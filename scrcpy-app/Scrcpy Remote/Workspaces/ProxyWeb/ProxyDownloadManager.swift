import Foundation
import SwiftUI
import QuickLook
import WebKit
import UniformTypeIdentifiers

struct ProxyDownloadRecord: Identifiable, Codable, Equatable {
    let id: UUID
    var fileName: String
    var fileURLString: String
    var state: String
    var createdAt: Date

    var fileURL: URL? { fileURLString.isEmpty ? nil : URL(string: fileURLString) }
}

@MainActor
final class ProxyDownloadManager: ObservableObject {
    static let shared = ProxyDownloadManager()

    @Published private(set) var downloads: [ProxyDownloadRecord] = []
    private let historyKey: String
    let storageDirectory: URL
    private var reservedDestinationPaths = Set<String>()

    var downloadDirectory: URL {
        try? FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        return storageDirectory
    }

    init(storageDirectory: URL? = nil, historyKey: String = "omnidesk.proxyweb.downloads.v1") {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.storageDirectory = storageDirectory ?? documents.appendingPathComponent("OmniDesk Downloads", isDirectory: true)
        self.historyKey = historyKey
        if let data = UserDefaults.standard.data(forKey: historyKey),
           let records = try? JSONDecoder().decode([ProxyDownloadRecord].self, from: data) {
            downloads = records
        }
    }

    func begin(fileName: String) -> ProxyDownloadRecord {
        var safeName = URL(fileURLWithPath: fileName.replacingOccurrences(of: "\\", with: "/")).lastPathComponent
        safeName = safeName
            .components(separatedBy: CharacterSet(charactersIn: "/\\")).joined(separator: "_")
        if safeName.isEmpty { safeName = "download" }
        let record = ProxyDownloadRecord(id: UUID(), fileName: safeName, fileURLString: "", state: "下载中", createdAt: Date())
        downloads.insert(record, at: 0)
        persist()
        return record
    }

    func destination(for record: ProxyDownloadRecord) -> URL {
        var destination = downloadDirectory.appendingPathComponent(record.fileName)
        var suffix = 1
        let base = destination.deletingPathExtension().lastPathComponent
        let ext = destination.pathExtension
        while FileManager.default.fileExists(atPath: destination.path) || reservedDestinationPaths.contains(destination.path) {
            let name = ext.isEmpty ? "\(base) (\(suffix))" : "\(base) (\(suffix)).\(ext)"
            destination = downloadDirectory.appendingPathComponent(name)
            suffix += 1
        }
        reservedDestinationPaths.insert(destination.path)
        return destination
    }

    func completed(_ record: ProxyDownloadRecord, destination: URL) {
        reservedDestinationPaths.remove(destination.path)
        update(record.id) { item in
            item.fileURLString = destination.absoluteString
            item.fileName = destination.lastPathComponent
            item.state = "已完成"
        }
    }

    func failed(_ record: ProxyDownloadRecord, destination: URL, error: Error) {
        reservedDestinationPaths.remove(destination.path)
        try? FileManager.default.removeItem(at: destination)
        update(record.id) { item in
            item.state = "失败: \(error.localizedDescription)"
        }
    }

    func delete(_ record: ProxyDownloadRecord) {
        if let url = record.fileURL { try? FileManager.default.removeItem(at: url) }
        downloads.removeAll(where: { $0.id == record.id })
        persist()
    }

    func clear() {
        for record in downloads where record.fileURL != nil {
            if let url = record.fileURL { try? FileManager.default.removeItem(at: url) }
        }
        downloads.removeAll()
        persist()
    }

    private func update(_ id: UUID, transform: (inout ProxyDownloadRecord) -> Void) {
        if let index = downloads.firstIndex(where: { $0.id == id }) {
            transform(&downloads[index])
            persist()
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(downloads) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }
}

@MainActor
final class ProxyWebBrowserCoordinator: NSObject, WKNavigationDelegate, WKDownloadDelegate {
    let allowInsecure: Bool
    let downloadManager: ProxyDownloadManager

    init(allowInsecure: Bool) {
        self.allowInsecure = allowInsecure
        self.downloadManager = .shared
        super.init()
    }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if allowInsecure,
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let record = downloadManager.begin(fileName: suggestedFilename)
        let destination = downloadManager.destination(for: record)
        completionHandler(destination)
        downloadDestinationRecords[ObjectIdentifier(download)] = (record, destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        if let pair = downloadDestinationRecords.removeValue(forKey: ObjectIdentifier(download)) {
            downloadManager.completed(pair.record, destination: pair.destination)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let pair = downloadDestinationRecords.removeValue(forKey: ObjectIdentifier(download)) {
            downloadManager.failed(pair.record, destination: pair.destination, error: error)
        }
    }

    private var downloadDestinationRecords: [ObjectIdentifier: (record: ProxyDownloadRecord, destination: URL)] = [:]
}
