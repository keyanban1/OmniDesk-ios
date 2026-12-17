//
//  SettingView.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/8/24.
//

import SwiftUI
import UniformTypeIdentifiers
import SafariServices

enum Appearance: String, Codable, CaseIterable, Identifiable {
    case system = "System"
    case dark = "Dark"
    case light = "Light"

    var id: String { self.rawValue }
}

enum VNCDisplayMode: String, Codable, CaseIterable, Identifiable {
    case fill = "fill"
    case fit = "fit"

    var id: String { self.rawValue }

    var localizedTitle: LocalizedStringKey {
        switch self {
        case .fill: return LocalizedStringKey("VNC Display Fill")
        case .fit: return LocalizedStringKey("VNC Display Fit")
        }
    }
}

enum DesktopPointerMode: String, Codable, CaseIterable, Identifiable {
    case responsive = "responsive"
    case linear = "linear"
    case precision = "precision"

    var id: String { self.rawValue }

    var localizedTitle: LocalizedStringKey {
        switch self {
        case .responsive: return LocalizedStringKey("Pointer Mode Responsive")
        case .linear: return LocalizedStringKey("Pointer Mode Linear")
        case .precision: return LocalizedStringKey("Pointer Mode Precision")
        }
    }

    var localizedHint: LocalizedStringKey {
        switch self {
        case .responsive: return LocalizedStringKey("Pointer Mode Responsive Hint")
        case .linear: return LocalizedStringKey("Pointer Mode Linear Hint")
        case .precision: return LocalizedStringKey("Pointer Mode Precision Hint")
        }
    }
}

enum BackgroundActiveDuration: String, Codable, CaseIterable, Identifiable {
    case oneMinute = "1 minute"
    case fiveMinutes = "5 minutes"
    case tenMinutes = "10 minutes"
    case thirtyMinutes = "30 minutes"
    case oneHour = "1 hour"
    case always = "Always"

    var id: String { self.rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .oneMinute: return 60
        case .fiveMinutes: return 300
        case .tenMinutes: return 600
        case .thirtyMinutes: return 1800
        case .oneHour: return 3600
        case .always: return nil
        }
    }
}

class AppSettings: ObservableObject {
    @AppStorage("settings.appearance")
    var apperance: Appearance = .system {
        didSet {
            print("Current apperance:", apperance)
            OmniDeskThemeSync.syncFromLinkDesk(apperance)
            applyTheme()
        }
    }
    
    @AppStorage("settings.background_active_duration")
    var backgroundActiveDuration: BackgroundActiveDuration = .fiveMinutes
    
    // Logging related settings
    @AppStorage("settings.logging.enabled")
    var loggingEnabled: Bool = false {
        didSet {
            // Only call AppLogManager when the value actually changes
            if loggingEnabled != AppLogManager.shared.isLoggingEnabled {
                AppLogManager.shared.toggleLogging(loggingEnabled)
            }
        }
    }

    init() {
        applyTheme()

        // Initialize logging settings, sync state without triggering didSet
        let savedLoggingEnabled = UserDefaults.standard.bool(forKey: "settings.logging.enabled")
        AppLogManager.shared.isLoggingEnabled = savedLoggingEnabled

        // Listen for system appearance change notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppearanceChange),
            name: NSNotification.Name("UITraitCollectionDidChangeNotification"),
            object: nil
        )
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    @objc private func handleAppearanceChange() {
        // When system appearance changes, apply the theme if user has set it to system mode
        if apperance == .system {
            applyTheme()
        }
    }
    
    var apperanceMode: ColorScheme {
        switch apperance {
        case .dark:
            return .dark
        case .light:
            return .light
        case .system:
            var window: UIWindow?

            // First try iOS 14+ method to get the window
            if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                window = windowScene.windows.first
            }

            // If the above method is not available (iOS 13), try the old method
            if window == nil {
                window = UIApplication.shared.windows.first
            }

            if let window = window {
                return window.traitCollection.userInterfaceStyle == .dark ? .dark : .light
            }

            return .dark // Return dark as fallback only
        }
    }
    
    func applyTheme() {
        var window: UIWindow?

        // First try iOS 14+ method to get the window
        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            window = windowScene.windows.first
        }

        // If the above method is not available (iOS 13), try the old method
        if window == nil {
            window = UIApplication.shared.windows.first
        }
        
        guard let window = window else {
            return
        }

        switch apperance {
        case .system:
            window.overrideUserInterfaceStyle = .unspecified
        case .light:
            window.overrideUserInterfaceStyle = .light
        case .dark:
            window.overrideUserInterfaceStyle = .dark
        }
    }
    
    @AppStorage("settings.socks_proxy.enable")
    var enableSocksProxy: Bool = false
    
    @AppStorage("settings.socks_proxy.address")
    var socksProxyAddress: String = ""
    
    @AppStorage("settings.socks_proxy.port")
    var socksProxyPort: String = ""
    
    @AppStorage("settings.socks_proxy.auth.enable")
    var enableSocksAuth: Bool = false
    
    @AppStorage("settings.socks_proxy.auth.username")
    var socksAuthUsername: String = ""
    
    @AppStorage("settings.socks_proxy.auth.password")
    var socksAuthPassword: String = ""
    
    @AppStorage("settings.tailscale.hostname")
    var tailscaleHostname: String = "LinkDesk_iOS"

    @AppStorage("settings.tailscale.auth_key")
    var tailscaleAuthKey: String = ""

    // OAuth settings for generating auth keys
    @AppStorage("settings.tailscale.oauth_client_id")
    var tailscaleOAuthClientID: String = ""

    @AppStorage("settings.tailscale.oauth_client_secret")
    var tailscaleOAuthClientSecret: String = ""

    @AppStorage("settings.tailscale.oauth_tag")
    var tailscaleOAuthTag: String = "tag:scrcpy-remote"

    // Track if auth key was generated via OAuth (for display purposes)
    @AppStorage("settings.tailscale.auth_key_generated_via_oauth")
    var tailscaleAuthKeyGeneratedViaOAuth: Bool = false

    @AppStorage("settings.tailscale.auth_key_expires_at")
    var tailscaleAuthKeyExpiresAt: String = ""
    
    // Auto reconnect setting
    @AppStorage("settings.auto_reconnect.enabled")
    var autoReconnectEnabled: Bool = false

    // Global clipboard auto-sync setting
    @AppStorage("settings.clipboard_sync.enabled")
    var clipboardSyncEnabled: Bool = true

    // VNC display scaling mode: "fill" (Aspect Fill, larger & easier to operate) or "fit" (Aspect Fit, full desktop)
    @AppStorage("settings.vnc.display_mode")
    var vncDisplayMode: VNCDisplayMode = .fill

    // VNC/RDP desktop trackpad pointer acceleration mode ("responsive" | "linear" | "precision")
    @AppStorage("settings.vnc.pointer_mode")
    var vncPointerMode: DesktopPointerMode = .responsive

    // VNC double-tap-and-hold text selection interval in seconds (0.12s ~ 0.60s, default 0.28s)
    @AppStorage("settings.vnc.double_tap_interval")
    var vncDoubleTapInterval: Double = 0.28

    // Floating overlay opacities (15% ~ 100%)
    @AppStorage("settings.overlay.stats_opacity")
    var overlayStatsOpacity: Double = 0.88

    @AppStorage("settings.overlay.toolbar_opacity")
    var overlayToolbarOpacity: Double = 0.85

    @AppStorage("settings.overlay.scroll_strip_opacity")
    var overlayScrollStripOpacity: Double = 0.78

    // New: ADB pairing history
    @AppStorage("settings.adb_pairing_history")
    var adbPairingHistory: String = ""

    // Pairing history item structure
    struct PairingHistoryItem: Codable, Identifiable {
        let id = UUID()
        let hostPort: String
        let timestamp: Date
        
        init(hostPort: String, timestamp: Date = Date()) {
            self.hostPort = hostPort
            self.timestamp = timestamp
        }
    }
    
    // Get pairing history array
    var pairingHistoryArray: [PairingHistoryItem] {
        if adbPairingHistory.isEmpty {
            return []
        }

        do {
            let data = Data(adbPairingHistory.utf8)
            let items = try JSONDecoder().decode([PairingHistoryItem].self, from: data)
            return items
        } catch {
            // If parsing fails, try to support old format (plain string array)
            let oldFormat = adbPairingHistory.components(separatedBy: ",").filter { !$0.isEmpty }
            return oldFormat.map { PairingHistoryItem(hostPort: $0) }
        }
    }

    // Add pairing history
    func addPairingHistory(_ hostPort: String) {
        var history = pairingHistoryArray
        // Remove existing same record
        history.removeAll { $0.hostPort == hostPort }
        // Add to the beginning
        history.insert(PairingHistoryItem(hostPort: hostPort), at: 0)
        // Limit history to 10 items
        if history.count > 10 {
            history = Array(history.prefix(10))
        }

        // Save as JSON format
        do {
            let data = try JSONEncoder().encode(history)
            adbPairingHistory = String(data: data, encoding: .utf8) ?? ""
        } catch {
            print("Failed to encode pairing history: \(error)")
        }
    }

    // Clear pairing history
    func clearPairingHistory() {
        adbPairingHistory = ""
    }
}

struct SettingsView: View {
    var isEmbeddedInTab: Bool = false

    @State private var showingClearAllLogsAlert = false
    @State private var showingPrivacySafari = false
    @State private var tailscaleConnected: Bool = TailscaleManager.shared.uiIsConnected
    @EnvironmentObject var appSettings: AppSettings
    @StateObject private var logManager = AppLogManager.shared
    @ObservedObject private var sshExtraKeyStore = SSHExtraKeyStore.shared
    @Environment(\.presentationMode) var presentationMode

    // Check if there are any ADB type sessions
    private var hasADBSessions: Bool {
        let sessions = SessionManager.shared.loadSessions()
        return sessions.contains { $0.deviceType == .adb }
    }
    
    private func iconBadge(_ systemName: String, color: Color) -> some View {
        LiquidGlassIconBadge(
            systemName: systemName,
            color: color,
            size: 30,
            iconSize: 13.5,
            cornerRadius: 8.5
        )
    }

