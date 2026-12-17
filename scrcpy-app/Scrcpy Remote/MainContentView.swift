//
//  MainContentView.swift
//  Scrcpy Remote
//
//  Single-page Ferry-inspired minimalist Devices view
//

import SwiftUI

struct MainContentView: View {
    @StateObject private var connectionManager = SessionConnectionManager.shared

    @AppStorage("ui.devices.layout") private var devicesLayout: String = "grid"
    @State private var isSettingsPresented = false
    @State private var isTailscaleSettingsPresented = false
    @State private var isSessionCreatePresented = false
    @State private var editingSession: ScrcpySession? = nil
    @State private var activeSSHSession: ScrcpySession? = nil
    @State private var activeWebSession: ScrcpySession? = nil
    @State private var savedSessions: [ScrcpySession] = []
    @State private var currentStatusMessage: String?
    @State private var isNavigationBarHidden: Bool = false
    @State private var userDismissedConnection: Bool = false
    @State private var refreshTrigger: UUID = UUID()
    @State private var refreshSpinAngle: Double = 0
    @State private var settingsGearAngle: Double = 0
    @EnvironmentObject var appSettings: AppSettings

    init(sessions: [ScrcpySession] = []) {
        self._savedSessions = State(initialValue: sessions)

        if #available(iOS 14.0, *) {
            let frostedAppearance = UINavigationBarAppearance()
            frostedAppearance.configureWithDefaultBackground()
            frostedAppearance.backgroundEffect = UIBlurEffect(style: .systemUltraThinMaterial)
            frostedAppearance.shadowColor = .clear

            let scrollEdgeAppearance = UINavigationBarAppearance()
            scrollEdgeAppearance.configureWithTransparentBackground()
            scrollEdgeAppearance.shadowColor = .clear

            UINavigationBar.appearance().standardAppearance = frostedAppearance
            UINavigationBar.appearance().compactAppearance = frostedAppearance
            UINavigationBar.appearance().scrollEdgeAppearance = scrollEdgeAppearance
        }
    }

    func reloadSessions() {
        savedSessions = SessionManager.shared.loadSessions().map {
            ScrcpySession(sessionModel: $0)
        }
        print("Reloaded sessions:", savedSessions.count)
    }

    /// 连接到指定会话
    private func connectToSession(_ session: ScrcpySession) {
        print("Connecting to session:", session.title)
        userDismissedConnection = false

        // SSH sessions use a native SwiftTerm fullscreen terminal instead of SDL
        if session.sessionModel.deviceType == .ssh {
            if connectionManager.connectionStatus.isActive || connectionManager.isConnecting {
                SessionConnectionManager.shared.disconnectCurrent()
            }
            activeSSHSession = session
            return
        }

        // Web sessions use the built-in multi-tab WKWebView browser (Tailscale SOCKS5 or WLAN)
        if session.sessionModel.deviceType == .web {
            if connectionManager.connectionStatus.isActive || connectionManager.isConnecting {
                SessionConnectionManager.shared.disconnectCurrent()
            }
            activeWebSession = session
            return
        }

        SessionConnectionManager.shared.connectToSession(
            session.sessionModel,
            statusCallback: { status, message, isConnecting in
                DispatchQueue.main.async {
                    self.currentStatusMessage = message
                }

                switch status {
                case ScrcpyStatusSDLWindowAppeared:
                    print("✅ Connected to session:", session.title)
                case ScrcpyStatusConnectingFailed:
                    print("❌ Failed to connect to session:", session.title)
                default:
                    print("🔄 Connection status update:", status.description)
                }
            },
            errorCallback: { title, message in
                print("❌ [MainContentView] Connection error: \(title) - \(message)")
            }
        )
    }

    /// 判断当前是否处于全屏远程会话中（用于暂停底层主窗口 SwiftUI 无限循环动画，降低 GPU 发热）
    private var isRemoteOverlayActive: Bool {
        activeSSHSession != nil ||
        activeWebSession != nil ||
        connectionManager.connectionStatus == ScrcpyStatusSDLWindowAppeared ||
        connectionManager.connectionStatus == ScrcpyStatusSDLWindowCreated
    }

    /// 判断是否应该显示连接状态视图
    private var shouldShowConnectionStatusView: Bool {
        guard !userDismissedConnection else {
            return false
        }

        return connectionManager.isConnecting ||
               (connectionManager.connectionStatus == ScrcpyStatusConnectingFailed &&
                (currentStatusMessage != nil || connectionManager.transientStatusMessage != nil)) ||
               (connectionManager.currentSession != nil &&
                connectionManager.connectionStatus != ScrcpyStatusDisconnected &&
                connectionManager.connectionStatus != ScrcpyStatusConnectingFailed &&
                connectionManager.connectionStatus.rawValue < ScrcpyStatusSDLWindowAppeared.rawValue)
    }

    /// Apple Liquid Glass 圆形按钮背景（兼容 iOS 15–26 / Xcode 16.4）
    @ViewBuilder
    private func liquidGlassCircle<Content: View>(
        tint: Color? = nil,
        size: CGFloat = 34,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)

            if let tint = tint {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.82), tint.opacity(0.56)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }

            // 顶部液态曲面反光
            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(tint == nil ? 0.36 : 0.42),
                            Color.white.opacity(0.06),
                            Color.clear,
                            Color.white.opacity(0.10)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            content()
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            // 液态玻璃对角折射高光描边
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(tint == nil ? 0.72 : 0.80),
                            Color.white.opacity(0.14),
                            Color.white.opacity(0.42)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1.0
                )
        )
        .shadow(color: (tint ?? Color.black).opacity(tint == nil ? 0.14 : 0.30), radius: 6, x: 0, y: 3)
    }

    private var mainContent: some View {
        SessionsView(
            savedSessions: $savedSessions,
            layoutMode: devicesLayout,
            refreshTrigger: refreshTrigger,
            onDeleteSession: { id in
                SessionManager.shared.deleteSession(id: id)
                reloadSessions()
            },
            onConnectSession: { session in
                connectToSession(session)
            },
            onEditSession: { session in
                editingSession = session
            },
            onDuplicateSession: { duplicatedSession in
                SessionManager.shared.saveSession(duplicatedSession.sessionModel)
                reloadSessions()
            },
            onOpenTailscaleSettings: {
                isTailscaleSettingsPresented = true
            },
            onCreateSession: {
                isSessionCreatePresented = true
            }
        )
        .navigationTitle(LocalizedStringKey("Devices"))
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button(action: {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.65)) {
                        settingsGearAngle += 60
                    }
                    isSettingsPresented = true
                }) {
                    liquidGlassCircle {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.accentColor)
                            .rotationEffect(.degrees(settingsGearAngle))
                    }
                }
                .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.90))
                .disabled(connectionManager.isConnecting)
                .accessibilityLabel(LocalizedStringKey("Settings"))
            }

            ToolbarItem(placement: .principal) {
                WorkspaceSwitcherButton(compact: false)
            }

            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(action: {
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.76)) {
                        devicesLayout = (devicesLayout == "grid") ? "list" : "grid"
                    }
                }) {
                    liquidGlassCircle {
                        Image(systemName: devicesLayout == "grid" ? "list.bullet" : "square.grid.2x2")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary.opacity(0.80))
                    }
                }
                .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.90))
                .disabled(connectionManager.isConnecting)

                Button(action: {
                    withAnimation(.spring(response: 0.55, dampingFraction: 0.72)) {
                        refreshSpinAngle += 360
                    }
                    refreshTrigger = UUID()
                }) {
                    liquidGlassCircle {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary.opacity(0.80))
                            .rotationEffect(.degrees(refreshSpinAngle))
                    }
                }
                .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.90))
                .disabled(connectionManager.isConnecting || savedSessions.isEmpty)

                Button(action: {
                    isSessionCreatePresented = true
                }) {
                    liquidGlassCircle(tint: .accentColor) {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                    }
                }
                .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.90))
                .disabled(connectionManager.isConnecting)
            }
        }
        .navigationBarHidden(isNavigationBarHidden)
        .environment(\.liquidGlassAnimationsPaused, isRemoteOverlayActive)
        .sheet(isPresented: $isSettingsPresented) {
            SettingsView()
                .environmentObject(appSettings)
        }
        .sheet(isPresented: $isTailscaleSettingsPresented, onDismiss: {
            Task { @MainActor in
                await UnifiedTailscaleStore.shared.refreshStatus(silent: true)
            }
            TailscaleManager.shared.autoConnectIfConfigured()
        }) {
            NavigationStack {
                UnifiedTailscaleView()
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(LocalizedStringKey("Done")) {
                                isTailscaleSettingsPresented = false
                            }
                        }
                    }
            }
        }
        .sheet(isPresented: $isSessionCreatePresented, onDismiss: {
            editingSession = nil
            reloadSessions()
        }) {
            SessionCreateView()
                .environmentObject(appSettings)
        }
        .sheet(item: $editingSession, onDismiss: {
            editingSession = nil
            reloadSessions()
        }) { item in
            SessionCreateView(sessionModel: item.sessionModel)
                .environmentObject(appSettings)
        }
        .fullScreenCover(item: $activeSSHSession, onDismiss: {
            activeSSHSession = nil
            reloadSessions()
        }) { item in
            SSHTerminalView(sessionModel: item.sessionModel)
        }
        .fullScreenCover(item: $activeWebSession, onDismiss: {
            activeWebSession = nil
            reloadSessions()
        }) { item in
            WebBrowserView(sessionModel: item.sessionModel)
        }
        .overlay(
            Group {
                if shouldShowConnectionStatusView {
                    ConnectionStatusView(
                        session: ScrcpySession(sessionModel: connectionManager.currentSession ?? connectionManager.connectingSession ?? ScrcpySessionModel()),
                        connectionStatus: connectionManager.connectionStatus,
                        statusMessage: currentStatusMessage ?? connectionManager.transientStatusMessage,
                        onCancel: {
                            userDismissedConnection = true
                            withAnimation(.easeInOut(duration: 0.25)) {
                                isNavigationBarHidden = false
                            }
                            currentStatusMessage = nil
                            SessionConnectionManager.shared.transientStatusMessage = nil
                            SessionConnectionManager.shared.disconnectCurrent()

                            if connectionManager.connectionStatus == ScrcpyStatusConnectingFailed {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                    SessionConnectionManager.shared.clearCurrentSession()
                                }
                            }
                        }
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    .animation(.spring(response: 0.34, dampingFraction: 0.84), value: shouldShowConnectionStatusView)
                }
            }
        )
        .onReceive(NotificationCenter.default.publisher(for: .startSchemeConnection)) { notification in
            guard let session = notification.userInfo?["session"] as? ScrcpySessionModel else {
                return
            }
            connectToSession(ScrcpySession(sessionModel: session))
        }
        .onAppear {
            if savedSessions.isEmpty {
                reloadSessions()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("ScrcpySessionStoreChanged"))) { _ in
            reloadSessions()
        }
        .onChange(of: connectionManager.isConnecting) { isConnecting in
            if isConnecting {
                isNavigationBarHidden = true
            }
            if !isConnecting && connectionManager.connectionStatus != ScrcpyStatusConnectingFailed {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    currentStatusMessage = nil
                }
            }
        }
        .onChange(of: connectionManager.connectionStatus) { newStatus in
            switch newStatus {
            case ScrcpyStatusSDLWindowAppeared:
                isNavigationBarHidden = false
                userDismissedConnection = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    currentStatusMessage = nil
                }
            case ScrcpyStatusConnected:
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    currentStatusMessage = nil
                }
            case ScrcpyStatusConnectingFailed:
                isNavigationBarHidden = true
            case ScrcpyStatusDisconnected:
                isNavigationBarHidden = connectionManager.isConnecting
                userDismissedConnection = false
                currentStatusMessage = nil
                WindowUtil.restoreMainAppWindowSystemChrome(allowWhileConnecting: connectionManager.isConnecting)
            default:
                break
            }
        }
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            NavigationStack {
                mainContent
            }
            .statusBar(hidden: false)
            .defersSystemGestures(on: [])
        } else {
            NavigationView {
                mainContent
            }
            .navigationViewStyle(.stack)
            .statusBar(hidden: false)
        }
    }
}

#Preview {
    MainContentView(sessions: [
        ScrcpySession(sessionModel: ScrcpySessionModel(host: "100.88.12.21", port: "5555", sessionName: "Pixel 8 Pro")),
        ScrcpySession(sessionModel: ScrcpySessionModel(host: "192.168.1.108", port: "5555", sessionName: "小米 14"))
    ])
    .environmentObject(AppSettings())
}
