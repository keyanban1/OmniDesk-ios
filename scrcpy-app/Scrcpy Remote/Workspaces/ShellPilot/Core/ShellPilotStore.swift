//
//  ShellPilotStore.swift
//  OmniDesk
//
//  Central @MainActor state store, legacy LinkDesk SSH auto-migration,
//  multi-tab concurrent SSH terminal engine, SFTP & port-forwarding bridge client.
//

import Combine
import Foundation
import ObjectiveC
import SwiftTerm
import SwiftUI
import UIKit

enum ShellPilotTab: Int, Hashable {
    case hosts = 0
    case terminals = 1
    case sftp = 2
    case toolbox = 3
}

// MARK: - SwiftTerm Subclass (Continuous Backspace Fix)

final class ShellPilotTerminalView: TerminalView {
    private static let backspaceSentinel = "\u{200B}"
    private let emptyKeyboardInputView = UIView(frame: .zero)
    nonisolated(unsafe) var isSuppressingSentinelSend: Bool = false

    /// When true, `inputView` returns a zero-size dummy view so UIKit selection handles
    /// and Copy/Paste menus can remain active without raising the iOS software keyboard.
    nonisolated(unsafe) var suppressSystemKeyboard: Bool = false

    var isSystemKeyboardActive: Bool {
        isFirstResponder && !suppressSystemKeyboard
    }

    func showSystemKeyboard() {
        suppressSystemKeyboard = false
        if isFirstResponder {
            reloadInputViews()
        } else {
            _ = becomeFirstResponder()
        }
    }

    func hideSystemKeyboard() {
        suppressSystemKeyboard = false
        if isFirstResponder {
            _ = resignFirstResponder()
        }
    }

    private static let installHasTextOverrideOnce: Void = {
        let selector = NSSelectorFromString("hasText")
        let block: @convention(block) (AnyObject) -> Bool = { _ in true }
        let imp = imp_implementationWithBlock(block)
        if let superMethod = class_getInstanceMethod(TerminalView.self, selector),
           let typeEncoding = method_getTypeEncoding(superMethod) {
            class_addMethod(ShellPilotTerminalView.self, selector, imp, typeEncoding)
        } else {
            class_addMethod(ShellPilotTerminalView.self, selector, imp, "B@:")
        }
    }()

    private static let installInputViewOverrideOnce: Void = {
        let selector = NSSelectorFromString("inputView")
        let block: @convention(block) (AnyObject) -> UIView? = { obj in
            if let tv = obj as? ShellPilotTerminalView, tv.suppressSystemKeyboard {
                return tv.emptyKeyboardInputView
            }
            return nil
        }
        let imp = imp_implementationWithBlock(block)
        if let superMethod = class_getInstanceMethod(TerminalView.self, selector),
           let typeEncoding = method_getTypeEncoding(superMethod) {
            class_addMethod(ShellPilotTerminalView.self, selector, imp, typeEncoding)
        } else {
            class_addMethod(ShellPilotTerminalView.self, selector, imp, "@@:")
        }
    }()

    static func installWorkarounds() {
        _ = installHasTextOverrideOnce
        _ = installInputViewOverrideOnce
    }

    private var currentCursorOffset: Int {
        guard let start = selectedTextRange?.start else { return 0 }
        return offset(from: beginningOfDocument, to: start)
    }

    func ensureBackspaceSentinel(minOffset: Int = 1) {
        guard markedTextRange == nil,
              !controlModifier,
              !metaModifier,
              selectedTextRange?.isEmpty != false else {
            return
        }
        let cur = currentCursorOffset
        guard cur < minOffset else { return }
        let padding = String(repeating: Self.backspaceSentinel, count: minOffset - cur)
        isSuppressingSentinelSend = true
        defer { isSuppressingSentinelSend = false }
        insertText(padding)
    }

    override func deleteBackward() {
        if markedTextRange == nil,
           !controlModifier,
           !metaModifier,
           selectedTextRange?.isEmpty != false,
           currentCursorOffset <= 1 {
            ensureBackspaceSentinel(minOffset: 2)
        }
        super.deleteBackward()
    }

    private static func unwrapOptional(_ value: Any) -> Any? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .optional else { return value }
        return mirror.children.first?.value
    }

    private static func inspectSelectionObjectForActive(_ raw: Any) -> Bool {
        guard let service = unwrapOptional(raw) else { return false }
        var sm: Mirror? = Mirror(reflecting: service)
        while let current = sm {
            for child in current.children {
                guard let label = child.label else { continue }
                let lower = label.lowercased()
                if lower == "active" || lower == "_active" ||
                   lower == "isactive" || lower == "_isactive" ||
                   lower == "hasselectionrange" || lower == "_hasselectionrange" {
                    if let flag = unwrapOptional(child.value) as? Bool {
                        return flag
                    }
                }
            }
            sm = current.superclassMirror
        }
        return false
    }

    /// Detects whether SwiftTerm currently has an active text selection (handles visible),
    /// matching `SSHTerminalViewControl` in the original SSH terminal.
    var isTerminalSelectionActive: Bool {
        if let selRange = selectedTextRange, !selRange.isEmpty {
            return true
        }

        var mirror: Mirror? = Mirror(reflecting: self)
        while let current = mirror {
            for child in current.children {
                guard let label = child.label else { continue }
                let lower = label.lowercased()
                if lower == "selection" || lower == "_selection" {
                    if Self.inspectSelectionObjectForActive(child.value) {
                        return true
                    }
                } else if (lower.contains("selection") || lower.contains("handle")) &&
                          (lower.contains("drag") || lower.contains("active")) {
                    if let flag = Self.unwrapOptional(child.value) as? Bool, flag {
                        return true
                    }
                    if lower.contains("drag"), Self.unwrapOptional(child.value) != nil {
                        return true
                    }
                }
            }
            mirror = current.superclassMirror
        }

        for subview in subviews where !subview.isHidden && subview.alpha > 0.01 {
            let typeName = String(describing: type(of: subview)).lowercased()
            if typeName.contains("selection") || typeName.contains("handle") {
                return true
            }
        }
        if let sublayers = layer.sublayers {
            for sublayer in sublayers where !sublayer.isHidden && sublayer.opacity > 0.01 {
                let name = (sublayer.name ?? "").lowercased()
                let typeName = String(describing: type(of: sublayer)).lowercased()
                if name.contains("selection") || name.contains("handle") ||
                   typeName.contains("selection") || typeName.contains("handle") {
                    return true
                }
            }
        }

        for subview in subviews {
            for gr in subview.gestureRecognizers ?? [] {
                if (gr is UIPanGestureRecognizer || gr is UILongPressGestureRecognizer) &&
                   (gr.state == .began || gr.state == .changed) {
                    return true
                }
            }
        }
        for gr in gestureRecognizers ?? [] {
            if gr is UILongPressGestureRecognizer,
               gr.name != "ShellWordSelectLongPress",
               (gr.state == .began || gr.state == .changed) {
                return true
            }
        }
        return false
    }
}

// MARK: - Multi-Tab Terminal Session

enum ShellTerminalConnectionState: Equatable {
    case idle
    case connecting
    case connected(route: String, address: String)
    case hostKeyMismatch(ShellHostKeyMismatchInfo)
    case disconnected(reason: String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isConnecting: Bool {
        if case .connecting = self { return true }
        return false
    }

    var statusColor: SwiftUI.Color {
        switch self {
        case .connected: return .green
        case .connecting: return .orange
        case .hostKeyMismatch: return .yellow
        case .disconnected, .idle: return .gray
        }
    }

    var shortLabel: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "连接中…"
        case .connected(let route, _):
            return route == "tailscale" ? "Tailscale" : "直连"
        case .hostKeyMismatch: return "指纹校验"
        case .disconnected: return "已断开"
        }
    }
}

@MainActor
final class ShellTerminalTab: ObservableObject, Identifiable {
    let id = UUID()
    let hostId: String

    @Published var title: String
    @Published var state: ShellTerminalConnectionState = .idle
    @Published var activeThemeId: String
    @Published var fontSize: Double
    @Published var ctrlActive: Bool = false
    @Published var ctrlLocked: Bool = false
    @Published var altActive: Bool = false
    @Published var terminalTitle: String = ""

