//
//  DockerModels.swift
//  OmniDesk
//
//  Data models for DockerPilot workspace (multi-host profiles, SSH/Remote API configs,
//  and Docker Engine overview/container/stats/logs/resources responses).
//

import Foundation

enum DockerConnectionMode: String, Codable, CaseIterable, Identifiable {
    case sshSocket = "ssh_socket"
    case remoteAPI = "remote_api"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sshSocket: return "SSH 隧道 (docker.sock)"
        case .remoteAPI: return "Docker Remote API"
        }
    }

    var shortLabel: String {
        switch self {
        case .sshSocket: return "SSH 隧道"
        case .remoteAPI: return "Remote API"
        }
    }

    var hint: String {
        switch self {
        case .sshSocket:
            return "通过 SSH 隧道直连宿主机 /var/run/docker.sock，无需暴露 2375 端口，安全性最高。"
        case .remoteAPI:
            return "直连 Docker Engine HTTP/HTTPS API（2375/2376）或 docker-socket-proxy，支持自定义请求头。"
        }
    }
}

enum DockerRouteMode: String, Codable, CaseIterable, Identifiable {
    case auto = "auto"
    case lan = "lan"
    case tailscale = "tailscale"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "自动选路"
        case .lan: return "仅内网直连"
        case .tailscale: return "Tailscale"
        }
    }
}

enum DockerSSHAuthType: String, Codable, CaseIterable, Identifiable {
    case password = "password"
    case privateKey = "private_key"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .password: return "密码"
        case .privateKey: return "SSH 私钥"
        }
    }
}

struct DockerHostProfile: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var mode: DockerConnectionMode
    var routeMode: DockerRouteMode
    var lanHost: String
    var tailscaleHost: String
    var port: Int
    var sshUser: String
    var sshAuthType: DockerSSHAuthType
    var socketPath: String
    var useTLS: Bool
    var allowInsecureTLS: Bool
    var authHeaderName: String
    var composePaths: [String]
    var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, name, mode, routeMode, lanHost, tailscaleHost, port
        case sshUser, sshAuthType, socketPath, useTLS, allowInsecureTLS, authHeaderName
        case composePaths, updatedAt
    }

    init(
        id: String = UUID().uuidString,
        name: String,
        mode: DockerConnectionMode = .sshSocket,
        routeMode: DockerRouteMode = .auto,
        lanHost: String = "",
        tailscaleHost: String = "",
        port: Int = 22,
        sshUser: String = "root",
        sshAuthType: DockerSSHAuthType = .password,
        socketPath: String = "/var/run/docker.sock",
        useTLS: Bool = false,
        allowInsecureTLS: Bool = true,
        authHeaderName: String = "Authorization",
        composePaths: [String] = [],
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.mode = mode
        self.routeMode = routeMode
        self.lanHost = lanHost
        self.tailscaleHost = tailscaleHost
        self.port = port
        self.sshUser = sshUser
        self.sshAuthType = sshAuthType
        self.socketPath = socketPath
        self.useTLS = useTLS
        self.allowInsecureTLS = allowInsecureTLS
        self.authHeaderName = authHeaderName
        self.composePaths = composePaths
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Docker Host"
        mode = try c.decodeIfPresent(DockerConnectionMode.self, forKey: .mode) ?? .sshSocket
        routeMode = try c.decodeIfPresent(DockerRouteMode.self, forKey: .routeMode) ?? .auto
        lanHost = try c.decodeIfPresent(String.self, forKey: .lanHost) ?? ""
        tailscaleHost = try c.decodeIfPresent(String.self, forKey: .tailscaleHost) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        sshUser = try c.decodeIfPresent(String.self, forKey: .sshUser) ?? "root"
        sshAuthType = try c.decodeIfPresent(DockerSSHAuthType.self, forKey: .sshAuthType) ?? .password
        socketPath = try c.decodeIfPresent(String.self, forKey: .socketPath) ?? "/var/run/docker.sock"
        useTLS = try c.decodeIfPresent(Bool.self, forKey: .useTLS) ?? false
        allowInsecureTLS = try c.decodeIfPresent(Bool.self, forKey: .allowInsecureTLS) ?? true
        authHeaderName = try c.decodeIfPresent(String.self, forKey: .authHeaderName) ?? "Authorization"
        composePaths = try c.decodeIfPresent([String].self, forKey: .composePaths) ?? []
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    var endpointSummary: String {
        var parts: [String] = []
        if !lanHost.isEmpty { parts.append(lanHost) }
        if !tailscaleHost.isEmpty { parts.append("TS: \(tailscaleHost)") }
        if parts.isEmpty { return "未填写地址" }
        return "\(parts.joined(separator: " / ")) :\(port)"
    }
}

