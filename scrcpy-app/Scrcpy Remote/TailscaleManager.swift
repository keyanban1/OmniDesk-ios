//
//  TailscaleManager.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/8/24.
//

import Foundation
import UIKit

extension Notification.Name {
    static let tailscaleStatusDidChange = Notification.Name("ScrcpyTailscaleStatusDidChange")
}

// MARK: - Tailscale C Wrapper Functions
/// A manager class that provides Swift wrappers for Tailscale C library functions
/// This class handles Tailscale network connections, configuration, and status monitoring
class TailscaleManager {
    static let shared = TailscaleManager()

    // Lock protecting mutable Swift state accessed from main & Swift Concurrency threads
    private let stateLock = NSLock()

    // Connection state management
    private var connectionTimer: Timer?
    private var lastConnectionTime: Date?
    private let connectionKeepAliveSeconds: TimeInterval = 180 // 3 minutes idle timeout when no forwards are active

    // Background lifecycle tracking: iOS suspension can reclaim underlying tsnet
    // sockets while Go's f.isStarted remains true.
    private var enteredBackgroundAt: Date?
    private var needsReconnectAfterBackground: Bool = false

    // Port forwarding management
    private var activeForwards: [(remoteAddr: String, remotePort: Int, localPort: Int)] = []
    private var socks5ProxyActiveCount: Int = 0

    // Configuration state
    private var lastConfiguredAuthKey: String = ""
    private var lastConfiguredHostname: String = ""

    // Auto-regeneration & auto-connect state
    private var isRegeneratingKey: Bool = false
    private var pendingRegenCompletions: [(Bool, String?) -> Void] = []
    private var isAutoConnecting: Bool = false

    // Non-blocking cached snapshot for SwiftUI / main-thread UI queries (protected by stateLock).
    // Main thread views MUST read these instead of invoking CGO synchronously.
    private var cachedIsConnected: Bool = false
    private var cachedIsStarted: Bool = false
    private var cachedConnectStatus: Int32 = 0
    private var cachedIPv4: String? = nil

