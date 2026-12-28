//
//  ShellModels.swift
//  OmniDesk
//
//  Data models & Go Bridge DTOs for the ShellPilot workspace.
//

import Foundation

// MARK: - Route & Auth Enums

enum ShellRouteMode: String, Codable, CaseIterable, Identifiable {
    case auto
    case lan
    case tailscale

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "自动选路"
        case .lan: return "局域网直连"
        case .tailscale: return "Tailscale"
        }
    }
}

enum ShellAuthMode: String, Codable, CaseIterable, Identifiable {
    case password
    case keychainKey
    case inlineKey

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .password: return "密码认证"
        case .keychainKey: return "钥匙串密钥"
        case .inlineKey: return "独立私钥"
        }
    }
}

// MARK: - Persisted Domain Models

struct ShellHostProfile: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String = ""
    var groupName: String = "默认分组"
    var tags: [String] = []
    var isPinned: Bool = false

    var routeMode: ShellRouteMode = .auto
    var lanHost: String = ""
    var tailscaleHost: String = ""
    var port: Int = 22
    var username: String = "root"

    var authMode: ShellAuthMode = .password
    var keyId: String? = nil

    var jumpHostId: String? = nil

    var themeId: String = "dark"
    var fontSize: Double = 14.0
    var startupCommand: String = ""
    var osVendorId: String = ""
    var osDisplayName: String = ""
    var updatedAt: Date = Date()

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let addr = primaryAddress
        return addr.isEmpty ? "未命名主机" : "\(username)@\(addr)"
    }

    var primaryAddress: String {
        let lan = lanHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let ts = tailscaleHost.trimmingCharacters(in: .whitespacesAndNewlines)
        switch routeMode {
        case .lan:
            return lan.isEmpty ? ts : lan
        case .tailscale:
            return ts.isEmpty ? lan : ts
        case .auto:
            return lan.isEmpty ? ts : lan
        }
    }

    var endpointSubtitle: String {
        let addr = primaryAddress.isEmpty ? "未配置地址" : primaryAddress
        let portPart = port == 22 ? "" : ":\(port)"
        return "\(username)@\(addr)\(portPart)"
    }

    var normalizedGroupName: String {
        let trimmed = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "默认分组" : trimmed
    }

    init() {}

    init(
        id: String = UUID().uuidString,
        name: String = "",
        groupName: String = "默认分组",
        tags: [String] = [],
        isPinned: Bool = false,
        routeMode: ShellRouteMode = .auto,
        lanHost: String = "",
        tailscaleHost: String = "",
        port: Int = 22,
        username: String = "root",
        authMode: ShellAuthMode = .password,
        keyId: String? = nil,
        jumpHostId: String? = nil,
        themeId: String = "dark",
        fontSize: Double = 14.0,
        startupCommand: String = "",
        osVendorId: String = "",
        osDisplayName: String = "",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.groupName = groupName
        self.tags = tags
        self.isPinned = isPinned
        self.routeMode = routeMode
        self.lanHost = lanHost
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.username = username
        self.authMode = authMode
        self.keyId = keyId
        self.jumpHostId = jumpHostId
        self.themeId = themeId
        self.fontSize = fontSize
        self.startupCommand = startupCommand
        self.osVendorId = osVendorId
        self.osDisplayName = osDisplayName
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.groupName = try c.decodeIfPresent(String.self, forKey: .groupName) ?? "默认分组"
        self.tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        self.routeMode = try c.decodeIfPresent(ShellRouteMode.self, forKey: .routeMode) ?? .auto
        self.lanHost = try c.decodeIfPresent(String.self, forKey: .lanHost) ?? ""
        self.tailscaleHost = try c.decodeIfPresent(String.self, forKey: .tailscaleHost) ?? ""
        self.port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        self.username = try c.decodeIfPresent(String.self, forKey: .username) ?? "root"
        self.authMode = try c.decodeIfPresent(ShellAuthMode.self, forKey: .authMode) ?? .password
        self.keyId = try c.decodeIfPresent(String.self, forKey: .keyId)
        self.jumpHostId = try c.decodeIfPresent(String.self, forKey: .jumpHostId)
        self.themeId = try c.decodeIfPresent(String.self, forKey: .themeId) ?? "dark"
        self.fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 14.0
        self.startupCommand = try c.decodeIfPresent(String.self, forKey: .startupCommand) ?? ""
        self.osVendorId = try c.decodeIfPresent(String.self, forKey: .osVendorId) ?? ""
        self.osDisplayName = try c.decodeIfPresent(String.self, forKey: .osDisplayName) ?? ""
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

struct ShellHostSecrets: Equatable {
    var password: String = ""
    var inlinePrivateKey: String = ""
    var inlinePassphrase: String = ""
}

struct ShellKeyItem: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String = ""
    var algorithm: String = "ED25519"
    var publicKey: String = ""
    var fingerprint: String = ""
    var hasPassphrase: Bool = false
    var createdAt: Date = Date()

    init() {}

    init(
        id: String = UUID().uuidString,
        name: String,
        algorithm: String = "ED25519",
        publicKey: String = "",
        fingerprint: String = "",
        hasPassphrase: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.algorithm = algorithm
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        self.hasPassphrase = hasPassphrase
        self.createdAt = createdAt
    }
}

