//
//  VaultModels.swift
//  OmniDesk
//
//  Data models for the VaultPilot workspace (multi-protocol remote storage,
//  Rclone Crypt overlay mounts, file entries, transfer queue, and playback history).
//

import Foundation
import SwiftUI

enum VaultPilotTab: Int, Hashable {
    case sources = 0
    case browser = 1
    case transfers = 2
    case photoSync = 3
}

enum VaultProtocol: String, Codable, CaseIterable, Identifiable {
    case webdav = "webdav"
    case sftp = "sftp"
    case smb = "smb"
    case ftp = "ftp"
    case s3 = "s3"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .webdav: return "WebDAV"
        case .sftp: return "SFTP"
        case .smb: return "SMB"
        case .ftp: return "FTP / FTPS"
        case .s3: return "S3 对象存储"
        }
    }

    var shortLabel: String {
        switch self {
        case .webdav: return "WebDAV"
        case .sftp: return "SFTP"
        case .smb: return "SMB"
        case .ftp: return "FTP"
        case .s3: return "S3"
        }
    }

    var systemImage: String {
        switch self {
        case .webdav: return "globe.badge.chevron.backward"
        case .sftp: return "terminal.fill"
        case .smb: return "externaldrive.connected.to.line.below.fill"
        case .ftp: return "arrow.up.arrow.down.square.fill"
        case .s3: return "icloud.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .webdav: return .blue
        case .sftp: return .mint
        case .smb: return .orange
        case .ftp: return .teal
        case .s3: return .indigo
        }
    }

    var defaultPort: Int {
        switch self {
        case .webdav: return 443
        case .sftp: return 22
        case .smb: return 445
        case .ftp: return 21
        case .s3: return 443
        }
    }
}

enum VaultTransportMode: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case tailscale = "tailscale"
    case direct = "direct"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动（直连 / Tailscale）"
        case .tailscale: return "仅经 Tailscale"
        case .direct: return "仅直连"
        }
    }

    var shortLabel: String {
        switch self {
        case .auto: return "自动"
        case .tailscale: return "Tailscale"
        case .direct: return "直连"
        }
    }
}

enum VaultFilenameEncryption: String, Codable, CaseIterable, Identifiable {
    case standard = "standard"
    case obfuscate = "obfuscate"
    case off = "off"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: return "Standard（标准 AES-EME）"
        case .obfuscate: return "Obfuscate（混淆）"
        case .off: return "Off（仅加密内容 .bin）"
        }
    }
}

struct VaultSourceProfile: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var protocolType: VaultProtocol
    var transport: VaultTransportMode = .auto
    var url: String = ""
    var host: String = ""
    var port: Int = 0
    var username: String = ""
    var share: String = ""
    var domain: String = ""
    var bucket: String = ""
    var region: String = "us-east-1"
    var accessKey: String = ""
    var forcePathStyle: Bool = false
    var tlsMode: String = "none" // FTP: none | explicit | implicit
    var basePath: String = ""
    var allowInsecureTLS: Bool = false
    var updatedAt: Date = Date()

    var endpointSummary: String {
        switch protocolType {
        case .webdav:
            return url.isEmpty ? "WebDAV" : url
        case .sftp:
            let p = port > 0 ? port : 22
            return "\(username.isEmpty ? "" : "\(username)@")\(host):\(p)"
        case .smb:
            let sh = share.isEmpty ? "自动发现共享" : "/\(share)"
            return "\(host)\(sh)"
        case .ftp:
            let p = port > 0 ? port : (tlsMode == "implicit" ? 990 : 21)
            let tlsTag = tlsMode == "none" ? "" : " (\(tlsMode.uppercased()))"
            return "\(host):\(p)\(tlsTag)"
        case .s3:
            let ep = URL(string: url)?.host ?? (url.isEmpty ? "amazonaws.com" : url)
            return "\(bucket) · \(ep)"
        }
    }
}

struct VaultSourceSecrets: Codable, Equatable {
    var password: String = ""
    var privateKey: String = ""
    var privateKeyPass: String = ""
    var secretKey: String = ""
}