    private func opacitySliderRow(
        icon: String,
        color: Color,
        titleKey: LocalizedStringKey,
        value: Binding<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                iconBadge(icon, color: color)
                Text(titleKey)
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%")
                    .font(.system(size: 13.5, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundColor(color)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(color.opacity(0.14))
                    )
            }

            HStack(spacing: 10) {
                Text("15%")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
                Slider(value: value, in: 0.15...1.0, step: 0.05)
                    .tint(color)
                Text("100%")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    var body: some View {
        NavigationStack {
            List {
                Section(header: Text("General")) {
                    NavigationLink(destination: AppearanceSettingsView()) {
                        HStack(spacing: 12) {
                            iconBadge("sun.max.fill", color: .indigo)
                            Text("Appearance")
                            Spacer()
                            Text(LocalizedStringKey(appSettings.apperance.rawValue))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }

                    HStack(spacing: 12) {
                        iconBadge("clock.fill", color: .orange)
                        Picker("Background Active", selection: $appSettings.backgroundActiveDuration) {
                            ForEach(BackgroundActiveDuration.allCases) {
                                Text(LocalizedStringKey($0.rawValue)).tag($0)
                            }
                        }
                    }

                    HStack(spacing: 12) {
                        iconBadge("arrow.triangle.2.circlepath", color: .green)
                        Toggle(NSLocalizedString("Auto Reconnect When Foregrounded", comment: "Auto reconnect setting"), isOn: $appSettings.autoReconnectEnabled)
                    }

                    HStack(spacing: 12) {
                        iconBadge("doc.on.clipboard.fill", color: .blue)
                        Toggle(LocalizedStringKey("Clipboard Auto Sync"), isOn: $appSettings.clipboardSyncEnabled)
                    }
                }
                .liquidGlassRow()

                Section(
                    header: Text("VNC"),
                    footer: Text(LocalizedStringKey("VNC Display Mode Footer"))
                ) {
                    HStack(spacing: 12) {
                        iconBadge("aspectratio.fill", color: .purple)
                        Picker(LocalizedStringKey("VNC Display Mode"), selection: $appSettings.vncDisplayMode) {
                            ForEach(VNCDisplayMode.allCases) { mode in
                                Text(mode.localizedTitle).tag(mode)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            iconBadge("cursorarrow.motionlines", color: .blue)
                            Text(LocalizedStringKey("Desktop Pointer Mode"))
                        }

                        Picker(LocalizedStringKey("Desktop Pointer Mode"), selection: $appSettings.vncPointerMode) {
                            ForEach(DesktopPointerMode.allCases) { mode in
                                Text(mode.localizedTitle).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)

                        Text(appSettings.vncPointerMode.localizedHint)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 12) {
                            iconBadge("hand.tap.fill", color: .indigo)
                            Text(LocalizedStringKey("VNC Double Tap Interval"))
                            Spacer()
                            Text("\(Int((appSettings.vncDoubleTapInterval * 1000).rounded())) ms")
                                .font(.system(size: 13.5, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundColor(.indigo)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule()
                                        .fill(Color.indigo.opacity(0.14))
                                )
                        }

                        HStack(spacing: 10) {
                            Text("120 ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                            Slider(value: $appSettings.vncDoubleTapInterval, in: 0.12...0.60, step: 0.02)
                                .tint(.indigo)
                            Text("600 ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundColor(.secondary)
                        }

                        Text(LocalizedStringKey("VNC Double Tap Interval Hint"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .liquidGlassRow()

                Section(
                    header: Text(LocalizedStringKey("Floating Overlay Opacity")),
                    footer: Text(LocalizedStringKey("Floating Overlay Opacity Footer"))
                ) {
                    opacitySliderRow(
                        icon: "speedometer",
                        color: .green,
                        titleKey: "Stats Bar Opacity",
                        value: $appSettings.overlayStatsOpacity
                    )

                    opacitySliderRow(
                        icon: "slider.horizontal.3",
                        color: .blue,
                        titleKey: "Toolbar Opacity",
                        value: $appSettings.overlayToolbarOpacity
                    )

                    opacitySliderRow(
                        icon: "arrow.up.and.down.circle.fill",
                        color: .cyan,
                        titleKey: "Scroll Strip Opacity",
                        value: $appSettings.overlayScrollStripOpacity
                    )
                }
                .liquidGlassRow()

                Section(header: Text(LocalizedStringKey("SSH Settings Section"))) {
                    NavigationLink(destination: SSHExtraKeysSettingsView()) {
                        HStack(spacing: 12) {
                            iconBadge("terminal.fill", color: .teal)
                            Text(LocalizedStringKey("SSH Extra Keys Setting"))
                            Spacer()
                            Text(String(format: NSLocalizedString("SSH Extra Keys Count Badge", comment: ""), sshExtraKeyStore.keys.count))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .liquidGlassRow()

                Section(header: Text("Networking")) {
                    NavigationLink(destination: UnifiedTailscaleView()) {
                        HStack(spacing: 12) {
                            iconBadge("network", color: .blue)
                            Text("Tailscale Auth Setting")
                            Spacer()
                            LiquidGlassPulseBeacon(
                                color: tailscaleConnected ? .green : Color.secondary.opacity(0.45),
                                isPulsing: false,
                                size: 7.5
                            )
                        }
                    }
                }
                .liquidGlassRow()

                if hasADBSessions {
                    Section(header: Text("ADB Managements")) {
                        NavigationLink(destination: ADBKeysManagementView()) {
                            HStack(spacing: 12) {
                                iconBadge("key.fill", color: .green)
                                Text("Manage ADB Keys")
                            }
                        }
                        NavigationLink(destination: ADBPairingView()) {
                            HStack(spacing: 12) {
                                iconBadge("qrcode", color: .cyan)
                                Text("Pair ADB with Pairing Code")
                            }
                        }
                    }
                    .liquidGlassRow()
                }

                Section(header: Text("Application Logs")) {
                    HStack(spacing: 12) {
                        iconBadge("doc.text.fill", color: .indigo)
                        Toggle("Enable Log Recording", isOn: $appSettings.loggingEnabled.animation(.spring(response: 0.34, dampingFraction: 0.78)))
                    }

                    NavigationLink(destination: LogsManagementView()) {
                        HStack(spacing: 12) {
                            iconBadge("eye.fill", color: .blue)
                            Text("Logs Management")
                            Spacer()
                            if logManager.logFilesCount > 0 {
                                Text(String(
                                    format: NSLocalizedString("(%d files)", comment: "Number of log files"),
                                    logManager.logFilesCount
                                ))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }

                    Button(action: {
                        showingClearAllLogsAlert = true
                    }) {
                        HStack(spacing: 12) {
                            iconBadge("trash.fill", color: .red)
                            Text("Clear All Logs")
                                .foregroundColor(.red)
                        }
                    }
                    .alert(isPresented: $showingClearAllLogsAlert) {
                        Alert(
                            title: Text("Clear All Logs"),
                            message: Text("This will permanently delete all log files. This action cannot be undone!"),
                            primaryButton: .destructive(Text("Clear All")) {
                                withAnimation(.spring(response: 0.36, dampingFraction: 0.8)) {
                                    _ = logManager.clearAllLogs()
                                }
                            },
                            secondaryButton: .cancel()
                        )
                    }

                    if logManager.totalLogFilesSize > 0 {
                        HStack {
                            Text("Total logs size:")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: logManager.totalLogFilesSize, countStyle: .file))
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .liquidGlassRow()

                Section(header: Text(LocalizedStringKey("About"))) {
                    NavigationLink(destination: AboutView()) {
                        HStack(spacing: 12) {
                            iconBadge("info.circle.fill", color: .blue)
                            Text(LocalizedStringKey("About LinkDesk"))
                        }
                    }

                    Button(action: {
                        showingPrivacySafari = true
                    }) {
                        HStack(spacing: 12) {
                            iconBadge("hand.raised.fill", color: .teal)
                            Text(LocalizedStringKey("Privacy Policy"))
                                .foregroundColor(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .liquidGlassRow()
            }
            .listStyle(.insetGrouped)
            .liquidGlassListBackground(accent: .indigo, secondaryAccent: .blue)
            .navigationTitle(LocalizedStringKey("Settings"))
            .navigationBarTitleDisplayMode(isEmbeddedInTab ? .automatic : .inline)
            .sheet(isPresented: $showingPrivacySafari) {
                if let url = URL(string: "https://keyanban1.github.io/scrcpy-mobile/privacy.html") {
                    SafariView(url: url)
                }
            }
            .toolbar {
                if isEmbeddedInTab {
                    ToolbarItem(placement: .topBarLeading) {
                        WorkspaceSwitcherButton(compact: true)
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: {
                            presentationMode.wrappedValue.dismiss()
                        }) {
                            Text("Done")
                                .font(.body.weight(.semibold))
                        }
                    }
                }
            }
        }
        .onAppear {
            // Initialize log manager state
            appSettings.loggingEnabled = logManager.isLoggingEnabled
            tailscaleConnected = TailscaleManager.shared.uiIsConnected
            TailscaleManager.shared.refreshCachedStatusAsync()
        }
        .onReceive(NotificationCenter.default.publisher(for: .tailscaleStatusDidChange)) { _ in
            tailscaleConnected = TailscaleManager.shared.uiIsConnected
        }
    }
}

struct AppearanceSettingsView: View {
    @EnvironmentObject var appSettings: AppSettings

    private func iconInfo(for mode: Appearance) -> (String, Color) {
        switch mode {
        case .system:
            return ("iphone", .blue)
        case .dark:
            return ("moon.stars.fill", .indigo)
        case .light:
            return ("sun.max.fill", .orange)
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(Appearance.allCases) { mode in
                    let info = iconInfo(for: mode)
                    let isSelected = (mode == appSettings.apperance)
                    Button(action: {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.76)) {
                            appSettings.apperance = mode
                        }
                    }) {
                        HStack(spacing: 12) {
                            LiquidGlassIconBadge(
                                systemName: info.0,
                                color: info.1,
                                size: 30,
                                iconSize: 13.5,
                                cornerRadius: 8.5
                            )
                            Text(LocalizedStringKey(mode.rawValue))
                                .fontWeight(isSelected ? .semibold : .regular)
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 19, weight: .semibold))
                                    .foregroundColor(info.1)
                                    .transition(.scale.combined(with: .opacity))
                            }
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.98))
                    .foregroundColor(.primary)
                }
            }
            .liquidGlassRow()
        }
        .listStyle(.insetGrouped)
        .liquidGlassListBackground(accent: .indigo, secondaryAccent: .purple)
        .navigationBarTitle("Appearance", displayMode: .inline)
    }
}

struct ProxySettingsView: View {
    @EnvironmentObject var appSettings: AppSettings

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    LiquidGlassIconBadge(systemName: "globe", color: .cyan, size: 30, iconSize: 13.5, cornerRadius: 8.5)
                    Toggle("Enable Proxy", isOn: $appSettings.enableSocksProxy.animation(.spring(response: 0.35, dampingFraction: 0.8)))
                }
                TextField("SOCKS Proxy Host", text: $appSettings.socksProxyAddress)
                    .textContentType(.URL)
                TextField("SOCKS Proxy Port", text: $appSettings.socksProxyPort)
                    .keyboardType(.numberPad)
            }
            .liquidGlassRow()

            Section {
                HStack(spacing: 12) {
                    LiquidGlassIconBadge(systemName: "lock.shield.fill", color: .blue, size: 30, iconSize: 13.5, cornerRadius: 8.5)
                    Toggle("Enable SOCKS Authentication", isOn: $appSettings.enableSocksAuth.animation(.spring(response: 0.35, dampingFraction: 0.8)))
                }
                if $appSettings.enableSocksAuth.wrappedValue {
                    TextField("User", text: $appSettings.socksAuthUsername)
                        .textContentType(.username)
                        .autocapitalization(.none)
                        .autocorrectionDisabled(true)
                    SecureField("Password", text: $appSettings.socksAuthPassword)
                        .textContentType(.password)
                }
            }
            .liquidGlassRow()
        }
        .liquidGlassListBackground(accent: .cyan, secondaryAccent: .blue)
        .navigationBarTitle("Socks Proxy", displayMode: .inline)
    }
}

struct TailscaleAuthSettingsView: View {
    @EnvironmentObject var appSettings: AppSettings
    @State private var isConnecting: Bool = false
    @State private var connectionResult: String = ""
    @State private var isConnected: Bool = false
    @State private var tailscaleIPv4: String = ""
    @State private var tailscaleIPv6: String = ""
    @State private var tailscaleMagicDNS: String = ""

    // OAuth states
    @State private var isGeneratingKey: Bool = false
    @State private var oauthResult: String = ""
    @State private var oauthSuccess: Bool = false
    @State private var showOAuthSection: Bool = false

    // Check if OAuth credentials are configured for auto-regeneration
    private var hasOAuthCredentials: Bool {
        !appSettings.tailscaleOAuthClientID.isEmpty &&
        !appSettings.tailscaleOAuthClientSecret.isEmpty &&
        !appSettings.tailscaleOAuthTag.isEmpty
    }

    var body: some View {
        let isConfigured = TailscaleManager.shared.isConfigurationValid()
        let statusTint: Color = isConnected ? .green : (isConnecting ? .blue : (isConfigured ? .orange : .secondary))
        let statusKey: LocalizedStringKey = isConnected
            ? "Connected"
            : (isConnecting ? "Connecting..." : (isConfigured ? "Ready" : "Not Configured"))
        let hostNameDisplay = appSettings.tailscaleHostname.isEmpty ? "LinkDesk_iOS" : appSettings.tailscaleHostname
        let statusSubtitle: String = {
            if !tailscaleIPv4.isEmpty {
                return "\(tailscaleIPv4) · \(hostNameDisplay)"
            } else if isConfigured {
                return hostNameDisplay
            } else {
                return NSLocalizedString("Tap to configure Tailscale Auth", comment: "")
            }
        }()
        let canGenerateOAuth = !isGeneratingKey &&
            !appSettings.tailscaleOAuthClientID.isEmpty &&
            !appSettings.tailscaleOAuthClientSecret.isEmpty &&
            !appSettings.tailscaleOAuthTag.isEmpty
        let canConnectTailscale = !isConnecting && !appSettings.tailscaleAuthKey.isEmpty

        Form {
            Section {
                HStack(spacing: 12) {
                    ZStack {
                        if isConnecting && !isConnected {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(statusTint.opacity(0.16))
                                .frame(width: 44, height: 44)
                            ProgressView()
                                .scaleEffect(0.85)
                                .tint(statusTint)
                        } else {
                            LiquidGlassIconBadge(
                                systemName: "network",
                                color: statusTint,
                                size: 44,
                                iconSize: 19,
                                cornerRadius: 12
                            )
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Tailscale Network")
                                .font(.headline)
                                .foregroundColor(.primary)

                            HStack(spacing: 5) {
                                LiquidGlassPulseBeacon(
                                    color: statusTint,
                                    isPulsing: isConnecting && !isConnected,
                                    size: 6.5
                                )
                                Text(statusKey)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(statusTint)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(statusTint.opacity(0.14))
                            .clipShape(Capsule())
                        }
                        Text(statusSubtitle)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            .liquidGlassRow()

            Section(header: Text("Tailscale Configuration")) {
                TextField("Hostname", text: $appSettings.tailscaleHostname)
                    .textContentType(.name)
                    .autocapitalization(.none)
                    .autocorrectionDisabled(true)

                VStack(alignment: .leading, spacing: 4) {
                    SecureField("Auth Key", text: $appSettings.tailscaleAuthKey)
                        .textContentType(.password)
                        .autocapitalization(.none)
                        .autocorrectionDisabled(true)

                    if appSettings.tailscaleAuthKeyGeneratedViaOAuth && !appSettings.tailscaleAuthKeyExpiresAt.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Image(systemName: "key.fill")
                                    .foregroundColor(.green)
                                    .font(.caption2)
                                Text("Generated via OAuth")
                                    .font(.caption2)
                                    .foregroundColor(.green)
                                Text("• Expires: \(formatExpiryDate(appSettings.tailscaleAuthKeyExpiresAt))")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            if hasOAuthCredentials {
                                Text("Will auto-regenerate when connecting")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .italic()
                            }
                        }
                    }
                }
            }
            .liquidGlassRow()

            Section(header: Text("Manual Auth Key")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Paste an auth key from Tailscale admin console:")
                        .font(.subheadline)
                        .fontWeight(.medium)

                    Text("1. Visit https://login.tailscale.com/admin/settings/keys")
                        .font(.caption)
                        .foregroundColor(.blue)
                        .textSelection(.enabled)

                    Text("2. Create a new Auth Key")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("3. Copy the key and paste it in the Auth Key field above")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            }
            .liquidGlassRow()

            // Generate Auth Key via OAuth Section
            Section(header: HStack {
                Text("Generate Auth Key via OAuth")
                Spacer()
                Button(action: {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
                        showOAuthSection.toggle()
                    }
                }) {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(showOAuthSection ? 180 : 0))
                }
            }) {
                if showOAuthSection {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("OAuth Client ID")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("Client ID", text: $appSettings.tailscaleOAuthClientID)
                                .textContentType(.username)
                                .autocapitalization(.none)
                                .autocorrectionDisabled(true)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("OAuth Client Secret")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            SecureField("Client Secret", text: $appSettings.tailscaleOAuthClientSecret)
                                .textContentType(.password)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Device Tag (required for OAuth)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("tag:your-tag", text: $appSettings.tailscaleOAuthTag)
                                .autocapitalization(.none)
                                .autocorrectionDisabled(true)
                        }

                        Button(action: {
                            generateAuthKeyViaOAuth()
                        }) {
                            HStack(spacing: 8) {
                                if isGeneratingKey {
                                    ProgressView()
                                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                        .scaleEffect(0.85)
                                } else {
                                    Image(systemName: "key.viewfinder")
                                }
                                Text(isGeneratingKey ? "Generating..." : "Generate Auth Key")
                                    .fontWeight(.semibold)
                            }
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(LiquidGlassProminentBackground(tint: .indigo, cornerRadius: 13))
                        }
                        .buttonStyle(LiquidGlassPressButtonStyle())
                        .opacity(canGenerateOAuth ? 1.0 : 0.5)
                        .disabled(!canGenerateOAuth)

                        if !oauthResult.isEmpty {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: oauthSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundColor(oauthSuccess ? .green : .red)
                                Text(oauthResult)
                                    .font(.caption)
                                    .foregroundColor(oauthSuccess ? .green : .red)
                            }
                            .padding(.vertical, 4)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Benefits of OAuth-generated keys:")
                            .font(.caption)
                            .fontWeight(.medium)
                        Text("• Can be automatically regenerated (up to 90 days each)")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text("• More secure than long-lived manual keys")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Text("• OAuth credentials can generate unlimited keys")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)

                    // How to setup OAuth - now inside the OAuth section
                    VStack(alignment: .leading, spacing: 8) {
                        Text("How to create an OAuth client:")
                            .font(.caption)
                            .fontWeight(.medium)

                        Text("Step 1: Create a Tag")
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundColor(.primary)

                        Text("Visit https://login.tailscale.com/admin/acls/visual/tags")
                            .font(.caption2)
                            .foregroundColor(.blue)
                            .textSelection(.enabled)

                        Text("Click 'Add Tag' and enter a name like 'scrcpy-remote'")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        Text("Step 2: Create OAuth Client")
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundColor(.primary)
                            .padding(.top, 4)

                        Text("Visit https://login.tailscale.com/admin/settings/trust-credentials")
                            .font(.caption2)
                            .foregroundColor(.blue)
                            .textSelection(.enabled)

                        Text("Click 'Credential' -> 'OAuth'")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        Text("Select 'auth_keys' scope with Write permission")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        Text("Select the tag you created (e.g., 'tag:scrcpy-remote')")
                            .font(.caption2)
                            .foregroundColor(.secondary)

                        Text("Click 'Generate credential' and copy the Client ID and Secret")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                } else {
                    Button(action: {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.78)) {
                            showOAuthSection = true
                        }
                    }) {
                        HStack(spacing: 10) {
                            LiquidGlassIconBadge(systemName: "key.viewfinder", color: .indigo, size: 28, iconSize: 13, cornerRadius: 8)
                            Text("Configure OAuth to generate auth keys automatically")
                                .font(.subheadline)
                        }
                    }
                    .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.98))
                }
            }
            .liquidGlassRow()

            Section {
                Button(action: {
                    connectAndTestTailscale()
                }) {
                    HStack(spacing: 8) {
                        if isConnecting {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.85)
                        } else {
                            Image(systemName: isConnected ? "arrow.triangle.2.circlepath" : "bolt.horizontal.fill")
                        }
                        Text(isConnecting ? "Connecting..." : "Connect & Test Tailscale")
                            .fontWeight(.semibold)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(LiquidGlassProminentBackground(tint: isConnected ? .green : .blue, cornerRadius: 14))
                }
                .buttonStyle(LiquidGlassPressButtonStyle())
                .opacity(canConnectTailscale ? 1.0 : 0.5)
                .disabled(!canConnectTailscale)
                .padding(.vertical, 4)

                if isConnected || !connectionResult.isEmpty {
                    Button(action: {
                        cleanupTailscale()
                    }) {
                        HStack(spacing: 10) {
                            LiquidGlassIconBadge(systemName: "trash", color: .red, size: 26, iconSize: 12, cornerRadius: 7.5)
                            Text("Disconnect & Cleanup")
                        }
                    }
                    .foregroundColor(.red)

                    Button(action: {
                        clearPersistentState()
                    }) {
                        HStack(spacing: 10) {
                            LiquidGlassIconBadge(systemName: "trash.fill", color: .orange, size: 26, iconSize: 12, cornerRadius: 7.5)
                            Text("Clear Persistent State")
                        }
                    }
                    .foregroundColor(.orange)
                }
            }
            .liquidGlassRow()

            if !connectionResult.isEmpty {
                Section(header: Text("Connection Status")) {
                    if isConnected {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text("Connected Successfully")
                                    .fontWeight(.semibold)
                                    .foregroundColor(.green)
                            }

                            if !tailscaleIPv4.isEmpty || !tailscaleIPv6.isEmpty || !tailscaleMagicDNS.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("Network Addresses")
                                            .font(.subheadline)
                                            .fontWeight(.medium)
                                        Spacer()
                                        Text("Long press to copy")
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }

                                    if !tailscaleIPv4.isEmpty {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("Tailscale IPv4:")
                                                .font(.caption)
                                                .fontWeight(.medium)
                                                .foregroundColor(.secondary)
                                            Text(tailscaleIPv4)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundColor(.blue)
                                                .textSelection(.enabled)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .liquidGlassCard(cornerRadius: 10, tint: .blue, tintOpacity: 0.10)
                                        }
                                    }

                                    if !tailscaleIPv6.isEmpty {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("Tailscale IPv6:")
                                                .font(.caption)
                                                .fontWeight(.medium)
                                                .foregroundColor(.secondary)
                                            Text(tailscaleIPv6)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundColor(.blue)
                                                .textSelection(.enabled)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .liquidGlassCard(cornerRadius: 10, tint: .blue, tintOpacity: 0.10)
                                        }
                                    }

                                    if !tailscaleMagicDNS.isEmpty {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("MagicDNS:")
                                                .font(.caption)
                                                .fontWeight(.medium)
                                                .foregroundColor(.secondary)
                                            Text(tailscaleMagicDNS)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundColor(.purple)
                                                .textSelection(.enabled)
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 6)
                                                .liquidGlassCard(cornerRadius: 10, tint: .purple, tintOpacity: 0.10)
                                        }
                                    }
                                }
                            }

                            Text(connectionResult)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 4)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.red)
                                Text("Connection Failed")
                                    .fontWeight(.semibold)
                                    .foregroundColor(.red)
                            }

                            Text(connectionResult)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
                .liquidGlassRow()
            }
        }
        .liquidGlassListBackground(accent: isConnected ? .green : .blue, secondaryAccent: .cyan)
        .animation(.spring(response: 0.38, dampingFraction: 0.80), value: isConnected)
        .animation(.spring(response: 0.38, dampingFraction: 0.80), value: isConnecting)
        .animation(.spring(response: 0.38, dampingFraction: 0.80), value: connectionResult.isEmpty)
        .navigationBarTitle("Tailscale Auth", displayMode: .inline)
        .onAppear {
            checkCurrentStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .tailscaleStatusDidChange)) { _ in
            checkCurrentStatus()
        }
        .onDisappear {
            // Do not cleanup on disappear
            // TailscaleManager will close connections automatically if not active
        }
    }

    private func formatExpiryDate(_ isoDate: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        if let date = formatter.date(from: isoDate) {
            let displayFormatter = DateFormatter()
            displayFormatter.dateStyle = .medium
            displayFormatter.timeStyle = .short
            return displayFormatter.string(from: date)
        }

        // Try without fractional seconds
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: isoDate) {
            let displayFormatter = DateFormatter()
            displayFormatter.dateStyle = .medium
            displayFormatter.timeStyle = .short
            return displayFormatter.string(from: date)
        }

        return isoDate
    }

    private func generateAuthKeyViaOAuth() {
        guard !appSettings.tailscaleOAuthClientID.isEmpty,
              !appSettings.tailscaleOAuthClientSecret.isEmpty,
              !appSettings.tailscaleOAuthTag.isEmpty else {
            oauthResult = NSLocalizedString("Please fill in all OAuth fields", comment: "")
            oauthSuccess = false
            return
        }

        isGeneratingKey = true
        oauthResult = ""
        oauthSuccess = false

        DispatchQueue.global(qos: .userInitiated).async {
            let manager = TailscaleManager.shared

            print("[OAuth] Setting credentials...")
            guard manager.setOAuthCredentials(
                clientID: self.appSettings.tailscaleOAuthClientID,
                clientSecret: self.appSettings.tailscaleOAuthClientSecret
            ) else {
                DispatchQueue.main.async {
                    self.isGeneratingKey = false
                    self.oauthResult = NSLocalizedString("Failed to set OAuth credentials", comment: "")
                    self.oauthSuccess = false
                }
                return
            }

            print("[OAuth] Creating auth key with tag: \(self.appSettings.tailscaleOAuthTag)")
            manager.resetOAuthStatus()

            guard manager.createAuthKeyViaOAuth(
                tags: [self.appSettings.tailscaleOAuthTag],
                reusable: true,
                ephemeral: false,
                preauthorized: true,
                expirySeconds: 0, // Use default (90 days max)
                description: "Generated by LinkDesk"
            ) else {
                DispatchQueue.main.async {
                    self.isGeneratingKey = false
                    self.oauthResult = NSLocalizedString("Failed to initiate auth key creation", comment: "")
                    self.oauthSuccess = false
                }
                return
            }

            // Poll for result (30s total = 60 attempts * 0.5s)
            let maxAttempts = 60
            var attempt = 0

            while attempt < maxAttempts {
                let status = manager.getOAuthStatus()

                if status == 1 {
                    // Success
                    if let authKey = manager.getOAuthLastAuthKey() {
                        let expiresAt = manager.getOAuthLastExpiresAt() ?? ""
                        DispatchQueue.main.async {
                            self.isGeneratingKey = false
                            self.appSettings.tailscaleAuthKey = authKey
                            self.appSettings.tailscaleAuthKeyGeneratedViaOAuth = true
                            self.appSettings.tailscaleAuthKeyExpiresAt = expiresAt
                            self.oauthResult = NSLocalizedString("Auth key generated successfully!", comment: "")
                            self.oauthSuccess = true
                        }
                    } else {
                        DispatchQueue.main.async {
                            self.isGeneratingKey = false
                            self.oauthResult = NSLocalizedString("Key generated but could not be retrieved", comment: "")
                            self.oauthSuccess = false
                        }
                    }
                    return
                } else if status == -1 {
                    // Error
                    let errorMsg = manager.getOAuthLastError() ?? "Unknown error"
                    DispatchQueue.main.async {
                        self.isGeneratingKey = false
                        self.oauthResult = "Failed: \(errorMsg)"
                        self.oauthSuccess = false
                    }
                    return
                }

                Thread.sleep(forTimeInterval: 0.5)
                attempt += 1
            }

            // Timeout
            DispatchQueue.main.async {
                self.isGeneratingKey = false
                self.oauthResult = NSLocalizedString("Timeout waiting for auth key generation", comment: "")
                self.oauthSuccess = false
            }
        }
    }

    private func checkCurrentStatus() {
        DispatchQueue.global(qos: .userInitiated).async {
            let manager = TailscaleManager.shared

            if manager.isConnected() {
                let ipv4 = manager.getLastIPv4() ?? ""
                let ipv6 = manager.getLastIPv6() ?? ""
                let magicDNS = manager.getLastMagicDNS() ?? ""
                let info = manager.getConnectionInfo()

                DispatchQueue.main.async {
                    self.isConnected = true
                    self.tailscaleIPv4 = ipv4
                    self.tailscaleIPv6 = ipv6
                    self.tailscaleMagicDNS = magicDNS
                    if let info = info {
                        self.connectionResult = "Already connected to Tailscale network!\n\(info)"
                    } else {
                        self.connectionResult = "Already connected to Tailscale network!"
                    }
                }
            } else if manager.hasPersistentState() {
                let statePath = manager.getStateDirectoryPath()
                DispatchQueue.main.async {
                    self.isConnected = false
                    self.connectionResult = "Persistent Tailscale state found at: \(statePath)\nTap 'Connect & Test Tailscale' to restore connection."
                }
            }
        }
    }
    
    private func cleanupTailscale() {
        DispatchQueue.global(qos: .userInitiated).async {
            let cleanedCount = TailscaleManager.shared.cleanup()
            
            DispatchQueue.main.async {
                self.isConnected = false
                self.connectionResult = "Cleaned up \(cleanedCount) connections. Tailscale disconnected."
                self.tailscaleIPv4 = ""
                self.tailscaleIPv6 = ""
                self.tailscaleMagicDNS = ""
            }
        }
    }
    
    private func clearPersistentState() {
        DispatchQueue.global(qos: .userInitiated).async {
            let manager = TailscaleManager.shared

            // First cleanup any active connections
            let cleanedCount = manager.cleanup()

            // Then clear persistent state
            let success = manager.clearPersistentState()
            
            DispatchQueue.main.async {
                self.isConnected = false
                self.tailscaleIPv4 = ""
                self.tailscaleIPv6 = ""
                self.tailscaleMagicDNS = ""
                
                if success {
                    self.connectionResult = "Persistent state cleared successfully. Cleaned up \(cleanedCount) connections."
                } else {
                    self.connectionResult = "Failed to clear persistent state. Cleaned up \(cleanedCount) connections."
                }
            }
        }
    }
    
    private func connectAndTestTailscale() {
        guard !appSettings.tailscaleAuthKey.isEmpty else {
            return
        }
        
        isConnecting = true
        connectionResult = ""
        isConnected = false
        tailscaleIPv4 = ""
        tailscaleIPv6 = ""
        tailscaleMagicDNS = ""
        
        // Execute Tailscale connection in background queue
        DispatchQueue.global(qos: .userInitiated).async {
            let manager = TailscaleManager.shared
            
            print("[Tailscale] Starting connection test...")
            print("[Tailscale] Auth Key: \(self.appSettings.tailscaleAuthKey.prefix(10))...")
            print("[Tailscale] Hostname: \(self.appSettings.tailscaleHostname)")
            
            // Step 1: Atomically apply auth key, hostname, and persistent state directory
            print("[Tailscale] Applying Tailscale configuration...")
            guard manager.configureFromSettings() else {
                print("[Tailscale] ERROR: Failed to configure Tailscale settings")
                DispatchQueue.main.async {
                    self.isConnecting = false
                    self.isConnected = false
                    self.connectionResult = NSLocalizedString("Failed to apply Tailscale configuration. Please verify the auth key, hostname, and app permissions.", comment: "")
                }
                return
            }
            print("[Tailscale] Configuration applied successfully (stateDir: \(manager.getStateDirectoryPath()))")
            
            // Step 4: Show current configuration
            let config = manager.getCurrentConfig()
            print("[Tailscale] Current config - Hostname: \(config.hostname ?? "N/A"), StateDir: \(config.stateDir ?? "N/A")")

            // Step 5: Start async connection
            print("[Tailscale] Starting async connection...")
            manager.connectAsync()

            // Step 6: Wait for connection with timeout
            let timeoutSeconds = 60
            var elapsed = 0
            
            print("[Tailscale] Waiting for connection (timeout: \(timeoutSeconds)s)...")
            
            while elapsed < timeoutSeconds {
                let status = manager.getConnectionStatus()
                
                if elapsed % 10 == 0 {
                    print("[Tailscale] Status check at \(elapsed)s: \(status)")
                }
                
                if status == 1 {
                    // Connection successful
                    print("[Tailscale] Connection successful!")
                    DispatchQueue.main.async {
                        self.isConnecting = false
                        self.isConnected = true

                        // Get connection information
                        let ipv4 = manager.getLastIPv4()
                        let ipv6 = manager.getLastIPv6()
                        let hostname = manager.getLastHostname()
                        let magicDNS = manager.getLastMagicDNS()

                        print("[Tailscale] Connection info - IPv4: \(ipv4 ?? "N/A"), IPv6: \(ipv6 ?? "N/A")")
                        print("[Tailscale] Hostname: \(hostname ?? "N/A"), MagicDNS: \(magicDNS ?? "N/A")")

                        // Store connection information
                        self.tailscaleIPv4 = ipv4 ?? ""
                        self.tailscaleIPv6 = ipv6 ?? ""
                        self.tailscaleMagicDNS = magicDNS ?? ""
                        
                        var resultComponents: [String] = []
                        resultComponents.append(NSLocalizedString("Successfully connected to Tailscale network!", comment: ""))
                        
                        if let hostname = hostname, !hostname.isEmpty {
                            resultComponents.append("Hostname: \(hostname)")
                        }
                        
                        if let magicDNS = magicDNS, !magicDNS.isEmpty {
                            resultComponents.append("MagicDNS: \(magicDNS)")
                        }
                        
                        if manager.isStarted() {
                            resultComponents.append(NSLocalizedString("TSNet server is running", comment: ""))
                            print("[Tailscale] TSNet server is confirmed running")
                            
                            if let allIPs = manager.getTailscaleIPs(), !allIPs.isEmpty {
                                resultComponents.append("Available IPs: \(allIPs)")
                                print("[Tailscale] All available IPs: \(allIPs)")
                            }
                        } else {
                            print("[Tailscale] WARNING: TSNet server is not running")
                        }
                        
                        self.connectionResult = resultComponents.joined(separator: "\n")
                    }
                    return

                } else if status == -1 {
                    // Connection failed
                    print("[Tailscale] Connection failed!")
                    DispatchQueue.main.async {
                        self.isConnecting = false
                        self.isConnected = false

                        let errorMessage = manager.getLastError() ?? "Unknown error"
                        print("[Tailscale] Error message: \(errorMessage)")
                        self.connectionResult = "Connection failed: \(errorMessage)\n\nTroubleshooting:\n• Check if Auth Key is valid and not expired\n• Ensure network connectivity\n• Verify Tailscale account permissions"
                    }
                    return
                }

                // Still connecting, wait a bit more
                Thread.sleep(forTimeInterval: 1.0)
                elapsed += 1
            }

            // Timeout reached
            print("[Tailscale] Connection timeout after \(timeoutSeconds) seconds")
            DispatchQueue.main.async {
                self.isConnecting = false
                self.isConnected = false
                self.connectionResult = "Connection timeout after \(timeoutSeconds) seconds.\n\nPossible causes:\n• Auth Key is invalid or expired\n• Network connectivity issues\n• Tailscale service unavailable\n• Firewall blocking connection\n\nPlease check your Auth Key and network connection."
            }
        }
    }
}

