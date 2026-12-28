import Foundation
import OSLog
import UIKit

enum LogLevel: String, CaseIterable, Codable, Identifiable {
    case debug = "DEBUG"
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"

    var id: String { rawValue }
}

struct UnifiedLogEntry: Identifiable, Hashable {
    let id = UUID()
    let timestamp: String
    let source: String      // "iOS" or "Go"
    let category: String    // e.g. "app", "pve", "tsnet", "router", "proxy", "ws"
    let level: LogLevel
    let message: String

    var formattedLine: String {
        "[\(timestamp)] [\(source)/\(category)] [\(level.rawValue)] \(message)"
    }
}

final class AppLogger: @unchecked Sendable {
    static let shared = AppLogger()

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "fun.isong.omnidesk.applogger.io", qos: .utility)
    private let osLog = Logger(subsystem: "fun.isong.omnidesk", category: "OmniDesk")
    private var entries: [UnifiedLogEntry] = []
    private var _isEnabled: Bool
    private let maxEntries = 1500
    private let maxFileBytes: UInt64 = 2 * 1024 * 1024
    private let isoFormatter: ISO8601DateFormatter
    let logDirectory: URL
    private let logFileURL: URL
    private static let enabledKey = "app_logging_enabled_v1"

    var isEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isEnabled
        }
        set {
            lock.lock()
            _isEnabled = newValue
            lock.unlock()
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
        }
    }

    private static let sanitizeRules: [(NSRegularExpression, String)] = {
        let specs: [(String, String)] = [
            (#"(?i)PVEAPIToken=[^\s"'&;]+"#, "[REDACTED]"),
            (#"(?i)PVEAuthCookie=[^\s"'&;]+"#, "[REDACTED]"),
            (#"(?i)tskey-[a-zA-Z0-9_\-]+"#, "[REDACTED]"),
            (#"(?i)(vncticket=)([^&\s"']+)"#, "$1[REDACTED]"),
            (#"(?i)(token=)([^&\s"']+)"#, "$1[REDACTED]"),
            (#"(?i)(password=)([^&\s"']+)"#, "$1[REDACTED]"),
            (#"(?i)(Authorization:\s*Bearer\s+)[^\s"']+"#, "$1[REDACTED]"),
            (#"(?i)(socks5h?://[^:\s/@]+:)([^@\s/]+)(@)"#, "$1[REDACTED]$3"),
            (#"(?i)(https?://[^:\s/@]+:)([^@\s/]+)(@)"#, "$1[REDACTED]$3"),
        ]
        return specs.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, replacement)
        }
    }()

    private init() {
        let saved = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool
        self._isEnabled = saved ?? false

        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.isoFormatter = fmt

        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.logDirectory = dir
        self.logFileURL = dir.appendingPathComponent("app_ios.log")
    }

    static func sanitize(_ input: String) -> String {
        var result = input
        for (regex, replacement) in sanitizeRules {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: replacement)
        }
        return result
    }

    func log(_ level: LogLevel, category: String, _ message: String) {
        guard isEnabled else { return }
        let clean = Self.sanitize(message).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        lock.lock()
        let timestamp = isoFormatter.string(from: Date())
        let entry = UnifiedLogEntry(
            timestamp: timestamp,
            source: "iOS",
            category: category,
            level: level,
            message: clean
        )
        if entries.count >= maxEntries {
            entries.removeFirst(maxEntries / 10)
        }
        entries.append(entry)
        lock.unlock()

        switch level {
        case .debug: osLog.debug("[\(category, privacy: .public)] \(clean, privacy: .public)")
        case .info:  osLog.info("[\(category, privacy: .public)] \(clean, privacy: .public)")
        case .warn:  osLog.warning("[\(category, privacy: .public)] \(clean, privacy: .public)")
        case .error: osLog.error("[\(category, privacy: .public)] \(clean, privacy: .public)")
        }

        let line = entry.formattedLine + "\n"
        ioQueue.async { [weak self] in
            self?.appendToDiskOnIOQueue(line)
        }
    }

    func debug(_ category: String, _ message: String) { log(.debug, category: category, message) }
    func info(_ category: String, _ message: String) { log(.info, category: category, message) }
    func warn(_ category: String, _ message: String) { log(.warn, category: category, message) }
    func error(_ category: String, _ message: String) { log(.error, category: category, message) }

    func swiftEntries() -> [UnifiedLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func swiftFileBytes() -> Int64 {
        ioQueue.sync {
            let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
    }

    func clearSwiftLogs() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        ioQueue.async { [logFileURL] in
            try? FileManager.default.removeItem(at: logFileURL)
        }
    }

    func buildDiagnosticsText(
        goSnapshot: GoLogSnapshot?,
        routeState: RouteState,
        tsStatus: TsStatus,
        activeServer: ServerProfile?
    ) -> String {
        lock.lock()
        let exportedAt = isoFormatter.string(from: Date())
        lock.unlock()
        var header: [String] = [
            "========== NodePilot Diagnostics ==========",
            "ExportedAt: \(exportedAt)",
            "Device: \(UIDevice.current.model) · iOS \(UIDevice.current.systemVersion)",
            "AppVersion: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"))",
            "ActiveServer: \(activeServer?.name ?? "None") (auth=\(activeServer?.authMode.rawValue ?? "-"), mode=\(routeState.mode.rawValue))",
            "ActiveRoute: \(routeState.activeRoute) latency=\(routeState.latencyMs)ms",
            "Tailscale: started=\(tsStatus.started) state=\(tsStatus.backendState) ips=\(tsStatus.selfIps.joined(separator: ",")) tailnet=\(tsStatus.tailnetName)",
            "===============================================",
            ""
        ]

        let merged = mergeEntries(goEntries: goSnapshot?.entries ?? [])
        header.append(contentsOf: merged.map(\.formattedLine))
        return header.joined(separator: "\n")
    }

    func mergeEntries(goEntries: [GoLogEntry]) -> [UnifiedLogEntry] {
        var combined = swiftEntries()
        for g in goEntries {
            let lvl = LogLevel(rawValue: g.level.uppercased()) ?? .info
            combined.append(
                UnifiedLogEntry(
                    timestamp: g.timestamp,
                    source: "Go",
                    category: g.category,
                    level: lvl,
                    message: g.message
                )
            )
        }
        combined.sort { $0.timestamp < $1.timestamp }
        return combined
    }

    func writeExportFile(text: String, prefix: String = "OmniDesk-logs") throws -> URL {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let fileName = "\(prefix)-\(df.string(from: Date())).log"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func appendToDiskOnIOQueue(_ line: String) {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
           let size = attrs[.size] as? UInt64,
           size >= maxFileBytes {
            try? Data().write(to: logFileURL)
        }
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: logFileURL.path),
           let handle = try? FileHandle(forWritingTo: logFileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: logFileURL, options: .atomic)
        }
    }
}