struct DockerHostSecrets {
    var sshPassword: String = ""
    var sshPrivateKey: String = ""
    var sshPassphrase: String = ""
    var authHeaderValue: String = ""
}

struct DockerHostConfigPayload: Encodable {
    let id: String
    let name: String
    let mode: String
    let routeMode: String
    let lanHost: String
    let tailscaleHost: String
    let port: Int
    let sshUser: String
    let sshAuthType: String
    let sshPassword: String
    let sshPrivateKey: String
    let sshPassphrase: String
    let socketPath: String
    let useTLS: Bool
    let allowInsecureTLS: Bool
    let authHeaderName: String
    let authHeaderValue: String
    let composePaths: [String]
}

// MARK: - API Response Models

struct DockerConnectionStatus: Codable, Equatable {
    var configured: Bool = false
    var connected: Bool = false
    var hostId: String = ""
    var hostName: String = ""
    var mode: String = ""
    var routeMode: String = "auto"
    var activeRoute: String = ""
    var activeTarget: String = ""
    var latencyMs: Int64 = 0
    var lastError: String = ""

    enum CodingKeys: String, CodingKey {
        case configured, connected, hostId, hostName, mode, routeMode, activeRoute, activeTarget, latencyMs, lastError
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configured = try c.decodeIfPresent(Bool.self, forKey: .configured) ?? false
        connected = try c.decodeIfPresent(Bool.self, forKey: .connected) ?? false
        hostId = try c.decodeIfPresent(String.self, forKey: .hostId) ?? ""
        hostName = try c.decodeIfPresent(String.self, forKey: .hostName) ?? ""
        mode = try c.decodeIfPresent(String.self, forKey: .mode) ?? ""
        routeMode = try c.decodeIfPresent(String.self, forKey: .routeMode) ?? "auto"
        activeRoute = try c.decodeIfPresent(String.self, forKey: .activeRoute) ?? ""
        activeTarget = try c.decodeIfPresent(String.self, forKey: .activeTarget) ?? ""
        latencyMs = try c.decodeIfPresent(Int64.self, forKey: .latencyMs) ?? 0
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError) ?? ""
    }

    var routeBadgeLabel: String {
        switch activeRoute {
        case "lan": return latencyMs > 0 ? "内网直连 · \(latencyMs)ms" : "内网直连"
        case "tailscale": return latencyMs > 0 ? "Tailscale · \(latencyMs)ms" : "Tailscale"
        default: return connected ? "已连接" : "未连接"
        }
    }
}

struct DockerTestResult: Codable, Equatable {
    var reachable: Bool = false
    var usedRoute: String = ""
    var target: String = ""
    var latencyMs: Int64 = 0
    var dockerVersion: String = ""
    var apiVersion: String = ""
    var operatingSystem: String = ""
    var hostname: String = ""
    var containersTotal: Int = 0
    var runningCount: Int = 0
    var message: String = ""

    enum CodingKeys: String, CodingKey {
        case reachable, usedRoute, target, latencyMs, dockerVersion, apiVersion, operatingSystem, hostname, containersTotal, runningCount, message
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reachable = try c.decodeIfPresent(Bool.self, forKey: .reachable) ?? false
        usedRoute = try c.decodeIfPresent(String.self, forKey: .usedRoute) ?? ""
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        latencyMs = try c.decodeIfPresent(Int64.self, forKey: .latencyMs) ?? 0
        dockerVersion = try c.decodeIfPresent(String.self, forKey: .dockerVersion) ?? ""
        apiVersion = try c.decodeIfPresent(String.self, forKey: .apiVersion) ?? ""
        operatingSystem = try c.decodeIfPresent(String.self, forKey: .operatingSystem) ?? ""
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        containersTotal = try c.decodeIfPresent(Int.self, forKey: .containersTotal) ?? 0
        runningCount = try c.decodeIfPresent(Int.self, forKey: .runningCount) ?? 0
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

struct DockerHostInfo: Codable, Equatable {
    var name: String = ""
    var serverVersion: String = ""
    var apiVersion: String = ""
    var operatingSystem: String = ""
    var osType: String = ""
    var architecture: String = ""
    var kernelVersion: String = ""
    var ncpu: Int = 0
    var memTotal: Int64 = 0
    var containersTotal: Int = 0
    var containersRunning: Int = 0
    var containersPaused: Int = 0
    var containersStopped: Int = 0
    var imagesCount: Int = 0
    var storageDriver: String = ""

