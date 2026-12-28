//
//  SessionNetworking.swift
//  Scrcpy Remote
//
//  Created by Ethan on 12/14/24.
//

import Foundation

/// Result of network configuration resolution
struct NetworkConnectionInfo {
    let host: String
    let port: String
    let isUsingTailscale: Bool
    let originalHost: String
    let originalPort: String
    let localForwardPort: Int?
    
    var description: String {
        if isUsingTailscale, let forwardPort = localForwardPort {
            return "Tailscale: \(originalHost):\(originalPort) -> 127.0.0.1:\(forwardPort)"
        } else {
            return "Direct: \(host):\(port)"
        }
    }
}

/// Manages network connections for sessions, handling both direct and Tailscale connections
class SessionNetworking {
    static let shared = SessionNetworking()

    // Port range for local forwarding (rotating cursor prevents reusing a port stuck in TIME_WAIT / adb offline)
    private let forwardPortMin = 20000
    private let forwardPortMax = 30000
    private var nextPortCursor = 20000

    // Lock protecting activeSessionForwards and statusUpdateCallback across threads
    private let lock = NSLock()

    // Track active sessions and their port forwards
    private var activeSessionForwards: [UUID: (host: String, port: Int, localPort: Int)] = [:]

    // Status callback for UI updates (e.g., "Regenerating auth key...")
    private var _statusUpdateCallback: ((String) -> Void)?
    var statusUpdateCallback: ((String) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _statusUpdateCallback
        }
        set {
            lock.lock()
            _statusUpdateCallback = newValue
            lock.unlock()
        }
    }

    private init() {}
    
    // MARK: - Public Methods
    
    /// Get the final connection info for a session
    /// - Parameter session: The session configuration
    /// - Returns: NetworkConnectionInfo with resolved connection details, or nil if setup failed
    func getConnectionInfo(for session: ScrcpySessionModel) async -> NetworkConnectionInfo? {
        let originalHost = session.hostReal
        let originalPort = session.port
        
        // If not using Tailscale, return direct connection
        guard session.useTailscale else {
            return NetworkConnectionInfo(
                host: originalHost,
                port: originalPort,
                isUsingTailscale: false,
                originalHost: originalHost,
                originalPort: originalPort,
                localForwardPort: nil
            )
        }
        
        // For Tailscale connections, set up port forwarding
        return await setupTailscaleConnection(
            sessionId: session.id,
            remoteHost: originalHost,
            remotePort: Int(originalPort) ?? 0
        )
    }
    
    /// Stop port forwarding for a specific session
    /// - Parameter sessionId: The session ID
    /// - Returns: true if successful or no forwarding was active
    func stopForwarding(for sessionId: UUID) -> Bool {
        lock.lock()
        let forward = activeSessionForwards.removeValue(forKey: sessionId)
        lock.unlock()

        guard let forward = forward else {
            // No active forwarding for this session
            return true
        }

        let success = TailscaleManager.shared.stopForward(
            remoteAddr: forward.host,
            remotePort: forward.port,
            localPort: forward.localPort
        )

        if success {
            print("[SessionNetworking] Stopped forwarding for session \(sessionId) (127.0.0.1:\(forward.localPort))")
        } else {
            print("[SessionNetworking] Failed to stop forwarding for session \(sessionId)")
        }

        return success
    }

    /// Stop all active port forwards
    /// - Returns: true if successful
    func stopAllForwarding() -> Bool {
        lock.lock()
        let sessionIds = Array(activeSessionForwards.keys)
        lock.unlock()

        var allSuccess = true
        for sessionId in sessionIds {
            if !stopForwarding(for: sessionId) {
                allSuccess = false
            }
        }

        // Also ensure any untracked forwards in Go are closed
        _ = TailscaleManager.shared.stopAllForwards()

        return allSuccess
    }

    /// Get information about active forwards
    /// - Returns: Dictionary of session IDs to their forward info
    func getActiveForwards() -> [UUID: (host: String, port: Int, localPort: Int)] {
        lock.lock()
        defer { lock.unlock() }
        return activeSessionForwards
    }
    
    // MARK: - Private Methods
    
    /// Set up Tailscale connection and port forwarding
    private func setupTailscaleConnection(sessionId: UUID, remoteHost: String, remotePort: Int) async -> NetworkConnectionInfo? {
        let manager = TailscaleManager.shared

        // Check if auth key needs regeneration before connecting
        if manager.isAuthKeyExpired() {
            if manager.canAutoRegenerateAuthKey() {
                statusUpdateCallback?("Auth key expired, regenerating...")
                print("[SessionNetworking] Auth key expired, attempting auto-regeneration")

                let regenerated = await withCheckedContinuation { continuation in
                    manager.autoRegenerateAuthKeyIfNeeded { success, error in
                        if let error = error {
                            print("[SessionNetworking] Auth key regeneration failed: \(error)")
                        }
                        continuation.resume(returning: success)
                    }
                }

                if regenerated {
                    statusUpdateCallback?("Auth key regenerated successfully")
                    print("[SessionNetworking] Auth key regenerated successfully")
                } else {
                    statusUpdateCallback?("Failed to regenerate auth key")
                    print("[SessionNetworking] Failed to regenerate auth key, connection may fail")
                    // Continue anyway - the old key might still work
                }
            } else {
                print("[SessionNetworking] Auth key expired but OAuth not configured for auto-regeneration")
                statusUpdateCallback?("Auth key expired - configure OAuth for auto-renewal")
            }
        }

        // Check if Tailscale configuration is valid
        guard manager.isConfigurationValid() else {
            print("[SessionNetworking] Tailscale configuration is invalid")
            let configStatus = manager.getConfigurationStatus()
            print("[SessionNetworking] Configuration status: \(configStatus)")
            statusUpdateCallback?("Tailscale configuration invalid")
            return nil
        }

        statusUpdateCallback?("Connecting to Tailscale...")

        // Ensure Tailscale is connected
        guard manager.ensureConnected() else {
            print("[SessionNetworking] Failed to ensure Tailscale connection")
            if let lastError = manager.getLastError() {
                print("[SessionNetworking] Tailscale error: \(lastError)")
                statusUpdateCallback?("Tailscale error: \(lastError)")
            }
            return nil
        }

        statusUpdateCallback?("Waiting for Tailscale connection...")

        // Wait for connection to be established
        let connected = await waitForTailscaleConnection(timeout: 30.0)
        guard connected else {
            print("[SessionNetworking] Tailscale connection timeout")
            if let lastError = manager.getLastError() {
                print("[SessionNetworking] Tailscale error after timeout: \(lastError)")
                statusUpdateCallback?("Connection timeout: \(lastError)")
            } else {
                statusUpdateCallback?("Tailscale connection timeout")
            }
            return nil
        }

        statusUpdateCallback?("Setting up port forwarding...")

        // Stop existing forward for this session BEFORE selecting a port so its port is released
        _ = stopForwarding(for: sessionId)

        // Try up to 3 available ports to handle any transient TOCTOU port collision
        var chosenPort: Int?
        var excludedPorts = Set<Int>()
        for _ in 0..<3 {
            guard let candidatePort = findAvailablePort(excluding: excludedPorts) else {
                break
            }
            if manager.startForward(remoteAddr: remoteHost, remotePort: remotePort, localPort: candidatePort) {
                chosenPort = candidatePort
                break
            }
            print("[SessionNetworking] Failed to bind local port \(candidatePort), retrying next port...")
            excludedPorts.insert(candidatePort)
        }

        guard let localPort = chosenPort else {
            print("[SessionNetworking] Failed to start port forwarding for \(remoteHost):\(remotePort)")
            if let lastError = manager.getLastError() {
                print("[SessionNetworking] Port forwarding error: \(lastError)")
                statusUpdateCallback?("Port forwarding failed: \(lastError)")
            } else {
                statusUpdateCallback?("No available local ports")
            }
            return nil
        }

        // Track the forward
        recordActiveSessionForward(sessionId: sessionId, host: remoteHost, port: remotePort, localPort: localPort)

        print("[SessionNetworking] Started port forwarding: \(remoteHost):\(remotePort) -> 127.0.0.1:\(localPort)")
        statusUpdateCallback?("Connected via Tailscale")

        return NetworkConnectionInfo(
            host: "127.0.0.1",
            port: String(localPort),
            isUsingTailscale: true,
            originalHost: remoteHost,
            originalPort: String(remotePort),
            localForwardPort: localPort
        )
    }

    private func recordActiveSessionForward(sessionId: String, host: String, port: Int, localPort: Int) {
        lock.lock()
        activeSessionForwards[sessionId] = (host: host, port: port, localPort: localPort)
        lock.unlock()
    }
    
    /// Wait for Tailscale connection to be established (must actually reach Running state)
    private func waitForTailscaleConnection(timeout: TimeInterval) async -> Bool {
        let startTime = Date()
        
        while Date().timeIntervalSince(startTime) < timeout {
            if Task.isCancelled { return false }

            let unifiedNeedsLogin = await MainActor.run { UnifiedTailscaleStore.shared.needsLogin }
            if unifiedNeedsLogin {
                statusUpdateCallback?("Tailscale 需要登录，请前往 Tailscale 设置完成认证")
                return false
            }

            let status = TailscaleManager.shared.getConnectionStatus()
            let started = TailscaleManager.shared.isStarted()
            if status == 1 && started {
                return true
            } else if status == -1 && !started {
                // Connection failed
                return false
            }
            
            // Wait a bit before checking again
            try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
        }
        
        return false
    }
    
    /// Find an available port in the specified range using a rotating cursor
    private func findAvailablePort(excluding: Set<Int> = []) -> Int? {
        // Get currently used ports and starting cursor
        lock.lock()
        let usedPorts = Set(activeSessionForwards.values.map { $0.localPort }).union(excluding)
        let startCursor = nextPortCursor
        lock.unlock()

        let span = forwardPortMax - forwardPortMin + 1
        for offset in 0..<span {
            let port = forwardPortMin + ((startCursor - forwardPortMin + offset) % span)
            if !usedPorts.contains(port) && isPortAvailable(port: port) {
                lock.lock()
                nextPortCursor = (port >= forwardPortMax) ? forwardPortMin : (port + 1)
                lock.unlock()
                return port
            }
        }

        return nil
    }
    
    /// Check if a port is available for binding
    private func isPortAvailable(port: Int) -> Bool {
        let socketFileDescriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFileDescriptor != -1 else {
            return false
        }
        
        defer {
            close(socketFileDescriptor)
        }
        
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFileDescriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        
        return bindResult != -1
    }
    
    // MARK: - Utility Methods
    
    /// Get connection summary for debugging
    func getConnectionSummary() -> String {
        var summary: [String] = []
        let forwardsSnapshot = getActiveForwards()

        summary.append("Active Session Forwards: \(forwardsSnapshot.count)")

        for (sessionId, forward) in forwardsSnapshot {
            summary.append("  \(sessionId): \(forward.host):\(forward.port) -> 127.0.0.1:\(forward.localPort)")
        }

        if let tailscaleInfo = TailscaleManager.shared.getConnectionInfo() {
            summary.append("Tailscale Status:")
            summary.append(tailscaleInfo)
        }

        return summary.joined(separator: "\n")
    }

    /// Clean up all resources
    func cleanup() {
        _ = stopAllForwarding()
        lock.lock()
        activeSessionForwards.removeAll()
        lock.unlock()
    }
} 