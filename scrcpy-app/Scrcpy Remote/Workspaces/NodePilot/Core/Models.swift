import Foundation

// MARK: - Server Profile & Auth

enum PveAuthMode: String, Codable, CaseIterable, Identifiable {
    case token
    case password

    var id: String { rawValue }

    var label: String {
        switch self {
        case .token: return "API Token（推荐）"
        case .password: return "账号密码 (+TOTP)"
        }
    }
}

enum RouteMode: String, Codable, CaseIterable, Identifiable {
    case auto
    case lan
    case tailscale
    case `public`

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "自动优先"
        case .lan: return "内网直连"
        case .tailscale: return "Tailscale"
        case .public: return "公网远程"
        }
    }
}

struct ServerProfile: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var lanUrl: String
    var tailscaleUrl: String
    var publicUrl: String
    var routeMode: RouteMode
    var authMode: PveAuthMode
    var username: String
    var realm: String
    var tokenId: String
    var allowInsecureTls: Bool
    var expectedFingerprint: String

    init(
        id: String = "pve_\(Int(Date().timeIntervalSince1970 * 1000))",
        name: String = "",
        lanUrl: String = "",
        tailscaleUrl: String = "",
        publicUrl: String = "",
        routeMode: RouteMode = .auto,
        authMode: PveAuthMode = .token,
        username: String = "root",
        realm: String = "pam",
        tokenId: String = "",
        allowInsecureTls: Bool = true,
        expectedFingerprint: String = ""
    ) {
        self.id = id
        self.name = name
        self.lanUrl = lanUrl
        self.tailscaleUrl = tailscaleUrl
        self.publicUrl = publicUrl
        self.routeMode = routeMode
        self.authMode = authMode
        self.username = username
        self.realm = realm
        self.tokenId = tokenId
        self.allowInsecureTls = allowInsecureTls
        self.expectedFingerprint = expectedFingerprint
    }

    var fullUsername: String {
        username.contains("@") ? username : "\(username)@\(realm)"
    }

    var fullTokenId: String {
        if tokenId.contains("!") { return tokenId }
        if tokenId.isEmpty { return "" }
        return "\(fullUsername)!\(tokenId)"
    }

    var hasAnyEndpoint: Bool {
        !lanUrl.trimmingCharacters(in: .whitespaces).isEmpty ||
        !tailscaleUrl.trimmingCharacters(in: .whitespaces).isEmpty ||
        !publicUrl.trimmingCharacters(in: .whitespaces).isEmpty
    }
}

struct ServerSecret: Codable {
    var tokenSecret: String = ""
    var password: String = ""
}

// MARK: - Go Bridge & Tailscale Models

struct BridgeStartInfo: Codable {
    let port: Int
    let token: String
    let error: String?
}

struct TsPeer: Codable, Identifiable, Equatable {
    let id: String
    let hostName: String
    let dnsName: String
    let ips: [String]
    let os: String
    let online: Bool
    let active: Bool
    let relay: String
    let curAddr: String

    enum CodingKeys: String, CodingKey {
        case id, hostName, dnsName, ips, os, online, active, relay, curAddr
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? ""
        dnsName = try c.decodeIfPresent(String.self, forKey: .dnsName) ?? ""
        ips = try c.decodeIfPresent([String].self, forKey: .ips) ?? []
        os = try c.decodeIfPresent(String.self, forKey: .os) ?? ""
        online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        active = try c.decodeIfPresent(Bool.self, forKey: .active) ?? false
        relay = try c.decodeIfPresent(String.self, forKey: .relay) ?? ""
        curAddr = try c.decodeIfPresent(String.self, forKey: .curAddr) ?? ""
    }

    var isDirect: Bool { !curAddr.isEmpty }

    var suggestedPveUrl: String {
        if let ip = ips.first, !ip.isEmpty {
            return "https://\(ip):8006"
        }
        return "https://\(dnsName.isEmpty ? hostName : dnsName):8006"
    }
}

struct TsStatus: Codable, Equatable {
    var started: Bool = false
    var backendState: String = "Stopped"
    var authUrl: String = ""
    var selfHostname: String = ""
    var selfDnsName: String = ""
    var selfIps: [String] = []
    var homeDerp: String = ""
    var tailnetName: String = ""
    var controlUrl: String = ""
    var acceptRoutes: Bool = true
    var subnetRoutes: [String] = []
    var peers: [TsPeer] = []
    var lastError: String = ""

    var isRunning: Bool { started && backendState == "Running" }
    var needsLogin: Bool { started && backendState == "NeedsLogin" }

