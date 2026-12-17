//
//  SSHClientManager.swift
//  Scrcpy Remote
//
//  Manages a single interactive SSH terminal session backed by Go's golang.org/x/crypto/ssh
//  (via libtsnet-forwarder.a) and SessionNetworking (LAN direct + Tailscale port forwarding).
//

import Foundation
import Combine

enum SSHConnectionState: Equatable {
    case idle
    case resolvingNetwork(String)
    case connecting
    case connected
    case hostKeyMismatch(expected: String, actual: String, keyType: String)
    case disconnected(reason: String?)
    case failed(String)

    var isActive: Bool {
        if case .connected = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .resolvingNetwork, .connecting:
            return true
        default:
            return false
        }
    }
}

@MainActor
final class SSHClientManager: ObservableObject {
    @Published var state: SSHConnectionState = .idle
    @Published var terminalTitle: String = ""
    @Published var activeEndpointLabel: String = ""
    @Published var isUsingTailscale: Bool = false

    let sessionModel: ScrcpySessionModel

    /// Callback invoked on main actor whenever remote shell output bytes arrive
    var onOutputData: (([UInt8]) -> Void)?

    private var sshHandle: Int64 = 0
    private var connectTask: Task<Void, Never>?
    private var readerQueue = DispatchQueue(label: "com.scrcpy.ssh.reader", qos: .userInteractive)
    private var writeQueue = DispatchQueue(label: "com.scrcpy.ssh.writer", qos: .userInteractive)
    private var activeReaderHandle: Int64 = 0
    private var lastCols: Int = 80
    private var lastRows: Int = 24
    private var hasUsedTailscaleForward: Bool = false

    init(sessionModel: ScrcpySessionModel) {
        self.sessionModel = sessionModel
        self.isUsingTailscale = sessionModel.useTailscale
        let defaultPort = sessionModel.port.isEmpty ? "22" : sessionModel.port
        self.activeEndpointLabel = "\(sessionModel.hostReal):\(defaultPort)"
    }

    deinit {
        let handle = sshHandle
        let sid = sessionModel.id
        let hadForward = hasUsedTailscaleForward
        connectTask?.cancel()
        if handle > 0 {
            DispatchQueue.global(qos: .utility).async {
                ssh_disconnect(handle)
                if hadForward {
                    _ = SessionNetworking.shared.stopForwarding(for: sid)
                }
            }
        } else if hadForward {
            DispatchQueue.global(qos: .utility).async {
                _ = SessionNetworking.shared.stopForwarding(for: sid)
            }
        }
    }

