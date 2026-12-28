//
//  OmniDeskApp.swift
//  OmniDesk
//
//  Unified @main entry point hosting LinkDesk, NodePilot, and future workspaces
//  on top of a shared single-tsnet Go core.
//

import SwiftUI
import UIKit

final class AppOrientationDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask? = nil

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        return Self.orientationLock ?? .all
    }
}

@main
struct OmniDeskApp: App {
    @UIApplicationDelegateAdaptor(AppOrientationDelegate.self) private var orientationDelegate
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var workspaceManager = WorkspaceManager.shared
    @StateObject private var tailscaleStore = UnifiedTailscaleStore.shared
    @StateObject private var appSettings = AppSettings()
    @StateObject private var pveAppState = AppState()
    @StateObject private var proxyWebStore = ProxyWebStore.shared
    @StateObject private var dockerPilotStore = DockerPilotStore.shared
    @StateObject private var shellPilotStore = ShellPilotStore.shared
    @StateObject private var vaultPilotStore = VaultPilotStore.shared
    @StateObject private var unifiedLogStore = OmniDeskLogStore.shared
    @StateObject private var appLockManager = AppLockManager.shared
    @StateObject private var schemeManager = AppSchemeManagerV2.shared

    @AppStorage("app_appearance") private var appearanceRaw: String = AppAppearance.system.rawValue
    @State private var showLaunchSplash: Bool
    @State private var enteredBackgroundAt: Date?
    @State private var tailscaleWasActiveBeforeBackground: Bool = false

    private var preferredScheme: ColorScheme? {
        (AppAppearance(rawValue: appearanceRaw) ?? .system).colorScheme
    }

    init() {
        #if DEBUG
        DebugHarnessServer.shared.start()
        #endif
        BackgroundKeepAliveManager.shared.setup()
        OmniDeskCacheManager.cleanupStaleTempCachesOnLaunch()

        let skipSplash = UserDefaults.standard.bool(forKey: "omnidesk.host.skip_launch_splash")
        _showLaunchSplash = State(initialValue: !skipSplash)
    }