    var lastCols: Int = 80
    var lastRows: Int = 24
    private var lastCtrlTap: Date = .distantPast
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var isManualDisconnect: Bool = false
    private var pendingOutput: [[UInt8]] = []
    private var pendingOutputBytes: Int = 0
    private var typedLineBuffer: String = ""
    private var recentOutputTail: String = ""
    private var rawTranscriptChunks: [String] = []
    private var rawTranscriptCharCount: Int = 0
    private var appliedThemeId: String = ""
    private var appliedFontSize: Double = 0
    private static let ansiRegex = try? NSRegularExpression(pattern: "\\x1B\\[[0-9;?]*[ -/]*[@-~]|\\x1B\\][^\\x07\\x1B]*(?:\\x07|\\x1B\\\\)", options: [])
    var wasConnectedBeforeBackground: Bool = false

    /// Persistent SwiftTerm view owned by this tab so switching tabs preserves scrollback and screen state.
    private var ownedTerminalView: ShellPilotTerminalView?
    private var terminalDelegateProxy: TerminalBridgeProxy?

    init(host: ShellHostProfile) {
        self.hostId = host.id
        self.title = host.displayName
        self.activeThemeId = host.themeId
        self.fontSize = max(10.0, min(26.0, host.fontSize))
    }

    var activeTheme: SSHTerminalTheme {
        SSHTerminalTheme.theme(for: activeThemeId)
    }

    func ensureTerminalView() -> ShellPilotTerminalView {
        if let existing = ownedTerminalView {
            return existing
        }
        ShellPilotTerminalView.installWorkarounds()
        let tv = ShellPilotTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        // Disable SwiftTerm's built-in TerminalAccessory so it never stacks a duplicate row above our SwiftUI extraKeysBar.
        tv.inputAccessoryView = nil
        tv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        tv.allowMouseReporting = true
        tv.optionAsMetaKey = true
        tv.autocorrectionType = .no
        tv.autocapitalizationType = .none
        tv.spellCheckingType = .no
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.smartInsertDeleteType = .no
        tv.keyboardAppearance = activeTheme.isDark ? .dark : .light

        let proxy = TerminalBridgeProxy(tab: self)
        tv.terminalDelegate = proxy
        self.terminalDelegateProxy = proxy
        self.ownedTerminalView = tv

        applyThemeAndFont(to: tv)

        if !pendingOutput.isEmpty {
            for chunk in pendingOutput {
                tv.feed(byteArray: chunk[...])
            }
            pendingOutput.removeAll()
            pendingOutputBytes = 0
        }
        return tv
    }

