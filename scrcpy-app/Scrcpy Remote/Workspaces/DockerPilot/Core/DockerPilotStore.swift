//
//  DockerPilotStore.swift
//  OmniDesk
//
//  Central @MainActor state store & Go bridge client for the DockerPilot workspace.
//

import Foundation
import SwiftUI

@MainActor
final class DockerPilotStore: ObservableObject {
    static let shared = DockerPilotStore()

    @Published var hosts: [DockerHostProfile] = []
    @Published var activeHostId: String = ""
    @Published var status: DockerConnectionStatus = DockerConnectionStatus()
    @Published var hostInfo: DockerHostInfo? = nil
    @Published var containers: [DockerContainerSummary] = []
    @Published var composeProjects: [DockerComposeProjectSummary] = []
    @Published var images: [DockerImageSummary] = []
    @Published var volumes: [DockerVolumeSummary] = []
    @Published var networks: [DockerNetworkSummary] = []

    @Published var isLoadingOverview: Bool = false
    @Published var isLoadingResources: Bool = false
    @Published var isApplyingHost: Bool = false
    @Published var busyComposeKey: String? = nil
    @Published var errorMessage: String? = nil
    @Published var actionNotice: String? = nil
    @Published var lastUpdated: Date? = nil

    private var hasBootstrapped: Bool = false

    private enum Keys {
        static let hosts = "omnidesk.dockerpilot.hosts_v1"
        static let activeHostId = "omnidesk.dockerpilot.active_host_id"
    }

    private init() {
        let ud = UserDefaults.standard
        let loadedHosts: [DockerHostProfile]
        if let data = ud.data(forKey: Keys.hosts),
           let decoded = try? JSONDecoder().decode([DockerHostProfile].self, from: data) {
            loadedHosts = decoded
        } else {
            loadedHosts = []
        }
        let savedActive = ud.string(forKey: Keys.activeHostId) ?? loadedHosts.first?.id ?? ""
        self.hosts = loadedHosts
        self.activeHostId = savedActive
    }

    var activeHost: DockerHostProfile? {
        if let match = hosts.first(where: { $0.id == activeHostId }) {
            return match
        }
        return hosts.first
    }

    var shouldSuppressTransientTailscaleError: Bool {
        let ts = UnifiedTailscaleStore.shared
        guard ts.isStarted && !ts.isRunning && !ts.needsLogin else { return false }
        guard let host = activeHost else { return false }
        return host.routeMode == .tailscale || (host.routeMode == .auto && !host.tailscaleHost.isEmpty)
    }

    // MARK: - Keychain Secrets

    private func secretAccount(_ hostId: String, field: String) -> String {
        "dockerpilot_secret_\(hostId)_\(field)"
    }

    func loadSecrets(for hostId: String) -> DockerHostSecrets {
        DockerHostSecrets(
            sshPassword: KeychainStore.load(account: secretAccount(hostId, field: "ssh_pwd")) ?? "",
            sshPrivateKey: KeychainStore.load(account: secretAccount(hostId, field: "ssh_key")) ?? "",
            sshPassphrase: KeychainStore.load(account: secretAccount(hostId, field: "ssh_pass")) ?? "",
            authHeaderValue: KeychainStore.load(account: secretAccount(hostId, field: "auth_val")) ?? ""
        )
    }

    func saveSecrets(_ secrets: DockerHostSecrets, for hostId: String) {
        saveOrDeleteSecret(secrets.sshPassword, account: secretAccount(hostId, field: "ssh_pwd"))
        saveOrDeleteSecret(secrets.sshPrivateKey, account: secretAccount(hostId, field: "ssh_key"))
        saveOrDeleteSecret(secrets.sshPassphrase, account: secretAccount(hostId, field: "ssh_pass"))
        saveOrDeleteSecret(secrets.authHeaderValue, account: secretAccount(hostId, field: "auth_val"))
    }

    private func saveOrDeleteSecret(_ value: String, account: String) {
        if value.isEmpty {
            KeychainStore.delete(account: account)
        } else {
            KeychainStore.save(value, account: account)
        }
    }

    private func deleteSecrets(for hostId: String) {
        for f in ["ssh_pwd", "ssh_key", "ssh_pass", "auth_val"] {
            KeychainStore.delete(account: secretAccount(hostId, field: f))
        }
    }

    private func persistHosts() {
        let ud = UserDefaults.standard
        if let data = try? JSONEncoder().encode(hosts) {
            ud.set(data, forKey: Keys.hosts)
        }
        ud.set(activeHostId, forKey: Keys.activeHostId)
    }

