//
//  UnifiedTailscaleStore.swift
//  OmniDesk
//
//  Single source of truth for the shared embedded Tailscale (tsnet) node used by
//  LinkDesk, NodePilot, and any future OmniDesk workspaces.
//

import Foundation
import SwiftUI

@MainActor
final class UnifiedTailscaleStore: ObservableObject {
    static let shared = UnifiedTailscaleStore()

    @Published var status: TsStatus = TsStatus()
    @Published var isBusy: Bool = false
    @Published var isGeneratingOAuthKey: Bool = false
    @Published var oauthStatusMessage: String?

    // Core unified node configuration
    @Published var hostname: String
    @Published var authKey: String
    @Published var controlUrl: String
    @Published var acceptRoutes: Bool
    @Published var autoStart: Bool

    // LinkDesk OAuth Client auto-key generation fields (preserved in full)
    @Published var oauthClientID: String
    @Published var oauthClientSecret: String
    @Published var oauthTag: String
    @Published var authKeyGeneratedViaOAuth: Bool
    @Published var authKeyExpiresAt: String

    private var pollTask: Task<Void, Never>?
    private var hasBootstrapped = false
    private var userStoppedExplicitly = false

    private init() {
        let ud = UserDefaults.standard
        let legacyLinkDeskHost = ud.string(forKey: "settings.tailscale.hostname")
        let legacyPveHost = ud.string(forKey: "ts_hostname")
        let initialHost = ud.string(forKey: "omnidesk.ts.hostname")
            ?? legacyPveHost
            ?? legacyLinkDeskHost
            ?? "omnidesk-ios"
        self.hostname = initialHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "omnidesk-ios"
            : initialHost

        let keychainKey = KeychainStore.load(account: "ts_auth_key") ?? ""
        let legacyKey = ud.string(forKey: "settings.tailscale.auth_key") ?? ""
        let resolvedAuthKey = !keychainKey.isEmpty ? keychainKey : legacyKey
        self.authKey = resolvedAuthKey

        self.controlUrl = ud.string(forKey: "ts_control_url") ?? ""
        self.acceptRoutes = (ud.object(forKey: "ts_accept_routes") as? Bool) ?? true
        let hasSaved = tsnet_has_saved_state() != 0
        self.autoStart = (ud.object(forKey: "ts_auto_start") as? Bool) ?? (!resolvedAuthKey.isEmpty || hasSaved)

        self.oauthClientID = ud.string(forKey: "settings.tailscale.oauth_client_id") ?? ""
        self.oauthClientSecret = ud.string(forKey: "settings.tailscale.oauth_client_secret") ?? ""
        self.oauthTag = ud.string(forKey: "settings.tailscale.oauth_tag") ?? "tag:scrcpy-remote"
        self.authKeyGeneratedViaOAuth = ud.bool(forKey: "settings.tailscale.auth_key_generated_via_oauth")
        self.authKeyExpiresAt = ud.string(forKey: "settings.tailscale.auth_key_expires_at") ?? ""

        // Keep legacy keys mirrored on init so LinkDesk's TailscaleManager stays in sync.
        mirrorSettingsToLegacyKeys()

        NotificationCenter.default.addObserver(
            forName: .tailscaleStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.refreshStatus(silent: true)
            }
        }
    }

    var isRunning: Bool { status.isRunning }
    var isStarted: Bool { status.started }
    var isConnecting: Bool { status.started && !status.isRunning && !status.needsLogin }
    var needsLogin: Bool { status.needsLogin }

    /// Called once when OmniDesk finishes starting the Go Bridge.
    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        saveSettings()
        await refreshStatus(silent: true)

        let hasSavedState = tsnet_has_saved_state() != 0
        if autoStart && !status.started && (!authKey.isEmpty || hasSavedState) {
            await startNode()
        } else if status.started {
            startPolling()
        }
    }

    func saveSettings() {
        let cleanHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        hostname = cleanHost.isEmpty ? "omnidesk-ios" : cleanHost
        controlUrl = controlUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        authKey = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        oauthClientID = oauthClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        oauthClientSecret = oauthClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        oauthTag = oauthTag.trimmingCharacters(in: .whitespacesAndNewlines)

        let ud = UserDefaults.standard
        ud.set(hostname, forKey: "omnidesk.ts.hostname")
        ud.set(hostname, forKey: "ts_hostname")
        ud.set(controlUrl, forKey: "ts_control_url")
        ud.set(acceptRoutes, forKey: "ts_accept_routes")
        ud.set(autoStart, forKey: "ts_auto_start")

        if authKey.isEmpty {
            KeychainStore.delete(account: "ts_auth_key")
        } else {
            KeychainStore.save(authKey, account: "ts_auth_key")
        }

        mirrorSettingsToLegacyKeys()

        // Propagate custom ControlURL to Go forwarder immediately.
        let urlCopy = controlUrl
        DispatchQueue.global(qos: .utility).async {
            urlCopy.withCString { cStr in
                _ = tsnet_update_control_url(UnsafeMutablePointer(mutating: cStr))
            }
        }
    }

    private func mirrorSettingsToLegacyKeys() {
        let ud = UserDefaults.standard
        ud.set(hostname, forKey: "settings.tailscale.hostname")
        ud.set(authKey, forKey: "settings.tailscale.auth_key")
        ud.set(oauthClientID, forKey: "settings.tailscale.oauth_client_id")
        ud.set(oauthClientSecret, forKey: "settings.tailscale.oauth_client_secret")
        ud.set(oauthTag, forKey: "settings.tailscale.oauth_tag")
        ud.set(authKeyGeneratedViaOAuth, forKey: "settings.tailscale.auth_key_generated_via_oauth")
        ud.set(authKeyExpiresAt, forKey: "settings.tailscale.auth_key_expires_at")
    }

    func startNode() async {
        userStoppedExplicitly = false
        if UserDefaults.standard.object(forKey: "ts_auto_start") == nil {
            autoStart = true
        }
        saveSettings()
        isBusy = true
        defer { isBusy = false }

        do {
            try BridgeClient.shared.ensureRunning()
            let st = try await BridgeClient.shared.startTailscale(
                hostname: hostname,
                authKey: authKey,
                controlUrl: controlUrl,
                acceptRoutes: acceptRoutes
            )
            applyStatus(st)
            startPolling()
        } catch {
            AppLogger.shared.error("tailscale", "Unified start failed: \(error.localizedDescription)")
            status.lastError = error.localizedDescription
        }
    }

    func stopNode() async {
        userStoppedExplicitly = true
        pollTask?.cancel()
        isBusy = true
        defer { isBusy = false }

        do {
            try BridgeClient.shared.ensureRunning()
            let st = try await BridgeClient.shared.stopTailscale()
            applyStatus(st)
        } catch {
            AppLogger.shared.error("tailscale", "Unified stop failed: \(error.localizedDescription)")
            status.lastError = error.localizedDescription
        }
    }

    func logoutNode() async {
        userStoppedExplicitly = true
        pollTask?.cancel()
        isBusy = true
        defer { isBusy = false }

        do {
            try BridgeClient.shared.ensureRunning()
            let st = try await BridgeClient.shared.logoutTailscale()
            authKey = ""
            authKeyGeneratedViaOAuth = false
            authKeyExpiresAt = ""
            saveSettings()
            applyStatus(st)
        } catch {
            AppLogger.shared.error("tailscale", "Unified logout failed: \(error.localizedDescription)")
            status.lastError = error.localizedDescription
        }
    }

    func refreshStatus(silent: Bool = false) async {
        guard BridgeClient.shared.isStarted else { return }
        if !silent { isBusy = true }
        defer { if !silent { isBusy = false } }

        if let st = try? await BridgeClient.shared.fetchTailscaleStatus() {
            applyStatus(st)
        }
    }

    func wakeOnForeground(
        wasBackgrounded: Bool = true,
        backgroundDuration: TimeInterval = 0,
        wasActiveBeforeBackground: Bool = false
    ) async {
        try? BridgeClient.shared.ensureRunning()
        guard BridgeClient.shared.isStarted else { return }

        if userStoppedExplicitly {
            await refreshStatus(silent: true)
            return
        }

        let hasCredentials = !authKey.isEmpty || tsnet_has_saved_state() != 0
        let shouldAutoConnect = status.started || wasActiveBeforeBackground || (autoStart && hasCredentials)

        if shouldAutoConnect && hasCredentials {
            if !status.started {
                await startNode()
                return
            }

            // If returning after iOS background suspension (> 2s), rebind idle tsnet sockets
            // cleanly so WireGuard/DERP reconnects immediately instead of hanging on stale FDs.
            let shouldRebindIfIdle = wasBackgrounded && backgroundDuration >= 2.0
            if let st = try? await BridgeClient.shared.wakeTailscale(forceReconnectIfIdle: shouldRebindIfIdle) {
                applyStatus(st)
                startPolling()
            } else {
                await startNode()
            }
        } else {
            await refreshStatus(silent: true)
        }
    }

    /// Generates an ephemeral/reusable Tailscale Auth Key via OAuth Client credentials
    /// (preserving LinkDesk's full OAuth automation) and optionally starts the shared node.
    func generateAuthKeyViaOAuth(andConnect: Bool = true) async {
        saveSettings()
        guard !oauthClientID.isEmpty, !oauthClientSecret.isEmpty else {
            oauthStatusMessage = "请先填写 OAuth Client ID 和 Client Secret"
            return
        }

        let tag = oauthTag.isEmpty ? "tag:scrcpy-remote" : oauthTag
        let cid = oauthClientID
        let csec = oauthClientSecret

        isGeneratingOAuthKey = true
        oauthStatusMessage = "正在通过 Tailscale OAuth 签发 Auth Key…"

        let result: (key: String?, expiresAt: String?, error: String?) = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let mgr = TailscaleManager.shared
                guard mgr.setOAuthCredentials(clientID: cid, clientSecret: csec) else {
                    cont.resume(returning: (nil, nil, "无法设置 OAuth 凭据"))
                    return
                }
                mgr.resetOAuthStatus()
                guard mgr.createAuthKeyViaOAuth(
                    tags: [tag],
                    reusable: true,
                    ephemeral: false,
                    preauthorized: true,
                    expirySeconds: 0,
                    description: "OmniDesk iOS"
                ) else {
                    cont.resume(returning: (nil, nil, "触发 OAuth Key 生成失败"))
                    return
                }

                for _ in 0..<60 {
                    let st = mgr.getOAuthStatus()
                    if st == 1 {
                        cont.resume(returning: (mgr.getOAuthLastAuthKey(), mgr.getOAuthLastExpiresAt(), nil))
                        return
                    } else if st == -1 {
                        cont.resume(returning: (nil, nil, mgr.getOAuthLastError() ?? "OAuth 错误"))
                        return
                    }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                cont.resume(returning: (nil, nil, "OAuth 请求超时，请检查网络与凭据权限"))
            }
        }

        isGeneratingOAuthKey = false

        if let err = result.error {
            oauthStatusMessage = "签发失败：\(err)"
            return
        }
        guard let newKey = result.key, !newKey.isEmpty else {
            oauthStatusMessage = "未返回有效的 Auth Key"
            return
        }

        authKey = newKey
        authKeyGeneratedViaOAuth = true
        authKeyExpiresAt = result.expiresAt ?? ""
        saveSettings()
        oauthStatusMessage = "已成功生成 Auth Key"

        if andConnect {
            await startNode()
        }
    }

    private func applyStatus(_ newStatus: TsStatus) {
        status = newStatus
        let ipv4 = newStatus.selfIps.first(where: { !$0.contains(":") }) ?? newStatus.selfIps.first
        TailscaleManager.shared.syncFromUnifiedStatus(
            started: newStatus.started,
            running: newStatus.isRunning,
            ipv4: ipv4
        )
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                let fast = !status.isRunning
                try? await Task.sleep(nanoseconds: fast ? 600_000_000 : 15_000_000_000)
                if Task.isCancelled { break }
                await refreshStatus(silent: true)
                if !status.started { break }
            }
        }
    }
}
