import Combine
import Foundation
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    let bridge = BridgeClient.shared
    lazy var pveAPI = PveAPIClient(bridge: bridge)

    // Startup & Bridge
    @Published var bridgeReady = false
    @Published var bridgeError: String?

    // Tailscale
    @Published var tsStatus = TsStatus()
    @Published var tsHostname: String = UserDefaults.standard.string(forKey: "ts_hostname") ?? "pveclient-ios"
    @Published var tsControlUrl: String = UserDefaults.standard.string(forKey: "ts_control_url") ?? ""
    @Published var tsAutoStart: Bool = UserDefaults.standard.bool(forKey: "ts_auto_start")
    @Published var tsAcceptRoutes: Bool = (UserDefaults.standard.object(forKey: "ts_accept_routes") as? Bool) ?? true
    @Published var tsAuthKey: String = KeychainStore.load(account: "ts_auth_key") ?? ""

    // Servers
    @Published var servers: [ServerProfile] = []
    @Published var activeServerId: String?

    // Session & Data
    @Published var isDemoMode = false
    @Published var routeState = RouteState()
    @Published var snapshot: PveClusterSnapshot?
    @Published var guestNetRates: [String: LiveNetRate] = [:]
    @Published var isConnecting = false
    @Published var waitingForTailscale = false
    @Published var isRefreshing = false
    @Published var sessionError: String?

    // TOTP 2FA Challenge
    @Published var pendingTfaChallenge: String?
    @Published var pendingTfaUsername: String?

    private var currentTicket: String?
    private var currentCsrf: String?
    private var tsPollTask: Task<Void, Never>?
    private var tsSyncCancellable: AnyCancellable?
    private var clusterPollTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var sessionGeneration: UInt64 = 0
    private var isInForeground = true
    private var isSilentRefreshing = false
    private var hasEnteredBackground = false
    private var pendingReprobeAfterConnect = false
    private var tsPostReadyRetryCount = 0

    var isTailscaleConnecting: Bool {
        let st = UnifiedTailscaleStore.shared.status
        return st.started && !st.isRunning && !st.needsLogin
    }

    var activeServer: ServerProfile? {
        if let id = activeServerId, let match = servers.first(where: { $0.id == id }) {
            return match
        }
        return servers.first
    }

    init() {
        loadSavedServers()
        tsSyncCancellable = UnifiedTailscaleStore.shared.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newStatus in
                Task { @MainActor [weak self] in
                    self?.applyTailscaleStatus(newStatus)
                }
            }
    }

    func bootstrap() async {
        guard !bridgeReady else { return }
        AppLogger.shared.info("app", "Bootstrapping NodePilot workspace on shared OmniDesk bridge")
        do {
            try bridge.start()
            bridgeReady = true
            bridgeError = nil
            await UnifiedTailscaleStore.shared.bootstrapIfNeeded()
            applyTailscaleStatus(UnifiedTailscaleStore.shared.status)
            if activeServer != nil {
                await connectActiveServer(forceProbe: true)
            }
        } catch {
            bridgeError = error.localizedDescription
            AppLogger.shared.error("app", "Bootstrap failed: \(error.localizedDescription)")
        }
    }

    func handleDidEnterBackground() {
        isInForeground = false
        hasEnteredBackground = true
        stopClusterPolling()
        tsPollTask?.cancel()
        tsPollTask = nil
        retryTask?.cancel()
        retryTask = nil
    }

    func handleForegroundResume() async {
        isInForeground = true
        guard bridgeReady, hasEnteredBackground else { return }
        hasEnteredBackground = false
        AppLogger.shared.info("lifecycle", "App entered foreground; verifying bridge listener & waking tsnet")
        do {
            try bridge.ensureRunning()
        } catch {
            AppLogger.shared.error("lifecycle", "Failed to recover bridge listener on resume: \(error.localizedDescription)")
        }
        applyTailscaleStatus(UnifiedTailscaleStore.shared.status)
        guard !isDemoMode, activeServer != nil, !isConnecting else { return }

        if isTailscaleConnecting && (routeState.activeRoute == "tailscale" || routeState.activeRoute == "none" || snapshot == nil) {
            waitingForTailscale = true
            sessionError = nil
            AppLogger.shared.info("lifecycle", "Tailscale is reconnecting after foreground resume; deferring PVE refresh until online")
            return
        }

        if snapshot == nil || routeState.mode == .auto {
            await reprobeRoutes()
        } else {
            await refreshCluster()
        }
        if snapshot != nil {
            startClusterPolling()
        }
    }

    // MARK: - Tailscale Actions

    func saveTailscaleSettings() {
        let host = tsHostname.trimmingCharacters(in: .whitespacesAndNewlines)
        tsHostname = host.isEmpty ? "pveclient-ios" : host
        UserDefaults.standard.set(tsHostname, forKey: "ts_hostname")
        UserDefaults.standard.set(tsControlUrl.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "ts_control_url")
        UserDefaults.standard.set(tsAutoStart, forKey: "ts_auto_start")
        UserDefaults.standard.set(tsAcceptRoutes, forKey: "ts_accept_routes")
        let key = tsAuthKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            KeychainStore.delete(account: "ts_auth_key")
        } else {
            KeychainStore.save(key, account: "ts_auth_key")
        }
    }

    func startTailscale() async {
        saveTailscaleSettings()
        await UnifiedTailscaleStore.shared.startNode()
        applyTailscaleStatus(UnifiedTailscaleStore.shared.status)
    }

    func stopTailscale() async {
        tsPollTask?.cancel()
        waitingForTailscale = false
        await UnifiedTailscaleStore.shared.stopNode()
        applyTailscaleStatus(UnifiedTailscaleStore.shared.status)
    }

    func logoutTailscale() async {
        tsPollTask?.cancel()
        waitingForTailscale = false
        await UnifiedTailscaleStore.shared.logoutNode()
        applyTailscaleStatus(UnifiedTailscaleStore.shared.status)
    }

    func refreshTailscaleStatus() async {
        await UnifiedTailscaleStore.shared.refreshStatus(silent: true)
        applyTailscaleStatus(UnifiedTailscaleStore.shared.status)
    }

    private func applyTailscaleStatus(_ newStatus: TsStatus) {
        let wasRunning = tsStatus.isRunning
        tsStatus = newStatus

        if !newStatus.started || newStatus.needsLogin {
            if waitingForTailscale {
                waitingForTailscale = false
                if newStatus.needsLogin {
                    sessionError = nil
                }
            }
            return
        }

        if !newStatus.isRunning {
            if waitingForTailscale {
                sessionError = nil
            }
            return
        }

        if newStatus.isRunning {
            if isConnecting {
                if !wasRunning {
                    pendingReprobeAfterConnect = true
                    AppLogger.shared.info("tailscale", "Embedded tsnet became Running during active connect; queued auto re-probe")
                }
                return
            }

            let becameRunning = !wasRunning
            if becameRunning || waitingForTailscale {
                if becameRunning {
                    AppLogger.shared.info("tailscale", "Embedded tsnet is now Running")
                }
                Task { await handleTailscaleBecameRunning() }
            }
        }
    }

    private func isTransientTailscaleProxyError(_ error: Error) -> Bool {
        if isTailscaleConnecting || waitingForTailscale {
            return true
        }
        if let apiErr = error as? PveAPIError, apiErr.statusCode == 502 {
            return UnifiedTailscaleStore.shared.isStarted &&
                (routeState.activeRoute == "tailscale" || routeState.activeRoute == "none" || !UnifiedTailscaleStore.shared.isRunning)
        }
        return false
    }

    private func handleTailscaleBecameRunning() async {
        guard bridgeReady, !isDemoMode, activeServer != nil, !isConnecting else { return }
        let tsProbeReachable = routeState.probes["tailscale"]?.reachable ?? false
        let shouldReprobe =
            waitingForTailscale ||
            snapshot == nil ||
            sessionError != nil ||
            (routeState.mode == .auto && routeState.activeRoute != "lan" && routeState.activeRoute != "tailscale") ||
            (routeState.mode == .tailscale && !tsProbeReachable)

        guard shouldReprobe else { return }
        waitingForTailscale = false
        sessionError = nil
        tsPostReadyRetryCount = 0
        AppLogger.shared.info("router", "Auto re-probing routes after Tailscale came online")
        if snapshot == nil {
            await connectActiveServer(forceProbe: true)
        } else {
            await reprobeRoutes()
        }
    }

    private func startTailscalePolling() {
        tsPollTask?.cancel()
        tsPollTask = Task {
            while !Task.isCancelled {
                let fastInterval = !tsStatus.isRunning || waitingForTailscale
                try? await Task.sleep(nanoseconds: fastInterval ? 1_000_000_000 : 15_000_000_000)
                if Task.isCancelled { break }
                await refreshTailscaleStatus()
                if !tsStatus.started { break }
            }
        }
    }

    // MARK: - Server Persistence

    func loadSavedServers() {
        if let data = UserDefaults.standard.data(forKey: "pve_servers_v1"),
           let decoded = try? JSONDecoder().decode([ServerProfile].self, from: data) {
            servers = decoded
        }
        activeServerId = UserDefaults.standard.string(forKey: "pve_active_server_id") ?? servers.first?.id
    }

    @discardableResult
    func replaceAllServersFromBackup(
        servers newServers: [ServerProfile],
        secrets: [String: ServerSecret],
        activeServerId restoredActiveId: String?,
        overwrite: Bool
    ) async -> Int {
        var addedCount = 0
        var secretIdsToWrite = Set<String>()

        if overwrite {
            for srv in servers {
                KeychainStore.delete(account: "pve_secret_\(srv.id)")
            }
            var dedup: [ServerProfile] = []
            var seen = Set<String>()
            for srv in newServers where seen.insert(srv.id).inserted {
                dedup.append(srv)
                secretIdsToWrite.insert(srv.id)
            }
            servers = dedup
            addedCount = dedup.count
        } else {
            var existingIds = Set(servers.map(\.id))
            for srv in newServers where existingIds.insert(srv.id).inserted {
                servers.append(srv)
                secretIdsToWrite.insert(srv.id)
                addedCount += 1
            }
        }

        for id in secretIdsToWrite {
            if let sec = secrets[id],
               let secData = try? JSONEncoder().encode(sec),
               let secStr = String(data: secData, encoding: .utf8) {
                KeychainStore.save(secStr, account: "pve_secret_\(id)")
            }
        }

        if let desired = restoredActiveId,
           (overwrite || activeServerId == nil),
           servers.contains(where: { $0.id == desired }) {
            activeServerId = desired
        } else if let cur = activeServerId, !servers.contains(where: { $0.id == cur }) {
            activeServerId = servers.first?.id
        } else if activeServerId == nil {
            activeServerId = servers.first?.id
        }

        if let active = activeServerId {
            UserDefaults.standard.set(active, forKey: "pve_active_server_id")
        } else {
            UserDefaults.standard.removeObject(forKey: "pve_active_server_id")
        }
        persistServers()
        resetSession()
        if activeServer != nil && WorkspaceManager.shared.isMounted(.nodePilot) {
            await connectActiveServer(forceProbe: true)
        }
        return addedCount
    }

    func enterDemoMode() {
        stopClusterPolling()
        DemoClusterStore.shared.reset()
        isDemoMode = true
        pveAPI.demoMode = true
        sessionError = nil
        pendingTfaChallenge = nil
        var demoRoute = RouteState()
        demoRoute.activeRoute = "lan"
        demoRoute.latencyMs = 3
        demoRoute.mode = .auto
        routeState = demoRoute
        snapshot = DemoClusterStore.shared.snapshot()
        AppLogger.shared.info("demo", "Entered offline interactive Demo Mode")
    }

    func exitDemoMode() async {
        isDemoMode = false
        pveAPI.demoMode = false
        resetSession()
        if activeServer != nil {
            await connectActiveServer(forceProbe: true)
        }
    }

    func saveServer(_ profile: ServerProfile, secret: ServerSecret) async {
        if isDemoMode {
            isDemoMode = false
            pveAPI.demoMode = false
        }
        if let idx = servers.firstIndex(where: { $0.id == profile.id }) {
            servers[idx] = profile
        } else {
            servers.append(profile)
        }
        persistServers()
        if let secretData = try? JSONEncoder().encode(secret),
           let str = String(data: secretData, encoding: .utf8) {
            KeychainStore.save(str, account: "pve_secret_\(profile.id)")
        }
        activeServerId = profile.id
        UserDefaults.standard.set(profile.id, forKey: "pve_active_server_id")
        resetSession()
        await connectActiveServer(forceProbe: true)
    }

    func deleteServer(id: String) {
        servers.removeAll { $0.id == id }
        KeychainStore.delete(account: "pve_secret_\(id)")
        if activeServerId == id {
            activeServerId = servers.first?.id
            UserDefaults.standard.set(activeServerId, forKey: "pve_active_server_id")
            resetSession()
        }
        persistServers()
    }

    func selectServer(id: String) async {
        isDemoMode = false
        pveAPI.demoMode = false
        activeServerId = id
        UserDefaults.standard.set(id, forKey: "pve_active_server_id")
        resetSession()
        await connectActiveServer(forceProbe: true)
    }

    func loadSecret(for serverId: String) -> ServerSecret {
        guard let raw = KeychainStore.load(account: "pve_secret_\(serverId)"),
              let data = raw.data(using: .utf8),
              let secret = try? JSONDecoder().decode(ServerSecret.self, from: data) else {
            return ServerSecret()
        }
        return secret
    }

    private func persistServers() {
        if let data = try? JSONEncoder().encode(servers) {
            UserDefaults.standard.set(data, forKey: "pve_servers_v1")
        }
    }

    // MARK: - Proxmox Session

    func resetSession() {
        sessionGeneration &+= 1
        stopClusterPolling()
        tsPollTask?.cancel()
        tsPollTask = nil
        retryTask?.cancel()
        retryTask = nil
        isConnecting = false
        isRefreshing = false
        currentTicket = nil
        currentCsrf = nil
        snapshot = nil
        guestNetRates = [:]
        sessionError = nil
        waitingForTailscale = false
        pendingReprobeAfterConnect = false
        tsPostReadyRetryCount = 0
        pendingTfaChallenge = nil
        pendingTfaUsername = nil
    }

    private func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    func connectActiveServer(forceProbe: Bool) async {
        guard bridgeReady, let profile = activeServer, !isConnecting else { return }
        let gen = sessionGeneration
        isConnecting = true
        waitingForTailscale = false
        pendingReprobeAfterConnect = false
        sessionError = nil
        pendingTfaChallenge = nil

        do {
            let secret = loadSecret(for: profile.id)
            var state = try await bridge.configureTarget(
                profile: profile,
                secret: secret,
                ticket: currentTicket ?? "",
                csrfToken: currentCsrf ?? ""
            )
            guard sessionGeneration == gen else { return }
            if forceProbe {
                state = try await bridge.probeRoutes()
                guard sessionGeneration == gen else { return }
            }
            routeState = state

            if forceProbe && !state.probes.isEmpty && !state.probes.values.contains(where: \.reachable) {
                let queuedReprobe = pendingReprobeAfterConnect
                pendingReprobeAfterConnect = false
                let latestTs = try? await bridge.fetchTailscaleStatus()
                guard sessionGeneration == gen else { return }
                let wasRunning = tsStatus.isRunning
                if let st = latestTs {
                    tsStatus = st
                }
                isConnecting = false

                let tsNowRunning = tsStatus.isRunning
                let tsNotReadyDuringProbe = state.probes["tailscale"]?.error == "tailscale not connected"
                if tsNowRunning && (queuedReprobe || !wasRunning || tsNotReadyDuringProbe || tsPostReadyRetryCount < 2) {
                    tsPostReadyRetryCount += 1
                    waitingForTailscale = true
                    AppLogger.shared.info("tailscale", "tsnet is Running after unreachable probe; scheduling automatic retry #\(tsPostReadyRetryCount)")
                    retryTask?.cancel()
                    retryTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 800_000_000)
                        guard !Task.isCancelled, let self, self.sessionGeneration == gen else { return }
                        await self.connectActiveServer(forceProbe: true)
                    }
                    return
                }

                if tsStatus.started && !tsStatus.isRunning && !tsStatus.needsLogin {
                    waitingForTailscale = true
                    sessionError = nil
                    if tsPollTask == nil || tsPollTask?.isCancelled == true {
                        startTailscalePolling()
                    }
                    AppLogger.shared.info("pve", "No routes reachable yet while tsnet is still starting; waiting for Running")
                } else {
                    waitingForTailscale = false
                    let details = state.probes
                        .sorted(by: { $0.key < $1.key })
                        .map { "\($0.key): \($0.value.error ?? "不可达")" }
                        .joined(separator: "；")
                    let hint = (!tsStatus.started && profile.routeMode != .lan) ? "（若不在内网，请先在「设置 → Tailscale」启动内置节点）" : ""
                    sessionError = "暂无可用连接链路（\(details)）\(hint)"
                    AppLogger.shared.warn("pve", "No reachable routes after probe: \(details)")
                }
                return
            }

            if profile.authMode == .password && (currentTicket?.isEmpty ?? true) {
                let res = try await pveAPI.createTicket(
                    username: profile.fullUsername,
                    password: secret.password
                )
                guard sessionGeneration == gen else { return }
                if res.needTfa {
                    pendingTfaChallenge = res.ticket
                    pendingTfaUsername = profile.fullUsername
                    isConnecting = false
                    AppLogger.shared.info("pve", "TOTP verification required for \(profile.fullUsername)")
                    return
                }
                currentTicket = res.ticket
                currentCsrf = res.csrfToken
                try await bridge.updateTicketAuth(ticket: res.ticket, csrfToken: res.csrfToken)
                guard sessionGeneration == gen else { return }
            }

            let snap = try await pveAPI.fetchClusterSnapshot()
            guard sessionGeneration == gen else { return }
            applySnapshot(snap)
            if let liveRoute = try? await bridge.fetchRouteState(), sessionGeneration == gen {
                routeState = liveRoute
            }
            guard sessionGeneration == gen else { return }
            isConnecting = false
            waitingForTailscale = false
            tsPostReadyRetryCount = 0
            startClusterPolling()
            AppLogger.shared.info("pve", "Connected to \(profile.name) via \(routeState.activeRoute) (\(routeState.latencyMs)ms)")
            if routeState.activeRoute == "tailscale" && !tsStatus.isRunning {
                await refreshTailscaleStatus()
            }
        } catch {
            guard sessionGeneration == gen else { return }
            isConnecting = false
            if isCancellationError(error) {
                return
            }
            if isTransientTailscaleProxyError(error) {
                waitingForTailscale = true
                sessionError = nil
                AppLogger.shared.info("pve", "Connect deferred while Tailscale initializes: \(error.localizedDescription)")
                if UnifiedTailscaleStore.shared.isRunning && tsPostReadyRetryCount < 2 {
                    tsPostReadyRetryCount += 1
                    retryTask?.cancel()
                    retryTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 900_000_000)
                        guard !Task.isCancelled, let self, self.sessionGeneration == gen else { return }
                        await self.connectActiveServer(forceProbe: true)
                    }
                }
            } else {
                waitingForTailscale = false
                sessionError = error.localizedDescription
                AppLogger.shared.error("pve", "Connect failed: \(error.localizedDescription)")
            }
        }
    }

    func submitTotp(code: String) async {
        guard let challenge = pendingTfaChallenge,
              let username = pendingTfaUsername else { return }
        isConnecting = true
        sessionError = nil
        do {
            let res = try await pveAPI.createTicket(
                username: username,
                password: "",
                tfaChallenge: challenge,
                totpCode: code.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            currentTicket = res.ticket
            currentCsrf = res.csrfToken
            try await bridge.updateTicketAuth(ticket: res.ticket, csrfToken: res.csrfToken)
            pendingTfaChallenge = nil
            pendingTfaUsername = nil
            applySnapshot(try await pveAPI.fetchClusterSnapshot())
            isConnecting = false
            startClusterPolling()
        } catch {
            isConnecting = false
            sessionError = "TOTP 验证失败: \(error.localizedDescription)"
            AppLogger.shared.error("pve", "TOTP failed: \(error.localizedDescription)")
        }
    }

    func refreshCluster(silent: Bool = false) async {
        if isDemoMode {
            snapshot = DemoClusterStore.shared.snapshot()
            return
        }
        guard bridgeReady, activeServer != nil else { return }
        if snapshot == nil {
            if !silent {
                await connectActiveServer(forceProbe: true)
            }
            return
        }
        if silent {
            guard isInForeground,
                  WorkspaceManager.shared.activeWorkspace == .nodePilot,
                  !isConnecting, !isRefreshing, !isSilentRefreshing, !waitingForTailscale else { return }
            let gen = sessionGeneration
            isSilentRefreshing = true
            defer { isSilentRefreshing = false }
            do {
                let snap = try await pveAPI.fetchClusterSnapshot()
                guard sessionGeneration == gen else { return }
                applySnapshot(snap)
                if let liveRoute = try? await bridge.fetchRouteState(), sessionGeneration == gen {
                    routeState = liveRoute
                }
                if sessionError != nil {
                    sessionError = nil
                }
            } catch let err as PveAPIError where err.statusCode == 401 {
                guard sessionGeneration == gen else { return }
                AppLogger.shared.warn("pve", "PVE ticket expired during auto-refresh (401); re-authenticating")
                currentTicket = nil
                currentCsrf = nil
                await connectActiveServer(forceProbe: false)
            } catch {
                // Keep existing snapshot & avoid noisy banners on transient silent poll failures.
                AppLogger.shared.debug("pve", "Silent cluster poll skipped error: \(error.localizedDescription)")
            }
            return
        }

        let gen = sessionGeneration
        isRefreshing = true
        sessionError = nil
        do {
            let snap = try await pveAPI.fetchClusterSnapshot()
            guard sessionGeneration == gen else { return }
            applySnapshot(snap)
            if let liveRoute = try? await bridge.fetchRouteState(), sessionGeneration == gen {
                routeState = liveRoute
            }
            isRefreshing = false
            waitingForTailscale = false
            sessionError = nil
            startClusterPolling()
        } catch let err as PveAPIError where err.statusCode == 401 {
            guard sessionGeneration == gen else { return }
            AppLogger.shared.warn("pve", "PVE ticket expired (401); re-authenticating")
            currentTicket = nil
            currentCsrf = nil
            isRefreshing = false
            await connectActiveServer(forceProbe: false)
        } catch {
            guard sessionGeneration == gen else { return }
            isRefreshing = false
            if isCancellationError(error) {
                return
            }
            if isTransientTailscaleProxyError(error) {
                waitingForTailscale = true
                sessionError = nil
                AppLogger.shared.info("pve", "Suppressed transient 502 while Tailscale connects: \(error.localizedDescription)")
                if UnifiedTailscaleStore.shared.isRunning && tsPostReadyRetryCount < 2 {
                    tsPostReadyRetryCount += 1
                    retryTask?.cancel()
                    retryTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 900_000_000)
                        guard !Task.isCancelled, let self, self.sessionGeneration == gen else { return }
                        await self.refreshCluster()
                    }
                }
            } else {
                sessionError = error.localizedDescription
            }
        }
    }

    /// Polls a Proxmox UPID task until it finishes (or timeout) and refreshes the cluster snapshot.
    func waitForTaskAndRefresh(node: String, upid: String, timeoutSeconds: Int = 30) async {
        guard !upid.isEmpty else {
            await refreshCluster(silent: true)
            return
        }
        if isDemoMode {
            snapshot = DemoClusterStore.shared.snapshot()
            return
        }
        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        while Date() < deadline && !Task.isCancelled {
            if let st = try? await pveAPI.fetchTaskStatus(node: node, upid: upid) {
                let status = st["status"] as? String ?? ""
                if !status.isEmpty && status != "running" {
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        await refreshCluster(silent: true)
    }

    private func applySnapshot(_ newSnap: PveClusterSnapshot) {
        if let prev = snapshot {
            let dt = newSnap.fetchedAt.timeIntervalSince(prev.fetchedAt)
            if dt >= 0.5 && dt <= 60 {
                let prevMap = Dictionary(uniqueKeysWithValues: prev.guests.map { ($0.id, $0) })
                var updatedRates = guestNetRates
                for g in newSnap.guests {
                    if !g.isRunning {
                        updatedRates.removeValue(forKey: g.id)
                        continue
                    }
                    if let old = prevMap[g.id], old.isRunning, g.netIn >= old.netIn, g.netOut >= old.netOut {
                        let inRate = Double(g.netIn - old.netIn) / dt
                        let outRate = Double(g.netOut - old.netOut) / dt
                        updatedRates[g.id] = LiveNetRate(inPerSec: inRate, outPerSec: outRate)
                    }
                }
                guestNetRates = updatedRates
            }
        }
        snapshot = newSnap
    }

    private func startClusterPolling() {
        guard !isDemoMode, activeServer != nil, isInForeground else { return }
        if let existing = clusterPollTask, !existing.isCancelled { return }
        clusterPollTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled || !isInForeground || isDemoMode || activeServer == nil { break }
                await refreshCluster(silent: true)
            }
        }
    }

    private func stopClusterPolling() {
        clusterPollTask?.cancel()
        clusterPollTask = nil
    }

    func switchRouteMode(_ mode: RouteMode) async {
        if let id = activeServer?.id, let idx = servers.firstIndex(where: { $0.id == id }) {
            servers[idx].routeMode = mode
            persistServers()
        }
        if snapshot == nil {
            await connectActiveServer(forceProbe: true)
            return
        }
        isRefreshing = true
        sessionError = nil
        do {
            _ = try await bridge.setRouteMode(mode)
            routeState = try await bridge.probeRoutes()
            await refreshCluster()
        } catch {
            isRefreshing = false
            sessionError = "切换链路失败: \(error.localizedDescription)"
        }
    }

    func reprobeRoutes() async {
        if snapshot == nil {
            await connectActiveServer(forceProbe: true)
            return
        }
        isRefreshing = true
        sessionError = nil
        do {
            let st = try await bridge.probeRoutes()
            routeState = st
            if !st.probes.values.contains(where: \.reachable) && isTailscaleConnecting {
                isRefreshing = false
                waitingForTailscale = true
                sessionError = nil
                AppLogger.shared.info("router", "No reachable route yet while Tailscale connects; waiting for online")
                return
            }
            await refreshCluster()
        } catch {
            isRefreshing = false
            if isTransientTailscaleProxyError(error) {
                waitingForTailscale = true
                sessionError = nil
                AppLogger.shared.info("router", "Re-probe deferred while Tailscale connects: \(error.localizedDescription)")
            } else {
                sessionError = "重新探测失败: \(error.localizedDescription)"
            }
        }
    }
}
