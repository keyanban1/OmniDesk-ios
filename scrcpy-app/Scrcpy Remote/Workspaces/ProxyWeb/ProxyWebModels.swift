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

    var progress: Double {
        guard totalBytes > 0 else { return state == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(receivedBytes) / Double(totalBytes)))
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

struct ProxyTestResult: Codable, Equatable {
    var reachable: Bool = false
    var latencyMs: Int = 0
    var usedRoute: String = ""
    var message: String = ""
    var error: String = ""

    enum CodingKeys: String, CodingKey {
        case reachable, latencyMs, usedRoute, message, error
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs) ?? 0
        usedRoute = try c.decodeIfPresent(String.self, forKey: .usedRoute) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        error = try c.decodeIfPresent(String.self, forKey: .error) ?? ""
    }
}