struct AboutView: View {
    @State private var appVersion: String = "Unknown"
    @State private var scrcpyVersion: String = "Unknown"
    @State private var showingSafariController = false
    @State private var currentSafariURL: URL?
    
    var body: some View {
        ZStack {
            LiquidGlassAmbientBackground(accent: .blue, secondaryAccent: .indigo)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .center, spacing: 10) {
                        LiquidGlassIconBadge(
                            systemName: "desktopcomputer",
                            color: .blue,
                            size: 58,
                            iconSize: 26,
                            cornerRadius: 18
                        )

                        Text("LinkDesk v\(appVersion)")
                            .font(.title3.weight(.bold))

                        Text("ADB · VNC · RDP · SSH")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .liquidGlassCard(cornerRadius: 99, tint: .blue, tintOpacity: 0.10)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .padding(.horizontal, 16)
                    .liquidGlassCard(cornerRadius: 22, tint: .blue, tintOpacity: 0.12)
                    .liquidGlassAppear(delay: 0.04)
                    
                    VStack(alignment: .leading, spacing: 14) {
                        Text(LocalizedStringKey("LinkDesk About Description"))
                            .font(.subheadline)
                        
                        Text("If you cannot connect to your service normally, please first check whether the network connection is working properly.")
                            .font(.subheadline)
                            .foregroundColor(.orange)
                        
                        Text("Additionally, this app has built-in Tailscale tsnet module, which allows you to establish a virtual network between the app and your target service through Tailscale, then connect to it.")
                            .font(.subheadline)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .liquidGlassCard(cornerRadius: 20)
                    .liquidGlassAppear(delay: 0.09)

                    VStack(alignment: .leading, spacing: 14) {
                        Text(LocalizedStringKey("Privacy & Legal"))
                            .font(.subheadline)
                            .fontWeight(.semibold)
                        
                        Button(action: {
                            currentSafariURL = URL(string: "https://keyanban1.github.io/scrcpy-mobile/privacy.html")
                            showingSafariController = true
                        }) {
                            HStack(spacing: 10) {
                                LiquidGlassIconBadge(systemName: "hand.raised.fill", color: .teal, size: 28, iconSize: 13, cornerRadius: 8)
                                Text(LocalizedStringKey("Privacy Policy"))
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Image(systemName: "arrow.up.right.square")
                                    .font(.caption)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .liquidGlassCard(cornerRadius: 14, tint: .teal, tintOpacity: 0.08)
                        }
                        .buttonStyle(LiquidGlassPressButtonStyle())
                        .foregroundColor(.teal)
                        
                        VStack(alignment: .leading, spacing: 8) {
                            Text(LocalizedStringKey("Open Source Components"))
                                .font(.subheadline)
                                .fontWeight(.semibold)
                            
                            Text("LinkDesk integrates open-source protocol libraries including scrcpy (v\(scrcpyVersion)), FreeRDP, LibVNCClient, SwiftTerm, SDL3, and Tailscale tsnet.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .liquidGlassCard(cornerRadius: 20)
                    .liquidGlassAppear(delay: 0.14)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
        }
        .sheet(isPresented: $showingSafariController) {
            if let url = currentSafariURL {
                SafariView(url: url)
            }
        }
        .navigationBarTitle(LocalizedStringKey("About LinkDesk"), displayMode: .inline)
        .onAppear {
            loadVersionInfo()
        }
    }
    
    private func loadVersionInfo() {
        // Get app version from bundle
        if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            appVersion = version
        }
        
        // Get Scrcpy core version
        let coreVersionCString = ScrcpyCoreVersion()
        if let coreVersionCString = coreVersionCString {
            scrcpyVersion = String(cString: coreVersionCString)
        }
    }
}

struct LogsManagementView: View {
    @StateObject private var logManager = AppLogManager.shared
    @State private var logFiles: [LogFileInfo] = []
    @State private var showingDeleteAlert = false
    @State private var selectedLogFile: LogFileInfo?
    @State private var showingClearOldLogsAlert = false
    @State private var refreshSpinAngle: Double = 0
    
    var body: some View {
        List {
            Section(header: Text("Log Files Statistics")) {
                HStack(spacing: 12) {
                    LiquidGlassIconBadge(systemName: "doc.on.doc.fill", color: .blue, size: 28, iconSize: 12.5, cornerRadius: 8)
                    Text("Total files:")
                    Spacer()
                    Text("\(logManager.logFilesCount)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                
                HStack(spacing: 12) {
                    LiquidGlassIconBadge(systemName: "internaldrive.fill", color: .indigo, size: 28, iconSize: 12.5, cornerRadius: 8)
                    Text("Total size:")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: logManager.totalLogFilesSize, countStyle: .file))
                        .font(.subheadline.monospacedDigit())
                        .foregroundColor(.secondary)
                }
                
                if logManager.currentLogFileSize > 0 {
                    HStack(spacing: 12) {
                        LiquidGlassIconBadge(systemName: "waveform.path.ecg", color: .cyan, size: 28, iconSize: 12.5, cornerRadius: 8)
                        Text("Current log size:")
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: logManager.currentLogFileSize, countStyle: .file))
                            .font(.subheadline.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }
            }
            .liquidGlassRow()
            
            Section(header: Text("Quick Actions")) {
                Button(action: {
                    showingClearOldLogsAlert = true
                }) {
                    HStack(spacing: 12) {
                        LiquidGlassIconBadge(systemName: "trash.fill", color: .orange, size: 28, iconSize: 12.5, cornerRadius: 8)
                        Text("Clear Old Logs")
                        Spacer()
                        Text("Keep Current Only")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .foregroundColor(.orange)
                .alert(isPresented: $showingClearOldLogsAlert) {
                    Alert(
                        title: Text("Clear Old Logs"),
                        message: Text("This will delete all log files except the current one. Are you sure?"),
                        primaryButton: .destructive(Text("Clear Old Logs")) {
                            withAnimation(.spring(response: 0.36, dampingFraction: 0.8)) {
                                _ = logManager.clearOldLogs()
                                refreshLogFiles()
                            }
                        },
                        secondaryButton: .cancel()
                    )
                }
            }
            .liquidGlassRow()
            
            if !logFiles.isEmpty {
                Section(header: Text("Log Files")) {
                    ForEach(logFiles) { logFile in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                LiquidGlassIconBadge(
                                    systemName: logFile.isCurrentLog ? "doc.text.magnifyingglass" : "doc.text.fill",
                                    color: logFile.isCurrentLog ? .blue : .secondary,
                                    size: 32,
                                    iconSize: 14,
                                    cornerRadius: 9.5
                                )

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(logFile.fileName)
                                        .font(.subheadline)
                                        .fontWeight(logFile.isCurrentLog ? .semibold : .regular)
                                    
                                    Text(logFile.formattedDate)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                
                                Spacer()
                                
                                VStack(alignment: .trailing, spacing: 4) {
                                    Text(logFile.formattedFileSize)
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                    
                                    if logFile.isCurrentLog {
                                        Text("Current")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 2.5)
                                            .background(LiquidGlassProminentBackground(tint: .blue, isCapsule: true))
                                            .foregroundColor(.white)
                                    }
                                }
                            }
                            
                            HStack(spacing: 16) {
                                NavigationLink(destination: LogFileDetailView(logFile: logFile)) {
                                    Label("View", systemImage: "doc.text")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(.blue)
                                }
                                .buttonStyle(PlainButtonStyle())
                                
                                Spacer()
                                
                                Button(action: {
                                    selectedLogFile = logFile
                                    showingDeleteAlert = true
                                }) {
                                    Label("Delete", systemImage: "trash")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(.red)
                                }
                                .buttonStyle(PlainButtonStyle())
                            }
                            .padding(.top, 4)
                        }
                        .padding(.vertical, 4)
                    }
                }
                .liquidGlassRow()
            } else {
                Section {
                    VStack(alignment: .center, spacing: 10) {
                        LiquidGlassIconBadge(systemName: "doc.text", color: .indigo, size: 48, iconSize: 22, cornerRadius: 14)
                        Text("No log files found")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.primary)
                        Text("Enable logging in settings to start recording logs")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
                .liquidGlassRow()
            }
        }
        .listStyle(.insetGrouped)
        .liquidGlassListBackground(accent: .blue, secondaryAccent: .indigo)
        .navigationBarTitle("Logs Management", displayMode: .inline)
        .navigationBarItems(trailing: Button(action: {
            withAnimation(.spring(response: 0.48, dampingFraction: 0.72)) {
                refreshSpinAngle += 360
                refreshLogFiles()
            }
        }) {
            Image(systemName: "arrow.clockwise")
                .rotationEffect(.degrees(refreshSpinAngle))
        }
        .buttonStyle(LiquidGlassPressButtonStyle()))
        .onAppear {
            refreshLogFiles()
        }
        .alert(isPresented: $showingDeleteAlert) {
            Alert(
                title: Text("Delete Log File"),
                message: Text("Are you sure you want to delete \(selectedLogFile?.fileName ?? "this log file")?"),
                primaryButton: .destructive(Text("Delete")) {
                    if let logFile = selectedLogFile {
                        withAnimation(.spring(response: 0.36, dampingFraction: 0.8)) {
                            _ = logManager.deleteLogFile(logFile.filePath)
                            refreshLogFiles()
                        }
                    }
                },
                secondaryButton: .cancel()
            )
        }
    }
    
    private func refreshLogFiles() {
        logFiles = logManager.getLogFilesList()
    }
}

struct LogFileDetailView: View {
    let logFile: LogFileInfo
    @State private var logContent: String = "Loading..."
    @State private var isLoading: Bool = true
    @State private var showingShareSheet = false
    @State private var refreshSpinAngle: Double = 0

    var body: some View {
        ZStack {
            LiquidGlassAmbientBackground(accent: .blue, secondaryAccent: .cyan)

            VStack(spacing: 14) {
                // File information
                HStack(spacing: 14) {
                    LiquidGlassIconBadge(systemName: "doc.text.fill", color: .blue, size: 42, iconSize: 18, cornerRadius: 13)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("File:")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text(logFile.fileName)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        
                        HStack {
                            Text("Size:")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text(logFile.formattedFileSize)
                                .font(.caption.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        
                        HStack {
                            Text("Last Modified:")
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text(logFile.formattedDate)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(14)
                .liquidGlassCard(cornerRadius: 18, tint: .blue, tintOpacity: 0.08)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .liquidGlassAppear(delay: 0.03)

                // Log content or empty state
                if isLoading {
                    VStack(spacing: 16) {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle())
                        Text("Loading log content...")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                    .liquidGlassCard(cornerRadius: 20)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                } else if isLogContentEmpty {
                    // Empty log file notice
                    VStack(alignment: .center, spacing: 16) {
                        LiquidGlassIconBadge(systemName: "doc.text", color: .indigo, size: 58, iconSize: 26, cornerRadius: 18)
                        
                        VStack(spacing: 8) {
                            Text("Empty Log File")
                                .font(.headline)
                                .foregroundColor(.primary)
                            
                            Text("This log file contains no content yet.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                            
                            if logFile.isCurrentLog {
                                Text("Start using the app to generate logs.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                    .liquidGlassCard(cornerRadius: 20)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                    .liquidGlassAppear(delay: 0.08)
                } else {
                    // Log content
                    ScrollView {
                        Text(logContent)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                    .liquidGlassCard(cornerRadius: 20)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 14)
                    .liquidGlassAppear(delay: 0.08)
                }
            }
        }
        .navigationBarTitle("Log Detail", displayMode: .inline)
        .navigationBarItems(trailing:
            HStack(spacing: 16) {
                Button(action: {
                    showingShareSheet = true
                }) {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(LiquidGlassPressButtonStyle())
                
                Button(action: {
                    withAnimation(.spring(response: 0.48, dampingFraction: 0.72)) {
                        refreshSpinAngle += 360
                    }
                    refreshContent()
                }) {
                    Image(systemName: "arrow.clockwise")
                        .rotationEffect(.degrees(refreshSpinAngle))
                }
                .buttonStyle(LiquidGlassPressButtonStyle())
                .disabled(isLoading)
            }
        )
        .sheet(isPresented: $showingShareSheet) {
            ShareSheet(activityItems: [URL(fileURLWithPath: logFile.filePath)])
        }
        .onAppear {
            loadLogContent()
        }
    }

    // Check if log content is empty
    private var isLogContentEmpty: Bool {
        let trimmedContent = logContent.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedContent.isEmpty ||
               trimmedContent == "No log file found at: \(logFile.filePath)" ||
               trimmedContent == "Failed to read log file" ||
               trimmedContent.hasPrefix("Log file not found")
    }
    
    private func loadLogContent() {
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let content = AppLogManager.shared.readLogFile(logFile.filePath, lineCount: 2000)
            DispatchQueue.main.async {
                self.logContent = content
                self.isLoading = false
            }
        }
    }
    
    private func refreshContent() {
        loadLogContent()
    }
}

struct DetailedLogsView: View {
    @StateObject private var logManager = AppLogManager.shared
    @State private var logs: String = "Loading logs..."
    @State private var isLoading: Bool = true
    @State private var isAutoRefreshEnabled: Bool = false
    @State private var refreshTimer: Timer?
    @State private var refreshSpinAngle: Double = 0

    var body: some View {
        ZStack {
            LiquidGlassAmbientBackground(accent: .indigo, secondaryAccent: .blue)

            VStack(spacing: 14) {
                // Control bar
                HStack(spacing: 12) {
                    LiquidGlassPulseBeacon(
                        color: isAutoRefreshEnabled ? .green : Color.secondary.opacity(0.45),
                        isPulsing: isAutoRefreshEnabled,
                        size: 7.5
                    )

                    Toggle("Auto Refresh", isOn: $isAutoRefreshEnabled.animation(.spring(response: 0.34, dampingFraction: 0.78)))
                        .onChange(of: isAutoRefreshEnabled) { enabled in
                            if enabled {
                                startAutoRefresh()
                            } else {
                                stopAutoRefresh()
                            }
                        }
                    
                    Spacer()
                    
                    Button(action: {
                        withAnimation(.spring(response: 0.48, dampingFraction: 0.72)) {
                            refreshSpinAngle += 360
                        }
                        loadLogs()
                    }) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.clockwise")
                                .rotationEffect(.degrees(refreshSpinAngle))
                            Text("Refresh")
                                .font(.subheadline.weight(.medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(LiquidGlassProminentBackground(tint: .indigo, isCapsule: true))
                        .foregroundColor(.white)
                    }
                    .buttonStyle(LiquidGlassPressButtonStyle())
                    .disabled(isLoading)
                }
                .padding(14)
                .liquidGlassCard(cornerRadius: 18, tint: .indigo, tintOpacity: 0.08)
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .liquidGlassAppear(delay: 0.03)

                // Log content
                ScrollView {
                    Text(logs)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .liquidGlassCard(cornerRadius: 20)
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
                .liquidGlassAppear(delay: 0.08)
            }
        }
        .navigationBarTitle("Current Logs", displayMode: .inline)
        .navigationBarItems(trailing: 
            Button(action: {
                shareContent()
            }) {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(LiquidGlassPressButtonStyle())
        )
        .onAppear {
            loadLogs()
        }
        .onDisappear {
            stopAutoRefresh()
        }
    }
    
    private func loadLogs() {
        isLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let content = logManager.readLatestLogs(lineCount: 1000)
            DispatchQueue.main.async {
                self.logs = content.isEmpty ? "No logs available.\n\nTo see logs here:\n1. Enable 'Log Recording' in Settings\n2. Use the app to generate some activity\n3. Come back to view the logs" : content
                self.isLoading = false
            }
        }
    }
    
    private func startAutoRefresh() {
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { _ in
            if !isLoading {
                loadLogs()
            }
        }
    }
    
    private func stopAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }
    
    private func shareContent() {
        let activityVC = UIActivityViewController(activityItems: [logs], applicationActivities: nil)

        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = windowScene.windows.first,
           let rootVC = window.rootViewController {

            // For iPad
            if let popover = activityVC.popoverPresentationController {
                popover.sourceView = window
                popover.sourceRect = CGRect(x: window.bounds.midX, y: window.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
            
            rootVC.present(activityVC, animated: true)
        }
    }
}

fileprivate extension View {
    @ViewBuilder
    func liquidGlassTransparentEditor() -> some View {
        if #available(iOS 16.0, *) {
            self.scrollContentBackground(.hidden)
        } else {
            self
        }
    }
}

struct ADBKeysManagementView: View {
    @State private var privateKey: String = ""
    @State private var publicKey: String = ""
    @State private var showPrivateKey: Bool = false
    @State private var isLoading: Bool = false
    @State private var statusMessage: String = ""
    @State private var statusIsError: Bool = false
    @State private var showingExportPicker: Bool = false
    @State private var showingImportPicker: Bool = false
    @State private var showingGenerateAlert: Bool = false

    let adbClient = ADBClient.shared()
    
    var body: some View {
        Form {
            Section(header: Text("ADB Keys Directory")) {
                HStack(spacing: 12) {
                    LiquidGlassIconBadge(systemName: "folder.fill", color: .green, size: 36, iconSize: 16, cornerRadius: 11)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ADB Home:")
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(.secondary)
                        Text(adbClient.getADBHomeDirectory())
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.blue)
                            .textSelection(.enabled)
                    }
                }
                .padding(.vertical, 4)
            }
            .liquidGlassRow()
            
            Section(header: Text("Private Key (adbkey)")) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Content:")
                            .font(.subheadline)
                            .fontWeight(.medium)
                        
                        Spacer()
                        
                        Button(action: {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                                showPrivateKey.toggle()
                            }
                        }) {
                            HStack(spacing: 4) {
                                Image(systemName: showPrivateKey ? "eye.slash.fill" : "eye.fill")
                                Text(showPrivateKey ? "Hide" : "Show")
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .liquidGlassCard(cornerRadius: 99, tint: .green, tintOpacity: 0.10)
                        }
                        .buttonStyle(LiquidGlassPressButtonStyle())
                    }
                    
                    if showPrivateKey {
                        TextEditor(text: $privateKey)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 100)
                            .padding(6)
                            .liquidGlassTransparentEditor()
                            .liquidGlassCard(cornerRadius: 12, tint: .green, tintOpacity: 0.06)
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    } else {
                        Text("••••••••••••••••••••••••••••••••")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 12)
                            .liquidGlassCard(cornerRadius: 12, tint: .green, tintOpacity: 0.05)
                            .transition(.opacity)
                    }
                }
                .padding(.vertical, 4)
            }
            .liquidGlassRow()
            
            Section(header: Text("Public Key (adbkey.pub)")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Content:")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    
                    TextEditor(text: $publicKey)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 80)
                        .padding(6)
                        .liquidGlassTransparentEditor()
                        .liquidGlassCard(cornerRadius: 12, tint: .teal, tintOpacity: 0.06)
                }
                .padding(.vertical, 4)
            }
            .liquidGlassRow()
            
            Section {
                Button(action: {
                    saveKeys()
                }) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("Save Keys")
                            .fontWeight(.semibold)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(LiquidGlassProminentBackground(tint: .green, cornerRadius: 13))
                }
                .buttonStyle(LiquidGlassPressButtonStyle())
                .opacity(isLoading ? 0.5 : 1.0)
                .disabled(isLoading)
                .padding(.vertical, 4)

                Button(action: {
                    showingImportPicker = true
                }) {
                    HStack(spacing: 10) {
                        LiquidGlassIconBadge(systemName: "square.and.arrow.down", color: .blue, size: 28, iconSize: 13, cornerRadius: 8)
                        Text("Import Keys")
                    }
                }
                .disabled(isLoading)

                Button(action: {
                    showingExportPicker = true
                }) {
                    HStack(spacing: 10) {
                        LiquidGlassIconBadge(systemName: "square.and.arrow.up", color: .indigo, size: 28, iconSize: 13, cornerRadius: 8)
                        Text("Export Keys")
                    }
                }
                .disabled(isLoading || !adbClient.adbKeyPairExists())

                Button(action: {
                    showingGenerateAlert = true
                }) {
                    HStack(spacing: 10) {
                        LiquidGlassIconBadge(systemName: "key.fill", color: .orange, size: 28, iconSize: 13, cornerRadius: 8)
                        Text("Generate New Key Pair")
                            .foregroundColor(.orange)
                    }
                }
                .disabled(isLoading)
            }
            .liquidGlassRow()
            
            if !statusMessage.isEmpty {
                Section(header: Text("Status")) {
                    HStack(spacing: 8) {
                        Image(systemName: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundColor(statusIsError ? .red : .green)
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundColor(statusIsError ? .red : .primary)
                    }
                    .padding(.vertical, 4)
                }
                .liquidGlassRow()
            }
        }
        .liquidGlassListBackground(accent: .green, secondaryAccent: .teal)
        .animation(.spring(response: 0.36, dampingFraction: 0.8), value: statusMessage.isEmpty)
        .navigationBarTitle("ADB Keys Management", displayMode: .inline)
        .onAppear {
            loadKeys()
        }
        .fileImporter(
            isPresented: $showingImportPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    importKeys(from: url)
                }
            case .failure(let error):
                setStatus("Import failed: \(error.localizedDescription)", isError: true)
            }
        }
        .fileExporter(
            isPresented: $showingExportPicker,
            document: ADBKeysDocument(),
            contentType: .folder,
            defaultFilename: "ADB_Keys"
        ) { result in
            switch result {
            case .success(let url):
                exportKeys(to: url)
            case .failure(let error):
                setStatus("Export failed: \(error.localizedDescription)", isError: true)
            }
        }
        .alert("⚠️ Generate New ADB Key Pair", isPresented: $showingGenerateAlert) {
            Button("Cancel", role: .cancel) { }
            Button("Generate New Keys", role: .destructive) {
                generateNewKeys()
            }
        } message: {
            Text("This is a destructive operation!\n\n• Your current ADB keys will be permanently deleted\n• All devices previously authorized with your current keys will lose authorization\n• You will need to re-authorize all devices manually\n• This action cannot be undone\n\nAre you sure you want to generate new ADB keys?")
        }
    }
    
    private func loadKeys() {
        isLoading = true
        
        DispatchQueue.global(qos: .userInitiated).async {
            let loadedPrivateKey = adbClient.readADBPrivateKey() ?? ""
            let loadedPublicKey = adbClient.readADBPublicKey() ?? ""
            
            DispatchQueue.main.async {
                self.privateKey = loadedPrivateKey
                self.publicKey = loadedPublicKey
                self.isLoading = false
                
                if loadedPrivateKey.isEmpty && loadedPublicKey.isEmpty {
                    self.setStatus("No ADB keys found. You may need to generate a new key pair.", isError: false)
                } else if loadedPrivateKey.isEmpty || loadedPublicKey.isEmpty {
                    self.setStatus("Incomplete key pair found. Some keys are missing.", isError: true)
                } else {
                    self.setStatus("ADB keys loaded successfully", isError: false)
                }
            }
        }
    }
    
    private func saveKeys() {
        guard !privateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
              !publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            setStatus("Both private and public keys must be provided", isError: true)
            return
        }
        
        isLoading = true
        
        DispatchQueue.global(qos: .userInitiated).async {
            let privateSuccess = adbClient.writeADBPrivateKey(self.privateKey)
            let publicSuccess = adbClient.writeADBPublicKey(self.publicKey)
            
            DispatchQueue.main.async {
                self.isLoading = false
                
                if privateSuccess && publicSuccess {
                    self.setStatus("ADB keys saved successfully", isError: false)
                } else {
                    var errorMessage = "Failed to save keys:"
                    if !privateSuccess { errorMessage += " private key" }
                    if !publicSuccess { errorMessage += " public key" }
                    self.setStatus(errorMessage, isError: true)
                }
            }
        }
    }
    
    private func exportKeys(to url: URL) {
        isLoading = true

        DispatchQueue.global(qos: .userInitiated).async {
            let success = adbClient.exportADBKeys(toDirectory: url.path)

            DispatchQueue.main.async {
                self.isLoading = false

                if success {
                    self.setStatus("ADB keys exported successfully to \(url.lastPathComponent)", isError: false)
                } else {
                    self.setStatus("Failed to export ADB keys", isError: true)
                }
            }
        }
    }

    private func importKeys(from url: URL) {
        isLoading = true

        DispatchQueue.global(qos: .userInitiated).async {
            // Start accessing security-scoped resource
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let success = adbClient.importADBKeys(fromDirectory: url.path)

            DispatchQueue.main.async {
                self.isLoading = false

                if success {
                    self.setStatus("ADB keys imported successfully from \(url.lastPathComponent)", isError: false)
                    // Reload the keys after import
                    self.loadKeys()
                } else {
                    self.setStatus("Failed to import ADB keys. Make sure the folder contains both 'adbkey' and 'adbkey.pub' files.", isError: true)
                }
            }
        }
    }

    private func generateNewKeys() {
        isLoading = true
        
        DispatchQueue.global(qos: .userInitiated).async {
            let success = adbClient.generateNewADBKeyPair()
            
            DispatchQueue.main.async {
                self.isLoading = false
                
                if success {
                    self.setStatus("New ADB key pair generated successfully", isError: false)
                    // Reload the keys after generation
                    self.loadKeys()
                } else {
                    self.setStatus("Failed to generate new ADB key pair", isError: true)
                }
            }
        }
    }
    
    private func setStatus(_ message: String, isError: Bool) {
        statusMessage = message
        statusIsError = isError
        
        // Auto-clear status after 5 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if self.statusMessage == message {
                self.statusMessage = ""
            }
        }
    }
}

// Helper document type for file export
struct ADBKeysDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.folder] }
    
    init() {}
    
    init(configuration: ReadConfiguration) throws {}
    
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        return FileWrapper(directoryWithFileWrappers: [:])
    }
}

