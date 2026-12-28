//
//  ProxyWebModels.swift
//  OmniDesk
//
//  Data models for the ProxyWeb workspace (proxy profiles, bookmarks,
//  downloads, and Go relay IPC payloads).
//

import Foundation
import SwiftUI

enum ProxyProtocolType: String, Codable, CaseIterable, Identifiable {
    case builtin = "builtin"
    case socks5 = "socks5"
    case http = "http"
    case https = "https"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .builtin: return "内置无代理"
        case .socks5: return "SOCKS5"
        case .http: return "HTTP"
        case .https: return "HTTPS"
        }
    }

    var badgeColor: Color {
        switch self {
        case .builtin: return .teal
        case .socks5: return .indigo
        case .http: return .blue
        case .https: return .green
        }
    }

    var defaultPort: Int {
        switch self {
        case .builtin: return 0
        case .socks5: return 1080
        case .http: return 7890
        case .https: return 8443
        }
    }

    static var customProtocols: [ProxyProtocolType] {
        [.socks5, .http, .https]
    }
}

enum ProxyTransportMode: String, Codable, CaseIterable, Identifiable {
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

    var systemImage: String {
        switch self {
        case .auto: return "sparkles"
        case .tailscale: return "network.badge.shield.half.filled"
        case .direct: return "wifi"
        }
    }

    var tintColor: Color {
        switch self {
        case .auto: return .teal
        case .tailscale: return .purple
        case .direct: return .green
        }
    }
}

struct ProxyProfile: Codable, Identifiable, Equatable {
    static let builtinAutoID = "builtin-auto"
    static let builtinTailscaleID = "builtin-tailscale"
    static let builtinDirectID = "builtin-direct"

    var id: String
    var name: String
    var protocolType: ProxyProtocolType
    var transportMode: ProxyTransportMode
    var host: String
    var port: Int
    var username: String
    var allowInsecureTLS: Bool
    var isBuiltin: Bool
    var updatedAt: Date

    init(
        id: String = UUID().uuidString,
        name: String,
        protocolType: ProxyProtocolType,
        transportMode: ProxyTransportMode = .auto,
        host: String = "",
        port: Int = 0,
        username: String = "",
        allowInsecureTLS: Bool = false,
        isBuiltin: Bool = false,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.protocolType = protocolType
        self.transportMode = transportMode
        self.host = host
        self.port = port
        self.username = username
        self.allowInsecureTLS = allowInsecureTLS
        self.isBuiltin = isBuiltin
        self.updatedAt = updatedAt
    }

    var endpointSummary: String {
        if protocolType == .builtin {
            switch transportMode {
            case .auto: return "无需外部代理 · 自动走直连或 Tailscale"
            case .tailscale: return "无需外部代理 · 强制经内置 Tailscale 节点"
            case .direct: return "无需外部代理 · 直接访问网络"
            }
        }
        let authTag = username.isEmpty ? "" : " · 需认证"
        return "\(protocolType.label) · \(host):\(port)\(authTag)"
    }

    static var defaultBuiltins: [ProxyProfile] {
        [
            ProxyProfile(
                id: builtinAutoID,
                name: "直连 / Tailscale 自动",
                protocolType: .builtin,
                transportMode: .auto,
                isBuiltin: true
            ),
            ProxyProfile(
                id: builtinTailscaleID,
                name: "仅经 Tailscale 内网",
                protocolType: .builtin,
                transportMode: .tailscale,
                isBuiltin: true
            ),
            ProxyProfile(
                id: builtinDirectID,
                name: "仅直连（不走代理）",
                protocolType: .builtin,
                transportMode: .direct,
                isBuiltin: true
            )
        ]
    }
}

struct ProxyBookmark: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var title: String
    var url: String
    var createdAt: Date = Date()

    var hostDisplay: String {
        URL(string: url)?.host ?? url
    }
}

enum ProxyDownloadState: String, Codable {
    case downloading
    case completed
    case failed
    case cancelled
}

struct ProxyDownloadItem: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var filename: String
    var sourceURL: String
    var totalBytes: Int64
    var receivedBytes: Int64
    var state: ProxyDownloadState
    var localRelativePath: String
    var errorMessage: String?
    var createdAt: Date = Date()
    var statusText: String? = nil
    var completedSegments: Int? = nil
    var totalSegments: Int? = nil

    var progress: Double {
        if let totalSeg = totalSegments, totalSeg > 0, let doneSeg = completedSegments {
            return min(1.0, max(0.0, Double(doneSeg) / Double(totalSeg)))
        }
        guard totalBytes > 0 else { return state == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(receivedBytes) / Double(totalBytes)))
    }

    var hasDeterminateProgress: Bool {
        if let totalSeg = totalSegments, totalSeg > 0 { return true }
        return totalBytes > 0
    }

    var isVideoFile: Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm", "mkv", "ts"].contains(ext)
    }

    var canSaveToPhotos: Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v"].contains(ext)
    }
}

// MARK: - Media Sniffing & Proxy Video Download Models

enum ProxySniffedMediaKind: String, Codable, Equatable {
    case directVideo = "direct"
    case hls = "hls"

    var badgeText: String {
        switch self {
        case .hls: return "HLS"
        case .directVideo: return "VIDEO"
        }
    }
}