    func connect(cols: Int = 80, rows: Int = 24, trustChangedHostKey: Bool = false) {
        lastCols = max(20, cols)
        lastRows = max(8, rows)

        connectTask?.cancel()
        connectTask = nil

        let creds = SSHKeyStore.shared.loadCredentials(for: sessionModel.id)
        let username = sessionModel.sshOptions.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveUser = username.isEmpty ? "root" : username

        let hasPassword = !creds.password.isEmpty
        let hasPrivateKey = !creds.privateKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasPassword || hasPrivateKey else {
            cleanupActiveHandle(keepForward: false)
            state = .failed(NSLocalizedString("No SSH password or private key configured for this session.", comment: ""))
            return
        }

        // Stop any active SSH handle immediately, but stop any existing Tailscale forward
        // sequentially inside connectTask before getConnectionInfo so old async stopForwarding
        // cannot race with setting up the new forward.
        let needsStopPreviousForward = hasUsedTailscaleForward
        hasUsedTailscaleForward = false
        cleanupActiveHandle(keepForward: true)

        let effectivePassword: String = (sessionModel.sshOptions.authMethod == .password || !hasPrivateKey) ? creds.password : ""
        let effectivePrivateKey: String = (sessionModel.sshOptions.authMethod == .privateKey || !hasPassword) ? creds.privateKey : ""
        let effectivePassphrase: String = effectivePrivateKey.isEmpty ? "" : creds.passphrase

        let originalHost = sessionModel.hostReal
        let originalPort = sessionModel.port.isEmpty ? "22" : sessionModel.port
        let knownEntry = SSHKeyStore.shared.knownHost(forHost: originalHost, port: originalPort)
        let expectedFP = knownEntry?.fingerprint ?? ""

        state = sessionModel.useTailscale
            ? .resolvingNetwork(NSLocalizedString("Connecting to Tailscale...", comment: ""))
            : .connecting

        connectTask = Task { [weak self] in
            guard let self = self else { return }

            if needsStopPreviousForward {
                let sid = self.sessionModel.id
                await Task.detached(priority: .userInitiated) {
                    _ = SessionNetworking.shared.stopForwarding(for: sid)
                }.value
                if Task.isCancelled { return }
            }

            // Hook up SessionNetworking progress messages for Tailscale setup
            if self.sessionModel.useTailscale {
                SessionNetworking.shared.statusUpdateCallback = { [weak self] msg in
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
                        if case .resolvingNetwork = self.state {
                            self.state = .resolvingNetwork(msg)
                        }
                    }
                }
            }

            var connectionInfo = await SessionNetworking.shared.getConnectionInfo(for: self.sessionModel)
            if Task.isCancelled { return }

            // Retry once on Tailscale setup failure (matching SessionConnectionManager behavior)
            if connectionInfo == nil && self.sessionModel.useTailscale {
                _ = SessionNetworking.shared.stopForwarding(for: self.sessionModel.id)
                _ = await Task.detached(priority: .utility) {
                    TailscaleManager.shared.ensureConnected(forceReconnect: true)
                }.value
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                connectionInfo = await SessionNetworking.shared.getConnectionInfo(for: self.sessionModel)
            }

            SessionNetworking.shared.statusUpdateCallback = nil
            if Task.isCancelled { return }

            guard let info = connectionInfo else {
                let errDetail = TailscaleManager.shared.getLastError()
                let msg = errDetail ?? NSLocalizedString("Failed to establish network route. Check Tailscale or network settings.", comment: "")
                self.state = .failed(msg)
                return
            }

            self.hasUsedTailscaleForward = info.isUsingTailscale
            self.isUsingTailscale = info.isUsingTailscale
            self.state = .connecting

            let targetHost = info.host
            let targetPort = Int32(info.port) ?? 22
            let initCols = Int32(self.lastCols)
            let initRows = Int32(self.lastRows)

            let handle: Int64 = await Task.detached(priority: .userInitiated) {
                return targetHost.withCString { hostPtr in
                    effectiveUser.withCString { userPtr in
                        effectivePassword.withCString { pwdPtr in
                            effectivePrivateKey.withCString { keyPtr in
                                effectivePassphrase.withCString { passPtr in
                                    expectedFP.withCString { fpPtr in
                                        return ssh_connect_async(
                                            UnsafeMutablePointer(mutating: hostPtr),
                                            targetPort,
                                            UnsafeMutablePointer(mutating: userPtr),
                                            UnsafeMutablePointer(mutating: pwdPtr),
                                            UnsafeMutablePointer(mutating: keyPtr),
                                            UnsafeMutablePointer(mutating: passPtr),
                                            UnsafeMutablePointer(mutating: fpPtr),
                                            trustChangedHostKey ? 1 : 0,
                                            initCols,
                                            initRows
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }.value

            if Task.isCancelled {
                DispatchQueue.global(qos: .utility).async { ssh_disconnect(handle) }
                return
            }

            self.sshHandle = handle

            // Poll Go SSH handshake status (up to ~20s)
            var finalStatus: Int32 = 0
            for _ in 0..<200 {
                if Task.isCancelled {
                    self.disconnect()
                    return
                }
                finalStatus = ssh_get_status(handle)
                if finalStatus != 0 {
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000) // 100ms
            }

            if Task.isCancelled {
                self.disconnect()
                return
            }

            let actualFP = Self.takeCString(ssh_get_host_fingerprint(handle))
            let keyType = Self.takeCString(ssh_get_host_key_type(handle))
            let errMsg = Self.takeCString(ssh_get_last_error(handle))

            switch finalStatus {
            case 1: // SSHStatusConnected
                if !actualFP.isEmpty {
                    SSHKeyStore.shared.recordKnownHost(
                        host: originalHost,
                        port: originalPort,
                        fingerprint: actualFP,
                        keyType: keyType.isEmpty ? "ssh" : keyType
                    )
                }
                self.state = .connected
                self.startReaderLoop(handle: handle)

                // Sync remote PTY dimensions if TerminalView resized while handshake was in progress
                let currentCols = self.lastCols
                let currentRows = self.lastRows
                if currentCols != Int(initCols) || currentRows != Int(initRows) {
                    self.writeQueue.async {
                        _ = ssh_resize(handle, Int32(currentCols), Int32(currentRows))
                    }
                }

                // Execute optional startup command once shell prompt initializes
                let startup = self.sessionModel.sshOptions.startupCommand
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !startup.isEmpty {
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        guard let self = self, self.state.isActive, self.sshHandle == handle else { return }
                        self.sendText(startup + "\n")
                    }
                }

            case -2: // SSHStatusHostKeyMismatch
                // Keep any active Tailscale forward tracked so reconnect() stops it sequentially
                // before re-establishing, avoiding an async stopForwarding race on quick "Trust & Connect".
                self.cleanupActiveHandle(keepForward: true)
                self.state = .hostKeyMismatch(
                    expected: expectedFP,
                    actual: actualFP,
                    keyType: keyType.isEmpty ? "ssh" : keyType
                )

            case 0: // Timed out waiting for handshake
                self.cleanupActiveHandle(keepForward: false)
                self.state = .failed(NSLocalizedString("SSH connection timed out.", comment: ""))

            default:
                self.cleanupActiveHandle(keepForward: false)
                let fallback = NSLocalizedString("SSH connection failed.", comment: "")
                self.state = .failed(errMsg.isEmpty ? fallback : errMsg)
            }
        }
    }

    func reconnect(trustChangedHostKey: Bool = false) {
        connect(cols: lastCols, rows: lastRows, trustChangedHostKey: trustChangedHostKey)
    }

    func disconnect() {
        connectTask?.cancel()
        connectTask = nil
        cleanupActiveHandle(keepForward: false)
        state = .disconnected(reason: nil)
    }

    func sendBytes(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        let handle = sshHandle
        guard handle > 0 else { return }
        writeQueue.async {
            bytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                _ = ssh_write(handle, UnsafeMutableRawPointer(mutating: base), Int32(bytes.count))
            }
        }
    }

    func sendBytes(_ slice: ArraySlice<UInt8>) {
        sendBytes(Array(slice))
    }

    func sendText(_ text: String) {
        guard !text.isEmpty else { return }
        sendBytes(Array(text.utf8))
    }

    func resize(cols: Int, rows: Int) {
        let clampedCols = max(20, cols)
        let clampedRows = max(8, rows)
        guard clampedCols != lastCols || clampedRows != lastRows else { return }
        lastCols = clampedCols
        lastRows = clampedRows

        let handle = sshHandle
        guard handle > 0, state.isActive else { return }
        writeQueue.async {
            _ = ssh_resize(handle, Int32(clampedCols), Int32(clampedRows))
        }
    }

    // MARK: - Private Helpers

    private func startReaderLoop(handle: Int64) {
        guard activeReaderHandle != handle else { return }
        activeReaderHandle = handle

        readerQueue.async { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let n: Int32 = buffer.withUnsafeMutableBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return ssh_read(handle, base, Int32(rawBuf.count), 100)
                }

                if n > 0 {
                    let chunk = Array(buffer.prefix(Int(n)))
                    Task { @MainActor [weak self] in
                        guard let self = self, self.sshHandle == handle else { return }
                        self.onOutputData?(chunk)
                    }
                } else if n < 0 {
                    let closeErr = Self.takeCString(ssh_get_last_error(handle))
                    Task { @MainActor [weak self] in
                        guard let self = self, self.sshHandle == handle else { return }
                        self.activeReaderHandle = 0
                        self.cleanupActiveHandle(keepForward: false)
                        self.state = .disconnected(reason: closeErr.isEmpty ? nil : closeErr)
                    }
                    return
                }
            }
        }
    }

    private func cleanupActiveHandle(keepForward: Bool) {
        let oldHandle = sshHandle
        sshHandle = 0
        activeReaderHandle = 0

        let shouldStopForward = !keepForward && hasUsedTailscaleForward
        if shouldStopForward {
            hasUsedTailscaleForward = false
        }
        let sid = sessionModel.id

        if oldHandle > 0 || shouldStopForward {
            DispatchQueue.global(qos: .utility).async {
                if oldHandle > 0 {
                    ssh_disconnect(oldHandle)
                }
                if shouldStopForward {
                    _ = SessionNetworking.shared.stopForwarding(for: sid)
                }
            }
        }
    }

    nonisolated private static func takeCString(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr = ptr else { return "" }
        let str = String(cString: ptr)
        free(ptr)
        return str
    }
}
