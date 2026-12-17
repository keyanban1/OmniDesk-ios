//
//  SessionCreateView.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/8/24.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SessionCreateView: View {
    @State var sessionModel = ScrcpySessionModel()
    // Local input state so device type reacts instantly
    @State private var hostInput: String = ""
    @State private var portInput: String = ""
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var appSettings: AppSettings
    @State private var showingTailscaleAuth = false
    @State private var returnedFromTailscaleAuth = false
    @State private var showingValidationError = false
    @State private var validationErrorMessage = ""
    @State private var selectedProtocol: SessionDeviceType = .adb
    @State private var forceVNCMode = false
    // Local state for picker selections to ensure UI refresh
    @State private var selectedCompressionLevel: VNCCompressionLevel = .standard
    @State private var selectedQualityLevel: VNCQualityLevel = .standard
    @State private var selectedVideoCodec: ADBVideoCodec = .h264
    @State private var selectedAudioCodec: ADBAudioCodec = .opus
    @State private var selectedVolumeScale: Double = 1.0
    @State private var selectedRDPResolutionMode: RDPResolutionMode = .autoFit
    @State private var selectedRDPScaleFactor: Int = 150
    // Local state for toggles that control show/hide to ensure UI refresh
    @State private var useTailscale: Bool = false
    @State private var enableVNCaudio: Bool = false
    @State private var enableADBaudio: Bool = false
    @State private var startNewDisplay: Bool = false
    @State private var enableRDPAudio: Bool = true
    @State private var enableRDPH264: Bool = true
    @State private var verifyRDPCertificate: Bool = false
    // SSH local input states (credentials stored securely in SSHKeyStore Keychain)
    @State private var selectedSSHAuthMethod: SSHAuthMethod = .password
    @State private var sshPassword: String = ""
    @State private var sshPrivateKey: String = ""
    @State private var sshPassphrase: String = ""
    @State private var selectedSSHThemeId: String = "dark"
    @State private var selectedSSHFontSize: Double = 14.0
    @State private var showingKeyFileImporter: Bool = false
    @State private var knownHostRefreshToken: Int = 0
    // Web browser local option states
    @State private var webDesktopMode: Bool = true
    @State private var webAllowSelfSignedCert: Bool = true
    @State private var webDefaultZoom: Double = 1.0
    private let isEditMode: Bool
    
    // Check if ADB is auto-selected based on input (not forced by user)
    private var isADBAutoSelected: Bool {
        return false
    }
    
    // Get effective device type based on protocol picker & explicit scheme
    private var effectiveDeviceType: SessionDeviceType {
        let lowerHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerHost.hasPrefix("http://") || lowerHost.hasPrefix("https://") || lowerHost.hasPrefix("web://") { return .web }
        if lowerHost.hasPrefix("ssh://") { return .ssh }
        if lowerHost.hasPrefix("rdp://") { return .rdp }
        if lowerHost.hasPrefix("vnc://") { return .vnc }
        if lowerHost.hasPrefix("adb://") { return .adb }
        return selectedProtocol
    }

    private var deviceAccent: Color {
        switch effectiveDeviceType {
        case .adb: return .green
        case .rdp: return .indigo
        case .vnc: return .blue
        case .ssh: return .teal
        case .web: return .orange
        }
    }

    private var protocolBadgeText: String {
        switch effectiveDeviceType {
        case .adb: return "ADB · scrcpy"
        case .rdp: return "RDP · Windows"
        case .vnc: return "VNC · RFB"
        case .ssh: return "SSH · Terminal"
        case .web: return "Web · Intranet"
        }
    }

    private var previewIconName: String {
        switch effectiveDeviceType {
        case .adb: return "iphone"
        case .ssh: return "terminal.fill"
        case .web: return "globe"
        case .vnc, .rdp: return "desktopcomputer"
        }
    }

    private var previewTitle: String {
        let trimmedName = sessionModel.sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            return trimmedName
        }
        let cleanedHost = hostInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "http://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "web://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "ssh://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "rdp://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "vnc://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "adb://", with: "", options: .caseInsensitive)
        if !cleanedHost.isEmpty {
            return cleanedHost
        }
        return NSLocalizedString(isEditMode ? "Edit Session" : "Create Session", comment: "")
    }

    private var previewEndpoint: String {
        if effectiveDeviceType == .web {
            let trimmed = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "http://192.168.x.x"
            }
            if trimmed.lowercased().hasPrefix("http://") || trimmed.lowercased().hasPrefix("https://") {
                return trimmed
            }
            let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPort.isEmpty && trimmedPort != "80" && trimmedPort != "443" {
                return "http://\(trimmed):\(trimmedPort)"
            }
            return (trimmedPort == "443" ? "https://" : "http://") + trimmed
        }
        let cleanedHost = hostInput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "http://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "web://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "ssh://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "rdp://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "vnc://", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "adb://", with: "", options: .caseInsensitive)
        let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostPart = cleanedHost.isEmpty ? "host" : cleanedHost
        let defaultPort: String = {
            switch effectiveDeviceType {
            case .adb: return "5555"
            case .rdp: return "3389"
            case .vnc: return "5900"
            case .ssh: return "22"
            case .web: return "80"
            }
        }()
        let portPart = trimmedPort.isEmpty ? defaultPort : trimmedPort
        return "\(hostPart):\(portPart)"
    }

    private func performSaveSession() {
        if validateSession() {
            syncInputsToSessionModel()
            applyForceVNCMode()
            if effectiveDeviceType == .ssh {
                SSHKeyStore.shared.saveCredentials(
                    SSHCredentials(
                        password: sshPassword,
                        privateKey: sshPrivateKey,
                        passphrase: sshPassphrase
                    ),
                    for: sessionModel.id
                )
            }
            SessionManager.shared.saveSession(sessionModel)
            dismiss()
        } else {
            showingValidationError = true
        }
    }
    
    init() {
        isEditMode = false
    }

    init(sessionModel: ScrcpySessionModel) {
        _sessionModel = State(initialValue: sessionModel)
        let initialHost = (sessionModel.deviceType == .web && !sessionModel.webOptions.urlString.isEmpty)
            ? sessionModel.webOptions.urlString
            : sessionModel.host
        _hostInput = State(initialValue: initialHost)
        _portInput = State(initialValue: sessionModel.port)
        _selectedProtocol = State(initialValue: sessionModel.deviceType)
        _selectedCompressionLevel = State(initialValue: sessionModel.vncOptions.compressionLevel)
        _selectedQualityLevel = State(initialValue: sessionModel.vncOptions.qualityLevel)
        _selectedVideoCodec = State(initialValue: sessionModel.adbOptions.videoCodec)
        _selectedAudioCodec = State(initialValue: sessionModel.adbOptions.audioCodec)
        _selectedVolumeScale = State(initialValue: sessionModel.adbOptions.volumeScale)
        _selectedRDPResolutionMode = State(initialValue: sessionModel.rdpOptions.resolutionMode)
        _selectedRDPScaleFactor = State(initialValue: sessionModel.rdpOptions.scaleFactor)
        // Initialize toggle states
        _useTailscale = State(initialValue: sessionModel.useTailscale)
        _enableVNCaudio = State(initialValue: sessionModel.vncOptions.enableAudio)
        _enableADBaudio = State(initialValue: sessionModel.adbOptions.enableAudio)
        _startNewDisplay = State(initialValue: sessionModel.adbOptions.startNewDisplay)
        _enableRDPAudio = State(initialValue: sessionModel.rdpOptions.enableAudio)
        _enableRDPH264 = State(initialValue: sessionModel.rdpOptions.enableH264)
        _verifyRDPCertificate = State(initialValue: sessionModel.rdpOptions.verifyCertificate)
        _selectedSSHAuthMethod = State(initialValue: sessionModel.sshOptions.authMethod)
        _selectedSSHThemeId = State(initialValue: sessionModel.sshOptions.themeId)
        _selectedSSHFontSize = State(initialValue: sessionModel.sshOptions.fontSize)
        _webDesktopMode = State(initialValue: sessionModel.webOptions.desktopMode)
        _webAllowSelfSignedCert = State(initialValue: sessionModel.webOptions.allowSelfSignedCert)
        _webDefaultZoom = State(initialValue: sessionModel.webOptions.defaultZoom)
        let savedCreds = SSHKeyStore.shared.loadCredentials(for: sessionModel.id)
        _sshPassword = State(initialValue: savedCreds.password)
        _sshPrivateKey = State(initialValue: savedCreds.privateKey)
        _sshPassphrase = State(initialValue: savedCreds.passphrase)
        isEditMode = true
    }
    
    var body: some View {
        NavigationView {
            Form {
                // Live Liquid Glass Device Preview Hero Card
                Section {
                    HStack(spacing: 14) {
                        LiquidGlassIconBadge(
                            systemName: previewIconName,
                            color: deviceAccent,
                            size: 50,
                            iconSize: 22,
                            cornerRadius: 15
                        )

                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                                Text(previewTitle)
                                    .font(.headline)
                                    .lineLimit(1)

                                Spacer(minLength: 4)

                                Text(protocolBadgeText)
                                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 3.5)
                                    .background(
                                        LiquidGlassProminentBackground(
                                            tint: deviceAccent,
                                            isCapsule: true
                                        )
                                    )
                            }

                            HStack(spacing: 8) {
                                Text(previewEndpoint)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)

                                if useTailscale {
                                    HStack(spacing: 5) {
                                        LiquidGlassPulseBeacon(color: .cyan, isPulsing: true, size: 5.5)
                                        Text("Tailscale")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(.cyan)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .liquidGlassCard(cornerRadius: 99, tint: .cyan, tintOpacity: 0.14)
                                    .transition(.scale.combined(with: .opacity))
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
                .liquidGlassRow()

                Section(header: Text("Remote Device")) {
                    Picker("Protocol", selection: $selectedProtocol) {
                        Text("ADB").tag(SessionDeviceType.adb)
                        Text("VNC").tag(SessionDeviceType.vnc)
                        Text("RDP").tag(SessionDeviceType.rdp)
                        Text("SSH").tag(SessionDeviceType.ssh)
                        Text("Web").tag(SessionDeviceType.web)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: selectedProtocol) { newProtocol in
                        // Strip conflicting scheme prefix if user switches protocol explicitly
                        let stripped = hostInput
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .replacingOccurrences(of: "ssh://", with: "", options: .caseInsensitive)
                            .replacingOccurrences(of: "rdp://", with: "", options: .caseInsensitive)
                            .replacingOccurrences(of: "vnc://", with: "", options: .caseInsensitive)
                            .replacingOccurrences(of: "adb://", with: "", options: .caseInsensitive)
                            .replacingOccurrences(of: "web://", with: "", options: .caseInsensitive)
                        if stripped != hostInput {
                            hostInput = stripped
                        }
                        if newProtocol != .web {
                            let noHttp = hostInput
                                .replacingOccurrences(of: "https://", with: "", options: .caseInsensitive)
                                .replacingOccurrences(of: "http://", with: "", options: .caseInsensitive)
                            if noHttp != hostInput {
                                hostInput = noHttp
                            }
                        }
                        let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        let isStandardPort = trimmedPort.isEmpty || trimmedPort == "5555" || trimmedPort == "5900" || trimmedPort == "3389" || trimmedPort == "22" || trimmedPort == "80" || trimmedPort == "443"
                        if isStandardPort {
                            switch newProtocol {
                            case .adb: portInput = trimmedPort.isEmpty ? "" : "5555"
                            case .vnc: portInput = "5900"
                            case .rdp: portInput = "3389"
                            case .ssh: portInput = "22"
                            case .web: portInput = ""
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        LiquidGlassIconBadge(systemName: "tag.fill", color: .indigo, size: 28, iconSize: 12.5, cornerRadius: 8)
                        TextField("Session Name (Optional)", text: $sessionModel.sessionName)
                            .autocorrectionDisabled()
                    }
                    HStack(spacing: 10) {
                        LiquidGlassIconBadge(systemName: "globe", color: deviceAccent, size: 28, iconSize: 12.5, cornerRadius: 8)
                        TextField(
                            LocalizedStringKey(
                                effectiveDeviceType == .web
                                    ? "URL (e.g. https://192.168.1.1:8006)"
                                    : "Host, IP, or Tailscale MagicDNS"
                            ),
                            text: $hostInput
                        )
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        .autocapitalization(.none)
                    }
                    if effectiveDeviceType != .web {
                        HStack(spacing: 10) {
                            LiquidGlassIconBadge(systemName: "number", color: .orange, size: 28, iconSize: 12.5, cornerRadius: 8)
                            TextField(
                                LocalizedStringKey(
                                    effectiveDeviceType == .adb
                                        ? "Port (Default: 5555)"
                                        : (effectiveDeviceType == .rdp
                                            ? "Port (Default: 3389)"
                                            : (effectiveDeviceType == .ssh ? "Port (Default: 22)" : "Port (Default: 5900)"))
                                ),
                                text: $portInput
                            )
                            .keyboardType(.numberPad)
                        }
                    }
                }
                .liquidGlassRow()
                
                // Show force VNC mode option when ADB is auto-selected
                if isADBAutoSelected {
                    Section {
                        HStack(spacing: 10) {
                            LiquidGlassIconBadge(systemName: "desktopcomputer", color: .blue, size: 28, iconSize: 12.5, cornerRadius: 8)
                            Toggle("Force Switch to VNC mode", isOn: $forceVNCMode.animation(.spring(response: 0.36, dampingFraction: 0.78)))
                        }
                    }
                    .liquidGlassRow()
                }
                
                Section(header: Text("Connection Options")) {
                    HStack(spacing: 10) {
                        LiquidGlassIconBadge(systemName: "network", color: .cyan, size: 28, iconSize: 12.5, cornerRadius: 8)
                        Toggle("Connect over Tailscale", isOn: $useTailscale.animation(.spring(response: 0.36, dampingFraction: 0.78)))
                            .onChange(of: useTailscale) { newValue in
                                sessionModel.useTailscale = newValue
                                if newValue {
                                    // Check if Tailscale Auth Key is set
                                    if appSettings.tailscaleAuthKey.isEmpty {
                                        // If not set, show Tailscale Auth settings
                                        showingTailscaleAuth = true
                                        // Temporarily disable the toggle until auth is set
                                        useTailscale = false
                                        sessionModel.useTailscale = false
                                    }
                                }
                            }
                    }

                    if !useTailscale {
                        Text("Please ensure you have a Tailscale account and the target device is connected to your Tailscale network.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .padding(.top, 2)
                    }

                    if useTailscale {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.green)
                                Text("Tailscale Authentication Configured")
                                    .font(.caption)
                                    .foregroundColor(.green)
                            }
                            Text("This session will connect through Tailscale network")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    
                    if effectiveDeviceType == .adb {
                        Toggle("Force Connect ADB Forward", isOn: $sessionModel.adbOptions.forceAdbForward)
                    }
                }
                .liquidGlassRow()
                
                if effectiveDeviceType == .ssh {
                    Section(header: Text("SSH Session Options")) {
                        TextField("Username (Default: root)", text: $sessionModel.sshOptions.username)
                            .textContentType(.username)
                            .autocapitalization(.none)
                            .autocorrectionDisabled(true)

                        Picker("Authentication", selection: $selectedSSHAuthMethod) {
                            ForEach(SSHAuthMethod.allCases, id: \.self) { method in
                                Text(method.displayName).tag(method)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: selectedSSHAuthMethod) { newValue in
                            sessionModel.sshOptions.authMethod = newValue
                        }

                        if selectedSSHAuthMethod == .password {
                            SecureField("SSH Password", text: $sshPassword)
                                .textContentType(.password)
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 10) {
                                    Text("Private Key (OpenSSH / PEM)")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Button(action: { showingKeyFileImporter = true }) {
                                        Label("Import File", systemImage: "doc.badge.plus")
                                            .font(.caption.weight(.medium))
                                    }
                                    .buttonStyle(.borderless)

                                    Button(action: {
                                        if let clip = UIPasteboard.general.string, !clip.isEmpty {
                                            sshPrivateKey = clip
                                        }
                                    }) {
                                        Label("Paste", systemImage: "doc.on.clipboard")
                                            .font(.caption.weight(.medium))
                                    }
                                    .buttonStyle(.borderless)
                                }

                                ZStack(alignment: .topLeading) {
                                    if sshPrivateKey.isEmpty {
                                        Text("-----BEGIN OPENSSH PRIVATE KEY-----")
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundColor(Color(.tertiaryLabel))
                                            .padding(.top, 8)
                                            .padding(.leading, 5)
                                    }
                                    TextEditor(text: $sshPrivateKey)
                                        .font(.system(.caption2, design: .monospaced))
                                        .autocapitalization(.none)
                                        .autocorrectionDisabled(true)
                                        .frame(minHeight: 96, maxHeight: 140)
                                }
                                .padding(4)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.secondary.opacity(0.08))
                                )

                                if !sshPrivateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    HStack {
                                        Image(systemName: "key.fill")
                                            .foregroundColor(.teal)
                                        Text("Private key loaded (\(sshPrivateKey.count) chars)")
                                            .font(.caption2)
                                            .foregroundColor(.teal)
                                        Spacer()
                                        Button("Clear", role: .destructive) {
                                            sshPrivateKey = ""
                                            sshPassphrase = ""
                                        }
                                        .font(.caption2)
                                        .buttonStyle(.borderless)
                                    }
                                }
                            }
                            .padding(.vertical, 4)

                            SecureField("Key Passphrase (Optional)", text: $sshPassphrase)
                        }

                        TextField("Startup Command (Optional)", text: $sessionModel.sshOptions.startupCommand)
                            .font(.system(.body, design: .monospaced))
                            .autocapitalization(.none)
                            .autocorrectionDisabled(true)

                        Picker("Color Theme", selection: $selectedSSHThemeId) {
                            ForEach(SSHTerminalTheme.all) { theme in
                                Text(theme.name).tag(theme.id)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .onChange(of: selectedSSHThemeId) { newValue in
                            sessionModel.sshOptions.themeId = newValue
                        }

                        HStack {
                            Text("Font Size")
                            Spacer()
                            Text("\(Int(selectedSSHFontSize)) pt")
                                .font(.subheadline.monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $selectedSSHFontSize, in: 10...24, step: 1)
                            .onChange(of: selectedSSHFontSize) { newValue in
                                sessionModel.sshOptions.fontSize = newValue
                            }

                        let cleanedHost = hostInput
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .replacingOccurrences(of: "ssh://", with: "", options: .caseInsensitive)
                        let effectivePort = portInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "22" : portInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        let _ = knownHostRefreshToken
                        if !cleanedHost.isEmpty, let known = SSHKeyStore.shared.knownHost(forHost: cleanedHost, port: effectivePort) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("Trusted Host Key (\(known.keyType))")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(.secondary)
                                    Spacer()
                                    Button("Forget", role: .destructive) {
                                        SSHKeyStore.shared.removeKnownHost(forHost: cleanedHost, port: effectivePort)
                                        knownHostRefreshToken += 1
                                    }
                                    .font(.caption)
                                    .buttonStyle(.borderless)
                                }
                                Text(known.fingerprint)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .liquidGlassRow()
                }

                if effectiveDeviceType == .web {
                    Section(header: Text("Web Browser Options")) {
                        Toggle(isOn: $webDesktopMode) {
                            HStack(spacing: 10) {
                                LiquidGlassIconBadge(systemName: "desktopcomputer", color: .orange, size: 28, iconSize: 12.5, cornerRadius: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("PC Desktop Mode")
                                    Text("Request full desktop layout by default")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }

                        Toggle(isOn: $webAllowSelfSignedCert) {
                            HStack(spacing: 10) {
                                LiquidGlassIconBadge(systemName: "lock.shield", color: .teal, size: 28, iconSize: 12.5, cornerRadius: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Allow Self-Signed HTTPS")
                                    Text("Trust intranet self-signed certificates (NAS, PVE, routers)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }

                        HStack(spacing: 10) {
                            LiquidGlassIconBadge(systemName: "magnifyingglass", color: .blue, size: 28, iconSize: 12.5, cornerRadius: 8)
                            Picker("Default Page Zoom", selection: $webDefaultZoom) {
                                Text("75%").tag(0.75)
                                Text("100%").tag(1.0)
                                Text("125%").tag(1.25)
                                Text("150%").tag(1.5)
                            }
                        }
                    }
                    .liquidGlassRow()
                }

                if effectiveDeviceType == .rdp {
                    Section(header: Text("RDP Session Options")) {
                        TextField("Windows Username", text: $sessionModel.rdpOptions.username)
                            .textContentType(.username)
                            .autocapitalization(.none)
                            .autocorrectionDisabled(true)
                        SecureField("Windows Password", text: $sessionModel.rdpOptions.password)
                            .textContentType(.password)
                        TextField("Domain (Optional)", text: $sessionModel.rdpOptions.domain)
                            .autocapitalization(.none)
                            .autocorrectionDisabled(true)

                        Picker("Resolution", selection: $selectedRDPResolutionMode) {
                            ForEach(RDPResolutionMode.allCases, id: \.self) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .onChange(of: selectedRDPResolutionMode) { newValue in
                            sessionModel.rdpOptions.resolutionMode = newValue
                        }

                        if selectedRDPResolutionMode == .custom {
                            HStack {
                                TextField("Width", text: $sessionModel.rdpOptions.customWidth)
                                    .keyboardType(.numberPad)
                                Text("×")
                                    .foregroundColor(.secondary)
                                TextField("Height", text: $sessionModel.rdpOptions.customHeight)
                                    .keyboardType(.numberPad)
                            }
                        }

                        Picker("Display Scaling (DPI)", selection: $selectedRDPScaleFactor) {
                            Text("100%").tag(100)
                            Text("125%").tag(125)
                            Text("150%").tag(150)
                            Text("200%").tag(200)
                        }
                        .pickerStyle(MenuPickerStyle())
                        .onChange(of: selectedRDPScaleFactor) { newValue in
                            sessionModel.rdpOptions.scaleFactor = newValue
                        }

                        Toggle("H.264 / GFX Acceleration", isOn: $enableRDPH264)
                            .onChange(of: enableRDPH264) { newValue in
                                sessionModel.rdpOptions.enableH264 = newValue
                            }

                        Toggle("Remote Audio (RDPSND)", isOn: $enableRDPAudio)
                            .onChange(of: enableRDPAudio) { newValue in
                                sessionModel.rdpOptions.enableAudio = newValue
                            }

                        Toggle("Verify Server Certificate", isOn: $verifyRDPCertificate)
                            .onChange(of: verifyRDPCertificate) { newValue in
                                sessionModel.rdpOptions.verifyCertificate = newValue
                            }

                        Text("Leave certificate verification off for LAN or Tailscale self-signed Windows hosts.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .liquidGlassRow()
                }
                if effectiveDeviceType == .vnc {
                    Section(header: Text("VNC Session Options")) {
                        TextField("VNC User (Optional)", text: $sessionModel.vncOptions.vncUser)
                            .textContentType(.username)
                            .autocapitalization(.none)
                            .autocorrectionDisabled(true)
                        SecureField("VNC Password", text: $sessionModel.vncOptions.vncPassword)
                            .textContentType(.password)

                        Picker("Compress Level", selection: $selectedCompressionLevel) {
                            ForEach(VNCCompressionLevel.allCases, id: \.self) { level in
                                Text(level.displayName).tag(level)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .onChange(of: selectedCompressionLevel) { newValue in
                            sessionModel.vncOptions.compressionLevel = newValue
                        }

                        Picker("Quality Level", selection: $selectedQualityLevel) {
                            ForEach(VNCQualityLevel.allCases, id: \.self) { level in
                                Text(level.displayName).tag(level)
                            }
                        }
                        .pickerStyle(MenuPickerStyle())
                        .onChange(of: selectedQualityLevel) { newValue in
                            sessionModel.vncOptions.qualityLevel = newValue
                        }

                        Toggle("Enable Audio Streaming", isOn: $enableVNCaudio.animation(.spring(response: 0.36, dampingFraction: 0.78)))
                            .onChange(of: enableVNCaudio) { newValue in
                                sessionModel.vncOptions.enableAudio = newValue
                            }

                        if enableVNCaudio {
                            TextField("Audio Port (Default: 4901)", text: $sessionModel.vncOptions.audioPort)
                                .keyboardType(.numberPad)

                            Stepper(value: $sessionModel.vncOptions.audioBufferMs, in: 50...500, step: 50) {
                                Text("Buffer: \(sessionModel.vncOptions.audioBufferMs) ms")
                            }

                            Text("Receives MP3 audio stream over TCP. Increase buffer if audio breaks.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .liquidGlassRow()
                }
                if effectiveDeviceType == .adb {
                    Section(header: Text("ADB Session Options")) {
                        TextField("Max Screen Size", text: $sessionModel.adbOptions.maxScreenSize)
                            .keyboardType(.numberPad)
                        TextField("Bit Rate, Default: 4M or 4000K", text: $sessionModel.adbOptions.bitRate)
                            .autocapitalization(.none)
                            .autocorrectionDisabled(true)
                            .onChange(of: sessionModel.adbOptions.bitRate) { newValue in
                                if !newValue.isEmpty {
                                    let filteredValue = filterBitRateInput(newValue)
                                    if filteredValue != newValue {
                                        sessionModel.adbOptions.bitRate = filteredValue
                                    }
                                }
                            }
                        Picker("Video Codec", selection: $selectedVideoCodec) {
                            ForEach(ADBVideoCodec.allCases, id: \.self) { codec in
                                Text(codec.rawValue)
                            }
                        }
                        .onChange(of: selectedVideoCodec) { newValue in
                            sessionModel.adbOptions.videoCodec = newValue
                        }
                        TextField("Max FPS, Default: 60", text: $sessionModel.adbOptions.maxFPS)
                            .keyboardType(.numberPad)
                        Toggle("Enable Audio (Android 11+)", isOn: $enableADBaudio.animation(.spring(response: 0.36, dampingFraction: 0.78)))
                            .onChange(of: enableADBaudio) { newValue in
                                sessionModel.adbOptions.enableAudio = newValue
                            }
                        if enableADBaudio {
                            Picker("Audio Codec", selection: $selectedAudioCodec) {
                                ForEach(ADBAudioCodec.allCases, id: \.self) { codec in
                                    Text(codec.rawValue)
                                }
                            }
                            .onChange(of: selectedAudioCodec) { newValue in
                                sessionModel.adbOptions.audioCodec = newValue
                            }
                            HStack {
                                Text("Volume Scale")
                                Spacer()
                                Text(String(format: "%.1fx", selectedVolumeScale))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            Slider(value: $selectedVolumeScale, in: 0...50, step: 0.1)
                                .onChange(of: selectedVolumeScale) { newValue in
                                    sessionModel.adbOptions.volumeScale = newValue
                                }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle("Enable Clipboard Sync", isOn: $sessionModel.adbOptions.enableClipboardSync)
                            Text("Disable on rooted devices or custom ROMs if the connection drops immediately after connect (clipboard SecurityException).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        
                        Toggle("Turn Remote Screen Off After Connected", isOn: $sessionModel.adbOptions.turnScreenOff)
                        
                        Toggle("Lock Remote Screen After Disconnected (Press Power)", isOn: $sessionModel.adbOptions.powerOffOnClose)

                        Toggle("No Cleanup After Disconnected (Keep Screen State)", isOn: $sessionModel.adbOptions.noCleanup)

                        Toggle("Keep Remote Device Awake During Use", isOn: $sessionModel.adbOptions.stayAwake)
                        
                        Toggle("Enable Hardware Decoding", isOn: $sessionModel.adbOptions.enableHardwareDecoding)

                        Toggle("Follow Remote Orientation Change", isOn: $sessionModel.adbOptions.followRemoteOrientation)

                        if !startNewDisplay {
                            HStack {
                                Text("Display ID")
                                Spacer()
                                TextField("0", text: $sessionModel.adbOptions.displayId)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(maxWidth: 120)
                            }
                        }

                        Toggle("Start New Display", isOn: $startNewDisplay.animation(.spring(response: 0.36, dampingFraction: 0.78)))
                            .onChange(of: startNewDisplay) { newValue in
                                sessionModel.adbOptions.startNewDisplay = newValue
                            }

                        if startNewDisplay {
                            HStack {
                                Text("Size:")
                                TextField("Width", text: $sessionModel.adbOptions.displayWidth)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.center)
                                Text("x")
                                    .foregroundColor(.secondary)
                                TextField("Height", text: $sessionModel.adbOptions.displayHeight)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.center)
                                Button(action: {
                                    withAnimation(.spring(response: 0.30, dampingFraction: 0.76)) {
                                        setLocalScreenSize()
                                    }
                                }) {
                                    Text("Sync iPhone Size")
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(.blue)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .liquidGlassCard(cornerRadius: 99, tint: .blue, tintOpacity: 0.10)
                                }
                                .buttonStyle(LiquidGlassPressButtonStyle(scaleAmount: 0.94))
                            }
                            TextField("Display DPI", text: $sessionModel.adbOptions.displayDPI)
                                .keyboardType(.numberPad)
                        }
                    }
                    .liquidGlassRow()
                }
                
                Section {
                    Button(action: {
                        performSaveSession()
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                            Text("Save Session")
                                .fontWeight(.semibold)
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 13)
                        .background(
                            LiquidGlassProminentBackground(
                                tint: deviceAccent,
                                cornerRadius: 15
                            )
                        )
                    }
                    .buttonStyle(LiquidGlassPressButtonStyle())
                    .listRowInsets(EdgeInsets(top: 6, leading: 2, bottom: 10, trailing: 2))
                }
                .listRowBackground(Color.clear)
            }
            .liquidGlassListBackground(
                accent: deviceAccent,
                secondaryAccent: useTailscale ? .cyan : .indigo
            )
            .animation(.spring(response: 0.38, dampingFraction: 0.78), value: effectiveDeviceType)
            .animation(.spring(response: 0.36, dampingFraction: 0.78), value: isADBAutoSelected)
            .animation(.spring(response: 0.36, dampingFraction: 0.78), value: useTailscale)
            .navigationBarTitle(isEditMode ? "Edit Session" : "Create Session", displayMode: .inline)
            .onAppear {
                // Always initialize local inputs from session model when view appears.
                // This ensures values are populated when reopening the editor.
                hostInput = sessionModel.host
                portInput = sessionModel.port
                if isEditMode {
                    selectedProtocol = sessionModel.deviceType
                }

                // Initialize picker state variables
                selectedCompressionLevel = sessionModel.vncOptions.compressionLevel
                selectedQualityLevel = sessionModel.vncOptions.qualityLevel
                selectedVideoCodec = sessionModel.adbOptions.videoCodec
                selectedAudioCodec = sessionModel.adbOptions.audioCodec
                selectedVolumeScale = sessionModel.adbOptions.volumeScale
                selectedRDPResolutionMode = sessionModel.rdpOptions.resolutionMode
                selectedRDPScaleFactor = sessionModel.rdpOptions.scaleFactor

                // Initialize toggle state variables
                useTailscale = sessionModel.useTailscale
                enableVNCaudio = sessionModel.vncOptions.enableAudio
                enableADBaudio = sessionModel.adbOptions.enableAudio
                startNewDisplay = sessionModel.adbOptions.startNewDisplay
                enableRDPAudio = sessionModel.rdpOptions.enableAudio
                enableRDPH264 = sessionModel.rdpOptions.enableH264
                verifyRDPCertificate = sessionModel.rdpOptions.verifyCertificate
                selectedSSHAuthMethod = sessionModel.sshOptions.authMethod
                selectedSSHThemeId = sessionModel.sshOptions.themeId
                selectedSSHFontSize = sessionModel.sshOptions.fontSize
                if isEditMode && sshPassword.isEmpty && sshPrivateKey.isEmpty {
                    let savedCreds = SSHKeyStore.shared.loadCredentials(for: sessionModel.id)
                    sshPassword = savedCreds.password
                    sshPrivateKey = savedCreds.privateKey
                    sshPassphrase = savedCreds.passphrase
                }
            }
            .onChange(of: hostInput) { newValue in
                let lower = newValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower.hasPrefix("ssh://") {
                    selectedProtocol = .ssh
                } else if lower.hasPrefix("rdp://") {
                    selectedProtocol = .rdp
                } else if lower.hasPrefix("vnc://") {
                    selectedProtocol = .vnc
                } else if lower.hasPrefix("adb://") {
                    selectedProtocol = .adb
                }
            }
            .onChange(of: portInput) { newValue in
                let lower = hostInput.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower.hasPrefix("ssh://") || lower.hasPrefix("rdp://") || lower.hasPrefix("vnc://") || lower.hasPrefix("adb://") {
                    return
                }
                if let portNum = Int(newValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    if portNum == 22 {
                        selectedProtocol = .ssh
                    } else if portNum == 3389 {
                        selectedProtocol = .rdp
                    } else if portNum == 5900 {
                        selectedProtocol = .vnc
                    } else if portNum == 5555 {
                        selectedProtocol = .adb
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .buttonStyle(LiquidGlassPressButtonStyle())
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save") {
                        performSaveSession()
                    }
                    .font(.headline)
                    .buttonStyle(LiquidGlassPressButtonStyle())
                }
            }
        }
        .sheet(isPresented: $showingTailscaleAuth) {
            NavigationStack {
                UnifiedTailscaleView()
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") {
                                showingTailscaleAuth = false
                                returnedFromTailscaleAuth = true
                            }
                        }
                    }
            }
        }
        .alert("Validation Error", isPresented: $showingValidationError) {
            Button("OK") { }
        } message: {
            Text(validationErrorMessage)
        }
        .fileImporter(
            isPresented: $showingKeyFileImporter,
            allowedContentTypes: [.data, .plainText, .item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url),
                   let content = String(data: data, encoding: .utf8) {
                    sshPrivateKey = content
                } else {
                    validationErrorMessage = NSLocalizedString("Unable to read SSH private key file as UTF-8 text.", comment: "")
                    showingValidationError = true
                }
            case .failure(let error):
                validationErrorMessage = error.localizedDescription
                showingValidationError = true
            }
        }
        .onChange(of: showingTailscaleAuth) { isShowing in
            if !isShowing && returnedFromTailscaleAuth {
                // Check if auth key was set after returning from Tailscale Auth
                if !appSettings.tailscaleAuthKey.isEmpty {
                    useTailscale = true
                    sessionModel.useTailscale = true
                }
                returnedFromTailscaleAuth = false
            }
        }
        .onAppear {
            // On view appear, if this is edit mode and Tailscale auth key is set,
            // keep the current useTailscale state. If it's create mode and auth key is set,
            // we can optionally suggest using Tailscale but don't force it.
            if isEditMode && sessionModel.useTailscale && appSettings.tailscaleAuthKey.isEmpty {
                // If editing a session that had Tailscale enabled but auth key is now missing,
                // disable Tailscale for safety
                useTailscale = false
                sessionModel.useTailscale = false
            }
        }
    }
    
    private func setLocalScreenSize() {
        // Set display dimensions based on current device screen
        let screen = UIScreen.main
        let bounds = screen.bounds
        let scale = screen.scale
        
        // Calculate pixel dimensions (points * scale = pixels)
        let pixelWidth = bounds.width * scale
        let pixelHeight = bounds.height * scale
        
        // Set the display dimensions to match local screen
        sessionModel.adbOptions.displayWidth = String(Int(pixelWidth))
        sessionModel.adbOptions.displayHeight = String(Int(pixelHeight))
    }
    
    private func setDefaultDisplayDimensions() {
        // Set default display dimensions based on current device screen
        let screen = UIScreen.main
        let bounds = screen.bounds
        
        // Calculate pixel dimensions (points * scale = pixels)
        let pixelWidth = bounds.width
        let pixelHeight = bounds.height
        
        // Set default values if they're empty
        if sessionModel.adbOptions.displayWidth.isEmpty {
            sessionModel.adbOptions.displayWidth = String(Int(pixelWidth))
        }
        if sessionModel.adbOptions.displayHeight.isEmpty {
            sessionModel.adbOptions.displayHeight = String(Int(pixelHeight))
        }
    }
    
    // MARK: - Validation Methods
    
    private func validateSession() -> Bool {
        // Check host
        if hostInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            validationErrorMessage = NSLocalizedString("Please enter a valid host address.", comment: "Validation: invalid host")
            return false
        }
        
        if effectiveDeviceType == .web {
            guard let parsed = ScrcpySessionModel.normalizedWebURL(from: hostInput),
                  let parsedHost = parsed.host, !parsedHost.isEmpty else {
                validationErrorMessage = NSLocalizedString("Please enter a valid web URL or IP address.", comment: "Validation: invalid web url")
                return false
            }
        } else {
            // Check port (ADB defaults to 5555, RDP defaults to 3389, VNC defaults to 5900 when left empty)
            let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPort.isEmpty && !isValidPort(trimmedPort) {
                validationErrorMessage = NSLocalizedString("Please enter a valid port number (1-65535).", comment: "Validation: invalid port range")
                return false
            }
        }

        if effectiveDeviceType == .ssh {
            if selectedSSHAuthMethod == .password {
                if sshPassword.isEmpty {
                    validationErrorMessage = NSLocalizedString("Please enter an SSH password.", comment: "Validation: empty SSH password")
                    return false
                }
            } else {
                if sshPrivateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    validationErrorMessage = NSLocalizedString("Please paste or import an SSH private key.", comment: "Validation: empty SSH private key")
                    return false
                }
            }
        }

        if effectiveDeviceType == .rdp {
            if sessionModel.rdpOptions.resolutionMode == .custom {
                if !isValidPositiveInteger(sessionModel.rdpOptions.customWidth) ||
                   !isValidPositiveInteger(sessionModel.rdpOptions.customHeight) {
                    validationErrorMessage = NSLocalizedString("Please enter a valid display width.", comment: "Validation: invalid width")
                    return false
                }
            }
        }
        
        // Check device-specific fields
        if effectiveDeviceType == .vnc {
            // VNC User is optional, only check password
            if sessionModel.vncOptions.vncPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                validationErrorMessage = NSLocalizedString("Please enter a VNC password.", comment: "Validation: empty VNC password")
                return false
            }
        }
        
        if effectiveDeviceType == .adb {
            // Validate new display settings if enabled
            if sessionModel.adbOptions.startNewDisplay {
                if sessionModel.adbOptions.displayWidth.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                   !isValidPositiveInteger(sessionModel.adbOptions.displayWidth) {
                    validationErrorMessage = NSLocalizedString("Please enter a valid display width.", comment: "Validation: invalid width")
                    return false
                }
                
                if sessionModel.adbOptions.displayHeight.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                   !isValidPositiveInteger(sessionModel.adbOptions.displayHeight) {
                    validationErrorMessage = NSLocalizedString("Please enter a valid display height.", comment: "Validation: invalid height")
                    return false
                }
                
                if !sessionModel.adbOptions.displayDPI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                   !isValidPositiveInteger(sessionModel.adbOptions.displayDPI) {
                    validationErrorMessage = NSLocalizedString("Please enter a valid display DPI.", comment: "Validation: invalid DPI")
                    return false
                }
            }
            
            // Validate max FPS if provided
            if !sessionModel.adbOptions.maxFPS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
               !isValidPositiveInteger(sessionModel.adbOptions.maxFPS) {
                validationErrorMessage = NSLocalizedString("Please enter a valid max FPS value.", comment: "Validation: invalid fps")
                return false
            }
            
            // Validate max screen size if provided
            if !sessionModel.adbOptions.maxScreenSize.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
               !isValidPositiveInteger(sessionModel.adbOptions.maxScreenSize) {
                validationErrorMessage = NSLocalizedString("Please enter a valid max screen size.", comment: "Validation: invalid max screen size")
                return false
            }
        }
        
        // Check Tailscale configuration
        if sessionModel.useTailscale && appSettings.tailscaleAuthKey.isEmpty {
            validationErrorMessage = NSLocalizedString("Tailscale authentication is required but not configured.", comment: "Validation: tailscale not configured")
            return false
        }
        
        return true
    }
    
    private func isValidPort(_ port: String) -> Bool {
        guard let portNumber = Int(port.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return portNumber >= 1 && portNumber <= 65535
    }
    
    private func isValidPositiveInteger(_ value: String) -> Bool {
        guard let intValue = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return intValue > 0
    }
    
    private func detectDeviceType(host: String, port: String) -> SessionDeviceType {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Respect explicit scheme first
        if trimmedHost.hasPrefix("http://") || trimmedHost.hasPrefix("https://") || trimmedHost.hasPrefix("web://") { return .web }
        if trimmedHost.hasPrefix("ssh://") { return .ssh }
        if trimmedHost.hasPrefix("rdp://") { return .rdp }
        if trimmedHost.hasPrefix("vnc://") { return .vnc }
        if trimmedHost.hasPrefix("adb://") { return .adb }
        // Fallback to port-based detection
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        if let portNumber = Int(trimmedPort) {
            if portNumber == 80 || portNumber == 443 {
                return .web
            }
            if portNumber == 22 {
                return .ssh
            }
            if portNumber == 3389 {
                return .rdp
            }
            if portNumber < 5555 ||
               (portNumber >= 5900 && portNumber <= 5909) ||
               (portNumber >= 15900 && portNumber <= 15909) ||
               (portNumber >= 25900 && portNumber <= 25909) {
                return .vnc
            }
            return .adb
        }
        // Default to ADB (scrcpy) when only IP/host is entered without a port
        return .adb
    }
    
    private func syncInputsToSessionModel() {
        let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = portInput.trimmingCharacters(in: .whitespacesAndNewlines)

        if effectiveDeviceType == .web {
            let normalizedURL = ScrcpySessionModel.normalizedWebURL(from: trimmedHost)
            let urlStr = normalizedURL?.absoluteString ?? trimmedHost
            let scheme = normalizedURL?.scheme?.lowercased() ?? "http"
            let parsedHost = normalizedURL?.host ?? trimmedHost
            let parsedPort: String = {
                if let p = normalizedURL?.port {
                    return String(p)
                }
                return (scheme == "https") ? "443" : "80"
            }()
            sessionModel.host = "\(scheme)://\(parsedHost)"
            sessionModel.port = parsedPort
            sessionModel.webOptions.urlString = urlStr
            sessionModel.webOptions.desktopMode = webDesktopMode
            sessionModel.webOptions.allowSelfSignedCert = webAllowSelfSignedCert
            sessionModel.webOptions.defaultZoom = webDefaultZoom
        } else {
            sessionModel.host = trimmedHost
            if trimmedPort.isEmpty {
                switch effectiveDeviceType {
                case .adb: sessionModel.port = "5555"
                case .rdp: sessionModel.port = "3389"
                case .vnc: sessionModel.port = "5900"
                case .ssh: sessionModel.port = "22"
                case .web: sessionModel.port = "80"
                }
            } else {
                sessionModel.port = trimmedPort
            }
        }
        sessionModel.rdpOptions.resolutionMode = selectedRDPResolutionMode
        sessionModel.rdpOptions.scaleFactor = selectedRDPScaleFactor
        sessionModel.rdpOptions.enableAudio = enableRDPAudio
        sessionModel.rdpOptions.enableH264 = enableRDPH264
        sessionModel.rdpOptions.verifyCertificate = verifyRDPCertificate
        sessionModel.sshOptions.authMethod = selectedSSHAuthMethod
        sessionModel.sshOptions.themeId = selectedSSHThemeId
        sessionModel.sshOptions.fontSize = selectedSSHFontSize
        if sessionModel.sshOptions.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sessionModel.sshOptions.username = "root"
        }
    }
    
    private func applyForceVNCMode() {
        // Ensure saved host preserves the chosen protocol even on non-standard ports
        let lower = sessionModel.host.lowercased()
        let hasExplicitScheme = lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("web://") || lower.hasPrefix("ssh://") || lower.hasPrefix("rdp://") || lower.hasPrefix("vnc://") || lower.hasPrefix("adb://")
        if !hasExplicitScheme && sessionModel.deviceType != effectiveDeviceType {
            switch effectiveDeviceType {
            case .web: sessionModel.host = "http://" + sessionModel.host
            case .ssh: sessionModel.host = "ssh://" + sessionModel.host
            case .rdp: sessionModel.host = "rdp://" + sessionModel.host
            case .vnc: sessionModel.host = "vnc://" + sessionModel.host
            case .adb: sessionModel.host = "adb://" + sessionModel.host
            }
        }
    }
}

struct CreateSessionView_Previews: PreviewProvider {
    static var previews: some View {
        SessionCreateView()
    }
}

private func filterBitRateInput(_ input: String) -> String {
    // If it's a valid number, return as is
    if let _ = Int(input) {
        return input
    }
    
    // Check if it ends with K or M (case insensitive)
    let upperInput = input.uppercased()
    if upperInput.hasSuffix("K") || upperInput.hasSuffix("M") {
        let numberPart = String(input.dropLast())
        if let _ = Int(numberPart) {
            return input
        }
    }
    
    // Filter out invalid characters, keeping only numbers and K/M
    let filtered = input.filter { char in
        char.isNumber || char.uppercased() == "K" || char.uppercased() == "M"
    }
    
    // If the filtered string ends with K or M, ensure there are numbers before it
    if filtered.uppercased().hasSuffix("K") || filtered.uppercased().hasSuffix("M") {
        let numberPart = String(filtered.dropLast())
        if let _ = Int(numberPart) {
            return filtered
        }
    }
    
    // If we have numbers, return just the numbers
    if let _ = Int(filtered) {
        return filtered
    }
    
    return ""
}