struct ShellKeySecrets: Equatable {
    var privateKeyPEM: String = ""
    var passphrase: String = ""
}

struct ShellSnippet: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var group: String = "常用命令"
    var title: String = ""
    var command: String = ""
    var sendEnter: Bool = true
    var note: String = ""

    var normalizedGroup: String {
        let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "常用命令" : trimmed
    }

    init() {}

    init(
        id: String = UUID().uuidString,
        group: String = "常用命令",
        title: String,
        command: String,
        sendEnter: Bool = true,
        note: String = ""
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.command = command
        self.sendEnter = sendEnter
        self.note = note
    }
}

struct ShellPortForwardProfile: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String = ""
    var hostId: String = ""
    var localPort: Int = 0
    var remoteHost: String = "127.0.0.1"
    var remotePort: Int = 8080

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return "\(remoteHost):\(remotePort)"
    }

    init() {}

    init(
        id: String = UUID().uuidString,
        name: String = "",
        hostId: String = "",
        localPort: Int = 0,
        remoteHost: String = "127.0.0.1",
        remotePort: Int = 8080
    ) {
        self.id = id
        self.name = name
        self.hostId = hostId
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
    }
}

// MARK: - Go Bridge Wire Payloads

final class ShellHostConfigPayload: Encodable {
    let id: String
    let name: String
    let routeMode: String
    let lanHost: String
    let tailscaleHost: String
    let port: Int
    let username: String
    let authType: String
    let password: String
    let privateKey: String
    let passphrase: String
    let expectedFingerprint: String
    let trustChangedHostKey: Bool
    let jumpHost: ShellHostConfigPayload?

    init(
        id: String,
        name: String,
        routeMode: String,
        lanHost: String,
        tailscaleHost: String,
        port: Int,
        username: String,
        authType: String,
        password: String,
        privateKey: String,
        passphrase: String,
        expectedFingerprint: String,
        trustChangedHostKey: Bool,
        jumpHost: ShellHostConfigPayload?
    ) {
        self.id = id
        self.name = name
        self.routeMode = routeMode
        self.lanHost = lanHost
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.username = username
        self.authType = authType
        self.password = password
        self.privateKey = privateKey
        self.passphrase = passphrase
        self.expectedFingerprint = expectedFingerprint
        self.trustChangedHostKey = trustChangedHostKey
        self.jumpHost = jumpHost
    }
}

struct ShellTerminalStartPayload: Encodable {
    let type: String = "start"
    let host: ShellHostConfigPayload
    let cols: Int
    let rows: Int
    let term: String
    let startupCommand: String
}

struct ShellTerminalResizePayload: Encodable {
    let type: String = "resize"
    let cols: Int
    let rows: Int
}

struct ShellTerminalServerEvent: Decodable {
    let type: String
    let route: String?
    let target: String?
    let address: String?
    let fingerprint: String?
    let keyType: String?
    let expected: String?
    let actual: String?
    let expectedFingerprint: String?
    let actualFingerprint: String?
    let hostAddress: String?
    let message: String?
    let vendorId: String?
    let displayName: String?

    var resolvedAddress: String? { target ?? address }
    var resolvedExpectedFingerprint: String? { expected ?? expectedFingerprint }
    var resolvedActualFingerprint: String? { actual ?? actualFingerprint }
}