struct VaultCryptProfile: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var sourceId: String
    var basePath: String = "/"
    var filenameEncryption: VaultFilenameEncryption = .standard
    var directoryNameEncryption: Bool = true
    var filenameEncoding: String = "base32" // base32 | base64 | base32768
    var suffix: String = ""                 // Optional encrypted file suffix (e.g. ".bin", ".mp4", ".enc", "none")
    var updatedAt: Date = Date()

    enum CodingKeys: String, CodingKey {
        case id, name, sourceId, basePath, filenameEncryption, directoryNameEncryption, filenameEncoding, suffix, updatedAt
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        sourceId: String,
        basePath: String = "/",
        filenameEncryption: VaultFilenameEncryption = .standard,
        directoryNameEncryption: Bool = true,
        filenameEncoding: String = "base32",
        suffix: String = "",
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.sourceId = sourceId
        self.basePath = basePath
        self.filenameEncryption = filenameEncryption
        self.directoryNameEncryption = directoryNameEncryption
        self.filenameEncoding = filenameEncoding
        self.suffix = suffix
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        sourceId = try c.decodeIfPresent(String.self, forKey: .sourceId) ?? ""
        basePath = try c.decodeIfPresent(String.self, forKey: .basePath) ?? "/"
        filenameEncryption = try c.decodeIfPresent(VaultFilenameEncryption.self, forKey: .filenameEncryption) ?? .standard
        directoryNameEncryption = try c.decodeIfPresent(Bool.self, forKey: .directoryNameEncryption) ?? true
        filenameEncoding = try c.decodeIfPresent(String.self, forKey: .filenameEncoding) ?? "base32"
        suffix = try c.decodeIfPresent(String.self, forKey: .suffix) ?? ""
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

struct VaultCryptSecrets: Codable, Equatable {
    var password: String = ""
    var salt: String = ""
}

/// Unified mount selectable in VaultBrowserView (either a direct source or a Crypt overlay).
struct VaultMountItem: Identifiable, Equatable {
    let id: String
    let name: String
    let subtitle: String
    let protocolType: VaultProtocol
    let isCrypt: Bool
    let source: VaultSourceProfile
    let crypt: VaultCryptProfile?
}

// MARK: - File Entries & Media Classification

enum VaultFileKind: Equatable {
    case folder
    case image
    case video
    case audio
    case text
    case document
    case other
}

struct VaultFileEntry: Codable, Identifiable, Equatable {
    var name: String
    var path: String
    var isDir: Bool
    var size: Int64
    var modTime: Date?
    var mimeType: String
    var encrypted: Bool

    var id: String { "\(isDir ? "d" : "f"):\(path)" }

    enum CodingKeys: String, CodingKey {
        case name, path, isDir, size, modTime, mimeType, encrypted
    }

    init(name: String, path: String, isDir: Bool, size: Int64 = 0, modTime: Date? = nil, mimeType: String = "", encrypted: Bool = false) {
        self.name = name
        self.path = path
        self.isDir = isDir
        self.size = size
        self.modTime = modTime
        self.mimeType = mimeType
        self.encrypted = encrypted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? "/"
        isDir = try c.decodeIfPresent(Bool.self, forKey: .isDir) ?? false
        size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType) ?? ""
        encrypted = try c.decodeIfPresent(Bool.self, forKey: .encrypted) ?? false
        if let rawDate = try c.decodeIfPresent(String.self, forKey: .modTime) {
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = fmt.date(from: rawDate) {
                modTime = d
            } else {
                fmt.formatOptions = [.withInternetDateTime]
                modTime = fmt.date(from: rawDate)
            }
        } else {
            modTime = nil
        }
    }

    var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }

    var kind: VaultFileKind {
        if isDir { return .folder }
        let ext = fileExtension
        if ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff"].contains(ext) || mimeType.hasPrefix("image/") {
            return .image
        }
        if ["mp4", "mov", "m4v", "mkv", "ts", "m2ts", "flv", "avi", "webm", "wmv", "rmvb"].contains(ext) || mimeType.hasPrefix("video/") {
            return .video
        }
        if ["mp3", "m4a", "flac", "wav", "aac", "ogg", "opus", "wma"].contains(ext) || mimeType.hasPrefix("audio/") {
            return .audio
        }
        if ["txt", "md", "markdown", "json", "yaml", "yml", "toml", "ini", "conf", "cfg", "log", "sh", "bash", "zsh", "py", "go", "swift", "c", "h", "cpp", "js", "jsx", "tsx", "css", "html", "xml", "sql", "csv", "env", "dockerfile", "gitignore"].contains(ext) || mimeType.hasPrefix("text/") {
            return .text
        }
        if ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "epub", "rtf"].contains(ext) {
            return .document
        }
        return .other
    }

    /// True for non-AVPlayer containers that should route through VaultLiveRemuxer (FFmpeg HLS).
    var needsLiveRemux: Bool {
        ["mkv", "ts", "m2ts", "flv", "avi", "webm"].contains(fileExtension)
    }

    var iconName: String {
        switch kind {
        case .folder: return encrypted ? "folder.fill.badge.questionmark" : "folder.fill"
        case .image: return "photo.fill"
        case .video: return "play.rectangle.fill"
        case .audio: return "waveform.circle.fill"
        case .text: return "doc.text.fill"
        case .document: return "doc.richtext.fill"
        case .other: return "doc.fill"
        }
    }

    var iconColor: Color {
        switch kind {
        case .folder: return encrypted ? .purple : .blue
        case .image: return .pink
        case .video: return .orange
        case .audio: return .teal
        case .text: return .mint
        case .document: return .red
        case .other: return .secondary
        }
    }
}