    enum CodingKeys: String, CodingKey {
        case started, backendState, authUrl, selfHostname, selfDnsName, selfIps, homeDerp, tailnetName, controlUrl, acceptRoutes, subnetRoutes, peers, lastError
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        started = try c.decodeIfPresent(Bool.self, forKey: .started) ?? false
        backendState = try c.decodeIfPresent(String.self, forKey: .backendState) ?? "Stopped"
        authUrl = try c.decodeIfPresent(String.self, forKey: .authUrl) ?? ""
        selfHostname = try c.decodeIfPresent(String.self, forKey: .selfHostname) ?? ""
        selfDnsName = try c.decodeIfPresent(String.self, forKey: .selfDnsName) ?? ""
        selfIps = try c.decodeIfPresent([String].self, forKey: .selfIps) ?? []
        homeDerp = try c.decodeIfPresent(String.self, forKey: .homeDerp) ?? ""
        tailnetName = try c.decodeIfPresent(String.self, forKey: .tailnetName) ?? ""
        controlUrl = try c.decodeIfPresent(String.self, forKey: .controlUrl) ?? ""
        acceptRoutes = try c.decodeIfPresent(Bool.self, forKey: .acceptRoutes) ?? true
        subnetRoutes = try c.decodeIfPresent([String].self, forKey: .subnetRoutes) ?? []
        peers = try c.decodeIfPresent([TsPeer].self, forKey: .peers) ?? []
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
    }
}

struct ProbeResult: Codable, Equatable {
    let route: String
    let url: String
    let reachable: Bool
    let latencyMs: Int
    let certFingerprint: String?
    let error: String?
}

struct RouteState: Codable, Equatable {
    var serverId: String = ""
    var mode: RouteMode = .auto
    var activeRoute: String = "none"
    var activeUrl: String = ""
    var latencyMs: Int = 0
    var certFingerprint: String = ""
    var probes: [String: ProbeResult] = [:]

    var activeRouteLabel: String {
        switch activeRoute {
        case "lan": return "内网直连"
        case "tailscale": return "Tailscale"
        case "public": return "公网远程"
        default: return "未连接"
        }
    }

    enum CodingKeys: String, CodingKey {
        case serverId, mode, activeRoute, activeUrl, latencyMs, certFingerprint, probes
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serverId = try c.decodeIfPresent(String.self, forKey: .serverId) ?? ""
        mode = try c.decodeIfPresent(RouteMode.self, forKey: .mode) ?? .auto
        activeRoute = try c.decodeIfPresent(String.self, forKey: .activeRoute) ?? "none"
        activeUrl = try c.decodeIfPresent(String.self, forKey: .activeUrl) ?? ""
        latencyMs = try c.decodeIfPresent(Int.self, forKey: .latencyMs) ?? 0
        certFingerprint = try c.decodeIfPresent(String.self, forKey: .certFingerprint) ?? ""
        probes = try c.decodeIfPresent([String: ProbeResult].self, forKey: .probes) ?? [:]
    }
}

struct GoLogEntry: Codable, Equatable {
    let timestamp: String
    let level: String
    let category: String
    let message: String
}

struct GoLogSnapshot: Codable, Equatable {
    let enabled: Bool?
    let entries: [GoLogEntry]
    let total: Int
    let fileBytes: Int64
}

// MARK: - Proxmox VE Models

struct PveNode: Identifiable, Equatable {
    var id: String { node }
    let node: String
    let status: String
    let cpu: Double
    let maxCpu: Int
    let mem: Int64
    let maxMem: Int64
    let disk: Int64
    let maxDisk: Int64
    let uptime: Int

    var isOnline: Bool { status == "online" }
    var memRatio: Double { maxMem > 0 ? min(1, max(0, Double(mem) / Double(maxMem))) : 0 }
    var diskRatio: Double { maxDisk > 0 ? min(1, max(0, Double(disk) / Double(maxDisk))) : 0 }
}

enum PveGuestType: String, CaseIterable {
    case qemu
    case lxc

    var label: String { self == .qemu ? "VM" : "LXC" }
}

struct PveGuest: Identifiable, Equatable {
    var id: String { "\(node)-\(type.rawValue)-\(vmid)" }
    let vmid: Int
    let name: String
    let node: String
    let type: PveGuestType
    let status: String
    let cpu: Double
    let cpus: Int
    let mem: Int64
    let maxMem: Int64
    let disk: Int64
    let maxDisk: Int64
    let uptime: Int
    let netIn: Int64
    let netOut: Int64

    var isRunning: Bool { status == "running" }
    var isStopped: Bool { status == "stopped" }
    var isPaused: Bool { status == "paused" }
    var memRatio: Double { maxMem > 0 ? min(1, max(0, Double(mem) / Double(maxMem))) : 0 }
}

struct LiveNetRate: Equatable {
    let inPerSec: Double
    let outPerSec: Double
}

struct PveGuestLiveStatus {
    let status: String
    let cpu: Double
    let mem: Int64
    let maxMem: Int64
    let netIn: Int64
    let netOut: Int64
    let uptime: Int
}

struct PveRrdPoint: Identifiable, Equatable {
    var id: Int { time }
    let time: Int
    let cpuPercent: Double
    let loadAvg: Double
    let memPercent: Double
    let netIn: Double
    let netOut: Double
    let diskRead: Double
    let diskWrite: Double

    var date: Date { Date(timeIntervalSince1970: TimeInterval(time)) }
}