// MARK: - ADB Pairing View
struct ADBPairingView: View {
    @State private var adbPairHostPort: String = ""
    @State private var adbPairCode: String = ""
    @State private var isPairing: Bool = false
    @State private var pairResultMessage: String = ""
    @State private var pairResultIsError: Bool = false
    @State private var showingClearHistoryAlert: Bool = false
    @EnvironmentObject var appSettings: AppSettings
    
    var body: some View {
        let canPair = !adbPairHostPort.trimmingCharacters(in: .whitespaces).isEmpty &&
                      !adbPairCode.trimmingCharacters(in: .whitespaces).isEmpty &&
                      !isPairing

        Form {
            Section(header: Text("Instructions")) {
                HStack(alignment: .top, spacing: 14) {
                    LiquidGlassIconBadge(systemName: "qrcode", color: .cyan, size: 42, iconSize: 19, cornerRadius: 13)

                    VStack(alignment: .leading, spacing: 7) {
                        Text("To pair your Android device for wireless ADB debugging:")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                        
                        Text("1. Open Android Settings")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Text("2. Go to Developer Options")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Text("3. Enable Wireless Debugging")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Text("4. Tap 'Pair device with pairing code'")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        
                        Text("5. Enter the Host:Port and Pairing Code below")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 6)
            }
            .liquidGlassRow()

            // Pairing history
            if !appSettings.pairingHistoryArray.isEmpty {
                Section(header: Text("Recent Pairing History")) {
                    ForEach(appSettings.pairingHistoryArray) { item in
                        Button(action: {
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.76)) {
                                adbPairHostPort = item.hostPort
                            }
                        }) {
                            HStack(spacing: 10) {
                                LiquidGlassIconBadge(systemName: "clock.arrow.circlepath", color: .blue, size: 28, iconSize: 12.5, cornerRadius: 8)
                                
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.hostPort)
                                        .foregroundColor(.primary)
                                        .font(.system(.subheadline, design: .monospaced))
                                    
                                    Text(formatPairingTime(item.timestamp))
                                        .foregroundColor(.secondary)
                                        .font(.caption)
                                }
                                
                                Spacer()
                                
                                Image(systemName: "arrow.up.left")
                                    .foregroundColor(.secondary)
                                    .font(.caption)
                            }
                        }
                        .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.98))
                    }
                    
                    Button(action: {
                        showingClearHistoryAlert = true
                    }) {
                        HStack(spacing: 10) {
                            LiquidGlassIconBadge(systemName: "trash", color: .red, size: 28, iconSize: 12.5, cornerRadius: 8)
                            Text("Clear History")
                                .foregroundColor(.red)
                        }
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .liquidGlassRow()
                .alert("Clear Pairing History", isPresented: $showingClearHistoryAlert) {
                    Button("Cancel", role: .cancel) { }
                    Button("Clear", role: .destructive) {
                        withAnimation(.spring(response: 0.36, dampingFraction: 0.8)) {
                            appSettings.clearPairingHistory()
                        }
                    }
                } message: {
                    Text("This will permanently delete all pairing history. This action cannot be undone.")
                }
            }
            
            Section(header: Text("Pairing Information")) {
                TextField("Host:Port (e.g., 192.168.1.100:12345)", text: $adbPairHostPort)
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .textContentType(.URL)
                
                TextField("Pairing Code (6 digits)", text: $adbPairCode)
                    .keyboardType(.numberPad)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .textContentType(.oneTimeCode)
            }
            .liquidGlassRow()
            
            Section {
                Button(action: { pairADBDevice() }) {
                    HStack(spacing: 8) {
                        if isPairing {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.85)
                        } else {
                            Image(systemName: "link")
                        }
                        Text(isPairing ? "Pairing..." : "Pair Device")
                            .fontWeight(.semibold)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(LiquidGlassProminentBackground(tint: .cyan, cornerRadius: 13))
                }
                .buttonStyle(LiquidGlassPressButtonStyle())
                .opacity(canPair ? 1.0 : 0.5)
                .disabled(!canPair)
                .padding(.vertical, 4)
            }
            .liquidGlassRow()
            
            if !pairResultMessage.isEmpty {
                Section(header: Text("Result")) {
                    HStack(spacing: 8) {
                        Image(systemName: pairResultIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .foregroundColor(pairResultIsError ? .red : .green)
                        Text(pairResultMessage)
                            .font(.subheadline)
                            .foregroundColor(pairResultIsError ? .red : .green)
                    }
                    .padding(.vertical, 4)
                }
                .liquidGlassRow()
            }
        }
        .liquidGlassListBackground(accent: .cyan, secondaryAccent: .green)
        .animation(.spring(response: 0.36, dampingFraction: 0.8), value: pairResultMessage.isEmpty)
        .navigationBarTitle("Pair ADB Device", displayMode: .inline)
    }
    
    private func pairADBDevice() {
        guard !adbPairHostPort.trimmingCharacters(in: .whitespaces).isEmpty,
              !adbPairCode.trimmingCharacters(in: .whitespaces).isEmpty else {
            pairResultMessage = "Please enter both Host:Port and Pairing Code."
            pairResultIsError = true
            return
        }
        
        isPairing = true
        pairResultMessage = ""
        pairResultIsError = false

        // Call ADBClient to perform pairing
        let adbClient = ADBClient.shared()
        let hostPort = adbPairHostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = adbPairCode.trimmingCharacters(in: .whitespacesAndNewlines)

        adbClient.executeADBCommandAsync(["pair", hostPort, code]) { output, returnCode in
            DispatchQueue.main.async {
                isPairing = false

                if returnCode == 0, let output = output, output.lowercased().contains("success") {
                    pairResultMessage = "Pairing succeeded! You can now connect via ADB wireless."
                    pairResultIsError = false

                    // Add to pairing history
                    appSettings.addPairingHistory(hostPort)

                    // Clear input fields
                    adbPairHostPort = ""
                    adbPairCode = ""
                } else {
                    let errorMessage = output ?? "Unknown error"
                    pairResultMessage = "Pairing failed: \(errorMessage)"
                    pairResultIsError = true
                }
            }
        }
    }
    
    private func formatPairingTime(_ timestamp: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: timestamp)
    }
}