    var body: some Scene {
        WindowGroup {
            ZStack {
                WorkspaceContainerView()
                    .environmentObject(workspaceManager)
                    .environmentObject(tailscaleStore)
                    .environmentObject(appSettings)
                    .environmentObject(pveAppState)
                    .environmentObject(proxyWebStore)
                    .environmentObject(dockerPilotStore)
                    .environmentObject(shellPilotStore)
                    .environmentObject(vaultPilotStore)
                    .environmentObject(schemeManager)
                    .scaleEffect(showLaunchSplash ? 0.97 : 1.0)
                    .animation(.easeOut(duration: 0.36), value: showLaunchSplash)

                if showLaunchSplash {
                    OmniDeskLaunchSplashView {
                        showLaunchSplash = false
                    }
                    .ignoresSafeArea()
                    .zIndex(999)
                }

                if appLockManager.isPrivacyShieldVisible && !appLockManager.isLocked {
                    AppPrivacyShieldView()
                        .ignoresSafeArea()
                        .zIndex(1000)
                }

                if appLockManager.isLocked {
                    AppLockOverlayView(lockManager: appLockManager)
                        .ignoresSafeArea()
                        .zIndex(1001)
                }
            }
            .preferredColorScheme(preferredScheme)
            .task {
                // Start the unified Go loopback bridge once at launch so the shared
                // Tailscale center works immediately from any workspace.
                do {
                    try BridgeClient.shared.start()
                    await unifiedLogStore.syncGoLoggingConfig()
                } catch {
                    AppLogger.shared.error("host", "Unified Go bridge startup failed: \(error.localizedDescription)")
                }
                await tailscaleStore.bootstrapIfNeeded()
            }
            .onAppear {
                syncUnifiedAppearance()
                unifiedLogStore.syncOnLaunch()
                appLockManager.handleInitialAppearance()
            }
            .onChange(of: appearanceRaw) { newRaw in
                if let parsed = AppAppearance(rawValue: newRaw) {
                    OmniDeskThemeSync.apply(appAppearance: parsed, to: appSettings)
                }
            }
            .onChange(of: scenePhase) { newPhase in
                appLockManager.handleScenePhaseChange(newPhase)
                switch newPhase {
                case .background:
                    enteredBackgroundAt = Date()
                    tailscaleWasActiveBeforeBackground = tailscaleStore.isStarted || tailscaleStore.isRunning
                    if workspaceManager.isMounted(.nodePilot) {
                        pveAppState.handleDidEnterBackground()
                    }
                    if workspaceManager.isMounted(.dockerPilot) {
                        dockerPilotStore.handleDidEnterBackground()
                    }
                    if workspaceManager.isMounted(.shellPilot) {
                        shellPilotStore.handleDidEnterBackground()
                    }
                case .active:
                    syncUnifiedAppearance()
                    unifiedLogStore.syncOnForeground()
                    let bgAt = enteredBackgroundAt
                    let wasBg = (bgAt != nil)
                    let bgDuration = bgAt.map { Date().timeIntervalSince($0) } ?? 0
                    let wasTsActive = tailscaleWasActiveBeforeBackground
                    enteredBackgroundAt = nil
                    tailscaleWasActiveBeforeBackground = false

                    Task {
                        try? BridgeClient.shared.ensureRunning()
                        await unifiedLogStore.syncGoLoggingConfig()
                        await tailscaleStore.wakeOnForeground(
                            wasBackgrounded: wasBg,
                            backgroundDuration: bgDuration,
                            wasActiveBeforeBackground: wasTsActive
                        )
                        if workspaceManager.isMounted(.nodePilot) {
                            await pveAppState.handleForegroundResume()
                        }
                        if workspaceManager.isMounted(.proxyWeb) {
                            await proxyWebStore.handleForegroundResume()
                        }
                        if workspaceManager.isMounted(.dockerPilot) {
                            await dockerPilotStore.handleForegroundResume()
                        }
                        if workspaceManager.isMounted(.shellPilot) {
                            shellPilotStore.handleForegroundResume()
                        }
                        if workspaceManager.isMounted(.vaultPilot) {
                            await vaultPilotStore.handleForegroundResume()
                        }
                    }
                default:
                    break
                }
            }
            .onOpenURL { url in
                showLaunchSplash = false
                handleIncomingURL(url)
            }
            .sheet(isPresented: $workspaceManager.isGlobalSettingsPresented) {
                GlobalSettingsView()
                    .environmentObject(appSettings)
                    .environmentObject(pveAppState)
                    .preferredColorScheme(preferredScheme)
            }
            .sheet(isPresented: $workspaceManager.isUnifiedTailscalePresented) {
                NavigationStack {
                    UnifiedTailscaleView()
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                Button("关闭") {
                                    workspaceManager.isUnifiedTailscalePresented = false
                                }
                            }
                        }
                }
                .preferredColorScheme(preferredScheme)
            }
            .sheet(isPresented: $workspaceManager.isUnifiedLogsPresented) {
                NavigationStack {
                    UnifiedLogsView(showsCloseButton: true)
                }
                .preferredColorScheme(preferredScheme)
            }
            .alert(
                "URL Scheme Connection",
                isPresented: $schemeManager.shouldShowConnectionAlert
            ) {
                Button("OK") {
                    schemeManager.shouldShowConnectionAlert = false
                }
            } message: {
                Text(schemeManager.connectionMessage)
            }
        }
    }

    private func syncUnifiedAppearance() {
        if let parsed = AppAppearance(rawValue: appearanceRaw) {
            OmniDeskThemeSync.apply(appAppearance: parsed, to: appSettings)
        } else {
            appSettings.applyTheme()
        }
    }

    private func handleIncomingURL(_ url: URL) {
        print("📱 [OmniDesk] Received URL: \(url)")
        if url.scheme?.lowercased() == "omnidesk",
           url.host?.lowercased() == "workspace" {
            let target = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if let wsID = WorkspaceID(rawValue: target) {
                workspaceManager.switchTo(wsID)
                return
            }
        }

        // Default to LinkDesk URL scheme handler (linkdesk:// or omnidesk://connect...)
        workspaceManager.switchTo(.linkDesk)
        _ = schemeManager.handleURL(url)
    }
}

// MARK: - Lazy-Mounted Keep-Alive Workspace Container

private struct WorkspaceContainerView: View {
    @EnvironmentObject var workspaceManager: WorkspaceManager

