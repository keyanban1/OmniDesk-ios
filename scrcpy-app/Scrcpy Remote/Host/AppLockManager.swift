//
//  AppLockManager.swift
//  OmniDesk
//
//  Biometric / passcode App Lock (Face ID / Touch ID + system passcode fallback)
//  and independent Background Privacy Blur Shield.
//

import LocalAuthentication
import SwiftUI

enum AppLockTimeout: Int, CaseIterable, Identifiable {
    case immediate = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .immediate: return "离开后立即锁定"
        case .oneMinute: return "1 分钟后锁定"
        case .fiveMinutes: return "5 分钟后锁定"
        case .fifteenMinutes: return "15 分钟后锁定"
        }
    }
}

@MainActor
final class AppLockManager: ObservableObject {
    static let shared = AppLockManager()

    private enum Keys {
        static let lockEnabled = "omnidesk.security.app_lock_enabled"
        static let lockTimeout = "omnidesk.security.app_lock_timeout"
        static let privacyBlur = "omnidesk.security.privacy_blur_enabled"
    }

    @Published var isLockEnabled: Bool
    @Published var lockTimeout: AppLockTimeout {
        didSet {
            UserDefaults.standard.set(lockTimeout.rawValue, forKey: Keys.lockTimeout)
        }
    }
    @Published var isPrivacyBlurEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isPrivacyBlurEnabled, forKey: Keys.privacyBlur)
        }
    }

    @Published var isLocked: Bool = false
    @Published var isPrivacyShieldVisible: Bool = false
    @Published var isAuthenticating: Bool = false
    @Published var lastAuthError: String? = nil

    private var backgroundedAt: Date? = nil
    private var didAuthenticateOnLaunch: Bool = false

    private init() {
        let ud = UserDefaults.standard
        let enabled = ud.bool(forKey: Keys.lockEnabled)
        self.isLockEnabled = enabled
        self.lockTimeout = AppLockTimeout(rawValue: ud.integer(forKey: Keys.lockTimeout)) ?? .oneMinute
        self.isPrivacyBlurEnabled = ud.bool(forKey: Keys.privacyBlur)
        self.isLocked = enabled
    }

    var biometryDisplayName: String {
        let ctx = LAContext()
        var err: NSError?
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        default: return "设备密码"
        }
    }

    var biometryIconName: String {
        let ctx = LAContext()
        var err: NSError?
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
        switch ctx.biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        default: return "lock.shield.fill"
        }
    }

    func handleInitialAppearance() {
        guard isLockEnabled, isLocked, !didAuthenticateOnLaunch else { return }
        didAuthenticateOnLaunch = true
        Task { await unlock() }
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .inactive:
            if isPrivacyBlurEnabled && !isAuthenticating {
                isPrivacyShieldVisible = true
            }
        case .background:
            backgroundedAt = Date()
            if isPrivacyBlurEnabled {
                isPrivacyShieldVisible = true
            }
            if isLockEnabled && lockTimeout == .immediate {
                isLocked = true
            }
        case .active:
            isPrivacyShieldVisible = false
            if isLockEnabled {
                if let bgAt = backgroundedAt {
                    let elapsed = Date().timeIntervalSince(bgAt)
                    backgroundedAt = nil
                    if elapsed >= TimeInterval(lockTimeout.rawValue) {
                        isLocked = true
                    }
                }
                if isLocked && !isAuthenticating {
                    Task { await unlock() }
                }
            } else {
                backgroundedAt = nil
            }
        @unknown default:
            break
        }
    }

    func setLockEnabled(_ desired: Bool) async -> Bool {
        let reason = desired ? "验证身份以开启 OmniDesk 应用安全锁" : "验证身份以关闭 OmniDesk 应用安全锁"
        let ok = await evaluateOwnerAuthentication(reason: reason)
        if ok {
            isLockEnabled = desired
            UserDefaults.standard.set(desired, forKey: Keys.lockEnabled)
            if !desired {
                isLocked = false
            }
            lastAuthError = nil
        }
        return ok
    }

    func unlock() async {
        guard isLocked, !isAuthenticating else { return }
        let ok = await evaluateOwnerAuthentication(reason: "解锁 OmniDesk 以访问服务器与密钥")
        if ok {
            withAnimation(.easeOut(duration: 0.2)) {
                isLocked = false
                lastAuthError = nil
            }
        }
    }

    /// Reusable owner authentication helper (Face ID / Touch ID with automatic system passcode fallback).
    /// Sets `isAuthenticating` so the global privacy blur shield will not flash over the system prompt.
    func authenticateOwner(reason: String) async -> (success: Bool, errorMessage: String?) {
        let context = LAContext()
        context.localizedFallbackTitle = "使用设备密码"
        var canError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &canError) else {
            let msg = canError?.localizedDescription ?? "此设备未设置面容、触控 ID 或设备密码"
            return (false, msg)
        }

        isAuthenticating = true
        defer { isAuthenticating = false }

        do {
            let success = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            if !success {
                return (false, "身份验证未通过，请重试")
            }
            return (true, nil)
        } catch let laError as LAError {
            switch laError.code {
            case .userCancel, .appCancel, .systemCancel:
                return (false, "已取消身份验证")
            default:
                return (false, laError.localizedDescription)
            }
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func evaluateOwnerAuthentication(reason: String) async -> Bool {
        let res = await authenticateOwner(reason: reason)
        if !res.success {
            lastAuthError = res.errorMessage
        }
        return res.success
    }
}

struct AppLockOverlayView: View {
    @ObservedObject var lockManager: AppLockManager

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            VStack(spacing: 18) {
                ZStack {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.mint.opacity(0.18))
                        .frame(width: 76, height: 76)
                    Image(systemName: lockManager.biometryIconName)
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundStyle(Color.mint)
                }

                VStack(spacing: 6) {
                    Text("OmniDesk 已锁定")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color.primary)
                    Text("请验证 \(lockManager.biometryDisplayName) 以继续访问")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                }

                if let err = lockManager.lastAuthError, !err.isEmpty {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }

                Button {
                    Task { await lockManager.unlock() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: lockManager.biometryIconName)
                        Text("点击解锁")
                            .fontWeight(.semibold)
                    }
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 12)
                    .background(Capsule().fill(Color.mint))
                }
                .disabled(lockManager.isAuthenticating)
                .padding(.top, 4)
            }
            .padding(28)
        }
    }
}

struct AppPrivacyShieldView: View {
    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            VStack(spacing: 10) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 38, weight: .semibold))
                    .foregroundStyle(Color.mint)
                Text("OmniDesk")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(Color.primary)
            }
        }
    }
}