struct ShellOSInfoResponse: Decodable, Equatable {
    let vendorId: String
    let displayName: String

    init(vendorId: String = "", displayName: String = "") {
        self.vendorId = vendorId
        self.displayName = displayName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.vendorId = try c.decodeIfPresent(String.self, forKey: .vendorId) ?? ""
        self.displayName = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
    }

    enum CodingKeys: String, CodingKey {
        case vendorId, displayName
    }
}

struct ShellProbeResult: Decodable, Equatable {
    let reachable: Bool
    let route: String
    let address: String
    let latencyMs: Int
    let error: String?

    init(
        reachable: Bool = false,
        route: String = "",
        address: String = "",
        latencyMs: Int = 0,
        error: String? = nil
    ) {
        self.reachable = reachable
        self.route = route
        self.address = address
        self.latencyMs = latencyMs
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        self.route = try c.decodeIfPresent(String.self, forKey: .usedRoute)
            ?? (try c.decodeIfPresent(String.self, forKey: .route))
            ?? ""
        self.address = try c.decodeIfPresent(String.self, forKey: .target)
            ?? (try c.decodeIfPresent(String.self, forKey: .address))
            ?? ""
        self.latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs) ?? 0
        let msg = try c.decodeIfPresent(String.self, forKey: .message)
            ?? (try c.decodeIfPresent(String.self, forKey: .error))
        self.error = reachable ? nil : msg
    }

    enum CodingKeys: String, CodingKey {
        case reachable, usedRoute, route, target, address, latencyMs, message, error
    }
}

struct ShellKeygenRequest: Encodable {
    let comment: String
    let passphrase: String
}

struct ShellKeygenResult: Decodable {
    let algorithm: String
    let privateKeyPem: String
    let publicKey: String
    let fingerprint: String
}

struct ShellSFTPPathRequest: Encodable {
    let host: ShellHostConfigPayload
    let path: String
    let isDir: Bool

    init(host: ShellHostConfigPayload, path: String, isDir: Bool = false) {
        self.host = host
        self.path = path
        self.isDir = isDir
    }
}

struct ShellSFTPRenameRequest: Encodable {
    let host: ShellHostConfigPayload
    let oldPath: String
    let newPath: String
}

struct ShellSFTPWriteTextRequest: Encodable {
    let host: ShellHostConfigPayload
    let path: String
    let content: String
}

struct ShellSFTPChmodRequest: Encodable {
    let host: ShellHostConfigPayload
    let path: String
    let mode: String
}

struct ShellTranscriptMatch: Identifiable, Equatable {
    let id: Int
    let lineNumber: Int
    let text: String
}

struct ShellSFTPFileEntry: Decodable, Identifiable, Equatable {
    let name: String
    let path: String
    let isDir: Bool
    let isSymlink: Bool
    let size: Int64
    let modeString: String
    let modTime: Int64

    var id: String { path }
    var mode: String { modeString }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        self.isDir = try c.decodeIfPresent(Bool.self, forKey: .isDir) ?? false
        self.isSymlink = try c.decodeIfPresent(Bool.self, forKey: .isSymlink) ?? false
        if let signed = try? c.decodeIfPresent(Int64.self, forKey: .size) {
            self.size = signed
        } else if let unsigned = try? c.decodeIfPresent(UInt64.self, forKey: .size) {
            self.size = Int64(min(unsigned, UInt64(Int64.max)))
        } else {
            self.size = 0
        }
        self.modeString = try c.decodeIfPresent(String.self, forKey: .modeString)
            ?? (try c.decodeIfPresent(String.self, forKey: .mode))
            ?? ""
        self.modTime = try c.decodeIfPresent(Int64.self, forKey: .modTime) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case name, path, isDir, isSymlink, size, modeString, mode, modTime
    }

    var formattedSize: String {
        if isDir { return "目录" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private static let dateLock = NSLock()
    private static let shortDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm"
        return fmt
    }()

    var formattedDate: String {
        guard modTime > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(modTime))
        Self.dateLock.lock()
        defer { Self.dateLock.unlock() }
        return Self.shortDateFormatter.string(from: date)
    }

    var isLikelyTextFile: Bool {
        guard !isDir, size <= 2 * 1024 * 1024 else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        let textExts: Set<String> = [
            "txt", "md", "json", "yml", "yaml", "toml", "ini", "conf", "cfg", "env",
            "sh", "bash", "zsh", "py", "go", "js", "ts", "tsx", "jsx", "swift",
            "c", "h", "cpp", "hpp", "rs", "java", "kt", "rb", "php", "html", "css",
            "xml", "sql", "log", "service", "dockerfile", "makefile", "csv", "properties"
        ]
        if textExts.contains(ext) { return true }
        let lower = name.lowercased()
        return lower == "dockerfile" || lower == "makefile" || lower.hasPrefix(".")
    }
}

