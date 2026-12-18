import Foundation
import SwiftUI

struct ProxyDownloadRecord: Identifiable, Codable, Equatable {
    let id: UUID
    var fileName: String
    var fileURLString: String
    var state: String
    var createdAt: Date
    var progress: Double?
    var bytesWritten: Int64?
    var bytesExpected: Int64?

    var fileURL: URL? { fileURLString.isEmpty ? nil : URL(string: fileURLString) }

    var progressFraction: Double {
        guard let progress else { return state == "已完成" ? 1 : 0 }
        return min(max(progress, 0), 1)
    }

    var byteProgressText: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        guard let bytesWritten else { return "等待下载…" }
        let written = formatter.string(fromByteCount: bytesWritten)
        guard let bytesExpected, bytesExpected > 0 else { return written }
        return "\(written) / \(formatter.string(fromByteCount: bytesExpected))"
    }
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
        let record = ProxyDownloadRecord(id: UUID(), fileName: safeName, fileURLString: "", state: "下载中", createdAt: Date(), progress: 0, bytesWritten: 0, bytesExpected: nil)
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
            item.progress = 1
        }
    }

    func updateProgress(_ record: ProxyDownloadRecord, completedUnitCount: Int64, totalUnitCount: Int64) {
        update(record.id) { item in
            let completed = max(0, completedUnitCount)
            item.bytesWritten = completed
            item.bytesExpected = totalUnitCount > 0 ? totalUnitCount : nil
            item.progress = totalUnitCount > 0 ? Double(completed) / Double(totalUnitCount) : nil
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