    func applyThemeAndFont(to explicitView: ShellPilotTerminalView? = nil, force: Bool = false) {
        guard let tv = explicitView ?? ownedTerminalView else { return }
        if !force && explicitView == nil && appliedThemeId == activeThemeId && appliedFontSize == fontSize {
            return
        }
        appliedThemeId = activeThemeId
        appliedFontSize = fontSize
        let theme = activeTheme
        tv.font = UIFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular)
        tv.nativeForegroundColor = theme.foregroundUIColor
        tv.nativeBackgroundColor = theme.backgroundUIColor
        tv.caretColor = theme.cursorUIColor
        tv.backgroundColor = theme.backgroundUIColor
        tv.keyboardAppearance = theme.isDark ? .dark : .light
        tv.installColors(theme.swiftTermAnsiColors)
    }

    func connect(trustChangedHostKey: Bool = false) {
        disconnect(silent: true)
        isManualDisconnect = false
        state = .connecting

        if let tv = ownedTerminalView {
            let term = tv.getTerminal()
            if term.cols > 0 && term.rows > 0 {
                lastCols = term.cols
                lastRows = term.rows
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try BridgeClient.shared.ensureRunning()
                guard let wsURL = BridgeClient.shared.buildShellTerminalWSURL() else {
                    self.state = .disconnected(reason: "内置 Go 核心未就绪")
                    return
                }
                guard let host = ShellPilotStore.shared.hosts.first(where: { $0.id == self.hostId }) else {
                    self.state = .disconnected(reason: "主机配置不存在或已被删除")
                    return
                }
                self.title = host.displayName
                let payload = try ShellPilotStore.shared.buildPayload(
                    for: host,
                    trustChangedHostKey: trustChangedHostKey
                )

                let task = URLSession.shared.webSocketTask(with: wsURL)
                self.wsTask = task
                task.resume()

                let startFrame = ShellTerminalStartPayload(
                    host: payload,
                    cols: max(20, self.lastCols),
                    rows: max(10, self.lastRows),
                    term: "xterm-256color",
                    startupCommand: host.startupCommand
                )
                let startJSON = try JSONEncoder().encode(startFrame)
                let startStr = String(data: startJSON, encoding: .utf8) ?? "{}"
                try await task.send(.string(startStr))

                AppLogger.shared.info("shell", "Opening terminal tab '\(host.displayName)' (\(self.lastCols)x\(self.lastRows))")
                self.startReceiveLoop(task: task, host: host)
            } catch {
                AppLogger.shared.error("shell", "Terminal connect error: \(error.localizedDescription)")
                self.state = .disconnected(reason: error.localizedDescription)
            }
        }
    }

    func reconnect(trustChangedHostKey: Bool = false) {
        if let tv = ownedTerminalView {
            let clearSeq = Array("\u{1B}[2J\u{1B}[3J\u{1B}[H".utf8)
            tv.feed(byteArray: clearSeq[...])
        }
        connect(trustChangedHostKey: trustChangedHostKey)
    }

    func resignKeyboard() {
        ownedTerminalView?.hideSystemKeyboard()
    }

    func disconnect(silent: Bool = false) {
        isManualDisconnect = true
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        if !silent {
            state = .disconnected(reason: "连接已关闭")
        }
    }

    func sendText(_ text: String, recordInHistory: Bool = false) {
        guard !text.isEmpty else { return }
        if recordInHistory {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 2 && !looksLikePasswordPrompt {
                ShellPilotStore.shared.recordCommandHistory(hostId: hostId, command: trimmed)
            }
            typedLineBuffer = ""
            sendBytes(Array(text.utf8), trackForHistory: false)
        } else {
            sendBytes(Array(text.utf8), trackForHistory: true)
        }
    }

    func sendBytes(_ bytes: [UInt8], trackForHistory: Bool = true) {
        guard !bytes.isEmpty, let task = wsTask else { return }
        if trackForHistory {
            updateHistoryBuffer(with: bytes)
        }
        let data = Data(bytes)
        task.send(.data(data)) { [weak self] error in
            if let error {
                Task { @MainActor [weak self] in
                    AppLogger.shared.warn("shell", "WS send bytes failed: \(error.localizedDescription)")
                    guard let self, self.wsTask === task else { return }
                    if self.state.isConnected {
                        self.state = .disconnected(reason: "连接已断开，请点击重连")
                    }
                }
            }
        }
    }

    func verifyOrReconnectAfterForeground() {
        if case .disconnected = state {
            AppLogger.shared.info("shell", "Auto-reconnecting terminal tab '\(title)' after foreground resume")
            connect()
            return
        }
        guard state.isConnected, let task = wsTask else { return }
        task.sendPing { [weak self] error in
            if error != nil {
                Task { @MainActor [weak self] in
                    guard let self, self.wsTask === task else { return }
                    AppLogger.shared.info("shell", "Terminal tab '\(self.title)' ping failed after foreground; reconnecting")
                    self.connect()
                }
            }
        }
    }

    private var looksLikePasswordPrompt: Bool {
        let lower = recentOutputTail.lowercased()
        return lower.contains("password:")
            || lower.contains("passphrase")
            || lower.contains("[sudo]")
            || lower.contains("verification code")
            || lower.contains("enter pin")
    }

    private func updateHistoryBuffer(with bytes: [UInt8]) {
        // Ignore escape sequences (arrows, F-keys, Home/End, etc.)
        if bytes.first == 0x1B {
            return
        }
        // Ctrl+C / Ctrl+D / Ctrl+U / Ctrl+Z clears current command line buffer
        if bytes.count == 1, let b = bytes.first {
            switch b {
            case 0x03, 0x04, 0x15, 0x1A:
                typedLineBuffer = ""
                return
            case 0x7F, 0x08:
                if !typedLineBuffer.isEmpty {
                    typedLineBuffer.removeLast()
                }
                return
            case 0x0D, 0x0A:
                let cmd = typedLineBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                typedLineBuffer = ""
                if cmd.count >= 2 && cmd.count <= 300 && !looksLikePasswordPrompt {
                    ShellPilotStore.shared.recordCommandHistory(hostId: hostId, command: cmd)
                }
                return
            case 0x09:
                // Tab auto-completion invalidates local guess until user completes/edits
                return
            default:
                if b < 0x20 { return }
            }
        }

        if let str = String(bytes: bytes, encoding: .utf8) {
            for ch in str {
                if ch == "\r" || ch == "\n" {
                    let cmd = typedLineBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    typedLineBuffer = ""
                    if cmd.count >= 2 && cmd.count <= 300 && !looksLikePasswordPrompt {
                        ShellPilotStore.shared.recordCommandHistory(hostId: hostId, command: cmd)
                    }
                } else if ch == "\u{7F}" || ch == "\u{08}" {
                    if !typedLineBuffer.isEmpty {
                        typedLineBuffer.removeLast()
                    }
                } else if !ch.isNewline, let scalar = ch.unicodeScalars.first, scalar.value >= 0x20 {
                    if typedLineBuffer.count < 320 {
                        typedLineBuffer.append(ch)
                    }
                }
            }
        }
    }

    func sendResize(cols: Int, rows: Int) {
        let clampedCols = max(20, cols)
        let clampedRows = max(10, rows)
        if clampedCols == lastCols && clampedRows == lastRows { return }
        lastCols = clampedCols
        lastRows = clampedRows
        guard state.isConnected, let task = wsTask else { return }
        let frame = ShellTerminalResizePayload(cols: clampedCols, rows: clampedRows)
        guard let data = try? JSONEncoder().encode(frame),
              let str = String(data: data, encoding: .utf8) else { return }
        task.send(.string(str)) { _ in }
    }

    func toggleCtrlModifier() {
        let now = Date()
        let isDoubleTap = now.timeIntervalSince(lastCtrlTap) < 0.35
        lastCtrlTap = now

        if isDoubleTap {
            ctrlLocked.toggle()
            ctrlActive = ctrlLocked
        } else if ctrlLocked {
            ctrlLocked = false
            ctrlActive = false
        } else {
            ctrlActive.toggle()
        }
        ownedTerminalView?.controlModifier = ctrlActive || ctrlLocked
    }

    func toggleAltModifier() {
        altActive.toggle()
        ownedTerminalView?.metaModifier = altActive
    }

    func clearOneShotModifiersIfNeeded() {
        if ctrlActive && !ctrlLocked {
            ctrlActive = false
            ownedTerminalView?.controlModifier = false
        }
        if altActive {
            altActive = false
            ownedTerminalView?.metaModifier = false
        }
    }

    func adjustFontSize(delta: Double) {
        fontSize = max(10.0, min(26.0, fontSize + delta))
        applyThemeAndFont()
    }

    func setTheme(_ themeId: String) {
        activeThemeId = themeId
        applyThemeAndFont()
        ShellPilotStore.shared.updateHostTheme(hostId: hostId, themeId: themeId)
    }

    private func feedOutput(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        if let chunk = String(bytes: bytes, encoding: .utf8) {
            let combined = recentOutputTail + chunk
            if combined.count > 200 {
                recentOutputTail = String(combined.suffix(200))
            } else {
                recentOutputTail = combined
            }
            appendToTranscript(chunk)
        }
        if let tv = ownedTerminalView {
            tv.feed(byteArray: bytes[...])
        } else {
            pendingOutput.append(bytes)
            pendingOutputBytes += bytes.count
            while pendingOutputBytes > 256 * 1024 && !pendingOutput.isEmpty {
                pendingOutputBytes -= pendingOutput.removeFirst().count
            }
        }
    }

    private func appendToTranscript(_ raw: String) {
        // Store raw chunks in a bounded ring buffer and strip ANSI lazily on search/export
        // so high-throughput terminal output never runs regexes on @MainActor.
        rawTranscriptChunks.append(raw)
        rawTranscriptCharCount += raw.count
        while rawTranscriptCharCount > 160_000 && rawTranscriptChunks.count > 1 {
            let dropped = rawTranscriptChunks.removeFirst()
            rawTranscriptCharCount -= dropped.count
        }
    }

    var currentTranscript: String {
        let joined = rawTranscriptChunks.joined()
        let stripped: String
        if let regex = Self.ansiRegex {
            let ns = joined as NSString
            stripped = regex.stringByReplacingMatches(
                in: joined,
                options: [],
                range: NSRange(location: 0, length: ns.length),
                withTemplate: ""
            )
        } else {
            stripped = joined
        }
        let cleaned = stripped.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "")
        if cleaned.count > 120_000 {
            return String(cleaned.suffix(120_000))
        }
        return cleaned
    }

    func searchTranscript(query: String) -> [ShellTranscriptMatch] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let lines = currentTranscript.components(separatedBy: .newlines)
        var results: [ShellTranscriptMatch] = []
        for (idx, line) in lines.enumerated() {
            if line.localizedCaseInsensitiveContains(q) {
                results.append(ShellTranscriptMatch(id: idx + 1, lineNumber: idx + 1, text: line))
            }
        }
        return results.reversed()
    }

    func exportTranscriptFile() -> URL? {
        let safeName = title.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let fileName = "ShellPilot-\(safeName)-\(fmt.string(from: Date())).log"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ShellPilotLogs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(fileName)
        let transcript = currentTranscript
        let content = transcript.isEmpty ? "(当前终端暂无可导出的输出记录)" : transcript
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    private func startReceiveLoop(task: URLSessionWebSocketTask, host: ShellHostProfile) {
        receiveTask?.cancel()
        receiveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    switch message {
                    case .data(let data):
                        self.feedOutput([UInt8](data))
                    case .string(let text):
                        self.handleServerJSON(text, host: host)
                    @unknown default:
                        break
                    }
                } catch {
                    if !self.isManualDisconnect {
                        if case .hostKeyMismatch = self.state {
                            // Preserve mismatch alert state
                        } else if case .disconnected = self.state {
                            // Keep explicit server error
                        } else {
                            self.state = .disconnected(reason: error.localizedDescription)
                        }
                    }
                    break
                }
            }
        }
    }

    private func handleServerJSON(_ text: String, host: ShellHostProfile) {
        guard let data = text.data(using: .utf8),
              let event = try? JSONDecoder().decode(ShellTerminalServerEvent.self, from: data) else {
            return
        }
        switch event.type {
        case "connected":
            let route = event.route ?? "lan"
            let address = event.resolvedAddress ?? host.endpointSubtitle
            state = .connected(route: route, address: address)
            if let fp = event.fingerprint, !fp.isEmpty {
                let targetHost = Self.extractHostOnly(from: address, fallback: host.primaryAddress)
                SSHKeyStore.shared.recordKnownHost(
                    host: targetHost,
                    port: "\(host.port)",
                    fingerprint: fp,
                    keyType: event.keyType ?? "ssh"
                )
            }
            AppLogger.shared.info("shell", "Terminal '\(host.displayName)' connected via \(route) (\(address))")

        case "host_key_mismatch":
            let info = ShellHostKeyMismatchInfo(
                hostAddress: event.hostAddress ?? host.endpointSubtitle,
                expectedFingerprint: event.resolvedExpectedFingerprint ?? "",
                actualFingerprint: event.resolvedActualFingerprint ?? "",
                keyType: event.keyType ?? "ssh"
            )
            state = .hostKeyMismatch(info)
            AppLogger.shared.warn("shell", "TOFU host key mismatch for \(info.hostAddress)")

        case "os_info":
            if let vendorId = event.vendorId, !vendorId.isEmpty {
                ShellPilotStore.shared.updateHostOS(
                    hostId: host.id,
                    vendorId: vendorId,
                    displayName: event.displayName ?? ""
                )
            }

        case "error":
            let msg = event.message ?? "SSH 连接失败"
            state = .disconnected(reason: msg)
            AppLogger.shared.error("shell", "Terminal error '\(host.displayName)': \(msg)")

        case "closed":
            let msg = event.message ?? "远程会话已结束"
            state = .disconnected(reason: msg)

        default:
            break
        }
    }

    private static func extractHostOnly(from address: String, fallback: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        if trimmed.hasPrefix("[") {
            if let end = trimmed.firstIndex(of: "]") {
                return String(trimmed[trimmed.index(after: trimmed.startIndex)..<end])
            }
        }
        if let colon = trimmed.lastIndex(of: ":"), trimmed.filter({ $0 == ":" }).count == 1 {
            return String(trimmed[..<colon])
        }
        return trimmed
    }

    // MARK: - SwiftTerm Delegate Proxy

    private final class TerminalBridgeProxy: NSObject, TerminalViewDelegate {
        weak var tab: ShellTerminalTab?

        init(tab: ShellTerminalTab) {
            self.tab = tab
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            Task { @MainActor [weak self] in
                self?.tab?.sendResize(cols: newCols, rows: newRows)
            }
        }

        func setTerminalTitle(source: TerminalView, title: String) {
            Task { @MainActor [weak self] in
                self?.tab?.terminalTitle = title
            }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            if let custom = source as? ShellPilotTerminalView {
                if custom.isSuppressingSentinelSend {
                    return
                }
                if data.count == 1, let first = data.first, first == 0x7F || first == 0x08 {
                    DispatchQueue.main.async {
                        custom.ensureBackspaceSentinel(minOffset: 1)
                    }
                }
            }
            let bytes = Array(data)
            Task { @MainActor [weak self] in
                guard let tab = self?.tab else { return }
                tab.sendBytes(bytes)
                tab.clearOneShotModifiersIfNeeded()
            }
        }

        func scrolled(source: TerminalView, position: Double) {}

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            if let url = URL(string: link) {
                Task { @MainActor in
                    UIApplication.shared.open(url)
                }
            }
        }

        func bell(source: TerminalView) {
            Task { @MainActor in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let text = String(data: content, encoding: .utf8) {
                Task { @MainActor in
                    UIPasteboard.general.string = text
                }
            }
        }

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

// MARK: - Central ShellPilot Store

struct ShellPendingAuthRequest: Identifiable, Equatable {
    enum Destination: Equatable {
        case terminal(forceNewTab: Bool)
        case sftp
    }
    let id = UUID()
    let host: ShellHostProfile
    let destination: Destination
    let reason: String?
}

@MainActor
final class ShellPilotStore: ObservableObject {
    static let shared = ShellPilotStore()

    @Published var hosts: [ShellHostProfile] = []
    @Published var keys: [ShellKeyItem] = []
    @Published var snippets: [ShellSnippet] = []
    @Published var forwardRules: [ShellPortForwardProfile] = []
    @Published var commandHistoryByHost: [String: [String]] = [:]

    @Published var probeResults: [String: ShellProbeResult] = [:]
    @Published var probingHostIds: Set<String> = []
    @Published var activeForwards: [String: ShellForwardStatus] = [:]

    @Published var selectedTab: ShellPilotTab = .hosts
    @Published var selectedSFTPHostId: String = ""

    @Published var terminalTabs: [ShellTerminalTab] = []
    @Published var activeTerminalTabId: UUID? = nil
    @Published var isTerminalPresented: Bool = false

    @Published var actionNotice: String? = nil
    @Published var errorMessage: String? = nil
    @Published var pendingAuthRequest: ShellPendingAuthRequest? = nil

    private var hasBootstrapped: Bool = false
    private var tsSyncCancellable: AnyCancellable?
    private var lastTailscaleRunning: Bool = false

    private enum Keys {
        static let hosts = "omnidesk.shellpilot.hosts_v1"
        static let keys = "omnidesk.shellpilot.keys_v1"
        static let snippets = "omnidesk.shellpilot.snippets_v1"
        static let forwards = "omnidesk.shellpilot.forwards_v1"
        static let commandHistory = "omnidesk.shellpilot.cmd_history_v1"
    }

    static let defaultSnippets: [ShellSnippet] = [
        ShellSnippet(group: "系统监控", title: "系统资源 (htop/top)", command: "htop || top", sendEnter: true),
        ShellSnippet(group: "系统监控", title: "磁盘空间 (df -h)", command: "df -h", sendEnter: true),
        ShellSnippet(group: "系统监控", title: "内存使用 (free -h)", command: "free -h", sendEnter: true),
        ShellSnippet(group: "系统监控", title: "监听端口 (ss -tulpn)", command: "ss -tulpn", sendEnter: true),
        ShellSnippet(group: "文件与终端", title: "列出目录 (ls -la)", command: "ls -la", sendEnter: true),
        ShellSnippet(group: "文件与终端", title: "恢复 Tmux 会话", command: "tmux attach || tmux", sendEnter: true),
        ShellSnippet(group: "文件与终端", title: "清屏 (clear)", command: "clear", sendEnter: true),
        ShellSnippet(group: "容器与服务", title: "Docker 容器列表", command: "docker ps -a", sendEnter: true),
        ShellSnippet(group: "容器与服务", title: "Systemd 失败服务", command: "systemctl --failed", sendEnter: true)
    ]

    private init() {
        let ud = UserDefaults.standard
        if let data = ud.data(forKey: Keys.hosts),
           var decoded = try? JSONDecoder().decode([ShellHostProfile].self, from: data) {
            var cleanedLegacyGroup = false
            for idx in decoded.indices {
                if decoded[idx].groupName == "从 LinkDesk 迁移" {
                    decoded[idx].groupName = "默认分组"
                    cleanedLegacyGroup = true
                }
            }
            self.hosts = decoded
            if cleanedLegacyGroup, let updatedData = try? JSONEncoder().encode(decoded) {
                ud.set(updatedData, forKey: Keys.hosts)
            }
        }
        if let data = ud.data(forKey: Keys.keys),
           let decoded = try? JSONDecoder().decode([ShellKeyItem].self, from: data) {
            self.keys = decoded
        }
        if let data = ud.data(forKey: Keys.snippets),
           let decoded = try? JSONDecoder().decode([ShellSnippet].self, from: data),
           !decoded.isEmpty {
            self.snippets = decoded
        } else {
            self.snippets = Self.defaultSnippets
        }
        if let data = ud.data(forKey: Keys.forwards),
           let decoded = try? JSONDecoder().decode([ShellPortForwardProfile].self, from: data) {
            self.forwardRules = decoded
        }
        if let data = ud.data(forKey: Keys.commandHistory),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            self.commandHistoryByHost = decoded
        }
        self.selectedSFTPHostId = hosts.first?.id ?? ""
        self.lastTailscaleRunning = UnifiedTailscaleStore.shared.isRunning

        tsSyncCancellable = UnifiedTailscaleStore.shared.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newStatus in
                Task { @MainActor [weak self] in
                    await self?.handleTailscaleStatusUpdate(newStatus)
                }
            }
    }

    var activeTerminalTab: ShellTerminalTab? {
        if let id = activeTerminalTabId, let match = terminalTabs.first(where: { $0.id == id }) {
            return match
        }
        return terminalTabs.first
    }

    var connectedTerminalCount: Int {
        terminalTabs.filter { $0.state.isConnected }.count
    }

    var runningForwardCount: Int {
        activeForwards.values.filter { $0.running }.count
    }

    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        try? BridgeClient.shared.ensureRunning()
        await refreshForwards()
    }

    func handleDidEnterBackground() {
        for tab in terminalTabs {
            tab.wasConnectedBeforeBackground = tab.state.isConnected
        }
    }

    func handleForegroundResume() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? BridgeClient.shared.ensureRunning()
            await self.refreshForwards()

            try? await Task.sleep(nanoseconds: 600_000_000)
            for tab in self.terminalTabs where tab.wasConnectedBeforeBackground {
                tab.wasConnectedBeforeBackground = false
                tab.verifyOrReconnectAfterForeground()
            }
        }
    }

    private func handleTailscaleStatusUpdate(_ newStatus: TsStatus) async {
        let nowRunning = newStatus.isRunning
        let becameOnline = nowRunning && !lastTailscaleRunning
        lastTailscaleRunning = nowRunning
        if becameOnline {
            AppLogger.shared.info("shell", "Tailscale became online; refreshing ShellPilot status")
            let _: [String: Bool]? = try? await BridgeClient.shared.requestRawJSON(
                method: "POST",
                path: "/_bridge/shell/reset"
            )
            await refreshForwards()
        }
    }

    // MARK: - Server OS / Vendor Detection

    func updateHostOS(hostId: String, vendorId: String, displayName: String) {
        let cleanVendor = vendorId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cleanVendor.isEmpty,
              let idx = hosts.firstIndex(where: { $0.id == hostId }) else { return }
        let cleanDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if hosts[idx].osVendorId == cleanVendor && hosts[idx].osDisplayName == cleanDisplay {
            return
        }
        hosts[idx].osVendorId = cleanVendor
        if !cleanDisplay.isEmpty {
            hosts[idx].osDisplayName = cleanDisplay
        }
        persistHosts()
    }

    func updateHostTheme(hostId: String, themeId: String) {
        guard let idx = hosts.firstIndex(where: { $0.id == hostId }) else { return }
        if hosts[idx].themeId == themeId { return }
        hosts[idx].themeId = themeId
        persistHosts()
    }

    // MARK: - Per-Host Command History (Max 30, Deduplicated, Most-Recent First)

    func commandHistory(for hostId: String) -> [String] {
        commandHistoryByHost[hostId] ?? []
    }

    func recordCommandHistory(hostId: String, command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostId.isEmpty, trimmed.count >= 2 else { return }
        var list = commandHistoryByHost[hostId] ?? []
        list.removeAll { $0 == trimmed }
        list.insert(trimmed, at: 0)
        if list.count > 30 {
            list = Array(list.prefix(30))
        }
        commandHistoryByHost[hostId] = list
        persistCommandHistory()
    }

    func removeCommandHistory(hostId: String, command: String) {
        var list = commandHistoryByHost[hostId] ?? []
        list.removeAll { $0 == command }
        commandHistoryByHost[hostId] = list
        persistCommandHistory()
    }

    func clearCommandHistory(for hostId: String) {
        commandHistoryByHost[hostId] = []
        persistCommandHistory()
    }

    private func persistCommandHistory() {
        if let data = try? JSONEncoder().encode(commandHistoryByHost) {
            UserDefaults.standard.set(data, forKey: Keys.commandHistory)
        }
    }

    func detectHostOS(_ host: ShellHostProfile) async {
        do {
            try BridgeClient.shared.ensureRunning()
            let payload = try buildPayload(for: host, trustChangedHostKey: true)
            let info: ShellOSInfoResponse = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/shell/detect-os",
                body: payload,
                timeoutSeconds: 15
            )
            if !info.vendorId.isEmpty {
                updateHostOS(hostId: host.id, vendorId: info.vendorId, displayName: info.displayName)
            }
        } catch {
            AppLogger.shared.warn("shell", "OS detection skipped for \(host.displayName): \(error.localizedDescription)")
        }
    }

    // MARK: - Keychain Secrets

    private func hostSecretAccount(_ hostId: String, field: String) -> String {
        "shellpilot_host_\(hostId)_\(field)"
    }

    private func keySecretAccount(_ keyId: String, field: String) -> String {
        "shellpilot_key_\(keyId)_\(field)"
    }

    func loadHostSecrets(for hostId: String) -> ShellHostSecrets {
        ShellHostSecrets(
            password: KeychainStore.load(account: hostSecretAccount(hostId, field: "pwd")) ?? "",
            inlinePrivateKey: KeychainStore.load(account: hostSecretAccount(hostId, field: "privkey")) ?? "",
            inlinePassphrase: KeychainStore.load(account: hostSecretAccount(hostId, field: "passphrase")) ?? ""
        )
    }

    func saveHostSecrets(_ secrets: ShellHostSecrets, for hostId: String) {
        saveOrDeleteSecret(secrets.password, account: hostSecretAccount(hostId, field: "pwd"))
        saveOrDeleteSecret(secrets.inlinePrivateKey, account: hostSecretAccount(hostId, field: "privkey"))
        saveOrDeleteSecret(secrets.inlinePassphrase, account: hostSecretAccount(hostId, field: "passphrase"))
    }

    func deleteHostSecrets(for hostId: String) {
        KeychainStore.delete(account: hostSecretAccount(hostId, field: "pwd"))
        KeychainStore.delete(account: hostSecretAccount(hostId, field: "privkey"))
        KeychainStore.delete(account: hostSecretAccount(hostId, field: "passphrase"))
    }

    func loadKeySecrets(for keyId: String) -> ShellKeySecrets {
        ShellKeySecrets(
            privateKeyPEM: KeychainStore.load(account: keySecretAccount(keyId, field: "pem")) ?? "",
            passphrase: KeychainStore.load(account: keySecretAccount(keyId, field: "pass")) ?? ""
        )
    }

    func saveKeySecrets(_ secrets: ShellKeySecrets, for keyId: String) {
        saveOrDeleteSecret(secrets.privateKeyPEM, account: keySecretAccount(keyId, field: "pem"))
        saveOrDeleteSecret(secrets.passphrase, account: keySecretAccount(keyId, field: "pass"))
    }

    func deleteKeySecrets(for keyId: String) {
        KeychainStore.delete(account: keySecretAccount(keyId, field: "pem"))
        KeychainStore.delete(account: keySecretAccount(keyId, field: "pass"))
    }

    private func saveOrDeleteSecret(_ value: String, account: String) {
        if value.isEmpty {
            KeychainStore.delete(account: account)
        } else {
            KeychainStore.save(value, account: account)
        }
    }

    // MARK: - Persistence Helpers

    private func persistHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: Keys.hosts)
        }
    }

    private func persistKeys() {
        if let data = try? JSONEncoder().encode(keys) {
            UserDefaults.standard.set(data, forKey: Keys.keys)
        }
    }

    private func persistSnippets() {
        if let data = try? JSONEncoder().encode(snippets) {
            UserDefaults.standard.set(data, forKey: Keys.snippets)
        }
    }

    private func persistForwards() {
        if let data = try? JSONEncoder().encode(forwardRules) {
            UserDefaults.standard.set(data, forKey: Keys.forwards)
        }
    }

    func showNotice(_ message: String) {
        actionNotice = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if self?.actionNotice == message {
                self?.actionNotice = nil
            }
        }
    }

    // MARK: - Host CRUD

    func saveHost(_ profile: ShellHostProfile, secrets: ShellHostSecrets) {
        var updated = profile
        updated.updatedAt = Date()
        if let idx = hosts.firstIndex(where: { $0.id == updated.id }) {
            hosts[idx] = updated
        } else {
            hosts.append(updated)
        }
        saveHostSecrets(secrets, for: updated.id)
        persistHosts()
        if selectedSFTPHostId.isEmpty {
            selectedSFTPHostId = updated.id
        }
    }

    func deleteHost(_ hostId: String) {
        for tab in terminalTabs where tab.hostId == hostId {
            tab.disconnect()
        }
        terminalTabs.removeAll { $0.hostId == hostId }
        if let active = activeTerminalTabId, !terminalTabs.contains(where: { $0.id == active }) {
            activeTerminalTabId = terminalTabs.first?.id
        }
        if terminalTabs.isEmpty {
            isTerminalPresented = false
        }
        hosts.removeAll { $0.id == hostId }
        // Clear any jumpHostId references pointing to deleted host
        for idx in hosts.indices where hosts[idx].jumpHostId == hostId {
            hosts[idx].jumpHostId = nil
        }
        // Stop and remove port forwarding rules belonging to deleted host
        let hostForwardIds = forwardRules.filter { $0.hostId == hostId }.map(\.id)
        for fid in hostForwardIds {
            if activeForwards[fid] != nil {
                Task { await stopForward(id: fid) }
            }
        }
        forwardRules.removeAll { $0.hostId == hostId }
        persistForwards()
        commandHistoryByHost.removeValue(forKey: hostId)
        persistCommandHistory()
        deleteHostSecrets(for: hostId)
        probeResults.removeValue(forKey: hostId)
        persistHosts()
        if selectedSFTPHostId == hostId {
            selectedSFTPHostId = hosts.first?.id ?? ""
        }
    }

    func togglePin(for hostId: String) {
        guard let idx = hosts.firstIndex(where: { $0.id == hostId }) else { return }
        hosts[idx].isPinned.toggle()
        persistHosts()
    }

    func duplicateHost(_ host: ShellHostProfile) {
        var copy = host
        copy.id = UUID().uuidString
        copy.name = "\(host.displayName) 副本"
        copy.isPinned = false
        copy.updatedAt = Date()
        let secrets = loadHostSecrets(for: host.id)
        saveHost(copy, secrets: secrets)
        showNotice("已复制主机 \(copy.name)")
    }

    // MARK: - Keychain Key CRUD & ED25519 Keygen

    func generateED25519Key(name: String, comment: String, passphrase: String) async throws -> ShellKeyItem {
        try BridgeClient.shared.ensureRunning()
        let req = ShellKeygenRequest(comment: comment, passphrase: passphrase)
        let res: ShellKeygenResult = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/shell/keygen",
            body: req,
            timeoutSeconds: 20
        )
        let item = ShellKeyItem(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "ED25519 密钥" : name,
            algorithm: res.algorithm,
            publicKey: res.publicKey,
            fingerprint: res.fingerprint,
            hasPassphrase: !passphrase.isEmpty
        )
        keys.insert(item, at: 0)
        saveKeySecrets(ShellKeySecrets(privateKeyPEM: res.privateKeyPem, passphrase: passphrase), for: item.id)
        persistKeys()
        showNotice("已生成密钥 \(item.name)")
        return item
    }

    func importKey(name: String, privateKeyPEM: String, publicKey: String, passphrase: String) {
        let item = ShellKeyItem(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "导入私钥" : name,
            algorithm: "IMPORTED",
            publicKey: publicKey.trimmingCharacters(in: .whitespacesAndNewlines),
            fingerprint: "",
            hasPassphrase: !passphrase.isEmpty
        )
        keys.insert(item, at: 0)
        saveKeySecrets(
            ShellKeySecrets(
                privateKeyPEM: privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines),
                passphrase: passphrase
            ),
            for: item.id
        )
        persistKeys()
        showNotice("已导入密钥 \(item.name)")
    }

    func deleteKey(_ keyId: String) {
        keys.removeAll { $0.id == keyId }
        deleteKeySecrets(for: keyId)
        for idx in hosts.indices where hosts[idx].keyId == keyId {
            hosts[idx].keyId = nil
        }
        persistKeys()
        persistHosts()
    }

    // MARK: - Snippets CRUD

    func saveSnippet(_ snippet: ShellSnippet) {
        if let idx = snippets.firstIndex(where: { $0.id == snippet.id }) {
            snippets[idx] = snippet
        } else {
            snippets.append(snippet)
        }
        persistSnippets()
    }

    func deleteSnippet(_ id: String) {
        snippets.removeAll { $0.id == id }
        persistSnippets()
    }

    func replaceAllFromBackup(
        hosts newHosts: [ShellHostProfile],
        hostSecrets: [String: ShellHostSecrets],
        keys newKeys: [ShellKeyItem],
        keySecrets: [String: ShellKeySecrets],
        snippets newSnippets: [ShellSnippet],
        forwards newForwards: [ShellPortForwardProfile],
        overwrite: Bool
    ) async -> (hosts: Int, keys: Int, snippets: Int) {
        var addedHosts = 0
        var addedKeys = 0
        var addedSnippets = 0
        var hostSecretIds = Set<String>()
        var keySecretIds = Set<String>()

        if overwrite {
            for tab in terminalTabs {
                tab.disconnect()
            }
            terminalTabs.removeAll()
            activeTerminalTabId = nil
            isTerminalPresented = false

            let runningFwdIds = Array(activeForwards.keys)
            for fid in runningFwdIds {
                await stopForward(id: fid)
            }
            for h in hosts { deleteHostSecrets(for: h.id) }
            for k in keys { deleteKeySecrets(for: k.id) }

            var dedupKeys: [ShellKeyItem] = []
            var seenKeys = Set<String>()
            for k in newKeys where seenKeys.insert(k.id).inserted {
                dedupKeys.append(k)
                keySecretIds.insert(k.id)
            }
            keys = dedupKeys
            addedKeys = dedupKeys.count

            var dedupHosts: [ShellHostProfile] = []
            var seenHosts = Set<String>()
            for h in newHosts where seenHosts.insert(h.id).inserted {
                dedupHosts.append(h)
                hostSecretIds.insert(h.id)
            }
            hosts = dedupHosts
            addedHosts = dedupHosts.count

            var dedupSnippets: [ShellSnippet] = []
            var seenSnippets = Set<String>()
            for sn in newSnippets where seenSnippets.insert(sn.id).inserted {
                dedupSnippets.append(sn)
            }
            snippets = dedupSnippets
            addedSnippets = dedupSnippets.count

            var dedupForwards: [ShellPortForwardProfile] = []
            var seenFwds = Set<String>()
            for fw in newForwards where seenFwds.insert(fw.id).inserted {
                dedupForwards.append(fw)
            }
            forwardRules = dedupForwards
            probeResults = [:]
            commandHistoryByHost = [:]
        } else {
            var existingKeys = Set(keys.map(\.id))
            for k in newKeys where existingKeys.insert(k.id).inserted {
                keys.append(k)
                keySecretIds.insert(k.id)
                addedKeys += 1
            }

            var existingHosts = Set(hosts.map(\.id))
            for h in newHosts where existingHosts.insert(h.id).inserted {
                hosts.append(h)
                hostSecretIds.insert(h.id)
                addedHosts += 1
            }

            var existingSnippets = Set(snippets.map(\.id))
            for sn in newSnippets where existingSnippets.insert(sn.id).inserted {
                snippets.append(sn)
                addedSnippets += 1
            }

            var existingFwds = Set(forwardRules.map(\.id))
            for fw in newForwards where existingFwds.insert(fw.id).inserted {
                forwardRules.append(fw)
            }
        }

        for id in keySecretIds {
            if let ks = keySecrets[id] { saveKeySecrets(ks, for: id) }
        }
        for id in hostSecretIds {
            if let hs = hostSecrets[id] { saveHostSecrets(hs, for: id) }
        }

        if !hosts.contains(where: { $0.id == selectedSFTPHostId }) {
            selectedSFTPHostId = hosts.first?.id ?? ""
        }
        persistKeys()
        persistHosts()
        persistSnippets()
        persistForwards()
        persistCommandHistory()
        return (addedHosts, addedKeys, addedSnippets)
    }

    func runSnippetInActiveTerminal(_ snippet: ShellSnippet) {
        guard let tab = activeTerminalTab else {
            errorMessage = "当前没有已打开的终端标签页"
            return
        }
        let payload = snippet.sendEnter ? (snippet.command + "\n") : snippet.command
        tab.sendText(payload, recordInHistory: snippet.sendEnter)
        let needsTabSwitch = selectedTab != .terminals
        selectedTab = .terminals
        if needsTabSwitch && !isTerminalPresented {
            DispatchQueue.main.async { [weak self] in
                self?.isTerminalPresented = true
            }
        } else {
            isTerminalPresented = true
        }
        showNotice("已发送：\(snippet.title)")
    }

    // MARK: - Port Forward Rules CRUD

    func saveForwardRule(_ rule: ShellPortForwardProfile) {
        if let idx = forwardRules.firstIndex(where: { $0.id == rule.id }) {
            forwardRules[idx] = rule
        } else {
            forwardRules.append(rule)
        }
        persistForwards()
    }

    func deleteForwardRule(_ id: String) {
        Task {
            await stopForward(id: id)
        }
        forwardRules.removeAll { $0.id == id }
        persistForwards()
    }

    // MARK: - Payload Builder (Recursive JumpHost + TOFU)

    func buildPayload(
        for host: ShellHostProfile,
        trustChangedHostKey: Bool = false,
        visitedIds: Set<String> = []
    ) throws -> ShellHostConfigPayload {
        if visitedIds.contains(host.id) {
            throw NSError(domain: "ShellPilot", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "检测到循环跳板机配置，请检查跳板机链路"
            ])
        }
        if visitedIds.count >= 3 {
            throw NSError(domain: "ShellPilot", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "跳板机最多支持 3 级嵌套"
            ])
        }

        let hostSecrets = loadHostSecrets(for: host.id)
        var authType = "password"
        var password = ""
        var privateKey = ""
        var passphrase = ""

        switch host.authMode {
        case .password:
            authType = "password"
            password = hostSecrets.password
        case .keychainKey:
            authType = "private_key"
            if let keyId = host.keyId {
                let keySecrets = loadKeySecrets(for: keyId)
                privateKey = keySecrets.privateKeyPEM
                passphrase = keySecrets.passphrase
            }
        case .inlineKey:
            authType = "private_key"
            privateKey = hostSecrets.inlinePrivateKey
            passphrase = hostSecrets.inlinePassphrase
        }

        var jumpPayload: ShellHostConfigPayload? = nil
        if let jumpId = host.jumpHostId,
           !jumpId.isEmpty,
           let jumpProfile = hosts.first(where: { $0.id == jumpId }) {
            var nextVisited = visitedIds
            nextVisited.insert(host.id)
            jumpPayload = try buildPayload(
                for: jumpProfile,
                trustChangedHostKey: true,
                visitedIds: nextVisited
            )
        }

        // Look up TOFU fingerprint from shared SSHKeyStore using primary address
        let knownEntry = SSHKeyStore.shared.knownHost(forHost: host.primaryAddress, port: "\(host.port)")
        let expectedFP = knownEntry?.fingerprint ?? ""

        return ShellHostConfigPayload(
            id: host.id,
            name: host.displayName,
            routeMode: host.routeMode.rawValue,
            lanHost: host.lanHost.trimmingCharacters(in: .whitespacesAndNewlines),
            tailscaleHost: host.tailscaleHost.trimmingCharacters(in: .whitespacesAndNewlines),
            port: host.port > 0 ? host.port : 22,
            username: host.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "root" : host.username.trimmingCharacters(in: .whitespacesAndNewlines),
            authType: authType,
            password: password,
            privateKey: privateKey,
            passphrase: passphrase,
            expectedFingerprint: expectedFP,
            trustChangedHostKey: trustChangedHostKey,
            jumpHost: jumpPayload
        )
    }

    // MARK: - Credential Guard & Quick Auth Prompt

    func hasCredentials(for host: ShellHostProfile) -> Bool {
        let secrets = loadHostSecrets(for: host.id)
        switch host.authMode {
        case .password:
            return !secrets.password.isEmpty
        case .keychainKey:
            guard let kid = host.keyId, !kid.isEmpty else { return false }
            return !loadKeySecrets(for: kid).privateKeyPEM.isEmpty
        case .inlineKey:
            return !secrets.inlinePrivateKey.isEmpty
        }
    }

    func promptCredentials(
        for host: ShellHostProfile,
        destination: ShellPendingAuthRequest.Destination,
        reason: String? = nil
    ) {
        let latest = hosts.first(where: { $0.id == host.id }) ?? host
        let req = ShellPendingAuthRequest(
            host: latest,
            destination: destination,
            reason: reason
        )
        // Defer one runloop beat so SwiftUI finishes mounting ShellPilotRootView if we just switched workspaces.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.pendingAuthRequest = req
        }
    }

    func submitQuickAuth(
        request: ShellPendingAuthRequest,
        username: String,
        port: Int,
        authMode: ShellAuthMode,
        password: String,
        keyId: String?
    ) {
        var updated = hosts.first(where: { $0.id == request.host.id }) ?? request.host
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.username = cleanUser.isEmpty ? "root" : cleanUser
        updated.port = (1...65535).contains(port) ? port : 22
        updated.authMode = authMode
        updated.keyId = authMode == .keychainKey ? keyId : nil

        var secrets = loadHostSecrets(for: updated.id)
        if authMode == .password {
            secrets.password = password
        }
        saveHost(updated, secrets: secrets)
        pendingAuthRequest = nil

        switch request.destination {
        case .terminal(let forceNewTab):
            if !forceNewTab,
               let existing = terminalTabs.first(where: { $0.hostId == updated.id }) {
                activeTerminalTabId = existing.id
                selectedTab = .terminals
                isTerminalPresented = true
                existing.reconnect()
            } else {
                openTerminalDirectly(for: updated, forceNewTab: forceNewTab)
            }
        case .sftp:
            openSFTPDirectly(for: updated)
        }
    }

    // MARK: - Multi-Tab Terminal Controls

    func openTerminal(for host: ShellHostProfile, forceNewTab: Bool = false) {
        let latest = hosts.first(where: { $0.id == host.id }) ?? host
        if !hasCredentials(for: latest) {
            promptCredentials(
                for: latest,
                destination: .terminal(forceNewTab: forceNewTab),
                reason: "首次连接该主机，请输入 SSH 账号与密码（或选择密钥）"
            )
            return
        }
        openTerminalDirectly(for: latest, forceNewTab: forceNewTab)
    }

    private func openTerminalDirectly(for host: ShellHostProfile, forceNewTab: Bool) {
        let needsTabSwitch = selectedTab != .terminals
        let present = { [weak self] in
            guard let self else { return }
            if needsTabSwitch && !self.isTerminalPresented {
                DispatchQueue.main.async { [weak self] in
                    self?.isTerminalPresented = true
                }
            } else {
                self.isTerminalPresented = true
            }
        }

        if !forceNewTab,
           let existing = terminalTabs.first(where: { $0.hostId == host.id && ($0.state.isConnected || $0.state.isConnecting) }) {
            activeTerminalTabId = existing.id
            selectedTab = .terminals
            present()
            return
        }
        let tab = ShellTerminalTab(host: host)
        terminalTabs.append(tab)
        activeTerminalTabId = tab.id
        selectedTab = .terminals
        present()
        tab.connect()
    }

    func presentTerminalTab(_ tabId: UUID) {
        guard terminalTabs.contains(where: { $0.id == tabId }) else { return }
        activeTerminalTabId = tabId
        selectedTab = .terminals
        isTerminalPresented = true
    }

    func dismissTerminalToList() {
        if let active = activeTerminalTab {
            active.resignKeyboard()
        }
        isTerminalPresented = false
    }

    func closeTerminalTab(_ tabId: UUID) {
        guard let idx = terminalTabs.firstIndex(where: { $0.id == tabId }) else { return }
        terminalTabs[idx].resignKeyboard()
        terminalTabs[idx].disconnect(silent: true)
        terminalTabs.remove(at: idx)
        if activeTerminalTabId == tabId {
            if terminalTabs.isEmpty {
                activeTerminalTabId = nil
                isTerminalPresented = false
            } else {
                let nextIdx = min(idx, terminalTabs.count - 1)
                activeTerminalTabId = terminalTabs[nextIdx].id
            }
        } else if terminalTabs.isEmpty {
            isTerminalPresented = false
        }
    }

    func closeAllTerminalTabs() {
        for tab in terminalTabs {
            tab.resignKeyboard()
            tab.disconnect(silent: true)
        }
        terminalTabs.removeAll()
        activeTerminalTabId = nil
        isTerminalPresented = false
    }

    func openSFTP(for host: ShellHostProfile) {
        let latest = hosts.first(where: { $0.id == host.id }) ?? host
        if !hasCredentials(for: latest) {
            promptCredentials(
                for: latest,
                destination: .sftp,
                reason: "打开 SFTP 前，请先输入 SSH 账号与密码（或选择密钥）"
            )
            return
        }
        openSFTPDirectly(for: latest)
    }

    private func openSFTPDirectly(for host: ShellHostProfile) {
        if isTerminalPresented {
            dismissTerminalToList()
        }
        selectedSFTPHostId = host.id
        selectedTab = .sftp
    }

    // MARK: - Probe Host Latency

    func probeHost(_ host: ShellHostProfile, secretsOverride: ShellHostSecrets? = nil) async -> ShellProbeResult {
        probingHostIds.insert(host.id)
        defer { probingHostIds.remove(host.id) }
        do {
            try BridgeClient.shared.ensureRunning()
            let payload: ShellHostConfigPayload
            if let secretsOverride {
                let authType: String
                var pwd = ""
                var priv = ""
                var pass = ""
                switch host.authMode {
                case .password:
                    authType = "password"
                    pwd = secretsOverride.password
                case .keychainKey:
                    authType = "private_key"
                    if let keyId = host.keyId {
                        let ks = loadKeySecrets(for: keyId)
                        priv = ks.privateKeyPEM
                        pass = ks.passphrase
                    }
                    case .inlineKey:
                        authType = "private_key"
                        priv = secretsOverride.inlinePrivateKey
                        pass = secretsOverride.inlinePassphrase
                }
                var jumpPayload: ShellHostConfigPayload? = nil
                if let jid = host.jumpHostId,
                   jid != host.id,
                   let jumpProfile = hosts.first(where: { $0.id == jid }) {
                    jumpPayload = try? buildPayload(for: jumpProfile, trustChangedHostKey: true)
                }
                payload = ShellHostConfigPayload(
                    id: host.id,
                    name: host.displayName,
                    routeMode: host.routeMode.rawValue,
                    lanHost: host.lanHost.trimmingCharacters(in: .whitespacesAndNewlines),
                    tailscaleHost: host.tailscaleHost.trimmingCharacters(in: .whitespacesAndNewlines),
                    port: host.port > 0 ? host.port : 22,
                    username: host.username,
                    authType: authType,
                    password: pwd,
                    privateKey: priv,
                    passphrase: pass,
                    expectedFingerprint: "",
                    trustChangedHostKey: true,
                    jumpHost: jumpPayload
                )
            } else {
                payload = try buildPayload(for: host, trustChangedHostKey: true)
            }

            let res: ShellProbeResult = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/shell/probe",
                body: payload,
                timeoutSeconds: 12
            )
            probeResults[host.id] = res
            return res
        } catch {
            let failed = ShellProbeResult(reachable: false, route: "", address: host.primaryAddress, latencyMs: 0, error: error.localizedDescription)
            probeResults[host.id] = failed
            return failed
        }
    }

    // MARK: - SFTP Bridge API

    func sftpList(host: ShellHostProfile, path: String) async throws -> ShellSFTPListResponse {
        try BridgeClient.shared.ensureRunning()
        let payload = try buildPayload(for: host, trustChangedHostKey: true)
        return try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/shell/sftp/list",
            body: ShellSFTPPathRequest(host: payload, path: path),
            timeoutSeconds: 30
        )
    }

    func sftpMkdir(host: ShellHostProfile, path: String) async throws {
        try BridgeClient.shared.ensureRunning()
        let payload = try buildPayload(for: host, trustChangedHostKey: true)
        let _: [String: Bool] = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/shell/sftp/mkdir",
            body: ShellSFTPPathRequest(host: payload, path: path),
            timeoutSeconds: 20
        )
    }

    func sftpRename(host: ShellHostProfile, oldPath: String, newPath: String) async throws {
        try BridgeClient.shared.ensureRunning()
        let payload = try buildPayload(for: host, trustChangedHostKey: true)
        let _: [String: Bool] = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/shell/sftp/rename",
            body: ShellSFTPRenameRequest(host: payload, oldPath: oldPath, newPath: newPath),
            timeoutSeconds: 20
        )
    }

    func sftpRemove(host: ShellHostProfile, path: String, isDir: Bool = false) async throws {
        try BridgeClient.shared.ensureRunning()
        let payload = try buildPayload(for: host, trustChangedHostKey: true)
        let _: [String: Bool] = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/shell/sftp/delete",
            body: ShellSFTPPathRequest(host: payload, path: path, isDir: isDir),
            timeoutSeconds: 20
        )
    }

    func sftpReadText(host: ShellHostProfile, path: String) async throws -> ShellSFTPTextResponse {
        try BridgeClient.shared.ensureRunning()
        let payload = try buildPayload(for: host, trustChangedHostKey: true)
        return try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/shell/sftp/read-text",
            body: ShellSFTPPathRequest(host: payload, path: path),
            timeoutSeconds: 30
        )
    }

    func sftpWriteText(host: ShellHostProfile, path: String, content: String) async throws {
        try BridgeClient.shared.ensureRunning()
        let payload = try buildPayload(for: host, trustChangedHostKey: true)
        let _: [String: Bool] = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/shell/sftp/write-text",
            body: ShellSFTPWriteTextRequest(host: payload, path: path, content: content),
            timeoutSeconds: 30
        )
    }

    func sftpChmod(host: ShellHostProfile, path: String, mode: String) async throws {
        try BridgeClient.shared.ensureRunning()
        let payload = try buildPayload(for: host, trustChangedHostKey: true)
        let _: [String: Bool] = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/shell/sftp/chmod",
            body: ShellSFTPChmodRequest(host: payload, path: path, mode: mode),
            timeoutSeconds: 20
        )
    }

    // MARK: - Cross-Workspace Host Resolution Helpers

    func findOrCreateHost(
        name: String,
        groupName: String,
        routeMode: ShellRouteMode,
        lanHost: String,
        tailscaleHost: String,
        port: Int = 22,
        username: String = "root",
        authMode: ShellAuthMode = .password,
        secrets: ShellHostSecrets? = nil,
        osVendorId: String = ""
    ) -> ShellHostProfile {
        let cleanLan = lanHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTs = tailscaleHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = hosts.first(where: { h in
            (!cleanLan.isEmpty && (h.lanHost == cleanLan || h.tailscaleHost == cleanLan))
                || (!cleanTs.isEmpty && (h.tailscaleHost == cleanTs || h.lanHost == cleanTs))
        }) {
            return existing
        }

        let created = ShellHostProfile(
            name: name,
            groupName: groupName,
            routeMode: routeMode,
            lanHost: cleanLan,
            tailscaleHost: cleanTs,
            port: port > 0 ? port : 22,
            username: username.isEmpty ? "root" : username,
            authMode: authMode,
            osVendorId: osVendorId
        )
        saveHost(created, secrets: secrets ?? ShellHostSecrets())
        return created
    }

    private static func sanitizeTempFileName(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty || base == "." || base == ".." {
            return "download.bin"
        }
        return base
    }

    private var activeSFTPTransfers: Int = 0

    private func beginSFTPTransfer() {
        activeSFTPTransfers += 1
        BackgroundKeepAliveManager.shared.updateTransferActivity(shellCount: activeSFTPTransfers)
    }

    private func endSFTPTransfer() {
        activeSFTPTransfers = max(0, activeSFTPTransfers - 1)
        BackgroundKeepAliveManager.shared.updateTransferActivity(shellCount: activeSFTPTransfers)
    }

    func sftpDownloadToTemp(host: ShellHostProfile, remotePath: String, fileName: String) async throws -> URL {
        beginSFTPTransfer()
        defer { endSFTPTransfer() }
        do {
            try BridgeClient.shared.ensureRunning()
            let payload = try buildPayload(for: host, trustChangedHostKey: true)
            let safeName = Self.sanitizeTempFileName(fileName)
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ShellPilotDownloads", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let dstURL = tempDir.appendingPathComponent(safeName)
            try await BridgeClient.shared.downloadRawToFile(
                method: "POST",
                path: "/_bridge/shell/sftp/download",
                body: ShellSFTPPathRequest(host: payload, path: remotePath),
                destinationURL: dstURL,
                timeoutSeconds: 3600
            )
            BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                title: "SFTP 下载完成",
                body: "\(safeName)（\(host.displayName)）"
            )
            return dstURL
        } catch {
            BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                title: "SFTP 下载失败",
                body: "\(fileName)：\(error.localizedDescription)",
                isError: true
            )
            throw error
        }
    }

    func sftpUploadFile(host: ShellHostProfile, remotePath: String, fileData: Data, fileName: String) async throws -> ShellSFTPUploadResponse {
        beginSFTPTransfer()
        defer { endSFTPTransfer() }
        try BridgeClient.shared.ensureRunning()
        let payload = try buildPayload(for: host, trustChangedHostKey: true)
        return try await BridgeClient.shared.uploadMultipartJSON(
            path: "/_bridge/shell/sftp/upload",
            meta: ShellSFTPPathRequest(host: payload, path: remotePath),
            fileData: fileData,
            fileName: fileName,
            timeoutSeconds: 3600
        )
    }

    func sftpUploadFileURL(host: ShellHostProfile, remotePath: String, fileURL: URL, fileName: String) async throws -> ShellSFTPUploadResponse {
        beginSFTPTransfer()
        defer { endSFTPTransfer() }
        do {
            try BridgeClient.shared.ensureRunning()
            let payload = try buildPayload(for: host, trustChangedHostKey: true)
            let res: ShellSFTPUploadResponse = try await BridgeClient.shared.uploadMultipartFileJSON(
                path: "/_bridge/shell/sftp/upload",
                meta: ShellSFTPPathRequest(host: payload, path: remotePath),
                fileURL: fileURL,
                fileName: fileName,
                timeoutSeconds: 3600
            )
            BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                title: "SFTP 上传完成",
                body: "\(fileName)（\(host.displayName)）"
            )
            return res
        } catch {
            BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                title: "SFTP 上传失败",
                body: "\(fileName)：\(error.localizedDescription)",
                isError: true
            )
            throw error
        }
    }

    // MARK: - Port Forwarding Bridge API

    func refreshForwards() async {
        do {
            try BridgeClient.shared.ensureRunning()
            let res: ShellForwardListResponse = try await BridgeClient.shared.requestRawJSON(
                method: "GET",
                path: "/_bridge/shell/forward/list",
                timeoutSeconds: 10
            )
            var map: [String: ShellForwardStatus] = [:]
            for item in res.forwards {
                map[item.id] = item
            }
            activeForwards = map
        } catch {
            AppLogger.shared.warn("shell", "Refresh forwards failed: \(error.localizedDescription)")
        }
    }

    func startForward(_ rule: ShellPortForwardProfile) async throws -> ShellForwardStatus {
        try BridgeClient.shared.ensureRunning()
        guard let host = hosts.first(where: { $0.id == rule.hostId }) else {
            throw NSError(domain: "ShellPilot", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "该转发规则绑定的 SSH 主机不存在"
            ])
        }
        let payload = try buildPayload(for: host, trustChangedHostKey: true)
        let req = ShellForwardStartRequest(
            id: rule.id,
            name: rule.displayName,
            host: payload,
            localPort: rule.localPort,
            remoteHost: rule.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines),
            remotePort: rule.remotePort
        )
        let status: ShellForwardStatus = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/shell/forward/start",
            body: req,
            timeoutSeconds: 20
        )
        activeForwards[status.id] = status
        showNotice("隧道已开启：\(status.listenAddr)")
        return status
    }

    func stopForward(id: String) async {
        do {
            try BridgeClient.shared.ensureRunning()
            let _: [String: Bool] = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/shell/forward/stop",
                body: ShellForwardStopRequest(id: id),
                timeoutSeconds: 10
            )
        } catch {
            AppLogger.shared.warn("shell", "Stop forward \(id) failed: \(error.localizedDescription)")
        }
        activeForwards.removeValue(forKey: id)
    }
}
