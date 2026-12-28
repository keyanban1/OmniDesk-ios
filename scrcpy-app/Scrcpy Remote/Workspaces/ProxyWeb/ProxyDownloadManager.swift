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
import Photos
import UIKit

@MainActor
final class ProxyDownloadManager: NSObject, ObservableObject, WKDownloadDelegate {
    static let shared = ProxyDownloadManager()

    @Published var items: [ProxyDownloadItem] = []

    private var activeDownloads: [String: WKDownload] = [:]
    private var activeMediaTasks: [String: Task<Void, Never>] = [:]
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
        if let mediaTask = activeMediaTasks.removeValue(forKey: id) {
            mediaTask.cancel()
            if let idx = items.firstIndex(where: { $0.id == id }) {
                items[idx].state = .cancelled
                items[idx].statusText = nil
                items[idx].errorMessage = "已取消"
                persistHistory()
            }
            return
        }
        guard let dl = activeDownloads[id] else { return }
        dl.cancel { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cleanupActive(id: id)
                if let idx = self.items.firstIndex(where: { $0.id == id }) {
                    let item = self.items[idx]
                    if let partial = self.fileURL(for: item) {
                        try? FileManager.default.removeItem(at: partial)
                    }
                    self.items[idx].state = .cancelled
                    self.items[idx].statusText = nil
                    self.items[idx].errorMessage = "已取消"
                    self.persistHistory()
                }
            }
        }
    }

    func deleteItem(id: String) {
        if activeDownloads[id] != nil || activeMediaTasks[id] != nil {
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

    // MARK: - Sniffed Video & HLS Download (via Go ProxyWeb Relay + FFmpeg Remux)

    @discardableResult
    func startSniffedMediaDownload(
        media: ProxySniffedMedia,
        overrideURL: String? = nil,
        qualityLabel: String? = nil,
        cookies: String,
        allowInsecureTLS: Bool
    ) -> String {
        ensureDownloadsDirectoryExists()
        let downloadURL = (overrideURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? overrideURL!.trimmingCharacters(in: .whitespacesAndNewlines)
            : media.url

        let id = UUID().uuidString
        let isHLS = media.kind == .hls || downloadURL.lowercased().contains(".m3u8")
        let targetExt: String = {
            if isHLS { return "mp4" }
            let ext = media.fileExtension.lowercased()
            if ["mp4", "m4v", "mov", "webm", "mkv", "flv"].contains(ext) {
                return ext
            }
            return "mp4"
        }()

        let rawTitle = Self.buildMediaFilename(
            baseTitle: media.displayTitle,
            qualityLabel: qualityLabel,
            ext: targetExt
        )
        let finalDestURL = uniqueDestinationURL(for: rawTitle)
        // Always stage into a separate tmp directory so Go never writes directly to finalDestURL
        // (preventing in-place FFmpeg truncation when a direct URL turns out to be MPEG-TS/HLS).
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyMediaStage", isDirectory: true)
        try? FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let stagingURL = stageDir.appendingPathComponent("stage_\(id).\(isHLS ? "ts" : "part")")

        let item = ProxyDownloadItem(
            id: id,
            filename: finalDestURL.lastPathComponent,
            sourceURL: downloadURL,
            totalBytes: 0,
            receivedBytes: 0,
            state: .downloading,
            localRelativePath: finalDestURL.lastPathComponent,
            errorMessage: nil,
            statusText: isHLS ? "正在解析 m3u8 播放列表…" : "正在连接视频源…"
        )
        items.insert(item, at: 0)
        persistHistory()

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runGoMediaDownload(
                id: id,
                url: downloadURL,
                kind: isHLS ? "hls" : "direct",
                referer: media.referer,
                userAgent: media.userAgent,
                cookies: cookies,
                allowInsecureTLS: allowInsecureTLS,
                stagingURL: stagingURL,
                finalDestURL: finalDestURL
            )
        }
        activeMediaTasks[id] = task
        return id
    }

    private func runGoMediaDownload(
        id: String,
        url: String,
        kind: String,
        referer: String,
        userAgent: String,
        cookies: String,
        allowInsecureTLS: Bool,
        stagingURL: URL,
        finalDestURL: URL
    ) async {
        defer {
            activeMediaTasks.removeValue(forKey: id)
            if stagingURL != finalDestURL {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }

        do {
            try BridgeClient.shared.ensureRunning()
            _ = await ProxyWebStore.shared.applyActiveProfileToRelay()

            struct MediaDownloadBody: Encodable {
                let url: String
                let destPath: String
                let kind: String
                let referer: String
                let userAgent: String
                let cookies: String
                let allowInsecureTls: Bool
                let concurrency: Int
            }

            let body = MediaDownloadBody(
                url: url,
                destPath: stagingURL.path,
                kind: kind,
                referer: referer,
                userAgent: userAgent,
                cookies: cookies,
                allowInsecureTls: allowInsecureTLS,
                concurrency: 6
            )

            var doneEvent: ProxyMediaDownloadEvent?
            var streamError: String?

            try await BridgeClient.shared.streamNDJSONLines(
                path: "/_bridge/proxyweb/media/download-stream",
                body: body,
                timeoutSeconds: 3600
            ) { [weak self] line in
                guard let self,
                      let data = line.data(using: .utf8),
                      let ev = try? JSONDecoder().decode(ProxyMediaDownloadEvent.self, from: data) else {
                    return
                }
                switch ev.type {
                case "progress":
                    self.applyMediaProgressEvent(id: id, event: ev)
                case "done":
                    doneEvent = ev
                case "error":
                    streamError = ev.error ?? "视频下载失败"
                default:
                    break
                }
            }

            if Task.isCancelled {
                markMediaCancelled(id: id)
                return
            }
            if let err = streamError {
                markMediaFailed(id: id, message: err)
                return
            }
            guard let finished = doneEvent else {
                markMediaFailed(id: id, message: "下载流提前结束")
                return
            }

            var outputURL = finalDestURL
            let needsRemux = (finished.needsRemux ?? false) || (kind == "hls")

            if needsRemux {
                if let idx = items.firstIndex(where: { $0.id == id }) {
                    items[idx].statusText = "正在无损封装 MP4…"
                }

                let remuxInputPath = stagingURL.path
                let remuxOutputPath = finalDestURL.path
                let remuxResult: (Int32, String) = await Task.detached(priority: .userInitiated) {
                    var errBuf = [CChar](repeating: 0, count: 512)
                    let code = proxy_media_remux_to_mp4(remuxInputPath, remuxOutputPath, &errBuf, errBuf.count)
                    let msg = String(cString: errBuf)
                    return (code, msg)
                }.value

                // Check cancellation after blocking remux returns so cancelled downloads never flip back to .completed
                if Task.isCancelled || !items.contains(where: { $0.id == id && $0.state == .downloading }) {
                    try? FileManager.default.removeItem(at: finalDestURL)
                    try? FileManager.default.removeItem(at: stagingURL)
                    markMediaCancelled(id: id)
                    return
                }

                if remuxResult.0 != 0 {
                    // Never lose the downloaded stream: fall back to keeping the merged .ts file.
                    let tsFallbackName = (finalDestURL.deletingPathExtension().lastPathComponent) + ".ts"
                    let tsFallbackURL = uniqueDestinationURL(for: tsFallbackName)
                    try? FileManager.default.removeItem(at: finalDestURL)
                    if FileManager.default.fileExists(atPath: stagingURL.path) {
                        try FileManager.default.moveItem(at: stagingURL, to: tsFallbackURL)
                        outputURL = tsFallbackURL
                        AppLogger.shared.warn("proxyweb", "FFmpeg remux failed (\(remuxResult.1)); kept raw TS at \(tsFallbackURL.lastPathComponent)")
                    } else {
                        markMediaFailed(id: id, message: "封装 MP4 失败：\(remuxResult.1)")
                        return
                    }
                } else {
                    try? FileManager.default.removeItem(at: stagingURL)
                }
            } else {
                // Direct file download (no remux needed): move atomically from staging tmp into Downloads
                try? FileManager.default.removeItem(at: finalDestURL)
                try FileManager.default.moveItem(at: stagingURL, to: finalDestURL)
            }

            var finalSize = finished.receivedBytes ?? 0
            if let attrs = try? FileManager.default.attributesOfItem(atPath: outputURL.path),
               let size = attrs[.size] as? NSNumber {
                finalSize = size.int64Value
            }

            if let idx = items.firstIndex(where: { $0.id == id }) {
                items[idx].filename = outputURL.lastPathComponent
                items[idx].localRelativePath = outputURL.lastPathComponent
                items[idx].receivedBytes = finalSize
                items[idx].totalBytes = finalSize
                items[idx].state = .completed
                items[idx].statusText = nil
                items[idx].errorMessage = nil
                persistHistory()
                BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                    title: "ProxyWeb 视频下载完成",
                    body: "\(outputURL.lastPathComponent)（\(Formatters.bytes(finalSize))）"
                )
            }
        } catch is CancellationError {
            markMediaCancelled(id: id)
        } catch {
            if Task.isCancelled {
                markMediaCancelled(id: id)
            } else {
                markMediaFailed(id: id, message: error.localizedDescription)
            }
        }
    }

    private func applyMediaProgressEvent(id: String, event: ProxyMediaDownloadEvent) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        if let rec = event.receivedBytes, rec > 0 {
            items[idx].receivedBytes = rec
        }
        if let tot = event.totalBytes, tot > 0 {
            items[idx].totalBytes = tot
        }
        if let doneSeg = event.completedSegments {
            items[idx].completedSegments = doneSeg
        }
        if let totSeg = event.totalSegments, totSeg > 0 {
            items[idx].totalSegments = totSeg
        }

        let speedSuffix: String = {
            guard let sp = event.speedBytesPerSec, sp > 0 else { return "" }
            return " · \(Formatters.bytes(sp))/s"
        }()

        switch event.stage {
        case "resolving":
            items[idx].statusText = "正在解析视频地址…"
        case "merging":
            items[idx].statusText = "正在合并视频分片…"
        default:
            if let totSeg = event.totalSegments, totSeg > 0 {
                let doneSeg = event.completedSegments ?? 0
                let sizeStr = items[idx].receivedBytes > 0 ? " · \(Formatters.bytes(items[idx].receivedBytes))" : ""
                items[idx].statusText = "分片 \(doneSeg)/\(totSeg)\(sizeStr)\(speedSuffix)"
            } else if items[idx].totalBytes > 0 {
                items[idx].statusText = "\(Formatters.bytes(items[idx].receivedBytes)) / \(Formatters.bytes(items[idx].totalBytes))\(speedSuffix)"
            } else {
                items[idx].statusText = "已下载 \(Formatters.bytes(items[idx].receivedBytes))\(speedSuffix)"
            }
        }
    }

    private func markMediaCancelled(id: String) {
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].state = .cancelled
            items[idx].statusText = nil
            items[idx].errorMessage = "已取消"
            persistHistory()
        }
    }

    private func markMediaFailed(id: String, message: String) {
        if let idx = items.firstIndex(where: { $0.id == id }) {
            if items[idx].state != .cancelled {
                let name = items[idx].filename
                items[idx].state = .failed
                items[idx].statusText = nil
                items[idx].errorMessage = message
                persistHistory()
                BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                    title: "ProxyWeb 下载失败",
                    body: "\(name)：\(message)",
                    isError: true
                )
            }
        }
    }

    // MARK: - Save Video to iOS Photos Library

    func saveVideoToPhotos(url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(
                domain: "ProxyDownloadManager",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: "未授予「照片」写入权限，请在系统设置中允许 OmniDesk 添加照片。"]
            )
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }

    private static func buildMediaFilename(baseTitle: String, qualityLabel: String?, ext: String) -> String {
        var stem = sanitizeFilename(baseTitle)
        // Strip existing extension if it looks like a video/playlist extension.
        let lowerExt = (stem as NSString).pathExtension.lowercased()
        if ["m3u8", "m3u", "mp4", "m4v", "mov", "webm", "mkv", "flv", "ts"].contains(lowerExt) {
            stem = (stem as NSString).deletingPathExtension
        }
        if stem.count > 48 {
            stem = String(stem.prefix(48)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if stem.isEmpty {
            stem = "video-\(Int(Date().timeIntervalSince1970))"
        }
        if let q = qualityLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            let shortQ = q.components(separatedBy: " · ").first ?? q
            let cleanQ = sanitizeFilename(shortQ).replacingOccurrences(of: " ", with: "")
            if !cleanQ.isEmpty && !stem.localizedCaseInsensitiveContains(cleanQ) {
                stem += "_\(cleanQ)"
            }
        }
        return "\(stem).\(ext)"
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
            var finalBytes: Int64 = items[idx].receivedBytes
            if let url = fileURL(for: items[idx]),
               let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber {
                finalBytes = size.int64Value
                items[idx].receivedBytes = finalBytes
                items[idx].totalBytes = finalBytes
            }
            let finishedName = items[idx].filename
            persistHistory()
            BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                title: "ProxyWeb 文件下载完成",
                body: "\(finishedName)（\(Formatters.bytes(finalBytes))）"
            )
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let id = downloadIdByTask[ObjectIdentifier(download)] else { return }
        cleanupActive(id: id)
        if let idx = items.firstIndex(where: { $0.id == id }) {
            let item = items[idx]
            if let partial = fileURL(for: item) {
                try? FileManager.default.removeItem(at: partial)
            }
            if items[idx].state != .cancelled {
                let failedName = items[idx].filename
                items[idx].state = .failed
                items[idx].statusText = nil
                items[idx].errorMessage = error.localizedDescription
                persistHistory()
                BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                    title: "ProxyWeb 下载失败",
                    body: "\(failedName)：\(error.localizedDescription)",
                    isError: true
                )
            } else {
                persistHistory()
            }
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
        sweepOrphanedStagingFiles()
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              var decoded = try? JSONDecoder().decode([ProxyDownloadItem].self, from: data) else {
            return
        }
        // Any download interrupted by app termination transitions to cancelled/failed cleanly.
        for i in decoded.indices where decoded[i].state == .downloading {
            decoded[i].state = .cancelled
            decoded[i].statusText = nil
            decoded[i].errorMessage = "应用重启中断"
        }
        items = decoded
    }

    private func sweepOrphanedStagingFiles() {
        let dir = downloadsDirectory
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                return
            }
            for url in entries {
                let name = url.lastPathComponent
                if name.hasPrefix(".hls_dl_") || name.hasPrefix(".hls_staging_") || name.hasSuffix(".part") {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    private func persistHistory() {
        BackgroundKeepAliveManager.shared.updateTransferActivity(proxyCount: activeCount)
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
