import Foundation

enum ProxyWebMode: String, Codable, CaseIterable, Identifiable {
    case builtin, socks5, http, https
    var id: String { rawValue }
    var label: String {
        switch self {
        case .builtin: return "直连 / 内置"
        case .socks5: return "SOCKS5"
        case .http: return "HTTP"
        case .https: return "HTTPS"
        }
    }
}

enum ProxyWebTransport: String, Codable, CaseIterable, Identifiable {
    case auto, tailscale, direct
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "自动"
        case .tailscale: return "仅 Tailscale"
        case .direct: return "仅直连"
        }
    }
}

struct ProxyProfile: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var mode: ProxyWebMode
    var transport: ProxyWebTransport
    var host: String
    var port: Int
    var username: String
    var allowInsecureTls: Bool
    var updatedAt: Date

    init(id: UUID = UUID(), name: String = "新代理", mode: ProxyWebMode = .socks5, transport: ProxyWebTransport = .auto, host: String = "", port: Int = 1080, username: String = "", allowInsecureTls: Bool = false, updatedAt: Date = Date()) {
        self.id = id; self.name = name; self.mode = mode; self.transport = transport
        self.host = host; self.port = port; self.username = username
        self.allowInsecureTls = allowInsecureTls; self.updatedAt = updatedAt
    }
}

struct ProxyRelayState: Codable, Equatable {
    let listening: Bool
    let localPort: Int
    let mode: ProxyWebMode
    let transport: ProxyWebTransport
    let upstreamAddr: String?
    let lastError: String?
}

struct ProxySiteTestResult: Codable, Equatable, Identifiable {
    var id: String { site }
    let site: String
    let reachable: Bool
    let statusCode: Int?
    let latencyMs: Int64
    let error: String?
}

struct ProxyTestResult: Codable, Equatable {
    let reachable: Bool
    let latencyMs: Int64
    let usedRoute: String?
    let message: String?
    let error: String?
    let sites: [ProxySiteTestResult]?
}
