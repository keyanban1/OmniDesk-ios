//
//  SessionsView.swift
//  Scrcpy Remote
//
//  Ferry-inspired Apple-native minimalist device list & grid
//

import SwiftUI

struct ScrcpySession: Codable, Identifiable {
    var id: UUID {
        sessionModel.id
    }
    var title: String {
        if !sessionModel.sessionName.isEmpty {
            return sessionModel.sessionName
        } else if sessionModel.deviceType == .web {
            if let url = sessionModel.webTargetURL {
                let hostPart = url.host ?? sessionModel.hostReal
                if let port = url.port, port != 80 && port != 443 {
                    return "\(hostPart):\(port)"
                }
                return hostPart
            }
            return sessionModel.hostReal
        } else {
            return "\(sessionModel.hostReal):\(sessionModel.port)"
        }
    }
    var imageName: String = ""
    var deviceType: String {
        sessionModel.deviceType.rawValue
    }

    var deviceBackgroundImageName: String {
        return "\(deviceType)-background"
    }

    var backgroundColor: LinearGradient {
        let accent: Color = {
            switch sessionModel.deviceType {
            case .adb: return .green
            case .rdp: return .indigo
            case .vnc: return .blue
            case .ssh: return .teal
            case .web: return .orange
            }
        }()
        return LinearGradient(
            gradient: Gradient(colors: [accent.opacity(0.85), accent.opacity(0.6)]),
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var backgroundImageOffset: CGFloat { 0 }

    var sessionModel: ScrcpySessionModel = ScrcpySessionModel()

    init() {}

    init(sessionModel: ScrcpySessionModel) {
        self.sessionModel = sessionModel
    }
}

private enum DeviceNetworkFilter: String, CaseIterable, Identifiable, Hashable {
    case tailscale = "Tailscale"
    case lan = "WLAN"

    var id: String { rawValue }
}

private enum DeviceProtocolFilter: String, CaseIterable, Identifiable, Hashable {
    case adb = "ADB"
    case vnc = "VNC"
    case rdp = "RDP"
    case ssh = "SSH"
    case web = "Web"

    var id: String { rawValue }

    var deviceType: SessionDeviceType {
        switch self {
        case .adb: return .adb
        case .vnc: return .vnc
        case .rdp: return .rdp
        case .ssh: return .ssh
        case .web: return .web
        }
    }

    var activeTint: Color {
        switch self {
        case .adb: return .green
        case .vnc: return .blue
        case .rdp: return .indigo
        case .ssh: return .teal
        case .web: return .orange
        }
    }
}

struct SessionsView: View {
    @Binding var savedSessions: [ScrcpySession]
    var layoutMode: String = "grid"
    var refreshTrigger: UUID = UUID()
    var onDeleteSession: ((UUID) -> Void)?
    var onConnectSession: ((ScrcpySession) -> Void)?
    var onEditSession: ((ScrcpySession) -> Void)?
    var onDuplicateSession: ((ScrcpySession) -> Void)?
    var onOpenTailscaleSettings: (() -> Void)?
    var onCreateSession: (() -> Void)?

    @EnvironmentObject var appSettings: AppSettings
    @ObservedObject private var tailscaleStore = UnifiedTailscaleStore.shared

    @State private var searchText: String = ""
    @State private var selectedNetworks: Set<DeviceNetworkFilter> = []
    @State private var selectedProtocols: Set<DeviceProtocolFilter> = []
    @FocusState private var isSearchFocused: Bool
    @State private var testingLatencySessionIds: Set<UUID> = []
    @State private var latencyTestTokens: [UUID: UUID] = [:]
    @State private var isBatchTesting: Bool = false
    @State private var latencyResults: [UUID: Double] = [:]
    @State private var latencyErrors: [UUID: String] = [:]
    @State private var isRefreshing: Bool = false
    @State private var showingDeleteAlert = false
    @State private var sessionToDelete: ScrcpySession? = nil
    @State private var showingCopyConfirmation = false
    @State private var copiedURLScheme = ""

    @State private var hasInitialized: Bool = false
    @State private var lastSessionsHash: Int = 0
    @State private var autoTestEnabled: Bool = true

    private var filteredSessions: [ScrcpySession] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return savedSessions.filter { session in
            if !selectedNetworks.isEmpty {
                let net: DeviceNetworkFilter = session.sessionModel.useTailscale ? .tailscale : .lan
                if !selectedNetworks.contains(net) { return false }
            }
            if !selectedProtocols.isEmpty {
                let matchedProtocol = selectedProtocols.contains { $0.deviceType == session.sessionModel.deviceType }
                if !matchedProtocol { return false }
            }
            if query.isEmpty { return true }
            return session.title.lowercased().contains(query)
                || session.sessionModel.hostReal.lowercased().contains(query)
                || session.sessionModel.port.lowercased().contains(query)
        }
    }

    private var tailscaleSessions: [ScrcpySession] {
        filteredSessions.filter { $0.sessionModel.useTailscale }
    }

    private var lanSessions: [ScrcpySession] {
        filteredSessions.filter { !$0.sessionModel.useTailscale }
    }

    private let gridColumns: [GridItem] = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ZStack {
            AppTheme.canvas.ignoresSafeArea()

            if savedSessions.isEmpty {
                VStack(spacing: 14) {
                    if tailscaleStore.isConnecting || tailscaleStore.needsLogin {
                        TailscaleStatusBanner(
                            subtitle: "正在建立加密隧道，上线后即可连接 Tailscale 设备",
                            onOpenTailscaleSettings: onOpenTailscaleSettings
                        )
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                    }
                    emptyStateView
                }
                .transition(.opacity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        if tailscaleStore.isConnecting || tailscaleStore.needsLogin {
                            TailscaleStatusBanner(
                                subtitle: "正在建立加密隧道，上线后即可连接 Tailscale 设备",
                                onOpenTailscaleSettings: onOpenTailscaleSettings
                            )
                        }

                        searchBarView
                        filterPillsView

                        if filteredSessions.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "magnifyingglass")
                                    .font(.title2)
                                    .foregroundStyle(.secondary)
                                Text("No matching devices")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 44)
                            .pveCard()
                        } else {
                            if !tailscaleSessions.isEmpty {
                                deviceGroupSection(titleKey: "Tailscale Network", sessions: tailscaleSessions)
                            }
                            if !lanSessions.isEmpty {
                                deviceGroupSection(titleKey: "LAN Devices", sessions: lanSessions)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                    .animation(.easeInOut(duration: 0.22), value: selectedNetworks)
                    .animation(.easeInOut(duration: 0.22), value: selectedProtocols)
                    .animation(.easeInOut(duration: 0.22), value: layoutMode)
                }
                .refreshable {
                    await performManualRefresh()
                }
            }
        }
        .onAppear {
            TailscaleManager.shared.refreshCachedStatusAsync()
            // Tailscale connects lazily on demand (when opening a Tailscale session,
            // tapping a Tailscale latency badge, pulling to refresh, or saving Tailscale settings)
            // so sitting idle on the Devices screen never boots Go tsnet/WireGuard goroutines.
            let currentSessionsHash = savedSessions.map { $0.id }.hashValue
            if shouldTriggerAutoTest(
                currentHash: currentSessionsHash,
                hasInitialized: hasInitialized,
                autoTestEnabled: autoTestEnabled
            ) {
                performAutoLatencyTest()
                hasInitialized = true
                lastSessionsHash = currentSessionsHash
            }
        }
        .onChange(of: refreshTrigger) { _ in
            TailscaleManager.shared.autoConnectIfConfigured(forceReconnect: !TailscaleManager.shared.uiIsConnected)
            Task {
                await performManualRefresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            TailscaleManager.shared.refreshCachedStatusAsync()
        }
        .alert(isPresented: $showingDeleteAlert) {
            Alert(
                title: Text("Delete Session"),
                message: Text("Are you sure you want to delete '\(sessionToDelete?.title ?? "")'?\n\nThis action cannot be undone."),
                primaryButton: .destructive(Text("Delete")) {
                    if let session = sessionToDelete {
                        savedSessions.removeAll { $0.id == session.id }
                        onDeleteSession?(session.id)
                        sessionToDelete = nil
                    }
                },
                secondaryButton: .cancel {
                    sessionToDelete = nil
                }
            )
        }
        .alert("URL Scheme Copied", isPresented: $showingCopyConfirmation) {
            Button("OK") { }
        } message: {
            Text("URL scheme has been copied to clipboard:\n\n\(copiedURLScheme)")
        }
    }