    var body: some View {
        ZStack {
            ForEach(workspaceManager.workspaces) { descriptor in
                if workspaceManager.isMounted(descriptor.id) {
                    let isActive = workspaceManager.activeWorkspace == descriptor.id
                    descriptor.makeRootView()
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                        .zIndex(isActive ? 1 : 0)
                }
            }
        }
    }
}

// MARK: - OmniDesk Launch Splash View

private struct OmniDeskLaunchSplashView: View {
    @Environment(\.colorScheme) private var colorScheme
    let onFinish: () -> Void

    @State private var auraExpanded = false
    @State private var emblemVisible = false
    @State private var titleVisible = false
    @State private var barProgress: CGFloat = 0.0
    @State private var dismissing = false

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        ZStack {
            (isDark
             ? Color(red: 0.04, green: 0.05, blue: 0.09)
             : Color(red: 0.96, green: 0.97, blue: 1.0))
                .ignoresSafeArea()

            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 0.22, green: 0.74, blue: 0.97).opacity(isDark ? 0.34 : 0.25),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: 10,
                            endRadius: 190
                        )
                    )
                    .frame(width: 360, height: 360)
                    .offset(x: auraExpanded ? -44 : -10, y: auraExpanded ? -72 : -20)

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 0.45, green: 0.36, blue: 0.98).opacity(isDark ? 0.32 : 0.22),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: 10,
                            endRadius: 200
                        )
                    )
                    .frame(width: 380, height: 380)
                    .offset(x: auraExpanded ? 52 : 12, y: auraExpanded ? 46 : 12)
            }
            .scaleEffect(auraExpanded ? 1.06 : 0.74)
            .opacity(auraExpanded ? 1.0 : 0.0)

            VStack(spacing: 22) {
                ZStack {
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.08, green: 0.62, blue: 0.98),
                                    Color(red: 0.30, green: 0.34, blue: 0.94),
                                    Color(red: 0.52, green: 0.24, blue: 0.92)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 92, height: 92)
                        .overlay(
                            RoundedRectangle(cornerRadius: 26, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.65), lineWidth: 1.2)
                        )
                        .shadow(color: Color(red: 0.24, green: 0.45, blue: 0.98).opacity(isDark ? 0.48 : 0.30), radius: 20, x: 0, y: 10)

                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 40, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .scaleEffect(emblemVisible ? 1.0 : 0.72)
                .opacity(emblemVisible ? 1.0 : 0.0)

                VStack(spacing: 7) {
                    Text("OmniDesk")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .tracking(titleVisible ? 1.0 : 4.5)
                        .foregroundStyle(
                            LinearGradient(
                                colors: isDark
                                    ? [Color.white, Color(red: 0.78, green: 0.90, blue: 1.0)]
                                    : [Color(red: 0.08, green: 0.12, blue: 0.24), Color(red: 0.22, green: 0.36, blue: 0.78)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )

                    Text("LinkDesk · NodePilot · ProxyWeb · DockerPilot · ShellPilot · VaultPilot")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundColor(isDark ? Color.white.opacity(0.58) : Color.black.opacity(0.48))
                }
                .offset(y: titleVisible ? 0 : 10)
                .opacity(titleVisible ? 1.0 : 0.0)

                Capsule()
                    .fill(isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08))
                    .frame(width: 90, height: 3.5)
                    .overlay(
                        GeometryReader { geo in
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 0.24, green: 0.78, blue: 1.0),
                                            Color(red: 0.48, green: 0.38, blue: 0.98)
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    )
                                )
                                .frame(width: max(12, geo.size.width * barProgress))
                        }
                    )
                    .clipShape(Capsule())
                    .opacity(titleVisible ? 1.0 : 0.0)
            }
        }
        .scaleEffect(dismissing ? 1.06 : 1.0)
        .opacity(dismissing ? 0.0 : 1.0)
        .onAppear {
            withAnimation(.easeOut(duration: 0.50)) {
                auraExpanded = true
            }
            withAnimation(.spring(response: 0.48, dampingFraction: 0.74)) {
                emblemVisible = true
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.80)) {
                    titleVisible = true
                }
                withAnimation(.easeInOut(duration: 0.55)) {
                    barProgress = 1.0
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.78) {
                withAnimation(.easeInOut(duration: 0.26)) {
                    dismissing = true
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.06) {
                onFinish()
            }
        }
    }
}
