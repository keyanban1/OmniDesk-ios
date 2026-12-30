//
//  BackgroundKeepAliveManager.swift
//  OmniDesk
//
//  Manages:
//  1. AVAudioSession category (.playback + .mixWithOthers) for remote audio streams
//     and mirrors foreground/background state to the native C porting layer.
//  2. On-demand background transfer keep-alive for sideloaded ProxyWeb & VaultPilot
//     downloads/uploads (UIApplication.beginBackgroundTask + ultra-low-power silent
//     PCM loop ONLY while active transfers > 0, immediately released once idle).
//  3. Local completion notifications via UNUserNotificationCenter when a background
//     transfer completes or fails while the app is minimized.
//

import AVFoundation
import Combine
import Foundation
import UIKit
import UserNotifications

final class BackgroundKeepAliveManager: ObservableObject {
    static let shared = BackgroundKeepAliveManager()

    @Published private(set) var silentAudioActive = false
    @Published private(set) var activeTransferCount: Int = 0

    @Published var transferKeepAliveEnabled: Bool {
        didSet {
            UserDefaults.standard.set(transferKeepAliveEnabled, forKey: Keys.keepAliveEnabled)
            evaluateTransferKeepAliveOnMain()
        }
    }

    @Published var transferNotificationsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(transferNotificationsEnabled, forKey: Keys.notificationsEnabled)
            if transferNotificationsEnabled {
                requestNotificationPermissionIfNeeded()
            }
        }
    }

    @Published private(set) var externalStreamActive: Bool = false

    var hasActiveTransfers: Bool {
        activeTransferCount > 0 || externalStreamActive
    }

    private enum Keys {
        static let keepAliveEnabled = "omnidesk.transfer.bg_keepalive_enabled"
        static let notificationsEnabled = "omnidesk.transfer.bg_notifications_enabled"
    }

    private var appIsInBackground = false
    private var sessionActive = false
    private var audioSessionConfigured = false
    private var proxyActiveCount = 0
    private var vaultActiveCount = 0
    private var shellActiveCount = 0
    private var photoSyncActiveCount = 0

    private var silentPlayer: AVAudioPlayer?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var externalStreamTimer: Timer?
    private var externalStreamCheckTask: Task<Void, Never>?
    private var externalStreamActivatedAt: Date?
    private var externalStreamLastActivityAt: Date?
    private var externalStreamIdleTimeout: TimeInterval = 240
    private var externalStreamMaxDuration: TimeInterval = 6 * 3600
    private var hasRequestedNotificationAuth = false
    private var cancellables: Set<AnyCancellable> = []
    private var didSetup = false

    private init() {
        let ud = UserDefaults.standard
        self.transferKeepAliveEnabled = (ud.object(forKey: Keys.keepAliveEnabled) as? Bool) ?? true
        self.transferNotificationsEnabled = (ud.object(forKey: Keys.notificationsEnabled) as? Bool) ?? true
    }

    /// Wire up notification observers. Idempotent.
    func setup() {
        guard !didSetup else { return }
        didSetup = true

        let state = UIApplication.shared.applicationState
        appIsInBackground = (state == .background)
        SetApplicationBackgroundState(appIsInBackground)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.appIsInBackground = true
                SetApplicationBackgroundState(true)
                self.evaluateTransferKeepAliveOnMain()
            }
            .store(in: &cancellables)

        let foregroundNotifications: [Notification.Name] = [
            UIApplication.willEnterForegroundNotification,
            UIApplication.didBecomeActiveNotification
        ]
        for name in foregroundNotifications {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self = self else { return }
                    self.appIsInBackground = false
                    SetApplicationBackgroundState(false)
                    self.endBackgroundTaskIfNeeded()
                    self.evaluateTransferKeepAliveOnMain()
                }
                .store(in: &cancellables)
        }

        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                self?.handleAudioInterruption(note)
            }
            .store(in: &cancellables)
    }

    // MARK: - Transfer Keep-Alive Coordination (ProxyWeb + VaultPilot + ShellPilot SFTP)

    func updateTransferActivity(
        proxyCount: Int? = nil,
        vaultCount: Int? = nil,
        shellCount: Int? = nil,
        photoSyncCount: Int? = nil
    ) {
        let apply = {
            if let p = proxyCount { self.proxyActiveCount = max(0, p) }
            if let v = vaultCount { self.vaultActiveCount = max(0, v) }
            if let s = shellCount { self.shellActiveCount = max(0, s) }
            if let ph = photoSyncCount { self.photoSyncActiveCount = max(0, ph) }
            let total = self.proxyActiveCount + self.vaultActiveCount + self.shellActiveCount + self.photoSyncActiveCount
            if self.activeTransferCount != total {
                self.activeTransferCount = total
            }
            if total > 0 && self.transferNotificationsEnabled {
                self.requestNotificationPermissionIfNeeded()
            }
            self.evaluateTransferKeepAliveOnMain()
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// Posts a local system notification when a background download/upload finishes or fails.
    /// Suppressed automatically if the app is currently active in the foreground.
    func notifyTransferCompleted(title: String, body: String, isError: Bool = false) {
        let post = {
            guard self.transferNotificationsEnabled else { return }
            guard UIApplication.shared.applicationState != .active else { return }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.2, repeats: false)
            let req = UNNotificationRequest(
                identifier: "omnidesk.transfer.\(UUID().uuidString)",
                content: content,
                trigger: trigger
            )
            UNUserNotificationCenter.current().add(req) { err in
                if let err {
                    AppLogger.shared.warn("keepalive", "Failed to schedule local notification: \(err.localizedDescription)")
                }
            }
        }
        if Thread.isMainThread {
            post()
        } else {
            DispatchQueue.main.async(execute: post)
        }
    }

    func requestNotificationPermissionIfNeeded() {
        guard !hasRequestedNotificationAuth else { return }
        hasRequestedNotificationAuth = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, err in
            if let err {
                AppLogger.shared.warn("keepalive", "Notification auth error: \(err.localizedDescription)")
            } else {
                AppLogger.shared.info("keepalive", "Transfer notification permission granted=\(granted)")
            }
        }
    }

    private struct VaultStreamStatusResponse: Decodable, Sendable {
        let activeStreams: Int64
        let lastActivityAt: Int64
        let idleSeconds: Int64
    }

    /// Keeps the local Go HTTP server + Tailscale alive in the background while an external
    /// player (Infuse / VLC) streams decrypted media from 127.0.0.1.
    /// Polls `/_bridge/vault/stream-status` every `checkIntervalSeconds` (default 2 min):
    /// automatically renews while data is flowing and stops once idle for `idleTimeoutSeconds` (default 4 min).
    func activateExternalStreamKeepAlive(
        checkIntervalSeconds: TimeInterval = 120,
        idleTimeoutSeconds: TimeInterval = 240,
        maxDurationSeconds: TimeInterval = 6 * 3600
    ) {
        let apply = {
            let now = Date()
            let interval = max(30, checkIntervalSeconds)
            self.externalStreamActive = true
            self.externalStreamActivatedAt = now
            self.externalStreamLastActivityAt = now
            self.externalStreamIdleTimeout = max(interval, idleTimeoutSeconds)
            self.externalStreamMaxDuration = max(self.externalStreamIdleTimeout, maxDurationSeconds)

            self.externalStreamTimer?.invalidate()
            self.externalStreamCheckTask?.cancel()
            self.externalStreamCheckTask = nil

            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                self?.checkExternalStreamActivityOnMain()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.externalStreamTimer = timer

            self.evaluateTransferKeepAliveOnMain()
            AppLogger.shared.info(
                "keepalive",
                "External player stream keep-alive activated (poll=\(Int(interval))s, idleTimeout=\(Int(self.externalStreamIdleTimeout))s)"
            )
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func stopExternalStreamKeepAlive(reason: String = "manual") {
        let apply = {
            self.externalStreamTimer?.invalidate()
            self.externalStreamTimer = nil
            self.externalStreamCheckTask?.cancel()
            self.externalStreamCheckTask = nil
            self.externalStreamActivatedAt = nil
            self.externalStreamLastActivityAt = nil
            if self.externalStreamActive {
                self.externalStreamActive = false
                AppLogger.shared.info("keepalive", "External player stream keep-alive stopped (\(reason))")
                self.evaluateTransferKeepAliveOnMain()
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func checkExternalStreamActivityOnMain() {
        guard externalStreamActive else { return }

        let now = Date()
        if let activatedAt = externalStreamActivatedAt,
           now.timeIntervalSince(activatedAt) >= externalStreamMaxDuration {
            stopExternalStreamKeepAlive(reason: "max-duration")
            return
        }

        externalStreamCheckTask?.cancel()
        externalStreamCheckTask = Task { [weak self] in
            let status = await Self.fetchVaultStreamStatus()
            await MainActor.run {
                guard let self, !Task.isCancelled, self.externalStreamActive else { return }
                let checkNow = Date()
                if let status, status.lastActivityAt > 0 {
                    let serverActivity = Date(timeIntervalSince1970: TimeInterval(status.lastActivityAt))
                    if let current = self.externalStreamLastActivityAt {
                        if serverActivity > current {
                            self.externalStreamLastActivityAt = serverActivity
                        }
                    } else {
                        self.externalStreamLastActivityAt = serverActivity
                    }
                }

                let referenceDate = self.externalStreamLastActivityAt ?? self.externalStreamActivatedAt ?? checkNow
                let idle = checkNow.timeIntervalSince(referenceDate)
                // Allow a 5-second timer jitter tolerance so a 2-minute poll stops promptly at the 4-minute mark.
                if idle >= max(0, self.externalStreamIdleTimeout - 5) {
                    self.stopExternalStreamKeepAlive(reason: "idle-\(Int(idle))s")
                } else {
                    AppLogger.shared.info(
                        "keepalive",
                        "External stream active/grace (idle=\(Int(idle))s, activeStreams=\(status?.activeStreams ?? 0)); renewed"
                    )
                }
            }
        }
    }

    private static func fetchVaultStreamStatus() async -> VaultStreamStatusResponse? {
        guard BridgeClient.shared.isStarted,
              let url = URL(string: "\(BridgeClient.shared.baseURLString)/_bridge/vault/stream-status") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 5
        req.setValue(BridgeClient.shared.currentToken, forHTTPHeaderField: "X-Bridge-Token")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try JSONDecoder().decode(VaultStreamStatusResponse.self, from: data)
        } catch {
            return nil
        }
    }

    private func evaluateTransferKeepAliveOnMain() {
        let shouldKeepAlive = (transferKeepAliveEnabled && activeTransferCount > 0) || externalStreamActive

        if shouldKeepAlive {
            // Start silent playback proactively as soon as a transfer is active so iOS
            // already holds a valid mixed playback assertion before the user swipes home.
            startSilentKeepAliveIfNeeded()
            if appIsInBackground {
                beginBackgroundTaskIfNeeded()
            }
        } else {
            stopSilentKeepAliveIfNeeded()
            endBackgroundTaskIfNeeded()
            if !sessionActive {
                deactivateAudioSession()
            }
        }
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "OmniDeskTransferKeepAlive") { [weak self] in
            self?.endBackgroundTaskIfNeeded()
        }
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func startSilentKeepAliveIfNeeded() {
        guard !silentAudioActive else { return }
        configureAudioSessionForRemoteStream()
        do {
            let wavData = Self.makeSilentWAVData()
            let player = try AVAudioPlayer(data: wavData)
            player.numberOfLoops = -1
            player.volume = 0.0
            player.prepareToPlay()
            if player.play() {
                silentPlayer = player
                silentAudioActive = true
                AppLogger.shared.info("keepalive", "Background transfer keep-alive started (active=\(activeTransferCount))")
            }
        } catch {
            AppLogger.shared.warn("keepalive", "Failed to start silent keep-alive player: \(error.localizedDescription)")
        }
    }

    private func stopSilentKeepAliveIfNeeded() {
        guard silentAudioActive || silentPlayer != nil else { return }
        silentPlayer?.stop()
        silentPlayer = nil
        silentAudioActive = false
        AppLogger.shared.info("keepalive", "Background transfer keep-alive stopped (idle)")
    }

    private func handleAudioInterruption(_ note: Notification) {
        guard let info = note.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return
        }
        if type == .ended && ((transferKeepAliveEnabled && activeTransferCount > 0) || externalStreamActive) {
            audioSessionConfigured = false
            configureAudioSessionForRemoteStream()
            silentPlayer?.play()
        }
    }

    /// Generates a minimal 1-second 8kHz mono 16-bit PCM silence WAV in memory (~16 KB).
    private static func makeSilentWAVData() -> Data {
        let sampleRate: UInt32 = 8000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let chunkSize: UInt32 = 36 + dataSize
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)

        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(chunkSize)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }

    // MARK: - Remote Session Audio Lifecycle Hooks

    /// Configure AVAudioSession for genuine remote audio forwarding (.playback + .mixWithOthers)
    /// so ADB/RDP/VNC audio is not muted by SDL's default .ambient category.
    func sessionConnected() {
        sessionActive = true
        SetApplicationBackgroundState(appIsInBackground)
        configureAudioSessionForRemoteStream()
    }

    /// Release AVAudioSession when the remote session ends so other audio apps resume normally.
    func sessionDisconnected() {
        sessionActive = false
        SetApplicationBackgroundState(appIsInBackground)
        if !silentAudioActive {
            deactivateAudioSession()
        }
    }

    private func configureAudioSessionForRemoteStream() {
        guard !audioSessionConfigured else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            audioSessionConfigured = true
        } catch {
            print("⚠️ [BackgroundKeepAliveManager] Failed to configure AVAudioSession: \(error.localizedDescription)")
        }
    }

    private func deactivateAudioSession() {
        guard audioSessionConfigured else { return }
        audioSessionConfigured = false
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            print("⚠️ [BackgroundKeepAliveManager] Failed to deactivate AVAudioSession: \(error.localizedDescription)")
        }
    }
}