    enum CodingKeys: String, CodingKey {
        case name, serverVersion, apiVersion, operatingSystem, osType, architecture, kernelVersion
        case ncpu, memTotal, containersTotal, containersRunning, containersPaused, containersStopped
        case imagesCount, storageDriver
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        serverVersion = try c.decodeIfPresent(String.self, forKey: .serverVersion) ?? ""
        apiVersion = try c.decodeIfPresent(String.self, forKey: .apiVersion) ?? ""
        operatingSystem = try c.decodeIfPresent(String.self, forKey: .operatingSystem) ?? ""
        osType = try c.decodeIfPresent(String.self, forKey: .osType) ?? ""
        architecture = try c.decodeIfPresent(String.self, forKey: .architecture) ?? ""
        kernelVersion = try c.decodeIfPresent(String.self, forKey: .kernelVersion) ?? ""
        ncpu = try c.decodeIfPresent(Int.self, forKey: .ncpu) ?? 0
        memTotal = try c.decodeIfPresent(Int64.self, forKey: .memTotal) ?? 0
        containersTotal = try c.decodeIfPresent(Int.self, forKey: .containersTotal) ?? 0
        containersRunning = try c.decodeIfPresent(Int.self, forKey: .containersRunning) ?? 0
        containersPaused = try c.decodeIfPresent(Int.self, forKey: .containersPaused) ?? 0
        containersStopped = try c.decodeIfPresent(Int.self, forKey: .containersStopped) ?? 0
        imagesCount = try c.decodeIfPresent(Int.self, forKey: .imagesCount) ?? 0
        storageDriver = try c.decodeIfPresent(String.self, forKey: .storageDriver) ?? ""
    }
}

struct DockerPortMapping: Codable, Equatable, Hashable {
    var ip: String = ""
    var privatePort: Int = 0
    var publicPort: Int = 0
    var type: String = "tcp"

    enum CodingKeys: String, CodingKey {
        case ip, privatePort, publicPort, type
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ip = try c.decodeIfPresent(String.self, forKey: .ip) ?? ""
        privatePort = try c.decodeIfPresent(Int.self, forKey: .privatePort) ?? 0
        publicPort = try c.decodeIfPresent(Int.self, forKey: .publicPort) ?? 0
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? "tcp"
    }

    var displayLabel: String {
        if publicPort > 0 {
            return "\(publicPort)→\(privatePort)/\(type)"
        }
        return "\(privatePort)/\(type)"
    }
}

struct DockerContainerSummary: Codable, Identifiable, Equatable {
    var id: String
    var shortId: String
    var name: String
    var image: String
    var imageId: String
    var command: String
    var created: Int64
    var state: String
    var status: String
    var health: String
    var composeProject: String
    var composeService: String
    var ports: [DockerPortMapping]
    var networks: [String]

    enum CodingKeys: String, CodingKey {
        case id, shortId, name, image, imageId, command, created, state, status, health
        case composeProject, composeService, ports, networks
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        shortId = try c.decodeIfPresent(String.self, forKey: .shortId) ?? String(id.prefix(12))
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? shortId
        image = try c.decodeIfPresent(String.self, forKey: .image) ?? ""
        imageId = try c.decodeIfPresent(String.self, forKey: .imageId) ?? ""
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        created = try c.decodeIfPresent(Int64.self, forKey: .created) ?? 0
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "unknown"
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        health = try c.decodeIfPresent(String.self, forKey: .health) ?? "none"
        composeProject = try c.decodeIfPresent(String.self, forKey: .composeProject) ?? ""
        composeService = try c.decodeIfPresent(String.self, forKey: .composeService) ?? ""
        ports = try c.decodeIfPresent([DockerPortMapping].self, forKey: .ports) ?? []
        networks = try c.decodeIfPresent([String].self, forKey: .networks) ?? []
    }

    var isRunning: Bool { state == "running" }
    var isPaused: Bool { state == "paused" }
    var isProblematic: Bool {
        state == "restarting" || state == "dead" || health == "unhealthy"
    }
}

struct DockerComposeServiceSummary: Codable, Identifiable, Equatable {
    var id: String { "\(serviceName)-\(containerId)" }
    var serviceName: String
    var image: String
    var containerName: String
    var containerId: String
    var state: String
    var status: String
    var health: String

    enum CodingKeys: String, CodingKey {
        case serviceName, image, containerName, containerId, state, status, health
    }

    init(
        serviceName: String,
        image: String = "",
        containerName: String = "",
        containerId: String = "",
        state: String = "not_created",
        status: String = "",
        health: String = "none"
    ) {
        self.serviceName = serviceName
        self.image = image
        self.containerName = containerName
        self.containerId = containerId
        self.state = state
        self.status = status
        self.health = health
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        serviceName = try c.decodeIfPresent(String.self, forKey: .serviceName) ?? ""
        image = try c.decodeIfPresent(String.self, forKey: .image) ?? ""
        containerName = try c.decodeIfPresent(String.self, forKey: .containerName) ?? ""
        containerId = try c.decodeIfPresent(String.self, forKey: .containerId) ?? ""
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "not_created"
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        health = try c.decodeIfPresent(String.self, forKey: .health) ?? "none"
    }