// MARK: - Quick Select Tags View
struct QuickSelectTagsView: View {
    @Binding var selectedPath: String

    private let row1 = ["/sdcard/Download", "/sdcard/DCIM", "/sdcard/Documents"]
    private let row2 = ["/sdcard/Pictures", "/sdcard/Music", "/sdcard/Movies"]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ForEach(row1, id: \.self) { path in
                    PathTagButton(
                        path: path,
                        isSelected: selectedPath == path,
                        action: {
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.74)) {
                                selectedPath = path
                            }
                        }
                    )
                }
            }
            HStack(spacing: 8) {
                ForEach(row2, id: \.self) { path in
                    PathTagButton(
                        path: path,
                        isSelected: selectedPath == path,
                        action: {
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.74)) {
                                selectedPath = path
                            }
                        }
                    )
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct PathTagButton: View {
    let path: String
    let isSelected: Bool
    let action: () -> Void

    private var displayName: String {
        path.replacingOccurrences(of: "/sdcard/", with: "")
    }

    var body: some View {
        Button(action: action) {
            Text(displayName)
                .font(.caption.weight(isSelected ? .semibold : .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    Group {
                        if isSelected {
                            LiquidGlassProminentBackground(tint: .blue, isCapsule: true)
                        } else {
                            LiquidGlassCardSurface(cornerRadius: 99)
                        }
                    }
                )
                .foregroundColor(isSelected ? .white : .primary)
        }
        .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.94))
    }
}

#Preview {
    SettingsView()
        .environmentObject(AppSettings())
}

// MARK: - SafariView
struct SafariView: UIViewControllerRepresentable {
    let url: URL
    
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let safariViewController = SFSafariViewController(url: url)
        safariViewController.preferredControlTintColor = UIColor.systemBlue
        return safariViewController
    }
    
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {
        // No update needed
    }
}

// MARK: - ShareSheet
struct ShareSheet: UIViewControllerRepresentable {
    var activityItems: [Any]
    var applicationActivities: [UIActivity]? = nil
    
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: applicationActivities)
        return controller
    }
    
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {
        // Nothing to do here
    }
}