// MARK: - Transfers & Playback History

enum VaultTransferDirection: String, Codable {
    case download
    case upload
}

enum VaultTransferState: String, Codable {
    case running
    case completed
    case failed
    case cancelled
}

struct VaultTransferItem: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var direction: VaultTransferDirection
    var filename: String
    var mountId: String
    var mountName: String
    var remotePath: String
    var localRelativePath: String = ""
    var receivedBytes: Int64 = 0
    var totalBytes: Int64 = 0
    var speedBytesPerSec: Int64 = 0
    var state: VaultTransferState = .running
    var errorMessage: String? = nil
    var createdAt: Date = Date()
    var isCrypt: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, direction, filename, mountId, mountName, remotePath, localRelativePath
        case receivedBytes, totalBytes, speedBytesPerSec, state, errorMessage, createdAt, isCrypt
    }

    init(
        id: String = UUID().uuidString,
        direction: VaultTransferDirection,
        filename: String,
        mountId: String,
        mountName: String,
        remotePath: String,
        localRelativePath: String = "",
        receivedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        speedBytesPerSec: Int64 = 0,
        state: VaultTransferState = .running,
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        isCrypt: Bool = false
    ) {
        self.id = id
        self.direction = direction
        self.filename = filename
        self.mountId = mountId
        self.mountName = mountName
        self.remotePath = remotePath
        self.localRelativePath = localRelativePath
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
        self.speedBytesPerSec = speedBytesPerSec
        self.state = state
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.isCrypt = isCrypt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        direction = try c.decodeIfPresent(VaultTransferDirection.self, forKey: .direction) ?? .download
        filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? ""
        mountId = try c.decodeIfPresent(String.self, forKey: .mountId) ?? ""
        mountName = try c.decodeIfPresent(String.self, forKey: .mountName) ?? ""
        remotePath = try c.decodeIfPresent(String.self, forKey: .remotePath) ?? ""
        localRelativePath = try c.decodeIfPresent(String.self, forKey: .localRelativePath) ?? ""
        receivedBytes = try c.decodeIfPresent(Int64.self, forKey: .receivedBytes) ?? 0
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes) ?? 0
        speedBytesPerSec = try c.decodeIfPresent(Int64.self, forKey: .speedBytesPerSec) ?? 0
        state = try c.decodeIfPresent(VaultTransferState.self, forKey: .state) ?? .completed
        errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        isCrypt = try c.decodeIfPresent(Bool.self, forKey: .isCrypt) ?? false
    }

    var progress: Double {
        guard totalBytes > 0 else { return state == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(receivedBytes) / Double(totalBytes)))
    }

    var canSaveToPhotos: Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "jpg", "jpeg", "png", "heic", "gif", "webp"].contains(ext)
    }

    var isVideoFile: Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v"].contains(ext)
    }
}

struct VaultPlaybackRecord: Codable, Identifiable, Equatable {
    var id: String { "\(mountId)::\(remotePath)" }
    var mountId: String
    var mountName: String
    var remotePath: String
    var filename: String
    var encrypted: Bool
    var positionSeconds: Double
    var durationSeconds: Double
    var updatedAt: Date = Date()

    var progressRatio: Double {
        guard durationSeconds > 1 else { return 0 }
        return min(1.0, max(0.0, positionSeconds / durationSeconds))
    }
}

// MARK: - Bridge IPC Payloads

struct VaultTestResult: Codable, Equatable {
    var reachable: Bool = false
    var latencyMs: Int = 0
    var usedRoute: String = ""
    var message: String = ""
    var error: String = ""
    var shares: [String] = []

    enum CodingKeys: String, CodingKey {
        case reachable, latencyMs, usedRoute, message, error, shares
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs) ?? 0
        usedRoute = try c.decodeIfPresent(String.self, forKey: .usedRoute) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        shares = try c.decodeIfPresent([String].self, forKey: .shares) ?? []
    }
}

struct VaultListResponse: Codable {
    var path: String = "/"
    var entries: [VaultFileEntry] = []
    var error: String? = nil
}

struct VaultTextReadResponse: Codable {
    var content: String = ""
    var truncated: Bool = false
    var size: Int64 = 0
}

struct VaultDownloadEvent: Decodable {
    var type: String
    var receivedBytes: Int64?
    var totalBytes: Int64?
    var speedBytesPerSec: Int64?
    var path: String?
    var error: String?
}