    var isNotCreated: Bool { state == "not_created" }
    var isRunning: Bool { state == "running" }
}

struct DockerComposeProjectSummary: Codable, Identifiable, Equatable {
    var id: String { "\(projectName)-\(workingDir)" }
    var projectName: String
    var workingDir: String
    var composeFile: String
    var canControl: Bool
    var totalCount: Int
    var runningCount: Int
    var stoppedCount: Int
    var missingCount: Int
    var services: [DockerComposeServiceSummary]

    enum CodingKeys: String, CodingKey {
        case projectName, workingDir, composeFile, canControl
        case totalCount, runningCount, stoppedCount, missingCount, services
    }

    init(
        projectName: String,
        workingDir: String = "",
        composeFile: String = "",
        canControl: Bool = false,
        totalCount: Int = 0,
        runningCount: Int = 0,
        stoppedCount: Int = 0,
        missingCount: Int = 0,
        services: [DockerComposeServiceSummary] = []
    ) {
        self.projectName = projectName
        self.workingDir = workingDir
        self.composeFile = composeFile
        self.canControl = canControl
        self.totalCount = totalCount
        self.runningCount = runningCount
        self.stoppedCount = stoppedCount
        self.missingCount = missingCount
        self.services = services
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projectName = try c.decodeIfPresent(String.self, forKey: .projectName) ?? ""
        workingDir = try c.decodeIfPresent(String.self, forKey: .workingDir) ?? ""
        composeFile = try c.decodeIfPresent(String.self, forKey: .composeFile) ?? ""
        canControl = try c.decodeIfPresent(Bool.self, forKey: .canControl) ?? false
        totalCount = try c.decodeIfPresent(Int.self, forKey: .totalCount) ?? 0
        runningCount = try c.decodeIfPresent(Int.self, forKey: .runningCount) ?? 0
        stoppedCount = try c.decodeIfPresent(Int.self, forKey: .stoppedCount) ?? 0
        missingCount = try c.decodeIfPresent(Int.self, forKey: .missingCount) ?? 0
        services = try c.decodeIfPresent([DockerComposeServiceSummary].self, forKey: .services) ?? []
    }
}

struct DockerComposeActionRequest: Encodable {
    let projectName: String
    let workingDir: String
    let composeFile: String
    let action: String
    let service: String
}

struct DockerComposeActionResult: Codable {
    var ok: Bool = false
    var output: String = ""
    var message: String = ""

    enum CodingKeys: String, CodingKey { case ok, output, message }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        output = try c.decodeIfPresent(String.self, forKey: .output) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

struct DockerComposeFileRequest: Encodable {
    let workingDir: String
    let composeFile: String
}

struct DockerComposeFileResponse: Codable {
    var workingDir: String = ""
    var composeFile: String = ""
    var content: String = ""
    var envPath: String = ""
    var envExists: Bool = false
    var envContent: String = ""

    enum CodingKeys: String, CodingKey {
        case workingDir, composeFile, content, envPath, envExists, envContent
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        workingDir = try c.decodeIfPresent(String.self, forKey: .workingDir) ?? ""
        composeFile = try c.decodeIfPresent(String.self, forKey: .composeFile) ?? ""
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        envPath = try c.decodeIfPresent(String.self, forKey: .envPath) ?? ""
        envExists = try c.decodeIfPresent(Bool.self, forKey: .envExists) ?? false
        envContent = try c.decodeIfPresent(String.self, forKey: .envContent) ?? ""
    }
}

struct DockerComposeValidateRequest: Encodable {
    let workingDir: String
    let composeFile: String
    let content: String
    let envContent: String
    let includeEnv: Bool
}

struct DockerComposeValidateResult: Codable, Equatable {
    var valid: Bool = false
    var message: String = ""
    var output: String = ""

    enum CodingKeys: String, CodingKey { case valid, message, output }

    init(valid: Bool = false, message: String = "", output: String = "") {
        self.valid = valid
        self.message = message
        self.output = output
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        valid = try c.decodeIfPresent(Bool.self, forKey: .valid) ?? false
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        output = try c.decodeIfPresent(String.self, forKey: .output) ?? ""
    }
}

struct DockerComposeSaveRequest: Encodable {
    let projectName: String
    let workingDir: String
    let composeFile: String
    let content: String
    let envContent: String
    let saveEnv: Bool
    let applyUpdate: Bool
    let pullBeforeUp: Bool
    let removeOrphans: Bool
}

struct DockerComposeSaveResult: Codable, Equatable {
    var ok: Bool = false
    var validated: Bool = false
    var saved: Bool = false
    var applied: Bool = false
    var backupFile: String = ""
    var output: String = ""
    var message: String = ""