struct ProxyHLSVariant: Codable, Identifiable, Equatable {
    var url: String
    var bandwidth: Int64 = 0
    var resolution: String = ""
    var label: String = ""
    var codecs: String = ""

    var id: String { url }

    enum CodingKeys: String, CodingKey {
        case url, bandwidth, resolution, label, codecs
    }

    init(url: String, bandwidth: Int64 = 0, resolution: String = "", label: String = "", codecs: String = "") {
        self.url = url
        self.bandwidth = bandwidth
        self.resolution = resolution
        self.label = label
        self.codecs = codecs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        bandwidth = try c.decodeIfPresent(Int64.self, forKey: .bandwidth) ?? 0
        resolution = try c.decodeIfPresent(String.self, forKey: .resolution) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        codecs = try c.decodeIfPresent(String.self, forKey: .codecs) ?? ""
    }
}

struct ProxyMediaProbeResult: Codable, Equatable {
    var url: String = ""
    var kind: String = "direct"
    var contentType: String = ""
    var contentLength: Int64 = -1
    var filename: String = ""
    var isMaster: Bool = false
    var variants: [ProxyHLSVariant] = []
    var segmentCount: Int = 0
    var durationSeconds: Double = 0
    var isEncrypted: Bool = false
    var encryptionMethod: String = ""
    var isFmp4: Bool = false
    var error: String = ""

    enum CodingKeys: String, CodingKey {
        case url, kind, contentType, contentLength, filename, isMaster, variants
        case segmentCount, durationSeconds, isEncrypted, encryptionMethod, isFmp4, error
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "direct"
        contentType = try c.decodeIfPresent(String.self, forKey: .contentType) ?? ""
        contentLength = try c.decodeIfPresent(Int64.self, forKey: .contentLength) ?? -1
        filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? ""
        isMaster = try c.decodeIfPresent(Bool.self, forKey: .isMaster) ?? false
        variants = try c.decodeIfPresent([ProxyHLSVariant].self, forKey: .variants) ?? []
        segmentCount = try c.decodeIfPresent(Int.self, forKey: .segmentCount) ?? 0
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        isEncrypted = try c.decodeIfPresent(Bool.self, forKey: .isEncrypted) ?? false
        encryptionMethod = try c.decodeIfPresent(String.self, forKey: .encryptionMethod) ?? ""
        isFmp4 = try c.decodeIfPresent(Bool.self, forKey: .isFmp4) ?? false
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

struct ProxyMediaDownloadEvent: Decodable {
    var type: String
    var stage: String?
    var receivedBytes: Int64?
    var totalBytes: Int64?
    var completedSegments: Int?
    var totalSegments: Int?
    var speedBytesPerSec: Int64?
    var path: String?
    var needsRemux: Bool?
    var isFmp4: Bool?
    var contentType: String?
    var error: String?
}

struct ProxySniffedMedia: Identifiable, Equatable {
    let id: String // normalized URL key
    var url: String
    var title: String
    var kind: ProxySniffedMediaKind
    var mimeType: String
    var fileExtension: String
    var referer: String
    var userAgent: String
    var sourceHint: String
    var detectedAt: Date

    var hostDisplay: String {
        URL(string: url)?.host ?? url
    }

    var badgeText: String {
        if kind == .hls {
            return "M3U8"
        }
        let ext = fileExtension.uppercased()
        return ext.isEmpty ? "VIDEO" : ext
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let last = URL(string: url)?.lastPathComponent, !last.isEmpty, last != "/" {
            return last
        }
        return hostDisplay
    }
}

struct ProxyRelayState: Codable, Equatable {
    var listening: Bool = false
    var localPort: Int = 0
    var mode: String = "builtin"
    var transport: String = "auto"
    var upstreamAddr: String = ""
    var lastError: String = ""

    enum CodingKeys: String, CodingKey {
        case listening, localPort, mode, transport, upstreamAddr, lastError
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        listening = try c.decodeIfPresent(Bool.self, forKey: .listening) ?? false
        localPort = try c.decodeIfPresent(Int.self, forKey: .localPort) ?? 0
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? "builtin"
        transport = try c.decodeIfPresent(String.self, forKey: .transport) ?? "auto"
        upstreamAddr = try c.decodeIfPresent(String.self, forKey: .upstreamAddr) ?? ""
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
    }
}

struct ProxySiteTestResult: Codable, Equatable {
    var site: String = ""
    var reachable: Bool = false
    var statusCode: Int = 0
    var latencyMs: Int = 0
    var error: String = ""

    enum CodingKeys: String, CodingKey {
        case site, reachable, statusCode, latencyMs, error
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        site = try c.decodeIfPresent(String.self, forKey: .site) ?? ""
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        statusCode = try c.decodeIfPresent(Int.self, forKey: .statusCode) ?? 0
        latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs) ?? 0
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}

struct ProxyTestResult: Codable, Equatable {
    var reachable: Bool = false
    var latencyMs: Int = 0
    var usedRoute: String = ""
    var message: String = ""
    var error: String = ""
    var sites: [ProxySiteTestResult] = []

    enum CodingKeys: String, CodingKey {
        case reachable, latencyMs, usedRoute, message, error, sites
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs) ?? 0
        usedRoute = try c.decodeIfPresent(String.self, forKey: .usedRoute) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
        sites = try c.decodeIfPresent([ProxySiteTestResult].self, forKey: .sites) ?? []
    }
}