struct VaultGoSourcePayload: Codable {
    var id: String
    var name: String
    var protocolType: String
    var transport: String
    var url: String
    var host: String
    var port: Int
    var username: String
    var password: String
    var privateKey: String
    var privateKeyPass: String
    var share: String
    var domain: String
    var bucket: String
    var region: String
    var accessKey: String
    var secretKey: String
    var forcePathStyle: Bool
    var tlsMode: String
    var basePath: String
    var allowInsecureTls: Bool

    enum CodingKeys: String, CodingKey {
        case id, name
        case protocolType = "protocol"
        case transport, url, host, port, username, password, privateKey, privateKeyPass
        case share, domain, bucket, region, accessKey, secretKey, forcePathStyle, tlsMode, basePath, allowInsecureTls
    }
}

struct VaultGoCryptPayload: Codable {
    var id: String
    var name: String
    var sourceId: String
    var basePath: String
    var password: String
    var salt: String
    var filenameEncryption: String
    var directoryNameEncryption: Bool
    var filenameEncoding: String
    var suffix: String
}

struct VaultGoMountPayload: Codable {
    var source: VaultGoSourcePayload
    var crypt: VaultGoCryptPayload?
}

struct VaultRcloneParseSource: Decodable, Identifiable {
    var id: String = ""
    var name: String = ""
    var protocolType: String = "webdav"
    var url: String = ""
    var host: String = ""
    var port: Int = 0
    var username: String = ""
    var password: String = ""
    var privateKey: String = ""
    var privateKeyPass: String = ""
    var share: String = ""
    var domain: String = ""
    var bucket: String = ""
    var region: String = "us-east-1"
    var accessKey: String = ""
    var secretKey: String = ""
    var forcePathStyle: Bool = false
    var tlsMode: String = "none"
    var allowInsecureTls: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, name
        case protocolType = "protocol"
        case url, host, port, username, password, privateKey, privateKeyPass
        case share, domain, bucket, region, accessKey, secretKey, forcePathStyle, tlsMode, allowInsecureTls
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        protocolType = try c.decodeIfPresent(String.self, forKey: .protocolType) ?? "webdav"
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 0
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
        privateKey = try c.decodeIfPresent(String.self, forKey: .privateKey) ?? ""
        privateKeyPass = try c.decodeIfPresent(String.self, forKey: .privateKeyPass) ?? ""
        share = try c.decodeIfPresent(String.self, forKey: .share) ?? ""
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? ""
        bucket = try c.decodeIfPresent(String.self, forKey: .bucket) ?? ""
        region = try c.decodeIfPresent(String.self, forKey: .region) ?? "us-east-1"
        accessKey = try c.decodeIfPresent(String.self, forKey: .accessKey) ?? ""
        secretKey = try c.decodeIfPresent(String.self, forKey: .secretKey) ?? ""
        forcePathStyle = try c.decodeIfPresent(Bool.self, forKey: .forcePathStyle) ?? false
        tlsMode = try c.decodeIfPresent(String.self, forKey: .tlsMode) ?? "none"
        allowInsecureTls = try c.decodeIfPresent(Bool.self, forKey: .allowInsecureTls) ?? false
    }
}

struct VaultRcloneParseCrypt: Decodable, Identifiable {
    var id: String = ""
    var name: String = ""
    var sourceId: String = ""
    var basePath: String = "/"
    var password: String = ""
    var salt: String = ""
    var filenameEncryption: String = "standard"
    var directoryNameEncryption: Bool = true
    var filenameEncoding: String = "base32"
    var suffix: String = ""

    enum CodingKeys: String, CodingKey {
        case id, name, sourceId, basePath, password, salt, filenameEncryption, directoryNameEncryption, filenameEncoding, suffix
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        sourceId = try c.decodeIfPresent(String.self, forKey: .sourceId) ?? ""
        basePath = try c.decodeIfPresent(String.self, forKey: .basePath) ?? "/"
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
        salt = try c.decodeIfPresent(String.self, forKey: .salt) ?? ""
        filenameEncryption = try c.decodeIfPresent(String.self, forKey: .filenameEncryption) ?? "standard"
        directoryNameEncryption = try c.decodeIfPresent(Bool.self, forKey: .directoryNameEncryption) ?? true
        filenameEncoding = try c.decodeIfPresent(String.self, forKey: .filenameEncoding) ?? "base32"
        suffix = try c.decodeIfPresent(String.self, forKey: .suffix) ?? ""
    }
}

struct VaultRcloneParseResult: Decodable {
    var sources: [VaultRcloneParseSource] = []
    var crypts: [VaultRcloneParseCrypt] = []
    var warnings: [String] = []

    enum CodingKeys: String, CodingKey {
        case sources, crypts, warnings
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sources = try c.decodeIfPresent([VaultRcloneParseSource].self, forKey: .sources) ?? []
        crypts = try c.decodeIfPresent([VaultRcloneParseCrypt].self, forKey: .crypts) ?? []
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }
}
