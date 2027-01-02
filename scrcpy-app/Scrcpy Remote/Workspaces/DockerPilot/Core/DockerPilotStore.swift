//
//  DockerPilotStore.swift
//  OmniDesk
//
//  Central @MainActor state store & Go bridge client for the DockerPilot workspace.
//

import Combine
import Foundation
import SwiftUI
import UIKit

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
    @Published var bindMounts: [DockerBindMountSummary] = []
    @Published var networks: [DockerNetworkSummary] = []

    @Published var composeFilter: DockerComposeFilterMode = .all

    @Published var isLoadingOverview: Bool = false
    @Published var isLoadingResources: Bool = false
    @Published var isApplyingHost: Bool = false
    @Published var isDaemonBusy: Bool = false
    @Published var busyComposeKey: String? = nil
    @Published var errorMessage: String? = nil
    @Published var actionNotice: String? = nil
    @Published var lastUpdated: Date? = nil
    @Published var operationLogs: [DockerOperationLogEntry] = []
    @Published var showOperationLogsSheet: Bool = false
    @Published var selectedOperationLogId: UUID? = nil

    private var hasBootstrapped: Bool = false
    private var tsSyncCancellable: AnyCancellable?
    private var lastTailscaleRunning: Bool = false
    private var pendingRefreshAfterTailscale: Bool = false
    private var inFlightOverviewTask: Task<Void, Never>? = nil
    private var inFlightResourcesTask: Task<Void, Never>? = nil
    private var hostGeneration: UInt64 = 0

    nonisolated static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
    }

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
        self.lastTailscaleRunning = UnifiedTailscaleStore.shared.isRunning

        tsSyncCancellable = UnifiedTailscaleStore.shared.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newStatus in
                Task { @MainActor [weak self] in
                    await self?.handleTailscaleStatusUpdate(newStatus)
                }
            }

        // Docker Log Center is strictly in-memory per session; explicitly wipe on app termination.
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.clearOperationLogs()
            }
        }
    }

    private func handleTailscaleStatusUpdate(_ newStatus: TsStatus) async {
        let nowRunning = newStatus.isRunning
        let becameOnline = nowRunning && !lastTailscaleRunning
        lastTailscaleRunning = nowRunning

        guard nowRunning else { return }
        guard hasBootstrapped, WorkspaceManager.shared.activeWorkspace == .dockerPilot else {
            if becameOnline && hasBootstrapped {
                pendingRefreshAfterTailscale = true
            }
            return
        }
        guard activeHost != nil, !isApplyingHost else { return }

        if becameOnline || pendingRefreshAfterTailscale {
            pendingRefreshAfterTailscale = false
            AppLogger.shared.info("docker", "Tailscale is online; refreshing DockerPilot active host")
            let _: [String: Bool]? = try? await BridgeClient.shared.requestRawJSON(
                method: "POST",
                path: "/_bridge/docker/reset"
            )
            await connectActiveHost(silentIfTailscaleConnecting: false)
        }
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

    func handleDidEnterBackground() {
        if activeHost != nil {
            pendingRefreshAfterTailscale = true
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
        if shouldSuppressTransientTailscaleError {
            pendingRefreshAfterTailscale = true
            errorMessage = nil
            AppLogger.shared.info("docker", "Tailscale reconnecting on foreground resume; deferring DockerPilot refresh until online")
            return
        }
        pendingRefreshAfterTailscale = false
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
            bindMounts = []
            networks = []
            composeFilter = .all
            status = DockerConnectionStatus()
            errorMessage = nil
        }
        persistHosts()
        if activeHost != nil {
            await connectActiveHost()
        }
    }

    @discardableResult
    func replaceAllFromBackup(
        hosts newHosts: [DockerHostProfile],
        secrets: [String: DockerHostSecrets],
        activeHostId restoredActiveId: String?,
        overwrite: Bool
    ) async -> Int {
        hostGeneration &+= 1
        inFlightOverviewTask?.cancel()
        inFlightOverviewTask = nil
        inFlightResourcesTask?.cancel()
        inFlightResourcesTask = nil

        var addedCount = 0
        var secretIdsToWrite = Set<String>()

        if overwrite {
            for h in hosts {
                deleteSecrets(for: h.id)
            }
            var dedup: [DockerHostProfile] = []
            var seen = Set<String>()
            for h in newHosts where seen.insert(h.id).inserted {
                dedup.append(h)
                secretIdsToWrite.insert(h.id)
            }
            hosts = dedup
            addedCount = dedup.count
        } else {
            var existingIds = Set(hosts.map(\.id))
            for h in newHosts where existingIds.insert(h.id).inserted {
                hosts.append(h)
                secretIdsToWrite.insert(h.id)
                addedCount += 1
            }
        }

        for id in secretIdsToWrite {
            if let sec = secrets[id] {
                saveSecrets(sec, for: id)
            }
        }

        if let desired = restoredActiveId,
           (overwrite || activeHostId.isEmpty),
           hosts.contains(where: { $0.id == desired }) {
            activeHostId = desired
        } else if !hosts.contains(where: { $0.id == activeHostId }) {
            activeHostId = hosts.first?.id ?? ""
        }

        if overwrite {
            hostInfo = nil
            containers = []
            composeProjects = []
            images = []
            volumes = []
            bindMounts = []
            networks = []
            composeFilter = .all
            status = DockerConnectionStatus()
            errorMessage = nil
        }

        persistHosts()
        let _: [String: Bool]? = try? await BridgeClient.shared.requestRawJSON(
            method: "POST",
            path: "/_bridge/docker/reset"
        )
        if activeHost != nil && WorkspaceManager.shared.isMounted(.dockerPilot) {
            await connectActiveHost(silentIfTailscaleConnecting: true)
        }
        return addedCount
    }

    func selectHost(id: String) async {
        guard activeHostId != id else { return }
        hostGeneration &+= 1
        inFlightOverviewTask?.cancel()
        inFlightOverviewTask = nil
        inFlightResourcesTask?.cancel()
        inFlightResourcesTask = nil
        activeHostId = id
        persistHosts()
        hostInfo = nil
        containers = []
        composeProjects = []
        images = []
        volumes = []
        bindMounts = []
        networks = []
        composeFilter = .all
        status = DockerConnectionStatus()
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
                self.pendingRefreshAfterTailscale = false
                await refreshOverview()
            } else if !st.lastError.isEmpty {
                if silentIfTailscaleConnecting && shouldSuppressTransientTailscaleError {
                    self.pendingRefreshAfterTailscale = true
                    self.errorMessage = nil
                } else {
                    self.errorMessage = st.lastError
                }
            }
        } catch {
            if Self.isCancellationError(error) { return }
            AppLogger.shared.error("docker", "Configure host \(host.name) failed: \(error.localizedDescription)")
            if silentIfTailscaleConnecting && shouldSuppressTransientTailscaleError {
                self.pendingRefreshAfterTailscale = true
            } else {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func refreshOverview() async {
        guard activeHost != nil else { return }
        if let existing = inFlightOverviewTask {
            await existing.value
            return
        }
        // Run inside an unstructured Task so SwiftUI's .refreshable gesture/layout cancellation
        // never aborts the in-flight URLSession request with URLError.cancelled (-999).
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inFlightOverviewTask = nil }
            await self.performRefreshOverview()
        }
        inFlightOverviewTask = task
        await task.value
    }

    private func performRefreshOverview() async {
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
            if Self.isCancellationError(error) { return }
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
        let targetName = containers.first(where: { $0.id == id })?.name ?? String(id.prefix(12))
        let opTitle = "\(actionDisplayName(action)) · \(targetName)"
        do {
            let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            let res: DockerOperationResult = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/docker/containers/\(escaped)/action",
                body: ActionBody(action: action, force: force)
            )
            let logText = res.output.isEmpty ? (res.message.isEmpty ? "操作成功" : res.message) : res.output
            recordOperationLog(title: opTitle, success: true, output: logText)
            flashNotice("已执行 \(actionDisplayName(action))（\(targetName)）")
            await refreshOverview()
        } catch {
            AppLogger.shared.error("docker", "Container \(action) failed: \(error.localizedDescription)")
            recordOperationLog(title: opTitle, success: false, output: error.localizedDescription)
            self.errorMessage = error.localizedDescription
        }
    }

    func createContainer(_ req: DockerCreateContainerRequest) async throws -> DockerCreateContainerResponse {
        try BridgeClient.shared.ensureRunning()
        let opTitle = "创建容器 · \(req.name.isEmpty ? req.image : req.name)"
        do {
            let resp: DockerCreateContainerResponse = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/docker/containers/create",
                body: req,
                timeoutSeconds: 300
            )
            let suffix = resp.started ? "并已启动" : "（未启动）"
            let pullNote = resp.pulled ? "（已自动拉取镜像）" : ""
            var lines = [
                "容器 ID: \(resp.id)",
                "镜像: \(req.image)",
                "自动拉取: \(resp.pulled ? "是" : "否") · 立即启动: \(resp.started ? "是" : "否")"
            ]
            if !resp.warnings.isEmpty {
                lines.append("警告:\n" + resp.warnings.joined(separator: "\n"))
            }
            recordOperationLog(title: opTitle, success: true, output: lines.joined(separator: "\n"))
            flashNotice("容器已创建\(suffix)\(pullNote)")
            await refreshOverview()
            return resp
        } catch {
            recordOperationLog(title: opTitle, success: false, output: error.localizedDescription)
            throw error
        }
    }

    func runComposeAction(
        project: DockerComposeProjectSummary,
        action: String,
        service: String = ""
    ) async {
        struct StreamEvent: Decodable {
            let type: String
            let ok: Bool?
            let text: String?
            let message: String?
            let error: String?
        }

        let key = service.isEmpty ? project.projectName : "\(project.projectName)/\(service)"
        let opTitle = "Compose \(composeActionDisplayName(action)) · \(key)"
        busyComposeKey = key
        defer { busyComposeKey = nil }

        let logId = beginStreamingOperationLog(title: opTitle)
        let req = DockerComposeActionRequest(
            projectName: project.projectName,
            workingDir: project.workingDir,
            composeFile: project.composeFile,
            action: action,
            service: service
        )

        var finalMessage = "Compose \(composeActionDisplayName(action)) 执行完成 (\(key))"
        var streamError: String? = nil

        do {
            try BridgeClient.shared.ensureRunning()
            try await BridgeClient.shared.streamNDJSONLines(
                path: "/_bridge/docker/compose/action-stream",
                body: req,
                timeoutSeconds: (action == "pull_up" || action == "pull") ? 320 : 180
            ) { [weak self] rawLine in
                guard let self, let data = rawLine.data(using: .utf8),
                      let evt = try? JSONDecoder().decode(StreamEvent.self, from: data) else {
                    return
                }
                switch evt.type {
                case "line":
                    if let text = evt.text, !text.isEmpty {
                        self.appendStreamingOperationLog(id: logId, line: text)
                    }
                case "done":
                    if let m = evt.message, !m.isEmpty { finalMessage = m }
                case "error":
                    streamError = evt.error ?? evt.message ?? "Compose \(action) 执行失败"
                default:
                    break
                }
            }

            if let errMsg = streamError {
                finishStreamingOperationLog(id: logId, success: false, finalLine: nil)
                AppLogger.shared.error("docker", "Compose \(action) failed: \(errMsg)")
                errorMessage = errMsg
                return
            }

            finishStreamingOperationLog(id: logId, success: true, finalLine: nil)
            flashNotice(finalMessage)
            await refreshOverview()
        } catch {
            AppLogger.shared.error("docker", "Compose \(action) failed: \(error.localizedDescription)")
            finishStreamingOperationLog(id: logId, success: false, finalLine: "✗ \(error.localizedDescription)")
            errorMessage = error.localizedDescription
        }
    }

    func readComposeFile(project: DockerComposeProjectSummary) async throws -> DockerComposeFileResponse {
        try BridgeClient.shared.ensureRunning()
        let req = DockerComposeFileRequest(
            workingDir: project.workingDir,
            composeFile: project.composeFile
        )
        return try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/docker/compose/read",
            body: req,
            timeoutSeconds: 20
        )
    }

    func validateComposeFile(
        project: DockerComposeProjectSummary,
        content: String,
        envContent: String,
        includeEnv: Bool
    ) async throws -> DockerComposeValidateResult {
        try BridgeClient.shared.ensureRunning()
        let req = DockerComposeValidateRequest(
            workingDir: project.workingDir,
            composeFile: project.composeFile,
            content: content,
            envContent: envContent,
            includeEnv: includeEnv
        )
        let res: DockerComposeValidateResult = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/docker/compose/validate",
            body: req,
            timeoutSeconds: 30
        )
        let logText = res.output.isEmpty ? res.message : res.output
        recordOperationLog(title: "校验 Compose · \(project.projectName)", success: res.valid, output: logText)
        return res
    }

    func saveComposeFile(
        project: DockerComposeProjectSummary,
        content: String,
        envContent: String,
        saveEnv: Bool,
        applyUpdate: Bool,
        pullBeforeUp: Bool,
        removeOrphans: Bool
    ) async throws -> DockerComposeSaveResult {
        try BridgeClient.shared.ensureRunning()
        let req = DockerComposeSaveRequest(
            projectName: project.projectName,
            workingDir: project.workingDir,
            composeFile: project.composeFile,
            content: content,
            envContent: envContent,
            saveEnv: saveEnv,
            applyUpdate: applyUpdate,
            pullBeforeUp: pullBeforeUp,
            removeOrphans: removeOrphans
        )
        let res: DockerComposeSaveResult = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/docker/compose/save",
            body: req,
            timeoutSeconds: 260
        )
        let opTitle = applyUpdate ? "保存并更新 Compose · \(project.projectName)" : "保存 Compose · \(project.projectName)"
        let logText = res.output.isEmpty ? res.message : res.output
        recordOperationLog(title: opTitle, success: res.ok, output: logText)
        flashNotice(res.message)
        if res.saved || res.applied {
            await refreshOverview()
        }
        return res
    }

    func fetchHostMetrics() async throws -> DockerHostMetrics {
        try BridgeClient.shared.ensureRunning()
        return try await BridgeClient.shared.requestRawJSON(
            method: "GET",
            path: "/_bridge/docker/host/metrics",
            timeoutSeconds: 15
        )
    }

    func runDaemonAction(_ action: String) async {
        isDaemonBusy = true
        defer { isDaemonBusy = false }
        let opTitle = "Docker 服务 \(action)"

        do {
            try BridgeClient.shared.ensureRunning()
            let res: DockerDaemonActionResult = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/docker/daemon/action",
                body: DockerDaemonActionRequest(action: action),
                timeoutSeconds: 95
            )
            let logText = res.output.isEmpty ? (res.message.isEmpty ? "执行完成" : res.message) : res.output
            recordOperationLog(title: opTitle, success: true, output: logText)
            flashNotice(res.message.isEmpty ? "Docker 服务 \(action) 完成" : res.message)
            switch action {
            case "restart", "start":
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await connectActiveHost()
            case "stop":
                self.status.connected = false
                self.containers = []
            default:
                await refreshOverview()
            }
        } catch {
            AppLogger.shared.error("docker", "Daemon \(action) failed: \(error.localizedDescription)")
            recordOperationLog(title: opTitle, success: false, output: error.localizedDescription)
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
        if let existing = inFlightResourcesTask {
            await existing.value
            return
        }
        // Insulate from SwiftUI .refreshable task cancellation (especially with .searchable).
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inFlightResourcesTask = nil }
            await self.performRefreshResources()
        }
        inFlightResourcesTask = task
        await task.value
    }

    private func performRefreshResources() async {
        guard activeHost != nil else { return }
        let gen = hostGeneration
        isLoadingResources = true
        defer { isLoadingResources = false }

        struct ImagesResp: Decodable { let images: [DockerImageSummary] }
        struct VolumesResp: Decodable {
            let volumes: [DockerVolumeSummary]
            let bindMounts: [DockerBindMountSummary]

            enum CodingKeys: String, CodingKey { case volumes, bindMounts }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                volumes = try c.decodeIfPresent([DockerVolumeSummary].self, forKey: .volumes) ?? []
                bindMounts = try c.decodeIfPresent([DockerBindMountSummary].self, forKey: .bindMounts) ?? []
            }
        }
        struct NetworksResp: Decodable { let networks: [DockerNetworkSummary] }

        do {
            try BridgeClient.shared.ensureRunning()
            if !status.configured {
                await connectActiveHost()
                if !status.connected || hostGeneration != gen {
                    return
                }
            }
        } catch {
            if Self.isCancellationError(error) || hostGeneration != gen { return }
            if !shouldSuppressTransientTailscaleError {
                self.errorMessage = error.localizedDescription
            }
            return
        }

        async let imagesResult: Result<ImagesResp, Error> = {
            do {
                let res: ImagesResp = try await BridgeClient.shared.requestRawJSON(method: "GET", path: "/_bridge/docker/images")
                return .success(res)
            } catch {
                return .failure(error)
            }
        }()
        async let volumesResult: Result<VolumesResp, Error> = {
            do {
                let res: VolumesResp = try await BridgeClient.shared.requestRawJSON(method: "GET", path: "/_bridge/docker/volumes")
                return .success(res)
            } catch {
                return .failure(error)
            }
        }()
        async let networksResult: Result<NetworksResp, Error> = {
            do {
                let res: NetworksResp = try await BridgeClient.shared.requestRawJSON(method: "GET", path: "/_bridge/docker/networks")
                return .success(res)
            } catch {
                return .failure(error)
            }
        }()

        let (imgRes, volRes, netRes) = await (imagesResult, volumesResult, networksResult)
        guard hostGeneration == gen else { return }

        var firstError: String? = nil

        switch imgRes {
        case .success(let i):
            self.images = i.images
        case .failure(let error):
            if !Self.isCancellationError(error) {
                AppLogger.shared.error("docker", "Images refresh failed: \(error.localizedDescription)")
                firstError = firstError ?? error.localizedDescription
            }
        }

        switch volRes {
        case .success(let v):
            self.volumes = v.volumes
            self.bindMounts = v.bindMounts
        case .failure(let error):
            if !Self.isCancellationError(error) {
                AppLogger.shared.error("docker", "Volumes refresh failed: \(error.localizedDescription)")
                firstError = firstError ?? error.localizedDescription
            }
        }

        switch netRes {
        case .success(let n):
            self.networks = n.networks
        case .failure(let error):
            if !Self.isCancellationError(error) {
                AppLogger.shared.error("docker", "Networks refresh failed: \(error.localizedDescription)")
                firstError = firstError ?? error.localizedDescription
            }
        }

        if let err = firstError {
            if !shouldSuppressTransientTailscaleError {
                self.errorMessage = err
            }
        } else {
            self.errorMessage = nil
        }
    }

    @discardableResult
    func pullImage(_ reference: String, onLine: ((String) -> Void)? = nil) async throws -> DockerOperationResult {
        struct PullBody: Encodable { let image: String }
        struct StreamEvent: Decodable {
            let type: String
            let ok: Bool?
            let target: String?
            let text: String?
            let message: String?
            let error: String?
        }

        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let opTitle = "拉取镜像 · \(trimmed)"
        let logId = beginStreamingOperationLog(title: opTitle)
        AppLogger.shared.info("docker", "[\(opTitle)] 开始拉取")

        var accumulatedLines: [String] = []
        var finalTarget = trimmed
        var finalMessage = "镜像 \(trimmed) 拉取完成"
        var streamError: String? = nil

        do {
            try BridgeClient.shared.ensureRunning()
            try await BridgeClient.shared.streamNDJSONLines(
                path: "/_bridge/docker/images/pull-stream",
                body: PullBody(image: trimmed),
                timeoutSeconds: 320
            ) { [weak self] rawLine in
                guard let self, let data = rawLine.data(using: .utf8),
                      let evt = try? JSONDecoder().decode(StreamEvent.self, from: data) else {
                    return
                }
                switch evt.type {
                case "line":
                    if let text = evt.text, !text.isEmpty {
                        accumulatedLines.append(text)
                        self.appendStreamingOperationLog(id: logId, line: text)
                        onLine?(text)
                        let lower = text.lowercased()
                        if lower.contains("digest:") || lower.contains("status:") || lower.contains("pull complete") || lower.contains("pulling from") || text.hasPrefix("[") || text.hasPrefix("✓") || text.hasPrefix("✗") {
                            AppLogger.shared.info("docker", "[\(opTitle)] \(text)")
                        }
                    }
                case "done":
                    if let t = evt.target, !t.isEmpty { finalTarget = t }
                    if let m = evt.message, !m.isEmpty { finalMessage = m }
                case "error":
                    if let t = evt.target, !t.isEmpty { finalTarget = t }
                    let errMsg = evt.error ?? evt.message ?? "拉取镜像失败"
                    streamError = errMsg
                default:
                    break
                }
            }

            if let errMsg = streamError {
                finishStreamingOperationLog(id: logId, success: false, finalLine: nil)
                AppLogger.shared.error("docker", "[\(opTitle)] FAILED: \(errMsg)")
                throw NSError(domain: "DockerPilot", code: 502, userInfo: [NSLocalizedDescriptionKey: errMsg])
            }

            finishStreamingOperationLog(id: logId, success: true, finalLine: nil)
            flashNotice(finalMessage)
            await refreshResources()
            return DockerOperationResult(
                ok: true,
                action: "pull",
                target: finalTarget,
                output: accumulatedLines.joined(separator: "\n"),
                message: finalMessage
            )
        } catch {
            if streamError == nil {
                finishStreamingOperationLog(id: logId, success: false, finalLine: "✗ \(error.localizedDescription)")
                AppLogger.shared.error("docker", "[\(opTitle)] FAILED: \(error.localizedDescription)")
            }
            throw error
        }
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
        let retagLog = "原 Tag: \(oldRef.isEmpty ? id : oldRef)\n新 Tag: \(res.newRef)\n删除原 Tag: \(res.deletedOld ? "是" : "否")" + (res.warning.isEmpty ? "" : "\n警告: \(res.warning)")
        recordOperationLog(title: "修改镜像 Tag · \(res.newRef)", success: res.ok, output: retagLog)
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
        let imgTag = images.first(where: { $0.id == id })?.primaryTag ?? String(id.prefix(12))
        let opTitle = "删除镜像 · \(imgTag)"
        do {
            let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            let q = force ? "?force=1" : ""
            let _: [String: Bool] = try await BridgeClient.shared.requestRawJSON(
                method: "DELETE",
                path: "/_bridge/docker/images/\(escaped)\(q)"
            )
            recordOperationLog(title: opTitle, success: true, output: "已删除镜像 \(imgTag) (\(id))")
            flashNotice("已删除镜像")
            await refreshResources()
        } catch {
            recordOperationLog(title: opTitle, success: false, output: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    func pruneImages() async {
        let opTitle = "清理悬空镜像"
        do {
            let res: DockerPruneResult = try await BridgeClient.shared.requestRawJSON(
                method: "POST",
                path: "/_bridge/docker/images/prune"
            )
            let saved = ByteCountFormatter.string(fromByteCount: Int64(res.spaceReclaimed), countStyle: .file)
            recordOperationLog(title: opTitle, success: true, output: "\(res.message)，释放空间 \(saved)")
            flashNotice("\(res.message)，释放 \(saved)")
            await refreshResources()
        } catch {
            recordOperationLog(title: opTitle, success: false, output: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    func removeVolume(name: String, force: Bool = false) async {
        let opTitle = "删除数据卷 · \(name)"
        do {
            let escaped = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
            let q = force ? "?force=1" : ""
            let _: [String: Bool] = try await BridgeClient.shared.requestRawJSON(
                method: "DELETE",
                path: "/_bridge/docker/volumes/\(escaped)\(q)"
            )
            recordOperationLog(title: opTitle, success: true, output: "已删除数据卷 \(name)")
            flashNotice("已删除数据卷 \(name)")
            await refreshResources()
        } catch {
            recordOperationLog(title: opTitle, success: false, output: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    func pruneVolumes() async {
        let opTitle = "清理未使用数据卷"
        do {
            let res: DockerPruneResult = try await BridgeClient.shared.requestRawJSON(
                method: "POST",
                path: "/_bridge/docker/volumes/prune"
            )
            let saved = ByteCountFormatter.string(fromByteCount: Int64(res.spaceReclaimed), countStyle: .file)
            recordOperationLog(title: opTitle, success: true, output: "\(res.message)，释放空间 \(saved)")
            flashNotice("\(res.message)，释放 \(saved)")
            await refreshResources()
        } catch {
            recordOperationLog(title: opTitle, success: false, output: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    func removeNetwork(id: String, name: String) async {
        let opTitle = "删除网络 · \(name)"
        do {
            let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
            let _: [String: Bool] = try await BridgeClient.shared.requestRawJSON(
                method: "DELETE",
                path: "/_bridge/docker/networks/\(escaped)"
            )
            recordOperationLog(title: opTitle, success: true, output: "已删除网络 \(name) (\(id))")
            flashNotice("已删除网络 \(name)")
            await refreshResources()
        } catch {
            recordOperationLog(title: opTitle, success: false, output: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    func pruneNetworks() async {
        let opTitle = "清理未使用网络"
        do {
            let res: DockerPruneResult = try await BridgeClient.shared.requestRawJSON(
                method: "POST",
                path: "/_bridge/docker/networks/prune"
            )
            recordOperationLog(title: opTitle, success: true, output: res.message)
            flashNotice(res.message)
            await refreshResources()
        } catch {
            recordOperationLog(title: opTitle, success: false, output: error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Operation Logs & Helpers

    func beginStreamingOperationLog(title: String) -> UUID {
        let entry = DockerOperationLogEntry(
            timestamp: Date(),
            title: title,
            success: true,
            isRunning: true,
            output: ""
        )
        operationLogs.insert(entry, at: 0)
        if operationLogs.count > 60 {
            operationLogs = Array(operationLogs.prefix(60))
        }
        selectedOperationLogId = entry.id
        return entry.id
    }

    func appendStreamingOperationLog(id: UUID, line: String) {
        guard let idx = operationLogs.firstIndex(where: { $0.id == id }) else { return }
        if operationLogs[idx].output.isEmpty {
            operationLogs[idx].output = line
        } else {
            operationLogs[idx].output += "\n" + line
        }
        // Cap per-entry streaming log size to 64 KB so long image pulls never bloat RAM.
        if operationLogs[idx].output.count > 65_536 {
            operationLogs[idx].output = "…(已截断较早日志)…\n" + String(operationLogs[idx].output.suffix(50_000))
        }
    }

    func finishStreamingOperationLog(id: UUID, success: Bool, finalLine: String?) {
        guard let idx = operationLogs.firstIndex(where: { $0.id == id }) else { return }
        if let finalLine, !finalLine.isEmpty {
            if operationLogs[idx].output.isEmpty {
                operationLogs[idx].output = finalLine
            } else {
                operationLogs[idx].output += "\n" + finalLine
            }
        }
        operationLogs[idx].success = success
        operationLogs[idx].isRunning = false
    }

    func recordOperationLog(title: String, success: Bool, output: String) {
        let entry = DockerOperationLogEntry(
            timestamp: Date(),
            title: title,
            success: success,
            isRunning: false,
            output: output.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        operationLogs.insert(entry, at: 0)
        if operationLogs.count > 60 {
            operationLogs = Array(operationLogs.prefix(60))
        }
        selectedOperationLogId = entry.id
        if success {
            AppLogger.shared.info("docker", "[\(title)] OK\n\(entry.output)")
        } else {
            AppLogger.shared.error("docker", "[\(title)] FAILED\n\(entry.output)")
        }
    }

    func openOperationLogs(entry: DockerOperationLogEntry? = nil) {
        if let entry {
            selectedOperationLogId = entry.id
        } else if selectedOperationLogId == nil {
            selectedOperationLogId = operationLogs.first?.id
        }
        showOperationLogsSheet = true
    }

    func clearOperationLogs() {
        operationLogs = []
        selectedOperationLogId = nil
    }

    private func composeActionDisplayName(_ action: String) -> String {
        switch action.lowercased() {
        case "up": return "up -d"
        case "down": return "down"
        case "restart": return "restart"
        case "pull": return "pull"
        case "pull_up": return "pull + up -d"
        default: return action
        }
    }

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