    enum CodingKeys: String, CodingKey {
        case ok, validated, saved, applied, backupFile, output, message
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        validated = try c.decodeIfPresent(Bool.self, forKey: .validated) ?? false
        saved = try c.decodeIfPresent(Bool.self, forKey: .saved) ?? false
        applied = try c.decodeIfPresent(Bool.self, forKey: .applied) ?? false
        backupFile = try c.decodeIfPresent(String.self, forKey: .backupFile) ?? ""
        output = try c.decodeIfPresent(String.self, forKey: .output) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

struct DockerOverviewResponse: Codable {
    var status: DockerConnectionStatus
    var hostInfo: DockerHostInfo
    var containers: [DockerContainerSummary]
    var composeProjects: [DockerComposeProjectSummary]

    enum CodingKeys: String, CodingKey {
        case status, hostInfo, containers, composeProjects
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(DockerConnectionStatus.self, forKey: .status) ?? DockerConnectionStatus()
        hostInfo = try c.decodeIfPresent(DockerHostInfo.self, forKey: .hostInfo) ?? DockerHostInfo()
        containers = try c.decodeIfPresent([DockerContainerSummary].self, forKey: .containers) ?? []
        composeProjects = try c.decodeIfPresent([DockerComposeProjectSummary].self, forKey: .composeProjects) ?? []
    }
}

struct DockerCreatePortBinding: Encodable, Identifiable, Equatable {
    let id = UUID()
    var hostIp: String = ""
    var hostPort: String = ""
    var containerPort: String = ""
    var protocolType: String = "tcp"

    enum CodingKeys: String, CodingKey {
        case hostIp, hostPort, containerPort
        case protocolType = "protocol"
    }
}

struct DockerCreateMountBinding: Encodable, Identifiable, Equatable {
    let id = UUID()
    var source: String = ""
    var target: String = ""
    var readOnly: Bool = false

    enum CodingKeys: String, CodingKey {
        case source, target, readOnly
    }
}

struct DockerCreateContainerRequest: Encodable {
    let name: String
    let image: String
    let autoPull: Bool
    let ports: [DockerCreatePortBinding]
    let mounts: [DockerCreateMountBinding]
    let env: [String]
    let network: String
    let restartPolicy: String
    let cmd: [String]
    let privileged: Bool
    let tty: Bool
    let startImmediately: Bool
}

struct DockerCreateContainerResponse: Codable {
    var id: String = ""
    var started: Bool = false
    var pulled: Bool = false
    var warnings: [String] = []

    enum CodingKeys: String, CodingKey { case id, started, pulled, warnings }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        started = try c.decodeIfPresent(Bool.self, forKey: .started) ?? false
        pulled = try c.decodeIfPresent(Bool.self, forKey: .pulled) ?? false
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
    }
}

struct DockerRetagImageRequest: Encodable {
    let newRepo: String
    let newTag: String
    let oldRef: String
    let deleteOldTag: Bool
}

struct DockerRetagImageResult: Codable {
    var ok: Bool = false
    var newRef: String = ""
    var deletedOld: Bool = false
    var warning: String = ""

    enum CodingKeys: String, CodingKey { case ok, newRef, deletedOld, warning }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        newRef = try c.decodeIfPresent(String.self, forKey: .newRef) ?? ""
        deletedOld = try c.decodeIfPresent(Bool.self, forKey: .deletedOld) ?? false
        warning = try c.decodeIfPresent(String.self, forKey: .warning) ?? ""
    }
}

struct DockerBindMountSummary: Codable, Identifiable, Equatable {
    var id: String { "\(source)->\(destination)-\(rw)" }
    var source: String
    var destination: String
    var rw: Bool
    var containers: [String]

    enum CodingKeys: String, CodingKey {
        case source, destination, rw, containers
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        destination = try c.decodeIfPresent(String.self, forKey: .destination) ?? ""
        rw = try c.decodeIfPresent(Bool.self, forKey: .rw) ?? true
        containers = try c.decodeIfPresent([String].self, forKey: .containers) ?? []
    }
}

struct DockerDaemonActionRequest: Encodable {
    let action: String
}

struct DockerDaemonActionResult: Codable {
    var ok: Bool = false
    var action: String = ""
    var output: String = ""
    var message: String = ""