    // MARK: - Subviews (NodePilot Unified Style)

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 84, height: 84)
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

            Text("No Devices")
                .font(.title2.bold())

            Text("Tap + to add your first Android or VNC device.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            if let onCreateSession = onCreateSession {
                Button(action: onCreateSession) {
                    Label("Add Device", systemImage: "plus")
                        .font(.headline)
                        .frame(maxWidth: 240)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
        .padding()
    }

    private var searchBarView: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isSearchFocused ? Color.accentColor : .secondary)

            TextField("Search devices, IP or domain", text: $searchText)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .focused($isSearchFocused)

            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isSearchFocused ? Color.accentColor.opacity(0.55) : AppTheme.border, lineWidth: 1)
        )
    }

    private var filterPillsView: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(DeviceNetworkFilter.allCases) { net in
                    let isSelected = selectedNetworks.contains(net)
                    filterChip(title: net.rawValue, isSelected: isSelected, tint: .accentColor) {
                        if isSelected {
                            selectedNetworks.remove(net)
                        } else {
                            selectedNetworks.insert(net)
                        }
                    }
                }

                Divider()
                    .frame(height: 18)
                    .padding(.horizontal, 2)

                ForEach(DeviceProtocolFilter.allCases) { proto in
                    let isSelected = selectedProtocols.contains(proto)
                    filterChip(title: proto.rawValue, isSelected: isSelected, tint: proto.activeTint) {
                        if isSelected {
                            selectedProtocols.remove(proto)
                        } else {
                            selectedProtocols.insert(proto)
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func filterChip(title: String, isSelected: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(isSelected ? .white : .secondary)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(
                    isSelected ? tint : AppTheme.card,
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .stroke(isSelected ? Color.clear : AppTheme.border, lineWidth: 1)
                )
        }
    }

    @ViewBuilder
    private func deviceGroupSection(titleKey: String, sessions: [ScrcpySession]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(LocalizedStringKey(titleKey))
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(sessions.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 2)
            .padding(.top, 4)

            if layoutMode == "grid" {
                LazyVGrid(columns: gridColumns, spacing: 12) {
                    ForEach(sessions) { session in
                        deviceGridCard(for: session)
                    }
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                        deviceListRow(for: session)
                        if index < sessions.count - 1 {
                            Divider()
                                .padding(.leading, 66)
                        }
                    }
                }
                .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(AppTheme.border, lineWidth: 1)
                )
            }
        }
    }

    private func deviceDisplayMeta(for deviceType: SessionDeviceType) -> (icon: String, accent: Color, badge: String) {
        switch deviceType {
        case .adb: return ("iphone", .green, "ADB")
        case .rdp: return ("desktopcomputer", .indigo, "RDP")
        case .vnc: return ("desktopcomputer", .blue, "VNC")
        case .ssh: return ("terminal.fill", .teal, "SSH")
        case .web: return ("globe", .orange, "WEB")
        }
    }

    private func deviceGridCard(for session: ScrcpySession) -> some View {
        let meta = deviceDisplayMeta(for: session.sessionModel.deviceType)
        let accent = meta.accent
        let badgeLabel = meta.badge

        return ZStack(alignment: .topTrailing) {
            Button(action: {
                onConnectSession?(session)
            }) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top) {
                        LiquidGlassIconBadge(
                            systemName: meta.icon,
                            color: accent,
                            size: 42,
                            iconSize: 18,
                            cornerRadius: 12
                        )
                        Spacer()
                        Color.clear.frame(width: 28, height: 28)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)

                        Text("\(session.sessionModel.hostReal):\(session.sessionModel.port)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    Divider()

                    HStack {
                        compactLatencyBadge(for: session)
                        Spacer()
                        Text(badgeLabel)
                            .font(.caption2.weight(.bold))
                            .foregroundColor(accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.14))
                            .clipShape(Capsule())
                    }
                }
                .pveCard(padding: 14, cornerRadius: 18)
            }
            .buttonStyle(.plain)
            .contextMenu {
                sessionMenuItems(for: session)
            }

            sessionActionMenu(for: session)
                .padding(.top, 12)
                .padding(.trailing, 12)
        }
    }

    private func deviceListRow(for session: ScrcpySession) -> some View {
        let meta = deviceDisplayMeta(for: session.sessionModel.deviceType)
        let accent = meta.accent
        let badgeLabel = meta.badge

        return HStack(spacing: 12) {
            Button(action: {
                onConnectSession?(session)
            }) {
                HStack(spacing: 12) {
                    LiquidGlassIconBadge(
                        systemName: meta.icon,
                        color: accent,
                        size: 40,
                        iconSize: 17,
                        cornerRadius: 11
                    )

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(session.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1)

                            Text(badgeLabel)
                                .font(.caption2.weight(.bold))
                                .foregroundColor(accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(accent.opacity(0.14))
                                .clipShape(Capsule())
                        }

                        Text("\(session.sessionModel.hostReal):\(session.sessionModel.port)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.98))

            compactLatencyBadge(for: session)

            sessionActionMenu(for: session)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contextMenu {
            sessionMenuItems(for: session)
        }
    }

    private func sessionActionMenu(for session: ScrcpySession) -> some View {
        Menu {
            sessionMenuItems(for: session)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(AppTheme.cardElevated, in: Circle())
        }
    }

    @ViewBuilder
    private func sessionMenuItems(for session: ScrcpySession) -> some View {
        Button(action: {
            onConnectSession?(session)
        }) {
            Label("Connect Session", systemImage: "play.fill")
        }
        Button(action: {
            onEditSession?(session)
        }) {
            Label("Edit Session", systemImage: "pencil")
        }
        Button(action: {
            onDuplicateSession?(createDuplicateSession(from: session))
        }) {
            Label("Duplicate Session", systemImage: "doc.on.doc")
        }
        Button(action: {
            let urlScheme = "linkdesk://\(session.sessionModel.id.uuidString)"
            UIPasteboard.general.string = urlScheme
            copiedURLScheme = urlScheme
            showingCopyConfirmation = true
        }) {
            Label("Copy URL Scheme", systemImage: "link")
        }
        Divider()
        Button(role: .destructive, action: {
            sessionToDelete = session
            showingDeleteAlert = true
        }) {
            Label("Delete Session", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func compactLatencyBadge(for session: ScrcpySession) -> some View {
        HStack(spacing: 5) {
            if testingLatencySessionIds.contains(session.id) {
                ProgressView()
                    .scaleEffect(0.65)
                    .frame(width: 12, height: 12)
                Text("Testing...")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else if let latency = latencyResults[session.id] {
                LiquidGlassPulseBeacon(
                    color: latencyColor(for: latency),
                    isPulsing: false,
                    size: 6
                )
                Text("\(Int(latency)) ms")
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundColor(.secondary)
            } else if latencyErrors[session.id] != nil {
                Circle()
                    .fill(Color.orange)
                    .frame(width: 6, height: 6)
                Text("Offline")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else {
                Circle()
                    .fill(Color(.tertiaryLabel))
                    .frame(width: 6, height: 6)
                Text(session.sessionModel.useTailscale ? "Tailscale" : NSLocalizedString("Tap to test", comment: ""))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !testingLatencySessionIds.contains(session.id) else { return }
            testLatency(for: session)
        }
    }

    // MARK: - Duplicate Session (Deep Copy)

    private func createDuplicateSession(from originalSession: ScrcpySession) -> ScrcpySession {
        let newSessionModel: ScrcpySessionModel
        if let encoded = try? JSONEncoder().encode(originalSession.sessionModel),
           let decoded = try? JSONDecoder().decode(ScrcpySessionModel.self, from: encoded) {
            newSessionModel = decoded
        } else {
            let fallback = ScrcpySessionModel(
                host: originalSession.sessionModel.host,
                port: originalSession.sessionModel.port,
                sessionName: originalSession.sessionModel.sessionName
            )
            fallback.useTailscale = originalSession.sessionModel.useTailscale
            fallback.adbOptions = originalSession.sessionModel.adbOptions
            fallback.vncOptions = originalSession.sessionModel.vncOptions
            fallback.rdpOptions = originalSession.sessionModel.rdpOptions
            fallback.sshOptions = originalSession.sessionModel.sshOptions
            newSessionModel = fallback
        }
        newSessionModel.id = UUID()
        newSessionModel.deviceId = UUID()
        if originalSession.sessionModel.deviceType == .ssh {
            SSHKeyStore.shared.copyCredentials(from: originalSession.sessionModel.id, to: newSessionModel.id)
        }

        let baseName = !originalSession.sessionModel.sessionName.isEmpty
            ? originalSession.sessionModel.sessionName
            : "\(originalSession.sessionModel.hostReal):\(originalSession.sessionModel.port)"

        var nextNumber = 2
        for session in savedSessions {
            let compareBaseName = !session.sessionModel.sessionName.isEmpty
                ? session.sessionModel.sessionName
                : "\(session.sessionModel.hostReal):\(session.sessionModel.port)"
            if compareBaseName.hasPrefix(baseName),
               let numberSuffix = extractNumberSuffix(from: compareBaseName, withBase: baseName) {
                nextNumber = max(nextNumber, numberSuffix + 1)
            }
        }

        if extractNumberSuffix(from: baseName, withBase: baseName) != nil {
            let nameWithoutSuffix = removeNumberSuffix(from: baseName)
            newSessionModel.sessionName = "\(nameWithoutSuffix) \(nextNumber)"
        } else {
            newSessionModel.sessionName = "\(baseName) \(nextNumber)"
        }

        return ScrcpySession(sessionModel: newSessionModel)
    }

    private func extractNumberSuffix(from name: String, withBase baseName: String) -> Int? {
        if name.hasPrefix(baseName) {
            let remainder = String(name.dropFirst(baseName.count)).trimmingCharacters(in: .whitespaces)
            if let number = Int(remainder) {
                return number
            }
        }
        let components = name.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")
        if let lastComponent = components.last,
           let number = Int(lastComponent),
           components.count > 1 {
            return number
        }
        return nil
    }

    private func removeNumberSuffix(from name: String) -> String {
        let components = name.trimmingCharacters(in: .whitespaces).components(separatedBy: " ")
        if components.count > 1,
           let lastComponent = components.last,
           Int(lastComponent) != nil {
            return components.dropLast().joined(separator: " ")
        }
        return name
    }

    // MARK: - Latency Testing (Direct + ADB-over-Tailscale Proxy Safe)

    private func testSessionsSequentially(sessions: [ScrcpySession], index: Int = 0) {
        let directSessions = sessions.filter { !$0.sessionModel.useTailscale }
        guard !directSessions.isEmpty else {
            isBatchTesting = false
            return
        }

        isBatchTesting = true
        for session in directSessions {
            if !testingLatencySessionIds.contains(session.id) {
                testLatency(for: session)
            }
        }
        isBatchTesting = false
    }

    private func testLatency(for session: ScrcpySession) {
        guard !testingLatencySessionIds.contains(session.id) else { return }

        let token = UUID()
        latencyResults[session.id] = nil
        latencyErrors[session.id] = nil
        testingLatencySessionIds.insert(session.id)
        latencyTestTokens[session.id] = token

        // Safety watchdog ensures a latency badge can never spin forever even if a lower-level callback stalls
        let watchdogSeconds: TimeInterval = session.sessionModel.useTailscale ? 12.0 : 8.0
        DispatchQueue.main.asyncAfter(deadline: .now() + watchdogSeconds) {
            if self.latencyTestTokens[session.id] == token {
                self.finishLatencyTest(
                    for: session,
                    token: token,
                    latency: nil,
                    errorMessage: "Latency test timed out"
                )
            }
        }

        if session.sessionModel.useTailscale {
            guard TailscaleManager.shared.isConfigurationValid() else {
                finishLatencyTest(for: session, token: token, latency: nil, errorMessage: "Tailscale not configured")
                return
            }

            let isCurrentlyConnectedSession = SessionConnectionManager.shared.currentSession?.id == session.id &&
                SessionConnectionManager.shared.connectionStatus.isActive

            if !isCurrentlyConnectedSession && !TailscaleManager.shared.uiIsConnected {
                // Fail fast instead of waiting 30s when Tailscale is still connecting or offline
                TailscaleManager.shared.autoConnectIfConfigured()
                finishLatencyTest(for: session, token: token, latency: nil, errorMessage: "Tailscale not connected")
                return
            }

            Task {
                if isCurrentlyConnectedSession,
                   let activeHost = SessionConnectionManager.shared.actualHost,
                   let activePort = SessionConnectionManager.shared.actualPort {
                    let reusedInfo = NetworkConnectionInfo(
                        host: activeHost,
                        port: activePort,
                        isUsingTailscale: true,
                        originalHost: session.sessionModel.hostReal,
                        originalPort: session.sessionModel.port,
                        localForwardPort: Int(activePort)
                    )
                    await testLatencyWithConnectionInfo(for: session, token: token, connectionInfo: reusedInfo, shouldStopForward: false)
                    return
                }

                guard let connectionInfo = await SessionNetworking.shared.getConnectionInfo(for: session.sessionModel) else {
                    await MainActor.run {
                        let manager = TailscaleManager.shared
                        let errMsg: String
                        if !manager.isConfigurationValid() {
                            errMsg = "Tailscale configuration invalid"
                        } else if let lastError = manager.getLastError() {
                            errMsg = "Tailscale error: \(lastError)"
                        } else {
                            errMsg = "Failed to setup Tailscale connection"
                        }
                        finishLatencyTest(for: session, token: token, latency: nil, errorMessage: errMsg)
                    }
                    return
                }

                await testLatencyWithConnectionInfo(for: session, token: token, connectionInfo: connectionInfo, shouldStopForward: true)
            }
        } else {
            performLatencyTest(for: session, token: token, host: session.sessionModel.hostReal, port: session.sessionModel.port)
        }
    }

    @MainActor
    private func testLatencyWithConnectionInfo(
        for session: ScrcpySession,
        token: UUID,
        connectionInfo: NetworkConnectionInfo,
        shouldStopForward: Bool
    ) async {
        defer {
            if shouldStopForward {
                let sid = session.id
                DispatchQueue.global(qos: .utility).async {
                    _ = SessionNetworking.shared.stopForwarding(for: sid)
                }
            }
        }

        await withCheckedContinuation { continuation in
            performLatencyTest(
                for: session,
                token: token,
                host: connectionInfo.host,
                port: connectionInfo.port,
                useProxiedAddress: connectionInfo.isUsingTailscale
            ) {
                continuation.resume()
            }
        }
    }

    private func performLatencyTest(
        for session: ScrcpySession,
        token: UUID,
        host: String,
        port: String,
        useProxiedAddress: Bool = false,
        completion: (() -> Void)? = nil
    ) {
        switch session.sessionModel.deviceType {
        case .adb:
            // Lightweight TCP connect probe avoids spawning the persistent local adb server daemon
            // just to display LAN latency on the main Devices screen.
            let tester = TCPLatencyTester(host: host, port: port)
            tester.probeMode = .tcpConnect
            tester.connectionTimeout = 3.0
            tester.readTimeout = 3.0
            tester.testAverageLatency(withCount: 1) { latency, error in
                DispatchQueue.main.async {
                    self.handleLatencyTestResult(for: session, token: token, latency: latency, error: error)
                    completion?()
                }
            }

        case .vnc:
            let tester = TCPLatencyTester(host: host, port: port)
            tester.probeMode = .vnc
            tester.connectionTimeout = 3.0
            tester.readTimeout = 3.0
            tester.testAverageLatency(withCount: 1) { latency, error in
                DispatchQueue.main.async {
                    self.handleLatencyTestResult(for: session, token: token, latency: latency, error: error)
                    completion?()
                }
            }

        case .rdp:
            let tester = TCPLatencyTester(host: host, port: port)
            tester.probeMode = .rdp
            tester.connectionTimeout = 3.0
            tester.readTimeout = 3.0
            tester.testAverageLatency(withCount: 1) { latency, error in
                DispatchQueue.main.async {
                    self.handleLatencyTestResult(for: session, token: token, latency: latency, error: error)
                    completion?()
                }
            }

        case .ssh:
            let tester = TCPLatencyTester(host: host, port: port)
            tester.probeMode = .ssh
            tester.connectionTimeout = 3.0
            tester.readTimeout = 3.0
            tester.testAverageLatency(withCount: 1) { latency, error in
                DispatchQueue.main.async {
                    self.handleLatencyTestResult(for: session, token: token, latency: latency, error: error)
                    completion?()
                }
            }

        case .web:
            let tester = TCPLatencyTester(host: host, port: port)
            tester.probeMode = .tcpConnect
            tester.connectionTimeout = 3.0
            tester.readTimeout = 3.0
            tester.testAverageLatency(withCount: 1) { latency, error in
                DispatchQueue.main.async {
                    self.handleLatencyTestResult(for: session, token: token, latency: latency, error: error)
                    completion?()
                }
            }
        }
    }

    private func handleLatencyTestResult(for session: ScrcpySession, token: UUID, latency: NSNumber?, error: Error?) {
        finishLatencyTest(
            for: session,
            token: token,
            latency: latency?.doubleValue,
            errorMessage: error?.localizedDescription
        )
    }

    private func finishLatencyTest(for session: ScrcpySession, token: UUID, latency: Double?, errorMessage: String?) {
        guard latencyTestTokens[session.id] == token else { return }
        if let latency = latency {
            latencyResults[session.id] = latency
            latencyErrors[session.id] = nil
        } else {
            latencyResults[session.id] = nil
            latencyErrors[session.id] = errorMessage ?? "Offline"
        }
        testingLatencySessionIds.remove(session.id)
        latencyTestTokens.removeValue(forKey: session.id)
    }

    private func latencyColor(for latency: Double) -> Color {
        switch latency {
        case ..<60: return .green
        case 60..<150: return .orange
        default: return .red
        }
    }

    private func shouldTriggerAutoTest(currentHash: Int, hasInitialized: Bool, autoTestEnabled: Bool) -> Bool {
        guard autoTestEnabled, !savedSessions.isEmpty, testingLatencySessionIds.isEmpty else {
            return false
        }
        return !hasInitialized || currentHash != lastSessionsHash
    }

    private func performAutoLatencyTest() {
        latencyResults = [:]
        latencyErrors = [:]
        testSessionsSequentially(sessions: savedSessions)
    }

    @MainActor
    private func performManualRefresh() async {
        isRefreshing = true
        TailscaleManager.shared.autoConnectIfConfigured(forceReconnect: !TailscaleManager.shared.uiIsConnected)

        // Clear stale results only for sessions not already mid-test, then test direct LAN devices
        for session in savedSessions where !testingLatencySessionIds.contains(session.id) {
            latencyResults[session.id] = nil
            latencyErrors[session.id] = nil
        }

        testSessionsSequentially(sessions: savedSessions)

        // Wait bounded up to 6s so pull-to-refresh never hangs indefinitely
        let deadline = Date().addingTimeInterval(6.0)
        while (isBatchTesting || !testingLatencySessionIds.isEmpty) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        isRefreshing = false
    }

    func setAutoTestEnabled(_ enabled: Bool) {
        autoTestEnabled = enabled
    }

    func triggerLatencyTest() {
        guard autoTestEnabled && !savedSessions.isEmpty else { return }
        performAutoLatencyTest()
    }

    func clearLatencyResults() {
        latencyResults = [:]
        latencyErrors = [:]
        testingLatencySessionIds.removeAll()
        latencyTestTokens.removeAll()
    }
}

struct DotLoadingView: View {
    @State private var animationStep = 0
    let timer = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(Color.secondary)
                    .frame(width: 4, height: 4)
                    .opacity(self.animationStep == index ? 1 : 0.3)
            }
        }
        .onReceive(timer) { _ in
            self.animationStep = (self.animationStep + 1) % 3
        }
    }
}

struct SessionsView_Previews: PreviewProvider {
    @State static private var previewSessions = [
        ScrcpySession(sessionModel: ScrcpySessionModel(host: "100.88.12.21", port: "5555", sessionName: "Pixel 8 Pro")),
        ScrcpySession(sessionModel: ScrcpySessionModel(host: "192.168.1.108", port: "5555", sessionName: "小米 14"))
    ]

    static var previews: some View {
        SessionsView(
            savedSessions: $previewSessions,
            onDuplicateSession: { _ in }
        )
        .environmentObject(AppSettings())
    }
}