struct ShellSFTPListResponse: Decodable {
    let path: String
    let entries: [ShellSFTPFileEntry]

    init(path: String = "/", entries: [ShellSFTPFileEntry] = []) {
        self.path = path
        self.entries = entries
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.path = try c.decodeIfPresent(String.self, forKey: .path) ?? "/"
        self.entries = try c.decodeIfPresent([ShellSFTPFileEntry].self, forKey: .entries) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case path, entries
    }
}

struct ShellSFTPTextResponse: Decodable {
    let path: String
    let content: String
    let size: Int64

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        self.content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        self.size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case path, content, size
    }
}

struct ShellSFTPUploadResponse: Decodable {
    let ok: Bool
    let bytes: Int64

    var written: Int64 { bytes }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? true
        self.bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes)
            ?? (try c.decodeIfPresent(Int64.self, forKey: .written))
            ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case ok, bytes, written
    }
}

struct ShellForwardStartRequest: Encodable {
    let id: String
    let name: String
    let host: ShellHostConfigPayload
    let localPort: Int
    let remoteHost: String
    let remotePort: Int
}

struct ShellForwardStopRequest: Encodable {
    let id: String
}

struct ShellForwardStatus: Decodable, Identifiable, Equatable {
    let id: String
    let name: String
    let hostId: String
    let hostName: String
    let listenAddr: String
    let localPort: Int
    let remoteAddr: String
    let usedRoute: String
    let activeConns: Int64
    let totalConns: Int64
    let bytesUp: Int64
    let bytesDown: Int64
    let running: Bool
    let lastError: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.hostId = try c.decodeIfPresent(String.self, forKey: .hostId) ?? ""
        self.hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? ""
        self.listenAddr = try c.decodeIfPresent(String.self, forKey: .listenAddr) ?? ""
        self.localPort = try c.decodeIfPresent(Int.self, forKey: .localPort) ?? 0
        self.remoteAddr = try c.decodeIfPresent(String.self, forKey: .remoteAddr) ?? ""
        self.usedRoute = try c.decodeIfPresent(String.self, forKey: .usedRoute) ?? ""
        self.activeConns = try c.decodeIfPresent(Int64.self, forKey: .activeConns) ?? 0
        self.totalConns = try c.decodeIfPresent(Int64.self, forKey: .totalConns) ?? 0
        self.bytesUp = try c.decodeIfPresent(Int64.self, forKey: .bytesSent)
            ?? (try c.decodeIfPresent(Int64.self, forKey: .bytesUp))
            ?? 0
        self.bytesDown = try c.decodeIfPresent(Int64.self, forKey: .bytesRecv)
            ?? (try c.decodeIfPresent(Int64.self, forKey: .bytesDown))
            ?? 0
        // Go forward/list and forward/start only return active rules, so default running = true when absent.
        self.running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? !self.listenAddr.isEmpty
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }

    enum CodingKeys: String, CodingKey {
        case id, name, hostId, hostName, listenAddr, localPort, remoteAddr, usedRoute
        case activeConns, totalConns, bytesSent, bytesRecv, bytesUp, bytesDown, running, lastError
    }
}

struct ShellForwardListResponse: Decodable {
    let forwards: [ShellForwardStatus]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.forwards = try c.decodeIfPresent([ShellForwardStatus].self, forKey: .forwards) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case forwards
    }
}

struct ShellHostKeyMismatchInfo: Identifiable, Equatable {
    let id = UUID()
    let hostAddress: String
    let expectedFingerprint: String
    let actualFingerprint: String
    let keyType: String
}