    func buildPayload(for host: DockerHostProfile, secrets: DockerHostSecrets) -> DockerHostConfigPayload {
        DockerHostConfigPayload(
            id: host.id,
            name: host.name,
            mode: host.mode.rawValue,
            routeMode: host.routeMode.rawValue,
            lanHost: host.lanHost,
            tailscaleHost: host.tailscaleHost,
            port: host.port,
            sshUser: host.sshUser,
            sshAuthType: host.sshAuthType.rawValue,
            sshPassword: secrets.sshPassword,
            sshPrivateKey: secrets.sshPrivateKey,
            sshPassphrase: secrets.sshPassphrase,
            socketPath: host.socketPath,
            useTLS: host.useTLS,
            allowInsecureTLS: host.allowInsecureTLS,
            authHeaderName: host.authHeaderName,
            authHeaderValue: secrets.authHeaderValue,
            composePaths: host.composePaths
        )
    }

    // MARK: - Lifecycle

    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        if activeHost != nil {
            await connectActiveHost()
        }
    }

    func handleForegroundResume() async {
        guard activeHost != nil else { return }
        try? BridgeClient.shared.ensureRunning()
        // Drop potentially suspended SSH sockets in Go before refreshing.
        let _: [String: Bool]? = try? await BridgeClient.shared.requestRawJSON(
            method: "POST",
            path: "/_bridge/docker/reset"
        )
        await connectActiveHost(silentIfTailscaleConnecting: true)
    }

    // MARK: - Host CRUD & Connection

    func saveHost(_ profile: DockerHostProfile, secrets: DockerHostSecrets, activate: Bool = true) async {
        var updated = profile
        updated.updatedAt = Date()
        if let idx = hosts.firstIndex(where: { $0.id == updated.id }) {
            hosts[idx] = updated
        } else {
            hosts.append(updated)
        }
        saveSecrets(secrets, for: updated.id)
        if activate || activeHostId.isEmpty {
            activeHostId = updated.id
        }
        persistHosts()
        if activeHostId == updated.id {
            await connectActiveHost()
        }
    }

    func deleteHost(_ host: DockerHostProfile) async {
        hosts.removeAll { $0.id == host.id }
        deleteSecrets(for: host.id)
        if activeHostId == host.id {
            activeHostId = hosts.first?.id ?? ""
            hostInfo = nil
            containers = []
            composeProjects = []
            images = []
            volumes = []
            networks = []
            status = DockerConnectionStatus()
            errorMessage = nil
        }
        persistHosts()
        if activeHost != nil {
            await connectActiveHost()
        }
    }

    func selectHost(id: String) async {
        guard activeHostId != id else { return }
        activeHostId = id
        persistHosts()
        hostInfo = nil
        containers = []
        images = []
        volumes = []
        networks = []
        errorMessage = nil
        await connectActiveHost()
    }

    func testHost(_ profile: DockerHostProfile, secrets: DockerHostSecrets) async -> DockerTestResult {
        do {
            try BridgeClient.shared.ensureRunning()
            let payload = buildPayload(for: profile, secrets: secrets)
            return try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/docker/test",
                body: payload,
                timeoutSeconds: 20
            )
        } catch {
            var fail = DockerTestResult()
            fail.reachable = false
            fail.message = error.localizedDescription
            return fail
        }
    }

    func connectActiveHost(silentIfTailscaleConnecting: Bool = false) async {
        guard let host = activeHost else {
            status = DockerConnectionStatus()
            hostInfo = nil
            containers = []
            return
        }
        isApplyingHost = true
        defer { isApplyingHost = false }

        do {
            try BridgeClient.shared.ensureRunning()
            let secrets = loadSecrets(for: host.id)
            let payload = buildPayload(for: host, secrets: secrets)
            let st: DockerConnectionStatus = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/docker/config",
                body: payload,
                timeoutSeconds: 20
            )
            self.status = st
            if st.connected {
                self.errorMessage = nil
                await refreshOverview()
            } else if !st.lastError.isEmpty {
                if silentIfTailscaleConnecting && shouldSuppressTransientTailscaleError {
                    self.errorMessage = nil
                } else {
                    self.errorMessage = st.lastError
                }
            }
        } catch {
            AppLogger.shared.error("docker", "Configure host \(host.name) failed: \(error.localizedDescription)")
            if !(silentIfTailscaleConnecting && shouldSuppressTransientTailscaleError) {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func refreshOverview() async {
        guard activeHost != nil else { return }
        isLoadingOverview = true
        defer { isLoadingOverview = false }

        do {
            try BridgeClient.shared.ensureRunning()
            if !status.configured {
                await connectActiveHost()
                return
            }
            let ov: DockerOverviewResponse = try await BridgeClient.shared.requestRawJSON(
                method: "GET",
                path: "/_bridge/docker/overview"
            )
            self.status = ov.status
            self.hostInfo = ov.hostInfo
            self.containers = ov.containers
            self.composeProjects = ov.composeProjects
            self.errorMessage = nil
            self.lastUpdated = Date()
        } catch {
            AppLogger.shared.error("docker", "Overview refresh failed: \(error.localizedDescription)")
            if !shouldSuppressTransientTailscaleError {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Container Actions & Inspection

    func performContainerAction(id: String, action: String, force: Bool = false) async {
        struct ActionBody: Encodable {
            let action: String
            let force: Bool
        }
        do {
            let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            let _: [String: Bool] = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/docker/containers/\(escaped)/action",
                body: ActionBody(action: action, force: force)
            )
            flashNotice("已执行 \(actionDisplayName(action))")
            await refreshOverview()
        } catch {
            AppLogger.shared.error("docker", "Container \(action) failed: \(error.localizedDescription)")
            self.errorMessage = error.localizedDescription
        }
    }

    func createContainer(_ req: DockerCreateContainerRequest) async throws -> DockerCreateContainerResponse {
        try BridgeClient.shared.ensureRunning()
        let resp: DockerCreateContainerResponse = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/docker/containers/create",
            body: req,
            timeoutSeconds: 300
        )
        let suffix = resp.started ? "并已启动" : "（未启动）"
        let pullNote = resp.pulled ? "（已自动拉取镜像）" : ""
        flashNotice("容器已创建\(suffix)\(pullNote)")
        await refreshOverview()
        return resp
    }

    func runComposeAction(
        project: DockerComposeProjectSummary,
        action: String,
        service: String = ""
    ) async {
        let key = service.isEmpty ? project.projectName : "\(project.projectName)/\(service)"
        busyComposeKey = key
        defer { busyComposeKey = nil }

        let req = DockerComposeActionRequest(
            projectName: project.projectName,
            workingDir: project.workingDir,
            composeFile: project.composeFile,
            action: action,
            service: service
        )
        do {
            try BridgeClient.shared.ensureRunning()
            let res: DockerComposeActionResult = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/docker/compose/action",
                body: req,
                timeoutSeconds: 180
            )
            flashNotice(res.message.isEmpty ? "Compose \(action) 执行完成" : res.message)
            await refreshOverview()
        } catch {
            AppLogger.shared.error("docker", "Compose \(action) failed: \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    func inspectContainer(id: String) async throws -> DockerContainerDetail {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await BridgeClient.shared.requestRawJSON(
            method: "GET",
            path: "/_bridge/docker/containers/\(escaped)/inspect"
        )
    }

    func fetchContainerStats(id: String) async throws -> DockerContainerStats {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await BridgeClient.shared.requestRawJSON(
            method: "GET",
            path: "/_bridge/docker/containers/\(escaped)/stats"
        )
    }

    func fetchContainerLogs(id: String, tail: Int = 200, timestamps: Bool = true) async throws -> [DockerLogLine] {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let ts = timestamps ? "1" : "0"
        let resp: DockerLogsResponse = try await BridgeClient.shared.requestRawJSON(
            method: "GET",
            path: "/_bridge/docker/containers/\(escaped)/logs?tail=\(tail)&timestamps=\(ts)"
        )
        return resp.lines
    }

    // MARK: - Images / Volumes / Networks

    func refreshResources() async {
        guard activeHost != nil else { return }
        isLoadingResources = true
        defer { isLoadingResources = false }

        struct ImagesResp: Decodable { let images: [DockerImageSummary] }
        struct VolumesResp: Decodable { let volumes: [DockerVolumeSummary] }
        struct NetworksResp: Decodable { let networks: [DockerNetworkSummary] }

        do {
            try BridgeClient.shared.ensureRunning()
            if !status.configured {
                await connectActiveHost()
            }
            async let imgsReq: ImagesResp = BridgeClient.shared.requestRawJSON(method: "GET", path: "/_bridge/docker/images")
            async let volsReq: VolumesResp = BridgeClient.shared.requestRawJSON(method: "GET", path: "/_bridge/docker/volumes")
            async let netsReq: NetworksResp = BridgeClient.shared.requestRawJSON(method: "GET", path: "/_bridge/docker/networks")
            let (i, v, n) = try await (imgsReq, volsReq, netsReq)
            self.images = i.images
            self.volumes = v.volumes
            self.networks = n.networks
            self.errorMessage = nil
        } catch {
            AppLogger.shared.error("docker", "Resources refresh failed: \(error.localizedDescription)")
            if !shouldSuppressTransientTailscaleError {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func pullImage(_ reference: String) async throws {
        struct PullBody: Encodable { let image: String }
        let _: [String: Bool] = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/docker/images/pull",
            body: PullBody(image: reference),
            timeoutSeconds: 300
        )
        flashNotice("镜像 \(reference) 拉取完成")
        await refreshResources()
    }

    func retagImage(
        id: String,
        newRepo: String,
        newTag: String,
        oldRef: String,
        deleteOldTag: Bool
    ) async throws -> DockerRetagImageResult {
        try BridgeClient.shared.ensureRunning()
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let body = DockerRetagImageRequest(
            newRepo: newRepo,
            newTag: newTag,
            oldRef: oldRef,
            deleteOldTag: deleteOldTag
        )
        let res: DockerRetagImageResult = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/docker/images/\(escaped)/retag",
            body: body
        )
        if !res.warning.isEmpty {
            flashNotice(res.warning)
        } else if res.deletedOld {
            flashNotice("已修改 Tag 为 \(res.newRef)")
        } else {
            flashNotice("已新增 Tag：\(res.newRef)")
        }
        await refreshResources()
        return res
    }

    func removeImage(id: String, force: Bool = false) async {
        do {
            let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            let q = force ? "?force=1" : ""
            let _: [String: Bool] = try await BridgeClient.shared.requestRawJSON(
                method: "DELETE",
                path: "/_bridge/docker/images/\(escaped)\(q)"
            )
            flashNotice("已删除镜像")
            await refreshResources()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func pruneImages() async {
        do {
            let res: DockerPruneResult = try await BridgeClient.shared.requestRawJSON(
                method: "POST",
                path: "/_bridge/docker/images/prune"
            )
            let saved = ByteCountFormatter.string(fromByteCount: Int64(res.spaceReclaimed), countStyle: .file)
            flashNotice("\(res.message)，释放 \(saved)")
            await refreshResources()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeVolume(name: String, force: Bool = false) async {
        do {
            let escaped = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            let q = force ? "?force=1" : ""
            let _: [String: Bool] = try await BridgeClient.shared.requestRawJSON(
                method: "DELETE",
                path: "/_bridge/docker/volumes/\(escaped)\(q)"
            )
            flashNotice("已删除数据卷 \(name)")
            await refreshResources()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func pruneVolumes() async {
        do {
            let res: DockerPruneResult = try await BridgeClient.shared.requestRawJSON(
                method: "POST",
                path: "/_bridge/docker/volumes/prune"
            )
            let saved = ByteCountFormatter.string(fromByteCount: Int64(res.spaceReclaimed), countStyle: .file)
            flashNotice("\(res.message)，释放 \(saved)")
            await refreshResources()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeNetwork(id: String, name: String) async {
        do {
            let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            let _: [String: Bool] = try await BridgeClient.shared.requestRawJSON(
                method: "DELETE",
                path: "/_bridge/docker/networks/\(escaped)"
            )
            flashNotice("已删除网络 \(name)")
            await refreshResources()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func pruneNetworks() async {
        do {
            let res: DockerPruneResult = try await BridgeClient.shared.requestRawJSON(
                method: "POST",
                path: "/_bridge/docker/networks/prune"
            )
            flashNotice(res.message)
            await refreshResources()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Helpers

    private func actionDisplayName(_ action: String) -> String {
        switch action {
        case "start": return "启动容器"
        case "stop": return "停止容器"
        case "restart": return "重启容器"
        case "pause": return "暂停容器"
        case "unpause": return "恢复容器"
        case "kill": return "强制终止"
        case "remove": return "删除容器"
        default: return action
        }
    }

    func flashNotice(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            actionNotice = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
            if self?.actionNotice == text {
                withAnimation(.easeInOut(duration: 0.2)) {
                    self?.actionNotice = nil
                }
            }
        }
    }
}
