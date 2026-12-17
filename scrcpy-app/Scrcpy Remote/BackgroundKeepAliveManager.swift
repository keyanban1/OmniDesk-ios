//
//  BackgroundKeepAliveManager.swift
//  LinkDesk
//
//  Manages AVAudioSession category (.playback + .mixWithOthers) for real
//  remote audio streams (ADB / RDP / VNC audio forwarding) and mirrors the
//  app foreground/background state to the native C porting layer so
//  VideoToolbox decoder suspension on backgrounding is handled gracefully.
//
//  App Store Guideline 2.5.4 compliance: no silent audio loop is played.
//

import AVFoundation
import Combine
import Foundation
import UIKit

final class BackgroundKeepAliveManager: ObservableObject {
    static let shared = BackgroundKeepAliveManager()

    /// Retained for API compatibility; always false since silent audio keep-alive is disabled for App Store compliance.
    @Published private(set) var silentAudioActive = false

    private var appIsInBackground = false
    private var sessionActive = false
    private var audioSessionConfigured = false
    private var cancellables: Set<AnyCancellable> = []
    private var didSetup = false

    private init() {}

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
                }
                .store(in: &cancellables)
        }
    }

    // MARK: - Session lifecycle hooks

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
        deactivateAudioSession()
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