struct PveStorage: Identifiable, Equatable {
    var id: String { "\(node)-\(storage)" }
    let storage: String
    let node: String
    let type: String
    let content: String
    let used: Int64
    let total: Int64
    let active: Bool
    let shared: Bool

    var usageRatio: Double { total > 0 ? min(1, max(0, Double(used) / Double(total))) : 0 }

    var contentTags: [String] {
        content.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

struct PveStorageContentItem: Identifiable, Equatable {
    var id: String { volid }
    let volid: String
    let storage: String
    let content: String // backup | iso | vztmpl | images | rootdir | snippets
    let size: Int64
    let format: String
    let vmid: Int?
    let ctime: Int
    let notes: String
    let isProtected: Bool

    var displayName: String {
        if let slash = volid.lastIndex(of: "/") {
            return String(volid[volid.index(after: slash)...])
        }
        if let colon = volid.firstIndex(of: ":") {
            return String(volid[volid.index(after: colon)...])
        }
        return volid
    }

    var contentLabel: String {
        switch content {
        case "backup": return "备份"
        case "iso": return "ISO 镜像"
        case "vztmpl": return "CT 模板"
        case "images": return "VM 磁盘"
        case "rootdir": return "CT 卷"
        case "snippets": return "片段"
        default: return content
        }
    }
}

struct PveTask: Identifiable, Equatable {
    var id: String { upid }
    let upid: String
    let node: String
    let type: String
    let targetId: String
    let user: String
    let status: String
    let startTime: Int

    var isRunning: Bool { status.isEmpty || status == "running" }
    var isSuccess: Bool { status == "OK" }
}

struct PveTicketResult {
    let ticket: String
    let csrfToken: String
    let username: String
    let needTfa: Bool
}

struct PveConsoleTicket {
    let port: Int
    let ticket: String
    let user: String
    let upid: String
}

struct PveSnapshot: Identifiable, Equatable {
    var id: String { name }
    let name: String
    let description: String
    let snaptime: Int
    let parent: String
    let hasVmState: Bool

    var isCurrent: Bool { name == "current" }
}

struct PveBackupItem: Identifiable, Equatable {
    var id: String { volid }
    let volid: String
    let storage: String
    let size: Int64
    let ctime: Int
    let format: String
    let notes: String
    let isProtected: Bool

    var fileName: String {
        volid.components(separatedBy: "/").last ?? volid
    }
}

struct PveClusterSnapshot: Equatable {
    let nodes: [PveNode]
    let guests: [PveGuest]
    let storages: [PveStorage]
    let tasks: [PveTask]
    let fetchedAt: Date

    var runningVms: Int { guests.filter { $0.type == .qemu && $0.isRunning }.count }
    var totalVms: Int { guests.filter { $0.type == .qemu }.count }
    var runningContainers: Int { guests.filter { $0.type == .lxc && $0.isRunning }.count }
    var totalContainers: Int { guests.filter { $0.type == .lxc }.count }
    var totalCpus: Int { nodes.reduce(0) { $0 + $1.maxCpu } }
    var avgCpuUsage: Double {
        let online = nodes.filter(\.isOnline)
        guard !online.isEmpty else { return 0 }
        return online.reduce(0.0) { $0 + $1.cpu } / Double(online.count)
    }
    var usedMem: Int64 { nodes.reduce(0) { $0 + $1.mem } }
    var totalMem: Int64 { nodes.reduce(0) { $0 + $1.maxMem } }
}

// MARK: - Formatting Helpers

enum Formatters {
    static func bytes(_ value: Int64) -> String {
        guard value > 0 else { return "0 B" }
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var v = Double(value)
        var idx = 0
        while v >= 1024 && idx < units.count - 1 {
            v /= 1024
            idx += 1
        }
        return idx == 0 ? "\(Int(v)) B" : String(format: "%.1f %@", v, units[idx])
    }

    static func rate(_ bytesPerSec: Double) -> String {
        guard bytesPerSec > 0 else { return "0 B/s" }
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var v = bytesPerSec
        var idx = 0
        while v >= 1024 && idx < units.count - 1 {
            v /= 1024
            idx += 1
        }
        return idx == 0 ? "\(Int(v)) B/s" : String(format: "%.1f %@", v, units[idx])
    }

    static func percent(_ ratio: Double) -> String {
        String(format: "%.1f%%", min(100, max(0, ratio * 100)))
    }

    static func uptime(_ seconds: Int) -> String {
        guard seconds > 0 else { return "--" }
        let d = seconds / 86400
        let h = (seconds % 86400) / 3600
        let m = (seconds % 3600) / 60
        if d > 0 { return "\(d)天 \(h)小时" }
        if h > 0 { return "\(h)小时 \(m)分" }
        return "\(m)分钟"
    }

    private static let timestampLock = NSLock()
    private static let timestampFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        return df
    }()

    static func timestamp(_ unixSeconds: Int) -> String {
        guard unixSeconds > 0 else { return "--" }
        timestampLock.lock()
        defer { timestampLock.unlock() }
        return timestampFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(unixSeconds)))
    }
}