    enum CodingKeys: String, CodingKey {
        case ok, action, output, message
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        action = try c.decodeIfPresent(String.self, forKey: .action) ?? ""
        output = try c.decodeIfPresent(String.self, forKey: .output) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

struct DockerHostMetrics: Codable, Equatable {
    var supported: Bool = false
    var hostname: String = ""
    var osName: String = ""
    var kernel: String = ""
    var arch: String = ""
    var uptimeSeconds: Int64 = 0
    var ipAddresses: String = ""
    var serviceStatus: String = "unknown"
    var cpuCores: Int = 0
    var cpuPercent: Double = 0
    var load1: Double = 0
    var load5: Double = 0
    var load15: Double = 0
    var memTotalBytes: UInt64 = 0
    var memUsedBytes: UInt64 = 0
    var memPercent: Double = 0
    var diskTotalBytes: UInt64 = 0
    var diskUsedBytes: UInt64 = 0
    var diskPercent: Double = 0
    var dockerDiskTotal: UInt64 = 0
    var dockerDiskUsed: UInt64 = 0
    var dockerDiskPct: Double = 0
    var message: String = ""

    enum CodingKeys: String, CodingKey {
        case supported, hostname, osName, kernel, arch, uptimeSeconds, ipAddresses, serviceStatus
        case cpuCores, cpuPercent, load1, load5, load15
        case memTotalBytes, memUsedBytes, memPercent
        case diskTotalBytes, diskUsedBytes, diskPercent
        case dockerDiskTotal, dockerDiskUsed, dockerDiskPct, message
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        supported = try c.decodeIfPresent(Bool.self, forKey: .supported) ?? false
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        osName = try c.decodeIfPresent(String.self, forKey: .osName) ?? ""
        kernel = try c.decodeIfPresent(String.self, forKey: .kernel) ?? ""
        arch = try c.decodeIfPresent(String.self, forKey: .arch) ?? ""
        uptimeSeconds = try c.decodeIfPresent(Int64.self, forKey: .uptimeSeconds) ?? 0
        ipAddresses = try c.decodeIfPresent(String.self, forKey: .ipAddresses) ?? ""
        serviceStatus = try c.decodeIfPresent(String.self, forKey: .serviceStatus) ?? "unknown"
        cpuCores = try c.decodeIfPresent(Int.self, forKey: .cpuCores) ?? 0
        cpuPercent = try c.decodeIfPresent(Double.self, forKey: .cpuPercent) ?? 0
        load1 = try c.decodeIfPresent(Double.self, forKey: .load1) ?? 0
        load5 = try c.decodeIfPresent(Double.self, forKey: .load5) ?? 0
        load15 = try c.decodeIfPresent(Double.self, forKey: .load15) ?? 0
        memTotalBytes = try c.decodeIfPresent(UInt64.self, forKey: .memTotalBytes) ?? 0
        memUsedBytes = try c.decodeIfPresent(UInt64.self, forKey: .memUsedBytes) ?? 0
        memPercent = try c.decodeIfPresent(Double.self, forKey: .memPercent) ?? 0
        diskTotalBytes = try c.decodeIfPresent(UInt64.self, forKey: .diskTotalBytes) ?? 0
        diskUsedBytes = try c.decodeIfPresent(UInt64.self, forKey: .diskUsedBytes) ?? 0
        diskPercent = try c.decodeIfPresent(Double.self, forKey: .diskPercent) ?? 0
        dockerDiskTotal = try c.decodeIfPresent(UInt64.self, forKey: .dockerDiskTotal) ?? 0
        dockerDiskUsed = try c.decodeIfPresent(UInt64.self, forKey: .dockerDiskUsed) ?? 0
        dockerDiskPct = try c.decodeIfPresent(Double.self, forKey: .dockerDiskPct) ?? 0
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

enum DockerComposeFilterMode: Equatable, Hashable {
    case all
    case composeOnly
    case excludeCompose
    case project(String)

    var displayLabel: String {
        switch self {
        case .all: return "全部容器"
        case .composeOnly: return "仅 Compose 项目"
        case .excludeCompose: return "不含 Compose"
        case .project(let name): return "项目：\(name)"
        }
    }
}

struct DockerContainerStats: Codable, Equatable {
    var containerId: String = ""
    var cpuPercent: Double = 0
    var memoryUsage: UInt64 = 0
    var memoryLimit: UInt64 = 0
    var memoryPercent: Double = 0
    var networkRxBytes: UInt64 = 0
    var networkTxBytes: UInt64 = 0
    var blockReadBytes: UInt64 = 0
    var blockWriteBytes: UInt64 = 0
    var pids: UInt64 = 0
    var onlineCpus: UInt32 = 1
    var readAt: String = ""

