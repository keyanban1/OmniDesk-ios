//
//  SSHKeyStore.swift
//  Scrcpy Remote
//
//  Secure Keychain storage for SSH credentials (password, private key, passphrase)
//  and TOFU (Trust On First Use) host key fingerprints.
//

import Foundation
import KeychainSwift

struct SSHCredentials {
    var password: String = ""
    var privateKey: String = ""
    var passphrase: String = ""
}

struct SSHKnownHostEntry: Codable, Equatable {
    var hostKey: String
    var fingerprint: String
    var keyType: String
    var firstSeen: Date
    var lastVerified: Date
}

final class SSHKeyStore {
    static let shared = SSHKeyStore()

    private let keychain = KeychainSwift()
    private let knownHostsDefaultsKey = "scrcpy.ssh.known_hosts.v1"
    private let lock = NSLock()

    private init() {
        keychain.synchronizable = true
    }

    // MARK: - Per-Session Credentials (Keychain)

    private func passwordKey(for sessionId: UUID) -> String { "scrcpy.ssh.pwd.\(sessionId.uuidString)" }
    private func privateKeyKey(for sessionId: UUID) -> String { "scrcpy.ssh.privkey.\(sessionId.uuidString)" }
    private func passphraseKey(for sessionId: UUID) -> String { "scrcpy.ssh.passphrase.\(sessionId.uuidString)" }

    func saveCredentials(_ creds: SSHCredentials, for sessionId: UUID) {
        lock.lock()
        defer { lock.unlock() }

        if creds.password.isEmpty {
            keychain.delete(passwordKey(for: sessionId))
        } else {
            keychain.set(creds.password, forKey: passwordKey(for: sessionId))
        }

        if creds.privateKey.isEmpty {
            keychain.delete(privateKeyKey(for: sessionId))
        } else {
            keychain.set(creds.privateKey, forKey: privateKeyKey(for: sessionId))
        }

        if creds.passphrase.isEmpty {
            keychain.delete(passphraseKey(for: sessionId))
        } else {
            keychain.set(creds.passphrase, forKey: passphraseKey(for: sessionId))
        }
    }

    func loadCredentials(for sessionId: UUID) -> SSHCredentials {
        lock.lock()
        defer { lock.unlock() }

        return SSHCredentials(
            password: keychain.get(passwordKey(for: sessionId)) ?? "",
            privateKey: keychain.get(privateKeyKey(for: sessionId)) ?? "",
            passphrase: keychain.get(passphraseKey(for: sessionId)) ?? ""
        )
    }

    func copyCredentials(from sourceSessionId: UUID, to targetSessionId: UUID) {
        let creds = loadCredentials(for: sourceSessionId)
        saveCredentials(creds, for: targetSessionId)
    }

    func deleteCredentials(for sessionId: UUID) {
        lock.lock()
        defer { lock.unlock() }

        keychain.delete(passwordKey(for: sessionId))
        keychain.delete(privateKeyKey(for: sessionId))
        keychain.delete(passphraseKey(for: sessionId))
    }

    // MARK: - TOFU Known Host Fingerprints

    private func normalizedHostIdentifier(host: String, port: String) -> String {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePort = trimmedPort.isEmpty ? "22" : trimmedPort
        return "\(trimmedHost):\(effectivePort)"
    }

    private func loadKnownHostsLocked() -> [String: SSHKnownHostEntry] {
        guard let data = UserDefaults.standard.data(forKey: knownHostsDefaultsKey),
              let map = try? JSONDecoder().decode([String: SSHKnownHostEntry].self, from: data) else {
            return [:]
        }
        return map
    }

    private func saveKnownHostsLocked(_ map: [String: SSHKnownHostEntry]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: knownHostsDefaultsKey)
        }
    }

    func knownHost(forHost host: String, port: String) -> SSHKnownHostEntry? {
        lock.lock()
        defer { lock.unlock() }
        let key = normalizedHostIdentifier(host: host, port: port)
        return loadKnownHostsLocked()[key]
    }

    func exportKnownHosts() -> [String: SSHKnownHostEntry] {
        lock.lock()
        defer { lock.unlock() }
        return loadKnownHostsLocked()
    }

    func restoreKnownHosts(_ incoming: [String: SSHKnownHostEntry], overwrite: Bool) {
        lock.lock()
        defer { lock.unlock() }
        var map = overwrite ? [:] : loadKnownHostsLocked()
        for (k, v) in incoming {
            if overwrite || map[k] == nil {
                map[k] = v
            }
        }
        saveKnownHostsLocked(map)
    }

    func recordKnownHost(host: String, port: String, fingerprint: String, keyType: String) {
        guard !fingerprint.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        let key = normalizedHostIdentifier(host: host, port: port)
        var map = loadKnownHostsLocked()
        let now = Date()
        if var existing = map[key], existing.fingerprint == fingerprint {
            existing.lastVerified = now
            existing.keyType = keyType
            map[key] = existing
        } else {
            map[key] = SSHKnownHostEntry(
                hostKey: key,
                fingerprint: fingerprint,
                keyType: keyType,
                firstSeen: now,
                lastVerified: now
            )
        }
        saveKnownHostsLocked(map)
    }

    func removeKnownHost(forHost host: String, port: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = normalizedHostIdentifier(host: host, port: port)
        var map = loadKnownHostsLocked()
        map.removeValue(forKey: key)
        saveKnownHostsLocked(map)
    }

    func allKnownHosts() -> [SSHKnownHostEntry] {
        lock.lock()
        defer { lock.unlock() }
        return loadKnownHostsLocked().values.sorted { $0.lastVerified > $1.lastVerified }
    }

    func removeKnownHost(hostKey: String) {
        lock.lock()
        defer { lock.unlock() }
        var map = loadKnownHostsLocked()
        map.removeValue(forKey: hostKey)
        saveKnownHostsLocked(map)
    }

    func clearAllKnownHosts() {
        lock.lock()
        defer { lock.unlock() }
        saveKnownHostsLocked([:])
    }
}
