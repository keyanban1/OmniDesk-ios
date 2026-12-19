//
//  ProxyDownloadManager.swift
//  OmniDesk
//
//  WKDownloadDelegate implementation + persistent download manager that saves
//  files into Documents/OmniDesk Downloads (exposed in iOS Files app) with
//  live progress, QuickLook preview, and share sheet support.
//

import Foundation
import SwiftUI
import WebKit
import QuickLook
import UIKit

@MainActor
final class ProxyDownloadManager: NSObject, ObservableObject, WKDownloadDelegate {
    static let shared = ProxyDownloadManager()

    @Published var items: [ProxyDownloadItem] = []

    private var activeDownloads: [String: WKDownload] = [:]
    private var downloadIdByTask: [ObjectIdentifier: String] = [:]
    private var progressObservations: [String: NSKeyValueObservation] = [:]

    private static let storageKey = "omnidesk.proxyweb.downloads_v1"

    private override init() {
        super.init()
        ensureDownloadsDirectoryExists()
        loadHistory()
    }

    var activeCount: Int {
        items.filter { $0.state == .downloading }.count
    }

    var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("Downloads", isDirectory: true)
    }

    private func ensureDownloadsDirectoryExists() {
        try? FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
    }

    func fileURL(for item: ProxyDownloadItem) -> URL? {
        guard !item.localRelativePath.isEmpty else { return nil }
        let url = downloadsDirectory.appendingPathComponent(item.localRelativePath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Attachment from WKWebView

    func attach(download: WKDownload, sourceURL: String? = nil) {
        let id = UUID().uuidString
        let urlStr = sourceURL ?? download.originalRequest?.url?.absoluteString ?? ""
        let guessName = URL(string: urlStr)?.lastPathComponent.nilIfEmpty ?? "download-\(Int(Date().timeIntervalSince1970))"

        let item = ProxyDownloadItem(
            id: id,
            filename: guessName,
            sourceURL: urlStr,
            totalBytes: 0,
            receivedBytes: 0,
            state: .downloading,
            localRelativePath: "",
            errorMessage: nil
        )
        items.insert(item, at: 0)
        activeDownloads[id] = download
        downloadIdByTask[ObjectIdentifier(download)] = id
        download.delegate = self

        let obs = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak self] prog, _ in
            let completed = prog.completedUnitCount
            let total = prog.totalUnitCount
            Task { @MainActor [weak self] in
                self?.updateProgress(id: id, received: completed, total: total)
            }
        }
        progressObservations[id] = obs
        persistHistory()
    }

    func cancelDownload(id: String) {
        guard let dl = activeDownloads[id] else { return }
        dl.cancel { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cleanupActive(id: id)
                if let idx = self.items.firstIndex(where: { $0.id == id }) {
                    self.items[idx].state = .cancelled
                    self.items[idx].errorMessage = "已取消"
                    self.persistHistory()
                }
            }
        }
    }

    func deleteItem(id: String) {
        if activeDownloads[id] != nil {
            cancelDownload(id: id)
        }
        if let idx = items.firstIndex(where: { $0.id == id }) {
            let item = items[idx]
            if let fileURL = fileURL(for: item) {
                try? FileManager.default.removeItem(at: fileURL)
            }
            items.remove(at: idx)
            persistHistory()
        }
    }

    func clearFinishedItems(deleteFiles: Bool = false) {
        if deleteFiles {
            for item in items where item.state != .downloading {
                if let url = fileURL(for: item) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        items.removeAll { $0.state != .downloading }
        persistHistory()
    }

    // MARK: - WKDownloadDelegate

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        ensureDownloadsDirectoryExists()
        let sanitized = Self.sanitizeFilename(suggestedFilename)
        let destURL = uniqueDestinationURL(for: sanitized)
        let relName = destURL.lastPathComponent

        if let id = downloadIdByTask[ObjectIdentifier(download)],
           let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].filename = relName
            items[idx].localRelativePath = relName
            if response.expectedContentLength > 0 {
                items[idx].totalBytes = response.expectedContentLength
            }
            if items[idx].sourceURL.isEmpty, let respURL = response.url?.absoluteString {
                items[idx].sourceURL = respURL
            }
            persistHistory()
        }
        completionHandler(destURL)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let id = downloadIdByTask[ObjectIdentifier(download)] else { return }
        cleanupActive(id: id)
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].state = .completed
            items[idx].errorMessage = nil
            if let url = fileURL(for: items[idx]),
               let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber {
                let bytes = size.int64Value
                items[idx].receivedBytes = bytes
                items[idx].totalBytes = bytes
            }
            persistHistory()
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let id = downloadIdByTask[ObjectIdentifier(download)] else { return }
        cleanupActive(id: id)
        if let idx = items.firstIndex(where: { $0.id == id }) {
            if items[idx].state != .cancelled {
                items[idx].state = .failed
                items[idx].errorMessage = error.localizedDescription
            }
            persistHistory()
        }
    }

    func download(
        _ download: WKDownload,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           ProxyWebStore.shared.allowSelfSignedWebCert,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    // MARK: - Internal Helpers

    private func updateProgress(id: String, received: Int64, total: Int64) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].receivedBytes = max(0, received)
        if total > 0 {
            items[idx].totalBytes = total
        }
    }

    private func cleanupActive(id: String) {
        progressObservations[id]?.invalidate()
        progressObservations.removeValue(forKey: id)
        if let dl = activeDownloads.removeValue(forKey: id) {
            downloadIdByTask.removeValue(forKey: ObjectIdentifier(dl))
        }
    }

    private func uniqueDestinationURL(for filename: String) -> URL {
        let baseURL = downloadsDirectory.appendingPathComponent(filename)
        if !FileManager.default.fileExists(atPath: baseURL.path) {
            return baseURL
        }
        let ext = baseURL.pathExtension
        let stem = baseURL.deletingPathExtension().lastPathComponent
        for n in 1...999 {
            let candidateName = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let candidate = downloadsDirectory.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return downloadsDirectory.appendingPathComponent("\(UUID().uuidString)-\(filename)")
    }

    private static func sanitizeFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let replaced = trimmed.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return replaced.isEmpty ? "download-\(Int(Date().timeIntervalSince1970))" : replaced
    }

    private func loadHistory() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              var decoded = try? JSONDecoder().decode([ProxyDownloadItem].self, from: data) else {
            return
        }
        // Any download interrupted by app termination transitions to cancelled/failed cleanly.
        for i in decoded.indices where decoded[i].state == .downloading {
            decoded[i].state = .cancelled
            decoded[i].errorMessage = "应用重启中断"
        }
        items = decoded
    }

    private func persistHistory() {
        let capped = Array(items.prefix(100))
        if let data = try? JSONEncoder().encode(capped) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

// MARK: - QuickLook Preview & Share Sheet Helpers

struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

struct FileShareActivitySheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