    enum CodingKeys: String, CodingKey {
        case containerId, cpuPercent, memoryUsage, memoryLimit, memoryPercent
        case networkRxBytes, networkTxBytes, blockReadBytes, blockWriteBytes, pids, onlineCpus, readAt
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        containerId = try c.decodeIfPresent(String.self, forKey: .containerId) ?? ""
        cpuPercent = try c.decodeIfPresent(Double.self, forKey: .cpuPercent) ?? 0
        memoryUsage = try c.decodeIfPresent(UInt64.self, forKey: .memoryUsage) ?? 0
        memoryLimit = try c.decodeIfPresent(UInt64.self, forKey: .memoryLimit) ?? 0
        memoryPercent = try c.decodeIfPresent(Double.self, forKey: .memoryPercent) ?? 0
        networkRxBytes = try c.decodeIfPresent(UInt64.self, forKey: .networkRxBytes) ?? 0
        networkTxBytes = try c.decodeIfPresent(UInt64.self, forKey: .networkTxBytes) ?? 0
        blockReadBytes = try c.decodeIfPresent(UInt64.self, forKey: .blockReadBytes) ?? 0
        blockWriteBytes = try c.decodeIfPresent(UInt64.self, forKey: .blockWriteBytes) ?? 0
        pids = try c.decodeIfPresent(UInt64.self, forKey: .pids) ?? 0
        onlineCpus = try c.decodeIfPresent(UInt32.self, forKey: .onlineCpus) ?? 1
        readAt = try c.decodeIfPresent(String.self, forKey: .readAt) ?? ""
    }
}

struct DockerContainerMount: Codable, Equatable, Hashable {
    var type: String = ""
    var name: String = ""
    var source: String = ""
    var destination: String = ""
    var rw: Bool = true

    enum CodingKeys: String, CodingKey { case type, name, source, destination, rw }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        destination = try c.decodeIfPresent(String.self, forKey: .destination) ?? ""
        rw = try c.decodeIfPresent(Bool.self, forKey: .rw) ?? true
    }
}

struct DockerContainerNetworkEndpoint: Codable, Equatable, Hashable {
    var name: String = ""
    var ipAddress: String = ""
    var gateway: String = ""
    var macAddress: String = ""

    enum CodingKeys: String, CodingKey { case name, ipAddress, gateway, macAddress }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        ipAddress = try c.decodeIfPresent(String.self, forKey: .ipAddress) ?? ""
        gateway = try c.decodeIfPresent(String.self, forKey: .gateway) ?? ""
        macAddress = try c.decodeIfPresent(String.self, forKey: .macAddress) ?? ""
    }
}

struct DockerContainerDetail: Codable, Equatable {
    var id: String = ""
    var shortId: String = ""
    var name: String = ""
    var image: String = ""
    var created: String = ""
    var state: String = ""
    var status: String = ""
    var running: Bool = false
    var paused: Bool = false
    var restarting: Bool = false
    var startedAt: String = ""
    var finishedAt: String = ""
    var exitCode: Int = 0
    var restartCount: Int = 0
    var restartPolicy: String = ""
    var healthStatus: String = "none"
    var healthLog: [String] = []
    var hostname: String = ""
    var workingDir: String = ""
    var user: String = ""
    var cmd: [String] = []
    var entrypoint: [String] = []
    var env: [String] = []
    var mounts: [DockerContainerMount] = []
    var networks: [DockerContainerNetworkEndpoint] = []
    var ports: [DockerPortMapping] = []
    var labels: [String: String] = [:]
    var tty: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, shortId, name, image, created, state, status, running, paused, restarting
        case startedAt, finishedAt, exitCode, restartCount, restartPolicy, healthStatus, healthLog
        case hostname, workingDir, user, cmd, entrypoint, env, mounts, networks, ports, labels, tty
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        shortId = try c.decodeIfPresent(String.self, forKey: .shortId) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        image = try c.decodeIfPresent(String.self, forKey: .image) ?? ""
        created = try c.decodeIfPresent(String.self, forKey: .created) ?? ""
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? ""
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? ""
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        restarting = try c.decodeIfPresent(Bool.self, forKey: .restarting) ?? false
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt) ?? ""
        finishedAt = try c.decodeIfPresent(String.self, forKey: .finishedAt) ?? ""
        exitCode = try c.decodeIfPresent(Int.self, forKey: .exitCode) ?? 0
        restartCount = try c.decodeIfPresent(Int.self, forKey: .restartCount) ?? 0
        restartPolicy = try c.decodeIfPresent(String.self, forKey: .restartPolicy) ?? ""
        healthStatus = try c.decodeIfPresent(String.self, forKey: .healthStatus) ?? "none"
        healthLog = try c.decodeIfPresent([String].self, forKey: .healthLog) ?? []
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        workingDir = try c.decodeIfPresent(String.self, forKey: .workingDir) ?? ""
        user = try c.decodeIfPresent(String.self, forKey: .user) ?? ""
        cmd = try c.decodeIfPresent([String].self, forKey: .cmd) ?? []
        entrypoint = try c.decodeIfPresent([String].self, forKey: .entrypoint) ?? []
        env = try c.decodeIfPresent([String].self, forKey: .env) ?? []
        mounts = try c.decodeIfPresent([DockerContainerMount].self, forKey: .mounts) ?? []
        networks = try c.decodeIfPresent([DockerContainerNetworkEndpoint].self, forKey: .networks) ?? []
        ports = try c.decodeIfPresent([DockerPortMapping].self, forKey: .ports) ?? []
        labels = try c.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        tty = try c.decodeIfPresent(Bool.self, forKey: .tty) ?? false
    }
}

struct DockerLogLine: Codable, Identifiable, Equatable {
    let id = UUID()
    var stream: String
    var text: String

