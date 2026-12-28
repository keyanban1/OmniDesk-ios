//
//  MainContentView.swift
//  Scrcpy Remote / OmniDesk
//
//  NodePilot-styled multi-tab root for LinkDesk workspace:
//  - Top-left: OmniDesk WorkspaceSwitcherButton
//  - Bottom TabBar: Devices + Settings (matching NodePilot's TabView structure)
//

import SwiftUI

struct MainContentView: View {
    @StateObject private var connectionManager = SessionConnectionManager.shared

    @AppStorage("ui.devices.layout") private var devicesLayout: String = "grid"
    @State private var selectedTab: Int = 0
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
    @EnvironmentObject var appSettings: AppSettings

    init(sessions: [ScrcpySession] = []) {
        self._savedSessions = State(initialValue: sessions)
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
            statusCallback: { status, message, _ in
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

    /// 判断当前是否处于全屏远程会话中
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

    private var devicesTabContent: some View {
        NavigationStack {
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
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                devicesLayout = (devicesLayout == "grid") ? "list" : "grid"
                            }
                        } label: {
                            Image(systemName: devicesLayout == "grid" ? "list.bullet" : "square.grid.2x2")
                                .font(.subheadline.weight(.semibold))
                        }
                        .disabled(connectionManager.isConnecting)

                        Button {
                            withAnimation(.spring(response: 0.55, dampingFraction: 0.72)) {
                                refreshSpinAngle += 360
                            }
                            refreshTrigger = UUID()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .rotationEffect(.degrees(refreshSpinAngle))
                        }
                        .disabled(connectionManager.isConnecting || savedSessions.isEmpty)

                        Button {
                            isSessionCreatePresented = true
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .font(.title3)
                        }
                        .disabled(connectionManager.isConnecting)
                    }
                }
            }
            .navigationBarHidden(isNavigationBarHidden)
        }
    }

    var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                devicesTabContent
                    .tabItem {
                        Label(LocalizedStringKey("Devices"), systemImage: "desktopcomputer")
                    }
                    .tag(0)

                SettingsView(isEmbeddedInTab: true)
                    .environmentObject(appSettings)
                    .tabItem {
                        Label(LocalizedStringKey("Settings"), systemImage: "gearshape.fill")
                    }
                    .tag(1)
            }
            .environment(\.liquidGlassAnimationsPaused, isRemoteOverlayActive)
            .statusBar(hidden: false)
            .defersSystemGestures(on: [])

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
                .zIndex(50)
            }
        }
        .sheet(isPresented: $isTailscaleSettingsPresented, onDismiss: {
            Task { @MainActor in
                await UnifiedTailscaleStore.shared.refreshStatus(silent: true)
            }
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
        .onReceive(NotificationCenter.default.publisher(for: .startSchemeConnection)) { notification in
            let session = AppSchemeManagerV2.shared.consumePendingSchemeSession()
                ?? (notification.userInfo?["session"] as? ScrcpySessionModel)
            guard let session else {
                return
            }
            selectedTab = 0
            connectToSession(ScrcpySession(sessionModel: session))
        }
        .onAppear {
            if savedSessions.isEmpty {
                reloadSessions()
            }
            if let pending = AppSchemeManagerV2.shared.consumePendingSchemeSession() {
                selectedTab = 0
                connectToSession(ScrcpySession(sessionModel: pending))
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
}

#Preview {
    MainContentView(sessions: [
        ScrcpySession(sessionModel: ScrcpySessionModel(host: "100.88.12.21", port: "5555", sessionName: "Pixel 8 Pro")),
        ScrcpySession(sessionModel: ScrcpySessionModel(host: "192.168.1.108", port: "5555", sessionName: "小米 14"))
    ])
    .environmentObject(AppSettings())
}