    /// Non-blocking cached connection flag safe to read directly from SwiftUI body / main thread
    var uiIsConnected: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedIsConnected
    }

    /// Non-blocking snapshot for the home-screen Tailscale status banner
    func getCachedBannerState() -> (connected: Bool, connecting: Bool, ipv4: String?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let connecting = isAutoConnecting || (cachedIsStarted && cachedConnectStatus == 0)
        return (cachedIsConnected, connecting, cachedIPv4)
    }

    /// Refreshes cached status from Go tsnet (must be called off the main thread)
    private func refreshCachedStatusFromGo() {
        let status = tsnet_get_connect_status()
        let started = tsnet_is_started() != 0
        let connected = (status == 1 && started)
        let ipv4: String? = connected ? getLastIPv4() : nil

        let changed: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            let didChange = (cachedIsConnected != connected ||
                             cachedIsStarted != started ||
                             cachedConnectStatus != status ||
                             cachedIPv4 != ipv4)
            cachedIsConnected = connected
            cachedIsStarted = started
            cachedConnectStatus = status
            cachedIPv4 = ipv4
            return didChange
        }()

        if changed {
            notifyStatusChanged()
        }
    }

    /// Synchronizes cached UI status from UnifiedTailscaleStore (shared Go tsnet.Server).
    func syncFromUnifiedStatus(started: Bool, running: Bool, ipv4: String?) {
        let changed: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            let newStatus: Int32 = running ? 1 : (started ? 0 : 0)
            let didChange = (cachedIsConnected != running ||
                             cachedIsStarted != started ||
                             cachedConnectStatus != newStatus ||
                             cachedIPv4 != ipv4)
            cachedIsConnected = running
            cachedIsStarted = started
            cachedConnectStatus = newStatus
            cachedIPv4 = ipv4
            return didChange
        }()
        if changed {
            notifyStatusChanged()
        }
    }

    /// Returns true if persistent tailscaled.state exists in the shared state directory
    /// (enabling Safari web login and Headscale nodes to work without a manual Auth Key).
    func hasSavedState() -> Bool {
        let stateDir = getPersistentStateDirectory()
        let stateFile = (stateDir as NSString).appendingPathComponent("tailscaled.state")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: stateFile),
           let size = attrs[.size] as? NSNumber, size.intValue > 0 {
            return true
        }
        return tsnet_has_saved_state() != 0
    }

    /// Asynchronously refreshes cached Tailscale status on a background queue
    func refreshCachedStatusAsync() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.refreshCachedStatusFromGo()
        }
    }

    /// Whether Tailscale is currently establishing a connection (non-blocking)
    var isConnecting: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if isAutoConnecting { return true }
        return cachedIsStarted && cachedConnectStatus == 0
    }

    private func notifyStatusChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .tailscaleStatusDidChange, object: nil)
        }
    }

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    @objc private func handleDidEnterBackground() {
        stateLock.lock()
        enteredBackgroundAt = Date()
        stateLock.unlock()
    }

    @objc private func handleWillEnterForeground() {
        let wasBackgrounded: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard enteredBackgroundAt != nil else { return false }
            enteredBackgroundAt = nil
            return true
        }()

        // UnifiedTailscaleStore handles foreground wake & rebind for the shared node;
        // refresh LinkDesk's cached UI snapshot once the background queue runs.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            if wasBackgrounded && self.isStarted() && !self.isConnected() {
                self.stateLock.lock()
                self.needsReconnectAfterBackground = true
                self.stateLock.unlock()
            }
            self.refreshCachedStatusFromGo()
        }
    }

    /// Automatically establish or refresh the Tailscale connection in the background
    /// whenever valid credentials are configured, posting `.tailscaleStatusDidChange`
    /// as the state transitions (connecting -> connected / failed).
    func autoConnectIfConfigured(forceReconnect: Bool = false) {
        guard isConfigurationValid() else {
            stateLock.lock()
            cachedIsConnected = false
            cachedIPv4 = nil
            stateLock.unlock()
            notifyStatusChanged()
            return
        }

        // Fast non-blocking guard on main thread: never call Go CGO synchronously here.
        let acquiredSlot: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if isAutoConnecting {
                return false
            }
            isAutoConnecting = true
            return true
        }()

        guard acquiredSlot else {
            notifyStatusChanged()
            return
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            defer {
                self.refreshCachedStatusFromGo()
                self.stateLock.lock()
                self.isAutoConnecting = false
                self.stateLock.unlock()
                self.notifyStatusChanged()
            }

            let authKey = UserDefaults.standard.string(forKey: "settings.tailscale.auth_key") ?? ""
            let hostname = UserDefaults.standard.string(forKey: "settings.tailscale.hostname") ?? "LinkDesk_iOS"

            // Read Swift state without holding stateLock across Go CGO calls
            let (hasActiveForwards, configChanged, needsBgReconnect): (Bool, Bool, Bool) = {
                self.stateLock.lock()
                defer { self.stateLock.unlock() }
                let active = !self.activeForwards.isEmpty
                let changed = (authKey != self.lastConfiguredAuthKey || hostname != self.lastConfiguredHostname)
                return (active, changed, self.needsReconnectAfterBackground)
            }()

            // Never rebuild/tear down tsnet while an active session port forward is live
            // (e.g. when returning from copying text or dismissing iOS's "Allow Paste" alert).
            if hasActiveForwards && !forceReconnect && self.isStarted() {
                return
            }

            if !forceReconnect && !needsBgReconnect && !configChanged && self.isConnected() {
                return
            }

            // Now actually connecting: notify UI to show connecting indicator
            self.notifyStatusChanged()

            if self.isAuthKeyExpired() && self.canAutoRegenerateAuthKey() {
                _ = self.ensureAuthKeyValid()
            }

            guard self.ensureConnected(forceReconnect: forceReconnect) else {
                return
            }

            // Poll until connected (1) or failed (-1), up to 25s
            for _ in 0..<50 {
                let status = self.getConnectionStatus()
                let started = self.isStarted()
                if (status == 1 && started) || status == -1 {
                    break
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    // MARK: - Auth Key Expiry Check

    /// Check if the current auth key has expired
    /// - Returns: true if the auth key has expired or will expire within 1 hour
    func isAuthKeyExpired() -> Bool {
        let expiresAtString = UserDefaults.standard.string(forKey: "settings.tailscale.auth_key_expires_at") ?? ""

        guard !expiresAtString.isEmpty else {
            // No expiry info, assume not expired (manual key)
            return false
        }

        // Parse ISO8601 date
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var expiryDate: Date?
        expiryDate = formatter.date(from: expiresAtString)

        // Try without fractional seconds
        if expiryDate == nil {
            formatter.formatOptions = [.withInternetDateTime]
            expiryDate = formatter.date(from: expiresAtString)
        }

        guard let expiry = expiryDate else {
            print("[TailscaleManager] Could not parse expiry date: \(expiresAtString)")
            return false
        }

        // Check if expired or will expire within 1 hour (buffer time)
        let bufferTime: TimeInterval = 3600 // 1 hour
        let isExpired = expiry.timeIntervalSinceNow < bufferTime

        if isExpired {
            print("[TailscaleManager] Auth key expired or expiring soon. Expiry: \(expiry), Now: \(Date())")
        }

        return isExpired
    }

    /// Check if OAuth credentials are configured for auto-regeneration
    /// - Returns: true if OAuth client ID, secret, and tag are all set
    func canAutoRegenerateAuthKey() -> Bool {
        let clientID = UserDefaults.standard.string(forKey: "settings.tailscale.oauth_client_id") ?? ""
        let clientSecret = UserDefaults.standard.string(forKey: "settings.tailscale.oauth_client_secret") ?? ""
        let tag = UserDefaults.standard.string(forKey: "settings.tailscale.oauth_tag") ?? ""

        return !clientID.isEmpty && !clientSecret.isEmpty && !tag.isEmpty
    }

    /// Auto-regenerate auth key using OAuth if expired (coalesces concurrent callers safely off main thread)
    /// - Parameter completion: Callback with success status and optional error message
    func autoRegenerateAuthKeyIfNeeded(completion: @escaping (Bool, String?) -> Void) {
        // Check if regeneration is needed
        guard isAuthKeyExpired() else {
            completion(true, nil)
            return
        }

        // Check if OAuth is configured
        guard canAutoRegenerateAuthKey() else {
            completion(false, "Auth key expired but OAuth not configured for auto-regeneration")
            return
        }

        // Coalesce concurrent regeneration callers instead of spinning recursively
        stateLock.lock()
        pendingRegenCompletions.append(completion)
        if isRegeneratingKey {
            stateLock.unlock()
            print("[TailscaleManager] Already regenerating auth key, coalescing caller")
            return
        }
        isRegeneratingKey = true
        stateLock.unlock()

        print("[TailscaleManager] Auth key expired, auto-regenerating via OAuth...")

        let clientID = UserDefaults.standard.string(forKey: "settings.tailscale.oauth_client_id") ?? ""
        let clientSecret = UserDefaults.standard.string(forKey: "settings.tailscale.oauth_client_secret") ?? ""
        let tag = UserDefaults.standard.string(forKey: "settings.tailscale.oauth_tag") ?? ""

        // Always execute CGO OAuth calls and polling on a background queue
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            guard self.setOAuthCredentials(clientID: clientID, clientSecret: clientSecret) else {
                self.finishRegeneratingKey(success: false, error: "Failed to set OAuth credentials")
                return
            }

            self.resetOAuthStatus()

            guard self.createAuthKeyViaOAuth(
                tags: [tag],
                reusable: true,
                ephemeral: false,
                preauthorized: true,
                expirySeconds: 0,
                description: "Auto-regenerated by LinkDesk"
            ) else {
                self.finishRegeneratingKey(success: false, error: "Failed to initiate auth key creation")
                return
            }

            // Poll for result (30s total = 60 iterations * 0.5s)
            let maxAttempts = 60
            var attempt = 0

            while attempt < maxAttempts {
                let status = self.getOAuthStatus()

                if status == 1 {
                    if let authKey = self.getOAuthLastAuthKey() {
                        let expiresAt = self.getOAuthLastExpiresAt() ?? ""

                        UserDefaults.standard.set(authKey, forKey: "settings.tailscale.auth_key")
                        UserDefaults.standard.set(true, forKey: "settings.tailscale.auth_key_generated_via_oauth")
                        UserDefaults.standard.set(expiresAt, forKey: "settings.tailscale.auth_key_expires_at")

                        self.stateLock.lock()
                        self.lastConfiguredAuthKey = "" // Force reconfiguration
                        self.stateLock.unlock()

                        print("[TailscaleManager] Auth key auto-regenerated successfully, expires: \(expiresAt)")
                        self.finishRegeneratingKey(success: true, error: nil)
                    } else {
                        self.finishRegeneratingKey(success: false, error: "Key generated but could not be retrieved")
                    }
                    return
                } else if status == -1 {
                    let errorMsg = self.getOAuthLastError() ?? "Unknown error"
                    self.finishRegeneratingKey(success: false, error: "OAuth error: \(errorMsg)")
                    return
                }

                Thread.sleep(forTimeInterval: 0.5)
                attempt += 1
            }

            self.finishRegeneratingKey(success: false, error: "Timeout waiting for auth key generation")
        }
    }

    private func finishRegeneratingKey(success: Bool, error: String?) {
        stateLock.lock()
        isRegeneratingKey = false
        let callbacks = pendingRegenCompletions
        pendingRegenCompletions.removeAll()
        stateLock.unlock()

        for cb in callbacks {
            cb(success, error)
        }
    }

    /// Synchronous version of auto-regenerate for use in connection flow (must not be called on main thread)
    /// - Returns: true if auth key is valid (not expired or successfully regenerated)
    func ensureAuthKeyValid() -> Bool {
        guard isAuthKeyExpired() else {
            return true
        }

        guard canAutoRegenerateAuthKey() else {
            print("[TailscaleManager] Auth key expired but OAuth not configured")
            return false
        }

        if Thread.isMainThread {
            print("[TailscaleManager] WARNING: ensureAuthKeyValid() called on main thread; refusing synchronous wait to avoid deadlock")
            return false
        }

        final class SyncResultBox {
            private let lock = NSLock()
            private var _success: Bool = false
            private var _errorMessage: String?

            func set(success: Bool, error: String?) {
                lock.lock()
                _success = success
                _errorMessage = error
                lock.unlock()
            }

            func get() -> (Bool, String?) {
                lock.lock()
                defer { lock.unlock() }
                return (_success, _errorMessage)
            }
        }

        let resultBox = SyncResultBox()
        let semaphore = DispatchSemaphore(value: 0)

        autoRegenerateAuthKeyIfNeeded { result, error in
            resultBox.set(success: result, error: error)
            semaphore.signal()
        }

        // Wait up to 35 seconds for regeneration
        let timeout = DispatchTime.now() + .seconds(35)
        if semaphore.wait(timeout: timeout) == .timedOut {
            print("[TailscaleManager] Auth key regeneration timed out")
            return false
        }

        let (success, errorMessage) = resultBox.get()
        if let error = errorMessage {
            print("[TailscaleManager] Auth key regeneration failed: \(error)")
        }

        return success
    }
    
    // MARK: - Configuration Management

    /// Configure Tailscale with settings from AppSettings
    /// - Parameter appSettings: The app settings containing Tailscale configuration
    /// - Returns: true if configuration was successful, false otherwise
    func configureFromSettings() -> Bool {
        // Read unified OmniDesk settings (falling back cleanly to legacy LinkDesk keys)
        let keychainKey = KeychainStore.load(account: "ts_auth_key") ?? ""
        let udKey = UserDefaults.standard.string(forKey: "settings.tailscale.auth_key") ?? ""
        let authKey = !keychainKey.isEmpty ? keychainKey : udKey
        let hostname = UserDefaults.standard.string(forKey: "omnidesk.ts.hostname")
            ?? UserDefaults.standard.string(forKey: "ts_hostname")
            ?? UserDefaults.standard.string(forKey: "settings.tailscale.hostname")
            ?? "omnidesk-ios"
        let controlUrl = UserDefaults.standard.string(forKey: "ts_control_url") ?? ""

        // Check if auth key needs regeneration (expired + OAuth configured)
        if isAuthKeyExpired() && canAutoRegenerateAuthKey() {
            print("[TailscaleManager] Auth key expired, will trigger regeneration in connection flow")
        }

        // Check if configuration has changed
        stateLock.lock()
        let configChanged = authKey != lastConfiguredAuthKey || hostname != lastConfiguredHostname
        stateLock.unlock()

        // If the shared node is already running or actively starting (managed by UnifiedTailscaleStore),
        // don't tear down / reconfigure it unless credentials genuinely changed.
        if isStarted() && !configChanged {
            print("[TailscaleManager] Shared node already started with unchanged configuration")
            return true
        }

        print("[TailscaleManager] Configuring with settings - Auth Key: \(authKey.isEmpty ? "EMPTY" : "\(authKey.prefix(10))..."), Hostname: \(hostname), ControlURL: \(controlUrl.isEmpty ? "default" : controlUrl)")

        // Allow empty authKey if a persistent Safari/Headscale login exists or the shared node is already running.
        guard !authKey.isEmpty || hasSavedState() || isStarted() else {
            print("[TailscaleManager] Neither auth key nor saved Tailscale login state is present")
            return false
        }

        // Ensure persistent state directory exists
        let stateDir = getPersistentStateDirectory()
        guard ensureDirectoryExists(stateDir) else {
            print("[TailscaleManager] Failed to create persistent state directory")
            return false
        }

        // Apply custom Headscale ControlURL if configured
        controlUrl.withCString { cStr in
            _ = tsnet_update_control_url(UnsafeMutablePointer(mutating: cStr))
        }

        // Atomically apply auth key, hostname, and state dir in a single Go call
        // (avoids restarting tsnet.Server 3 consecutive times)
        guard configure(authKey: authKey, hostname: hostname, stateDir: stateDir) else {
            print("[TailscaleManager] Failed to apply Tailscale configuration")
            return false
        }

        // Update last configured values
        stateLock.lock()
        lastConfiguredAuthKey = authKey
        lastConfiguredHostname = hostname
        stateLock.unlock()

        print("[TailscaleManager] Configuration completed successfully")
        return true
    }

    /// Configure and connect with automatic auth key regeneration if needed
    /// - Parameter statusCallback: Optional callback to report status updates (for UI)
    /// - Parameter completion: Callback with success status
    func ensureConnectedWithAutoRegenerate(statusCallback: ((String) -> Void)? = nil, completion: @escaping (Bool) -> Void) {
        let performConfigureAndConnect: () -> Void = { [weak self] in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else {
                    DispatchQueue.main.async { completion(false) }
                    return
                }
                let ok = self.ensureConnected()
                DispatchQueue.main.async { completion(ok) }
            }
        }

        // Check if auth key needs regeneration
        if isAuthKeyExpired() && canAutoRegenerateAuthKey() {
            statusCallback?("Regenerating expired auth key...")

            autoRegenerateAuthKeyIfNeeded { [weak self] success, error in
                guard self != nil else {
                    DispatchQueue.main.async { completion(false) }
                    return
                }

                if !success {
                    print("[TailscaleManager] Auto-regeneration failed: \(error ?? "Unknown error")")
                    statusCallback?("Failed to regenerate auth key")
                    DispatchQueue.main.async { completion(false) }
                    return
                }

                statusCallback?("Auth key regenerated, connecting...")
                performConfigureAndConnect()
            }
        } else {
            performConfigureAndConnect()
        }
    }
    
    /// Check if Tailscale configuration is valid
    /// - Returns: true if both auth key and hostname are set, false otherwise
    func isConfigurationValid() -> Bool {
        let keychainKey = KeychainStore.load(account: "ts_auth_key") ?? ""
        let authKey = UserDefaults.standard.string(forKey: "settings.tailscale.auth_key") ?? ""
        return !keychainKey.isEmpty || !authKey.isEmpty || canAutoRegenerateAuthKey() || hasSavedState() || uiIsConnected
    }
    
    /// Get current configuration status for debugging
    /// - Returns: Dictionary with configuration details
    func getConfigurationStatus() -> [String: Any] {
        let authKey = UserDefaults.standard.string(forKey: "settings.tailscale.auth_key") ?? ""
        let hostname = UserDefaults.standard.string(forKey: "settings.tailscale.hostname") ?? ""
        
        return [
            "authKeySet": !authKey.isEmpty,
            "authKeyLength": authKey.count,
            "hostname": hostname,
            "lastConfiguredAuthKey": lastConfiguredAuthKey.isEmpty ? "none" : "\(lastConfiguredAuthKey.prefix(10))...",
            "lastConfiguredHostname": lastConfiguredHostname,
            "configurationValid": isConfigurationValid(),
            "isConnected": isConnected()
        ]
    }
    
    // MARK: - Connection Management
    
    /// Checks if connection should be kept alive
    private var shouldKeepConnectionAlive: Bool {
        stateLock.lock()
        let lastTime = lastConnectionTime
        stateLock.unlock()
        guard let lastTime = lastTime else { return false }
        return Date().timeIntervalSince(lastTime) < connectionKeepAliveSeconds
    }

    /// Starts or maintains Tailscale connection
    /// - Parameter forceReconnect: Force tearing down and recreating tsnet.Server (e.g. after background suspension)
    /// - Returns: true if connected or connection initiated successfully
    func ensureConnected(forceReconnect: Bool = false) -> Bool {
        // First, configure from settings
        guard configureFromSettings() else {
            print("[TailscaleManager] Failed to configure from settings")
            return false
        }

        stateLock.lock()
        let needsRefresh = forceReconnect || needsReconnectAfterBackground
        if needsRefresh {
            needsReconnectAfterBackground = false
        }
        stateLock.unlock()

        // If caller explicitly forced a reconnect, rebuild tsnet.Server.
        // Do NOT tear down a shared node that is already starting via UnifiedTailscaleStore.
        if forceReconnect && isStarted() {
            print("[TailscaleManager] Rebuilding tsnet server due to forceReconnect")
            stateLock.lock()
            activeForwards.removeAll()
            lastConnectionTime = Date()
            stateLock.unlock()
            reconnectAsync()
            setupKeepAliveTimer()
            return true
        }

        // If already connected (or already started and actively booting via UnifiedTailscaleStore),
        // reuse the shared node instead of resetting connectStatus or spawning a duplicate connect.
        if isConnected() {
            extendConnectionKeepAlive()
            return true
        }
        if isStarted() && !needsRefresh {
            stateLock.lock()
            lastConnectionTime = Date()
            stateLock.unlock()
            setupKeepAliveTimer()
            return true
        }

        // Start new connection
        connectAsync()
        stateLock.lock()
        lastConnectionTime = Date()
        stateLock.unlock()

        // Set up keep-alive timer
        setupKeepAliveTimer()

        return true
    }
    
    /// Sets up a timer to maintain connection for 10 minutes.
    ///
    /// Foundation's Timer is NOT thread-safe and must only be invalidated /
    /// scheduled on the runloop it lives on (main here). This is reachable
    /// from Swift Concurrency completion threads (SessionNetworking →
    /// ensureConnected) and racing two threads on `connectionTimer` produced
    /// the field crash:
    ///   TailscaleManager.setupKeepAliveTimer +36 → CFRunLoopTimerInvalidate
    ///   → CFRetain → CF_IS_OBJC (pointer-auth DA fault)
    /// Always hop to main before touching the timer.
    private func setupKeepAliveTimer() {
        if Thread.isMainThread {
            performSetupKeepAliveTimer()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.performSetupKeepAliveTimer()
            }
        }
    }

    private func performSetupKeepAliveTimer() {
        connectionTimer?.invalidate()
        connectionTimer = Timer.scheduledTimer(withTimeInterval: connectionKeepAliveSeconds, repeats: false) { [weak self] _ in
            self?.handleConnectionTimeout()
        }
    }
    
    /// Handles connection timeout - cleanup if no active forwards or SOCKS5 proxy users
    private func handleConnectionTimeout() {
        stateLock.lock()
        let hasActiveUsers = !activeForwards.isEmpty || socks5ProxyActiveCount > 0
        stateLock.unlock()

        if !hasActiveUsers {
            print("[TailscaleManager] Connection timeout, cleaning up inactive connection")
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self = self else { return }
                _ = self.cleanup()
                self.stateLock.lock()
                self.lastConnectionTime = nil
                self.stateLock.unlock()
            }
        } else {
            print("[TailscaleManager] Connection timeout but has active forwards/proxy, keeping connection")
            // Extend keep-alive if there are active forwards or proxy users
            setupKeepAliveTimer()
        }
    }

    // MARK: - Loopback SOCKS5 Proxy (Intranet Web Browser)

    /// Returns the active loopback SOCKS5 proxy port, or 0 if not running.
    func getSocks5ProxyPort() -> Int {
        return Int(tsnet_get_socks5_proxy_port())
    }

    /// Ensures Tailscale is connected and starts (or reuses) the loopback SOCKS5 proxy
    /// backed by `tsnet.Server.Dial`. Must be awaited asynchronously; never blocks main thread.
    func acquireSocks5Proxy(statusCallback: ((String) -> Void)? = nil) async -> Int? {
        return await Task.detached(priority: .userInitiated) { [weak self] () -> Int? in
            guard let self = self else { return nil }

            guard self.isConfigurationValid() else {
                statusCallback?(NSLocalizedString("Tailscale is not configured", comment: ""))
                return nil
            }

            if self.isAuthKeyExpired() && self.canAutoRegenerateAuthKey() {
                statusCallback?(NSLocalizedString("Regenerating expired auth key...", comment: ""))
                _ = self.ensureAuthKeyValid()
            }

            statusCallback?(NSLocalizedString("Connecting to Tailscale...", comment: ""))
            guard self.ensureConnected() else {
                return nil
            }

            // Wait up to 25 seconds for tsnet to reach connected state
            for _ in 0..<50 {
                let status = self.getConnectionStatus()
                let started = self.isStarted()
                if status == 1 && started {
                    break
                } else if status == -1 {
                    return nil
                }
                Thread.sleep(forTimeInterval: 0.5)
            }

            guard self.getConnectionStatus() == 1 && self.isStarted() else {
                return nil
            }

            statusCallback?(NSLocalizedString("Starting local Tailscale proxy...", comment: ""))
            let port = Int(tsnet_start_socks5_proxy())
            guard port > 0 else {
                return nil
            }

            self.stateLock.lock()
            self.socks5ProxyActiveCount += 1
            self.stateLock.unlock()
            self.extendConnectionKeepAlive()
            self.refreshCachedStatusFromGo()
            print("[TailscaleManager] Loopback SOCKS5 proxy ready on 127.0.0.1:\(port)")
            return port
        }.value
    }

    /// Releases a SOCKS5 proxy lease; stops the loopback listener when no browser session uses it.
    func releaseSocks5Proxy() {
        let shouldStop: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            if socks5ProxyActiveCount > 0 {
                socks5ProxyActiveCount -= 1
            }
            return socks5ProxyActiveCount == 0
        }()

        if shouldStop {
            DispatchQueue.global(qos: .utility).async {
                tsnet_stop_socks5_proxy()
            }
        }
    }

    /// Extends the connection keep-alive timer
    func extendConnectionKeepAlive() {
        stateLock.lock()
        lastConnectionTime = Date()
        stateLock.unlock()
        setupKeepAliveTimer()
    }

    // MARK: - Configuration Functions

    /// Atomically configure auth key, hostname, and state directory
    func configure(authKey: String, hostname: String, stateDir: String) -> Bool {
        return authKey.withCString { keyPtr in
            return hostname.withCString { hostPtr in
                return stateDir.withCString { dirPtr in
                    return tsnet_configure(
                        UnsafeMutablePointer(mutating: keyPtr),
                        UnsafeMutablePointer(mutating: hostPtr),
                        UnsafeMutablePointer(mutating: dirPtr)
                    ) == 0
                }
            }
        }
    }
    
    /// Set the Tailscale authentication key
    /// - Parameter authKey: The Tailscale auth key obtained from the admin console
    /// - Returns: true if successful, false otherwise
    func setAuthKey(_ authKey: String) -> Bool {
        return authKey.withCString { cString in
            return update_tsnet_auth_key(UnsafeMutablePointer(mutating: cString)) == 0
        }
    }
    
    /// Set the device hostname for Tailscale
    /// - Parameter hostname: The hostname to use for this device
    /// - Returns: true if successful, false otherwise
    func setHostname(_ hostname: String) -> Bool {
        return hostname.withCString { cString in
            return tsnet_update_hostname(UnsafeMutablePointer(mutating: cString)) == 0
        }
    }
    
    /// Set the state directory for Tailscale data
    /// - Parameter stateDir: Path to the directory where Tailscale will store state data
    /// - Returns: true if successful, false otherwise
    func setStateDirectory(_ stateDir: String) -> Bool {
        return stateDir.withCString { cString in
            return tsnet_update_state_dir(UnsafeMutablePointer(mutating: cString)) == 0
        }
    }
    
    // MARK: - Connection Functions
    
    /// Start an asynchronous connection to Tailscale
    func connectAsync() {
        stateLock.lock()
        cachedIsConnected = false
        cachedConnectStatus = 0
        cachedIPv4 = nil
        stateLock.unlock()
        tsnet_connect_async()
        notifyStatusChanged()
    }

    /// Force tear down and asynchronously reconnect to Tailscale (preserving stateDir)
    func reconnectAsync() {
        stateLock.lock()
        cachedIsConnected = false
        cachedIsStarted = false
        cachedConnectStatus = 0
        cachedIPv4 = nil
        stateLock.unlock()
        tsnet_reconnect_async()
        notifyStatusChanged()
    }

    /// Get the current connection status
    /// - Returns: 1 if connected, -1 if failed, 0 if connecting
    func getConnectionStatus() -> Int32 {
        let status = tsnet_get_connect_status()
        stateLock.lock()
        cachedConnectStatus = status
        if status != 1 {
            cachedIsConnected = false
            cachedIPv4 = nil
        }
        stateLock.unlock()
        return status
    }

    /// Check if the TSNet server is started and running
    /// - Returns: true if the server is running, false otherwise
    func isStarted() -> Bool {
        let started = tsnet_is_started() != 0
        stateLock.lock()
        cachedIsStarted = started
        if !started {
            cachedIsConnected = false
            cachedIPv4 = nil
        }
        stateLock.unlock()
        return started
    }

    /// Clean up all Tailscale connections
    /// - Returns: Number of connections cleaned up
    func cleanup() -> Int32 {
        invalidateConnectionTimerOnMain()
        stateLock.lock()
        lastConnectionTime = nil
        needsReconnectAfterBackground = false
        socks5ProxyActiveCount = 0
        cachedIsConnected = false
        cachedIsStarted = false
        cachedConnectStatus = 0
        cachedIPv4 = nil
        stateLock.unlock()

        // Stop all forwards before cleanup
        _ = stopAllForwards()

        let result = tsnet_cleanup()
        notifyStatusChanged()
        return result
    }

    // MARK: - Port Forwarding Functions

    /// Start port forwarding from remote address to local port
    /// - Parameters:
    ///   - remoteAddr: Remote address to forward from
    ///   - remotePort: Remote port to forward from
    ///   - localPort: Local port to forward to
    /// - Returns: true if successful, false otherwise
    func startForward(remoteAddr: String, remotePort: Int, localPort: Int) -> Bool {
        let result = remoteAddr.withCString { cString in
            return tsnet_start_forward(UnsafeMutablePointer(mutating: cString), Int32(remotePort), Int32(localPort)) == 0
        }

        if result {
            // Add to active forwards list
            let forward = (remoteAddr: remoteAddr, remotePort: remotePort, localPort: localPort)
            stateLock.lock()
            if !activeForwards.contains(where: { $0.remoteAddr == forward.remoteAddr && $0.remotePort == forward.remotePort && $0.localPort == forward.localPort }) {
                activeForwards.append(forward)
            }
            stateLock.unlock()

            // Extend connection keep-alive when starting forwards
            extendConnectionKeepAlive()
        }

        return result
    }

    /// Stop port forwarding
    /// - Parameters:
    ///   - remoteAddr: Remote address
    ///   - remotePort: Remote port
    ///   - localPort: Local port
    /// - Returns: true if successful, false otherwise
    func stopForward(remoteAddr: String, remotePort: Int, localPort: Int) -> Bool {
        // tsnet_stop_forward returns the count of stopped forwards (>= 0), NOT an errno
        let stoppedCount = remoteAddr.withCString { cString in
            return tsnet_stop_forward(UnsafeMutablePointer(mutating: cString), Int32(remotePort), Int32(localPort))
        }

        stateLock.lock()
        activeForwards.removeAll { $0.remoteAddr == remoteAddr && $0.remotePort == remotePort && $0.localPort == localPort }
        stateLock.unlock()

        return stoppedCount >= 0
    }

    /// Stop all port forwarding
    /// - Returns: true if successful, false otherwise
    func stopAllForwards() -> Bool {
        // tsnet_stop_all_forwards returns the count of stopped forwards (>= 0), NOT an errno
        let stoppedCount = tsnet_stop_all_forwards()

        stateLock.lock()
        activeForwards.removeAll()
        stateLock.unlock()

        return stoppedCount >= 0
    }

    /// Get list of active port forwards
    /// - Returns: Array of active forwards
    func getActiveForwards() -> [(remoteAddr: String, remotePort: Int, localPort: Int)] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeForwards
    }

    // MARK: - Information Retrieval Functions

    /// Get the last error message from Tailscale operations
    /// - Returns: Error message string, or nil if no error
    func getLastError() -> String? {
        guard let errorPtr = tsnet_get_last_error() else { return nil }
        let errorString = String(cString: errorPtr)
        free(errorPtr)
        return errorString.isEmpty ? nil : errorString
    }

    /// Get the last assigned IPv4 address
    /// - Returns: IPv4 address string, or nil if not available
    func getLastIPv4() -> String? {
        guard let ipPtr = tsnet_get_last_ipv4() else { return nil }
        let ipString = String(cString: ipPtr)
        free(ipPtr)
        return ipString.isEmpty ? nil : ipString
    }

    /// Get the last assigned IPv6 address
    /// - Returns: IPv6 address string, or nil if not available
    func getLastIPv6() -> String? {
        guard let ipPtr = tsnet_get_last_ipv6() else { return nil }
        let ipString = String(cString: ipPtr)
        free(ipPtr)
        return ipString.isEmpty ? nil : ipString
    }

    /// Get the last used hostname
    /// - Returns: Hostname string, or nil if not available
    func getLastHostname() -> String? {
        guard let hostnamePtr = tsnet_get_last_hostname() else { return nil }
        let hostnameString = String(cString: hostnamePtr)
        free(hostnamePtr)
        return hostnameString.isEmpty ? nil : hostnameString
    }

    /// Get the MagicDNS configuration
    /// - Returns: MagicDNS string, or nil if not available
    func getLastMagicDNS() -> String? {
        guard let dnsPtr = tsnet_get_last_magic_dns() else { return nil }
        let dnsString = String(cString: dnsPtr)
        free(dnsPtr)
        return dnsString.isEmpty ? nil : dnsString
    }

    /// Get all available Tailscale IP addresses
    /// - Returns: Comma-separated list of IP addresses, or nil if not available
    func getTailscaleIPs() -> String? {
        guard let ipsPtr = tsnet_get_tailscale_ips() else { return nil }
        let ipsString = String(cString: ipsPtr)
        free(ipsPtr)
        return ipsString.isEmpty ? nil : ipsString
    }
    
    // MARK: - Utility Functions
    
    /// Check if currently connected to Tailscale
    /// - Returns: true if connected and server is running, false otherwise
    func isConnected() -> Bool {
        let status = getConnectionStatus()
        let started = isStarted()
        let connected = (status == 1 && started)
        stateLock.lock()
        cachedIsConnected = connected
        stateLock.unlock()
        return connected
    }
    
    /// Get current configuration summary
    /// - Returns: Tuple containing current hostname and state directory
    func getCurrentConfig() -> (hostname: String?, stateDir: String?) {
        var hostname: String?
        var stateDir: String?
        
        if let hostnamePtr = tsnet_get_hostname() {
            hostname = String(cString: hostnamePtr)
            free(hostnamePtr)
        }
        
        if let stateDirPtr = tsnet_get_state_dir() {
            stateDir = String(cString: stateDirPtr)
            free(stateDirPtr)
        }
        
        return (hostname, stateDir)
    }
    
    /// Get detailed connection info for display
    /// - Returns: Formatted string with connection details, or nil if not connected
    func getConnectionInfo() -> String? {
        guard isConnected() else { return nil }
        
        var info: [String] = []
        
        if let hostname = getLastHostname() {
            info.append("Hostname: \(hostname)")
        }
        
        if let ipv4 = getLastIPv4() {
            info.append("IPv4: \(ipv4)")
        }
        
        if let ipv6 = getLastIPv6() {
            info.append("IPv6: \(ipv6)")
        }
        
        if let magicDNS = getLastMagicDNS() {
            info.append("MagicDNS: \(magicDNS)")
        }
        
        if let allIPs = getTailscaleIPs() {
            info.append("All IPs: \(allIPs)")
        }
        
        let forwards = getActiveForwards()
        if !forwards.isEmpty {
            let forwardInfo = forwards.map { "Forward: \($0.remoteAddr):\($0.remotePort) -> 127.0.0.1:\($0.localPort)" }
            info.append(contentsOf: forwardInfo)
        }
        
        return info.isEmpty ? nil : info.joined(separator: "\n")
    }
    
    /// Get the primary IP address (IPv4 preferred, fallback to IPv6)
    /// - Returns: Primary IP address string, or nil if not available
    func getPrimaryIP() -> String? {
        if let ipv4 = getLastIPv4(), !ipv4.isEmpty {
            return ipv4
        } else if let ipv6 = getLastIPv6(), !ipv6.isEmpty {
            return ipv6
        }
        return nil
    }
    
    // MARK: - Private Helper Functions
    
    /// Get the persistent state directory path for Tailscale data
    /// - Returns: Path to the persistent state directory in app's Library folder
    private func getPersistentStateDirectory() -> String {
        return OmniDeskSharedPaths.tailscaleStateDirectory
    }
    
    /// Ensure the state directory exists
    /// - Parameter path: Directory path to create
    /// - Returns: true if directory exists or was created successfully
    private func ensureDirectoryExists(_ path: String) -> Bool {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: nil)
            return true
        } catch {
            print("[TailscaleManager] Failed to create directory at \(path): \(error)")
            return false
        }
    }
    
    /// Setup persistent state directory with proper configuration
    /// - Returns: true if setup was successful, false otherwise
    func setupPersistentStateDirectory() -> Bool {
        let stateDir = getPersistentStateDirectory()
        
        // Ensure the directory exists
        guard ensureDirectoryExists(stateDir) else {
            return false
        }
        
        // Set the state directory in Tailscale
        return setStateDirectory(stateDir)
    }
    
    /// Get the current persistent state directory path
    /// - Returns: Path to the persistent state directory
    func getStateDirectoryPath() -> String {
        return getPersistentStateDirectory()
    }
    
    /// Clear all persistent state data
    /// - Returns: true if successful, false otherwise
    func clearPersistentState() -> Bool {
        let stateDir = getPersistentStateDirectory()
        
        do {
            // Remove the entire Tailscale directory
            if FileManager.default.fileExists(atPath: stateDir) {
                try FileManager.default.removeItem(atPath: stateDir)
                print("[TailscaleManager] Persistent state directory cleared: \(stateDir)")
            }
            return true
        } catch {
            print("[TailscaleManager] Failed to clear persistent state: \(error)")
            return false
        }
    }
    
    /// Check if persistent state exists
    /// - Returns: true if state directory exists and contains data
    func hasPersistentState() -> Bool {
        let stateDir = getPersistentStateDirectory()
        return FileManager.default.fileExists(atPath: stateDir)
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
        // deinit may run on any thread; hop to main before touching the timer.
        let timer = connectionTimer
        connectionTimer = nil
        if let timer = timer {
            if Thread.isMainThread {
                timer.invalidate()
            } else {
                DispatchQueue.main.async {
                    timer.invalidate()
                }
            }
        }
    }

    private func invalidateConnectionTimerOnMain() {
        if Thread.isMainThread {
            connectionTimer?.invalidate()
            connectionTimer = nil
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.connectionTimer?.invalidate()
                self?.connectionTimer = nil
            }
        }
    }

    // MARK: - OAuth Functions

    /// Set OAuth client credentials
    /// - Parameters:
    ///   - clientID: OAuth client ID from Tailscale admin console
    ///   - clientSecret: OAuth client secret
    /// - Returns: true if successful, false otherwise
    func setOAuthCredentials(clientID: String, clientSecret: String) -> Bool {
        return clientID.withCString { idPtr in
            return clientSecret.withCString { secretPtr in
                return oauth_set_credentials(
                    UnsafeMutablePointer(mutating: idPtr),
                    UnsafeMutablePointer(mutating: secretPtr)
                ) == 0
            }
        }
    }

    /// Validate OAuth credentials by attempting to get an access token
    func validateOAuthCredentials() {
        oauth_validate_credentials()
    }

    /// Check if OAuth credentials are configured
    /// - Returns: true if OAuth credentials are set
    func isOAuthCredentialsSet() -> Bool {
        return oauth_is_credentials_set() != 0
    }

    /// Get the configured OAuth client ID
    /// - Returns: Client ID string, or nil if not set
    func getOAuthClientID() -> String? {
        guard let clientIDPtr = oauth_get_client_id() else { return nil }
        let clientID = String(cString: clientIDPtr)
        free(clientIDPtr)
        return clientID.isEmpty ? nil : clientID
    }

    /// Clear OAuth credentials
    func clearOAuthCredentials() {
        oauth_clear_credentials()
    }

    /// Create an auth key using OAuth
    /// - Parameters:
    ///   - tags: Array of tags (e.g., ["tag:server", "tag:mobile"])
    ///   - reusable: Whether the key can be used multiple times
    ///   - ephemeral: Whether devices using this key are ephemeral
    ///   - preauthorized: Whether to skip device approval
    ///   - expirySeconds: Key expiry in seconds (0 for default, max 90 days)
    ///   - description: Optional description for the key
    /// - Returns: true if the request was initiated, false otherwise
    func createAuthKeyViaOAuth(tags: [String], reusable: Bool = true, ephemeral: Bool = false, preauthorized: Bool = true, expirySeconds: Int = 0, description: String = "") -> Bool {
        let tagsString = tags.joined(separator: ",")

        return tagsString.withCString { tagsPtr in
            return description.withCString { descPtr in
                return oauth_create_auth_key(
                    UnsafeMutablePointer(mutating: tagsPtr),
                    reusable ? 1 : 0,
                    ephemeral ? 1 : 0,
                    preauthorized ? 1 : 0,
                    Int32(expirySeconds),
                    UnsafeMutablePointer(mutating: descPtr)
                ) == 0
            }
        }
    }

    /// Get OAuth operation status
    /// - Returns: 0 = in progress, 1 = success, -1 = error
    func getOAuthStatus() -> Int32 {
        return oauth_get_status()
    }

    /// Get the last generated auth key via OAuth
    /// - Returns: Auth key string, or nil if not available
    func getOAuthLastAuthKey() -> String? {
        guard let keyPtr = oauth_get_last_auth_key() else { return nil }
        let key = String(cString: keyPtr)
        free(keyPtr)
        return key.isEmpty ? nil : key
    }

    /// Get the expiration time of the last generated auth key
    /// - Returns: Expiration time string, or nil if not available
    func getOAuthLastExpiresAt() -> String? {
        guard let expiresPtr = oauth_get_last_expires_at() else { return nil }
        let expires = String(cString: expiresPtr)
        free(expiresPtr)
        return expires.isEmpty ? nil : expires
    }

    /// Get the last OAuth error message
    /// - Returns: Error message string, or nil if no error
    func getOAuthLastError() -> String? {
        guard let errorPtr = oauth_get_last_error() else { return nil }
        let error = String(cString: errorPtr)
        free(errorPtr)
        return error.isEmpty ? nil : error
    }

    /// Reset OAuth status for a new operation
    func resetOAuthStatus() {
        oauth_reset_status()
    }
} 