    enum CodingKeys: String, CodingKey { case stream, text }

    init(stream: String, text: String) {
        self.stream = stream
        self.text = text
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        stream = try c.decodeIfPresent(String.self, forKey: .stream) ?? "stdout"
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
    }
}

struct DockerLogsResponse: Codable {
    var containerId: String
    var lines: [DockerLogLine]
}

struct DockerImageSummary: Codable, Identifiable, Equatable {
    var id: String
    var shortId: String
    var repoTags: [String]
    var size: Int64
    var created: Int64
    var containers: Int64
    var dangling: Bool

    enum CodingKeys: String, CodingKey {
        case id, shortId, repoTags, size, created, containers, dangling
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        shortId = try c.decodeIfPresent(String.self, forKey: .shortId) ?? String(id.prefix(12))
        repoTags = try c.decodeIfPresent([String].self, forKey: .repoTags) ?? ["<none>:<none>"]
        size = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        created = try c.decodeIfPresent(Int64.self, forKey: .created) ?? 0
        containers = try c.decodeIfPresent(Int64.self, forKey: .containers) ?? 0
        dangling = try c.decodeIfPresent(Bool.self, forKey: .dangling) ?? false
    }

    var primaryTag: String {
        repoTags.first ?? "<none>:<none>"
    }

    private static let createdDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt
    }()

    var formattedCreated: String {
        guard created > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(created))
        return Self.createdDateFormatter.string(from: date)
    }
}

struct DockerVolumeSummary: Codable, Identifiable, Equatable {
    var id: String { name }
    var name: String
    var driver: String
    var mountpoint: String
    var createdAt: String
    var scope: String

    enum CodingKeys: String, CodingKey {
        case name, driver, mountpoint, createdAt, scope
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        driver = try c.decodeIfPresent(String.self, forKey: .driver) ?? "local"
        mountpoint = try c.decodeIfPresent(String.self, forKey: .mountpoint) ?? ""
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? "local"
    }
}

struct DockerNetworkSummary: Codable, Identifiable, Equatable {
    var id: String
    var shortId: String
    var name: String
    var driver: String
    var scope: String
    var internalOnly: Bool
    var subnet: String
    var gateway: String
    var containerCount: Int

    enum CodingKeys: String, CodingKey {
        case id, shortId, name, driver, scope
        case internalOnly = "internal"
        case subnet, gateway, containerCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        shortId = try c.decodeIfPresent(String.self, forKey: .shortId) ?? String(id.prefix(12))
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        driver = try c.decodeIfPresent(String.self, forKey: .driver) ?? ""
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? ""
        internalOnly = try c.decodeIfPresent(Bool.self, forKey: .internalOnly) ?? false
        subnet = try c.decodeIfPresent(String.self, forKey: .subnet) ?? ""
        gateway = try c.decodeIfPresent(String.self, forKey: .gateway) ?? ""
        containerCount = try c.decodeIfPresent(Int.self, forKey: .containerCount) ?? 0
    }
}

struct DockerPruneResult: Codable, Equatable {
    var deletedCount: Int = 0
    var spaceReclaimed: UInt64 = 0
    var message: String = ""

    enum CodingKeys: String, CodingKey {
        case deletedCount, spaceReclaimed, message
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deletedCount = try c.decodeIfPresent(Int.self, forKey: .deletedCount) ?? 0
        spaceReclaimed = try c.decodeIfPresent(UInt64.self, forKey: .spaceReclaimed) ?? 0
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

struct DockerOperationResult: Codable, Equatable {
    var ok: Bool = false
    var action: String = ""
    var target: String = ""
    var output: String = ""
    var message: String = ""

    enum CodingKeys: String, CodingKey {
        case ok, action, target, output, message
    }

    init(ok: Bool = false, action: String = "", target: String = "", output: String = "", message: String = "") {
        self.ok = ok
        self.action = action
        self.target = target
        self.output = output
        self.message = message
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        action = try c.decodeIfPresent(String.self, forKey: .action) ?? ""
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        output = try c.decodeIfPresent(String.self, forKey: .output) ?? ""
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
    }
}

struct DockerOperationLogEntry: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let title: String
    var success: Bool
    var isRunning: Bool = false
    var output: String

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    var formattedTime: String {
        Self.timeFormatter.string(from: timestamp)
    }
}
