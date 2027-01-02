//
//  OmniDeskBackupManager.swift
//  OmniDesk
//
//  Full-app AES-256-GCM passphrase-encrypted backup & restore (.omnidesk)
//  covering all 6 workspaces (LinkDesk, NodePilot, ProxyWeb, DockerPilot, ShellPilot, VaultPilot),
//  Keychain secrets, SSH keys & known hosts, Rclone Crypt keys, Photo Sync config,
//  ProxyWeb incognito fingerprint preferences, snippets, extra keys, and shared Tailscale settings.
//

import CommonCrypto
import CryptoKit
import Foundation
import Security
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Codable Backup Models

struct OmniDeskBackupDockerSecrets: Codable {
    var sshPassword: String = ""
    var sshPrivateKey: String = ""
    var sshPassphrase: String = ""
    var authHeaderValue: String = ""
}

struct OmniDeskBackupShellHostSecrets: Codable {
    var password: String = ""
    var inlinePrivateKey: String = ""
    var inlinePassphrase: String = ""
}

struct OmniDeskBackupShellKeySecrets: Codable {
    var privateKeyPEM: String = ""
    var passphrase: String = ""
}

struct OmniDeskBackupTailscale: Codable {
    var hostname: String = ""
    var authKey: String = ""
    var controlUrl: String = ""
    var acceptRoutes: Bool = true
    var autoStart: Bool = false
    var oauthClientID: String = ""
    var oauthClientSecret: String = ""
    var oauthTag: String = ""
    var authKeyExpiresAt: String = ""
    var authKeyGeneratedViaOAuth: Bool = false

    enum CodingKeys: String, CodingKey {
        case hostname, authKey, controlUrl, acceptRoutes, autoStart
        case oauthClientID, oauthClientSecret, oauthTag, authKeyExpiresAt, authKeyGeneratedViaOAuth
    }

    init(
        hostname: String = "",
        authKey: String = "",
        controlUrl: String = "",
        acceptRoutes: Bool = true,
        autoStart: Bool = false,
        oauthClientID: String = "",
        oauthClientSecret: String = "",
        oauthTag: String = "",
        authKeyExpiresAt: String = "",
        authKeyGeneratedViaOAuth: Bool = false
    ) {
        self.hostname = hostname
        self.authKey = authKey
        self.controlUrl = controlUrl
        self.acceptRoutes = acceptRoutes
        self.autoStart = autoStart
        self.oauthClientID = oauthClientID
        self.oauthClientSecret = oauthClientSecret
        self.oauthTag = oauthTag
        self.authKeyExpiresAt = authKeyExpiresAt
        self.authKeyGeneratedViaOAuth = authKeyGeneratedViaOAuth
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        authKey = try c.decodeIfPresent(String.self, forKey: .authKey) ?? ""
        controlUrl = try c.decodeIfPresent(String.self, forKey: .controlUrl) ?? ""
        acceptRoutes = try c.decodeIfPresent(Bool.self, forKey: .acceptRoutes) ?? true
        autoStart = try c.decodeIfPresent(Bool.self, forKey: .autoStart) ?? false
        oauthClientID = try c.decodeIfPresent(String.self, forKey: .oauthClientID) ?? ""
        oauthClientSecret = try c.decodeIfPresent(String.self, forKey: .oauthClientSecret) ?? ""
        oauthTag = try c.decodeIfPresent(String.self, forKey: .oauthTag) ?? ""
        authKeyExpiresAt = try c.decodeIfPresent(String.self, forKey: .authKeyExpiresAt) ?? ""
        authKeyGeneratedViaOAuth = try c.decodeIfPresent(Bool.self, forKey: .authKeyGeneratedViaOAuth) ?? false
    }
}

struct OmniDeskBackupBundle: Codable {
    var version: Int = 1
    var exportedAt: Date = Date()
    var appVersion: String = ""

    var tailscale: OmniDeskBackupTailscale? = nil

    // 1. LinkDesk
    var linkDeskSessions: [ScrcpySessionModel] = []
    var linkDeskActions: [ScrcpyAction] = []

    // 2. NodePilot (PVE)
    var pveServers: [ServerProfile] = []
    var pveSecrets: [String: ServerSecret] = [:]
    var pveActiveServerId: String? = nil

    // 3. ProxyWeb
    var proxyProfiles: [ProxyProfile] = []
    var proxyPasswords: [String: String] = [:]
    var proxyBookmarks: [ProxyBookmark] = []
    var proxyActiveProfileId: String? = nil
    var proxyIsIncognito: Bool? = nil
    var proxyAllowSelfSignedWebCert: Bool? = nil
    var proxyDefaultDesktopMode: Bool? = nil
    var proxyIncognitoTimezone: String? = nil
    var proxyIncognitoLanguage: String? = nil
    var proxyIncognitoBlockWebRTC: Bool? = nil

    // 4. DockerPilot
    var dockerHosts: [DockerHostProfile] = []
    var dockerSecrets: [String: OmniDeskBackupDockerSecrets] = [:]
    var dockerActiveHostId: String? = nil

    // 5. ShellPilot
    var shellHosts: [ShellHostProfile] = []
    var shellHostSecrets: [String: OmniDeskBackupShellHostSecrets] = [:]
    var shellKeys: [ShellKeyItem] = []
    var shellKeySecrets: [String: OmniDeskBackupShellKeySecrets] = [:]
    var shellSnippets: [ShellSnippet] = []
    var shellForwards: [ShellPortForwardProfile] = []
    var shellExtraKeys: [SSHExtraKeyItem] = []
    var sshKnownHosts: [String: SSHKnownHostEntry]? = nil

    // 6. VaultPilot (Optional for backward compatibility with older backups)
    var vaultSources: [VaultSourceProfile]? = nil
    var vaultSourceSecrets: [String: VaultSourceSecrets]? = nil
    var vaultCrypts: [VaultCryptProfile]? = nil
    var vaultCryptSecrets: [String: VaultCryptSecrets]? = nil
    var vaultPhotoSyncConfig: VaultPhotoSyncConfig? = nil
    var vaultRequireBiometricForCrypt: Bool? = nil
    var vaultIsGridMode: Bool? = nil
    var vaultSortBy: String? = nil
    var vaultShowThumbnails: Bool? = nil
    var vaultEnableVideoPiP: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case version, exportedAt, appVersion, tailscale
        case linkDeskSessions, linkDeskActions
        case pveServers, pveSecrets, pveActiveServerId
        case proxyProfiles, proxyPasswords, proxyBookmarks
        case proxyActiveProfileId, proxyIsIncognito, proxyAllowSelfSignedWebCert, proxyDefaultDesktopMode
        case proxyIncognitoTimezone, proxyIncognitoLanguage, proxyIncognitoBlockWebRTC
        case dockerHosts, dockerSecrets, dockerActiveHostId
        case shellHosts, shellHostSecrets, shellKeys, shellKeySecrets, shellSnippets, shellForwards, shellExtraKeys, sshKnownHosts
        case vaultSources, vaultSourceSecrets, vaultCrypts, vaultCryptSecrets
        case vaultPhotoSyncConfig, vaultRequireBiometricForCrypt, vaultIsGridMode, vaultSortBy, vaultShowThumbnails, vaultEnableVideoPiP
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        exportedAt = try c.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date()
        appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion) ?? ""
        tailscale = try c.decodeIfPresent(OmniDeskBackupTailscale.self, forKey: .tailscale)

        linkDeskSessions = try c.decodeIfPresent([ScrcpySessionModel].self, forKey: .linkDeskSessions) ?? []
        linkDeskActions = try c.decodeIfPresent([ScrcpyAction].self, forKey: .linkDeskActions) ?? []

        pveServers = try c.decodeIfPresent([ServerProfile].self, forKey: .pveServers) ?? []
        pveSecrets = try c.decodeIfPresent([String: ServerSecret].self, forKey: .pveSecrets) ?? [:]
        pveActiveServerId = try c.decodeIfPresent(String.self, forKey: .pveActiveServerId)

        proxyProfiles = try c.decodeIfPresent([ProxyProfile].self, forKey: .proxyProfiles) ?? []
        proxyPasswords = try c.decodeIfPresent([String: String].self, forKey: .proxyPasswords) ?? [:]
        proxyBookmarks = try c.decodeIfPresent([ProxyBookmark].self, forKey: .proxyBookmarks) ?? []
        proxyActiveProfileId = try c.decodeIfPresent(String.self, forKey: .proxyActiveProfileId)
        proxyIsIncognito = try c.decodeIfPresent(Bool.self, forKey: .proxyIsIncognito)
        proxyAllowSelfSignedWebCert = try c.decodeIfPresent(Bool.self, forKey: .proxyAllowSelfSignedWebCert)
        proxyDefaultDesktopMode = try c.decodeIfPresent(Bool.self, forKey: .proxyDefaultDesktopMode)
        proxyIncognitoTimezone = try c.decodeIfPresent(String.self, forKey: .proxyIncognitoTimezone)
        proxyIncognitoLanguage = try c.decodeIfPresent(String.self, forKey: .proxyIncognitoLanguage)
        proxyIncognitoBlockWebRTC = try c.decodeIfPresent(Bool.self, forKey: .proxyIncognitoBlockWebRTC)

        dockerHosts = try c.decodeIfPresent([DockerHostProfile].self, forKey: .dockerHosts) ?? []
        dockerSecrets = try c.decodeIfPresent([String: OmniDeskBackupDockerSecrets].self, forKey: .dockerSecrets) ?? [:]
        dockerActiveHostId = try c.decodeIfPresent(String.self, forKey: .dockerActiveHostId)

        shellHosts = try c.decodeIfPresent([ShellHostProfile].self, forKey: .shellHosts) ?? []
        shellHostSecrets = try c.decodeIfPresent([String: OmniDeskBackupShellHostSecrets].self, forKey: .shellHostSecrets) ?? [:]
        shellKeys = try c.decodeIfPresent([ShellKeyItem].self, forKey: .shellKeys) ?? []
        shellKeySecrets = try c.decodeIfPresent([String: OmniDeskBackupShellKeySecrets].self, forKey: .shellKeySecrets) ?? [:]
        shellSnippets = try c.decodeIfPresent([ShellSnippet].self, forKey: .shellSnippets) ?? []
        shellForwards = try c.decodeIfPresent([ShellPortForwardProfile].self, forKey: .shellForwards) ?? []
        shellExtraKeys = try c.decodeIfPresent([SSHExtraKeyItem].self, forKey: .shellExtraKeys) ?? []
        sshKnownHosts = try c.decodeIfPresent([String: SSHKnownHostEntry].self, forKey: .sshKnownHosts)

        vaultSources = try c.decodeIfPresent([VaultSourceProfile].self, forKey: .vaultSources)
        vaultSourceSecrets = try c.decodeIfPresent([String: VaultSourceSecrets].self, forKey: .vaultSourceSecrets)
        vaultCrypts = try c.decodeIfPresent([VaultCryptProfile].self, forKey: .vaultCrypts)
        vaultCryptSecrets = try c.decodeIfPresent([String: VaultCryptSecrets].self, forKey: .vaultCryptSecrets)
        vaultPhotoSyncConfig = try c.decodeIfPresent(VaultPhotoSyncConfig.self, forKey: .vaultPhotoSyncConfig)
        vaultRequireBiometricForCrypt = try c.decodeIfPresent(Bool.self, forKey: .vaultRequireBiometricForCrypt)
        vaultIsGridMode = try c.decodeIfPresent(Bool.self, forKey: .vaultIsGridMode)
        vaultSortBy = try c.decodeIfPresent(String.self, forKey: .vaultSortBy)
        vaultShowThumbnails = try c.decodeIfPresent(Bool.self, forKey: .vaultShowThumbnails)
        vaultEnableVideoPiP = try c.decodeIfPresent(Bool.self, forKey: .vaultEnableVideoPiP)
    }
}

struct OmniDeskEncryptedEnvelope: Codable, Sendable {
    let format: String
    let version: Int
    let kdf: String
    let iterations: UInt32
    let saltBase64: String
    let ciphertextBase64: String
}

enum OmniDeskRestoreMode: String, CaseIterable, Identifiable {
    case merge
    case overwrite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .merge: return "合并导入（保留现有）"
        case .overwrite: return "覆盖还原（清空重写）"
        }
    }

    var description: String {
        switch self {
        case .merge: return "保留当前已有记录与密钥，仅补充备份中不存在的新主机、密钥、片段与书签。"
        case .overwrite: return "清空各工作区当前配置后，完全按备份文件还原（操作前需身份验证并二次确认）。"
        }
    }
}

struct OmniDeskBackupSummary: Equatable {
    var linkDeskCount: Int = 0
    var pveCount: Int = 0
    var proxyCount: Int = 0
    var dockerCount: Int = 0
    var shellHostCount: Int = 0
    var shellKeyCount: Int = 0
    var snippetCount: Int = 0
    var vaultCount: Int = 0

    var formattedLine: String {
        "LinkDesk \(linkDeskCount) · PVE \(pveCount) · 代理 \(proxyCount) · Docker \(dockerCount) · SSH主机 \(shellHostCount) · 密钥 \(shellKeyCount) · 片段 \(snippetCount) · 云盘 \(vaultCount)"
    }
}

enum OmniDeskBackupError: LocalizedError {
    case emptyPassphrase
    case invalidFileFormat
    case unsupportedVersion(Int)
    case fileTooLarge
    case keyDerivationFailed
    case decryptionFailed
    case corruptedPayload

    var errorDescription: String? {
        switch self {
        case .emptyPassphrase: return "请输入至少 6 位加密口令"
        case .invalidFileFormat: return "文件不是有效的 OmniDesk 加密备份 (.omnidesk)"
        case .unsupportedVersion(let v): return "当前应用版本不支持备份格式版本 v\(v)，请先更新 OmniDesk"
        case .fileTooLarge: return "备份文件体积超过 50 MB 上限，无法导入"
        case .keyDerivationFailed: return "密钥派生失败"
        case .decryptionFailed: return "解密失败：备份口令不正确或文件已损坏"
        case .corruptedPayload: return "备份内容解析失败：数据结构已损坏"
        }
    }
}

// MARK: - Backup & Restore Engine

@MainActor
enum OmniDeskBackupManager {
    private static let currentEnvelopeVersion = 1
    private static let currentBundleVersion = 1
    private static let exportKDF = "PBKDF2-HMAC-SHA256"
    private static let exportIterations: UInt32 = 600_000
    private static let minDecryptIterations: UInt32 = 10_000
    private static let maxDecryptIterations: UInt32 = 2_000_000
    static let maxImportFileBytes: Int64 = 50 * 1024 * 1024

    static func currentInventorySummary(pveAppState: AppState) -> OmniDeskBackupSummary {
        let linkDesk = SessionManager.shared.loadSessions().filter { $0.deviceType != .ssh }
        return OmniDeskBackupSummary(
            linkDeskCount: linkDesk.count,
            pveCount: pveAppState.servers.count,
            proxyCount: ProxyWebStore.shared.customProfiles.count,
            dockerCount: DockerPilotStore.shared.hosts.count,
            shellHostCount: ShellPilotStore.shared.hosts.count,
            shellKeyCount: ShellPilotStore.shared.keys.count,
            snippetCount: ShellPilotStore.shared.snippets.count,
            vaultCount: VaultPilotStore.shared.sources.count + VaultPilotStore.shared.crypts.count
        )
    }

    static func exportEncryptedBackup(passphrase: String, pveAppState: AppState) async throws -> (url: URL, summary: OmniDeskBackupSummary) {
        guard passphrase.count >= 6 else {
            throw OmniDeskBackupError.emptyPassphrase
        }

        let tsStore = UnifiedTailscaleStore.shared
        let proxyStore = ProxyWebStore.shared
        let dockerStore = DockerPilotStore.shared
        let shellStore = ShellPilotStore.shared
        let vaultStore = VaultPilotStore.shared
        let photoSyncStore = VaultPhotoSyncManager.shared

        var bundle = OmniDeskBackupBundle()
        bundle.version = currentBundleVersion
        bundle.exportedAt = Date()
        bundle.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"

        bundle.tailscale = OmniDeskBackupTailscale(
            hostname: tsStore.hostname,
            authKey: tsStore.authKey,
            controlUrl: tsStore.controlUrl,
            acceptRoutes: tsStore.acceptRoutes,
            autoStart: tsStore.autoStart,
            oauthClientID: tsStore.oauthClientID,
            oauthClientSecret: tsStore.oauthClientSecret,
            oauthTag: tsStore.oauthTag,
            authKeyExpiresAt: tsStore.authKeyExpiresAt,
            authKeyGeneratedViaOAuth: tsStore.authKeyGeneratedViaOAuth
        )

        // 1. LinkDesk
        bundle.linkDeskSessions = SessionManager.shared.loadSessions().filter { $0.deviceType != .ssh }
        bundle.linkDeskActions = ActionManager.shared.actions

        // 2. NodePilot
        bundle.pveServers = pveAppState.servers
        bundle.pveActiveServerId = pveAppState.activeServerId
        for srv in pveAppState.servers {
            bundle.pveSecrets[srv.id] = pveAppState.loadSecret(for: srv.id)
        }

        // 3. ProxyWeb
        bundle.proxyProfiles = proxyStore.customProfiles
        for p in proxyStore.customProfiles {
            let pwd = proxyStore.loadPassword(for: p.id)
            if !pwd.isEmpty {
                bundle.proxyPasswords[p.id] = pwd
            }
        }
        bundle.proxyBookmarks = proxyStore.bookmarks
        bundle.proxyActiveProfileId = proxyStore.activeProfileId
        bundle.proxyIsIncognito = proxyStore.isIncognito
        bundle.proxyAllowSelfSignedWebCert = proxyStore.allowSelfSignedWebCert
        bundle.proxyDefaultDesktopMode = proxyStore.defaultDesktopMode
        bundle.proxyIncognitoTimezone = proxyStore.incognitoFingerprintTimezone
        bundle.proxyIncognitoLanguage = proxyStore.incognitoFingerprintLanguage
        bundle.proxyIncognitoBlockWebRTC = proxyStore.incognitoBlockWebRTC

        // 4. DockerPilot
        bundle.dockerHosts = dockerStore.hosts
        bundle.dockerActiveHostId = dockerStore.activeHostId.isEmpty ? nil : dockerStore.activeHostId
        for h in dockerStore.hosts {
            let s = dockerStore.loadSecrets(for: h.id)
            bundle.dockerSecrets[h.id] = OmniDeskBackupDockerSecrets(
                sshPassword: s.sshPassword,
                sshPrivateKey: s.sshPrivateKey,
                sshPassphrase: s.sshPassphrase,
                authHeaderValue: s.authHeaderValue
            )
        }

        // 5. ShellPilot
        bundle.shellHosts = shellStore.hosts
        for h in shellStore.hosts {
            let s = shellStore.loadHostSecrets(for: h.id)
            bundle.shellHostSecrets[h.id] = OmniDeskBackupShellHostSecrets(
                password: s.password,
                inlinePrivateKey: s.inlinePrivateKey,
                inlinePassphrase: s.inlinePassphrase
            )
        }
        bundle.shellKeys = shellStore.keys
        for k in shellStore.keys {
            let s = shellStore.loadKeySecrets(for: k.id)
            bundle.shellKeySecrets[k.id] = OmniDeskBackupShellKeySecrets(
                privateKeyPEM: s.privateKeyPEM,
                passphrase: s.passphrase
            )
        }
        bundle.shellSnippets = shellStore.snippets
        bundle.shellForwards = shellStore.forwardRules
        bundle.shellExtraKeys = SSHExtraKeyStore.shared.keys
        bundle.sshKnownHosts = SSHKeyStore.shared.exportKnownHosts()

        // 6. VaultPilot (Sources, Crypt overlays, Photo Sync config, & preferences)
        bundle.vaultSources = vaultStore.sources
        var vsSec: [String: VaultSourceSecrets] = [:]
        for s in vaultStore.sources {
            vsSec[s.id] = vaultStore.loadSourceSecrets(for: s.id)
        }
        bundle.vaultSourceSecrets = vsSec
        bundle.vaultCrypts = vaultStore.crypts
        var vcSec: [String: VaultCryptSecrets] = [:]
        for c in vaultStore.crypts {
            vcSec[c.id] = vaultStore.loadCryptSecrets(for: c.id)
        }
        bundle.vaultCryptSecrets = vcSec
        bundle.vaultPhotoSyncConfig = photoSyncStore.config
        bundle.vaultRequireBiometricForCrypt = vaultStore.requireBiometricForCrypt
        bundle.vaultIsGridMode = vaultStore.isGridMode
        bundle.vaultSortBy = vaultStore.sortBy.rawValue
        bundle.vaultShowThumbnails = vaultStore.showThumbnails
        bundle.vaultEnableVideoPiP = vaultStore.enableVideoPiP

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plaintext = try encoder.encode(bundle)

        // Perform heavy PBKDF2-HMAC-SHA256 + AES-256-GCM encryption off @MainActor.
        let passCopy = passphrase
        let envelopeData: Data = try await Task.detached(priority: .userInitiated) {
            let envelope = try Self.encryptOffMain(plaintext: plaintext, passphrase: passCopy)
            return try JSONEncoder().encode(envelope)
        }.value

        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let fileName = "OmniDesk-backup-\(fmt.string(from: Date())).omnidesk"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OmniDeskBackups", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outURL = dir.appendingPathComponent(fileName)
        try envelopeData.write(to: outURL, options: [.atomic, .completeFileProtection])

        let summary = OmniDeskBackupSummary(
            linkDeskCount: bundle.linkDeskSessions.count,
            pveCount: bundle.pveServers.count,
            proxyCount: bundle.proxyProfiles.count,
            dockerCount: bundle.dockerHosts.count,
            shellHostCount: bundle.shellHosts.count,
            shellKeyCount: bundle.shellKeys.count,
            snippetCount: bundle.shellSnippets.count,
            vaultCount: (bundle.vaultSources?.count ?? 0) + (bundle.vaultCrypts?.count ?? 0)
        )
        AppLogger.shared.info("backup", "Exported encrypted OmniDesk backup: \(summary.formattedLine)")
        return (outURL, summary)
    }

    static func importEncryptedBackup(
        from data: Data,
        passphrase: String,
        mode: OmniDeskRestoreMode,
        pveAppState: AppState
    ) async throws -> OmniDeskBackupSummary {
        guard !passphrase.isEmpty else {
            throw OmniDeskBackupError.emptyPassphrase
        }
        guard Int64(data.count) <= maxImportFileBytes else {
            throw OmniDeskBackupError.fileTooLarge
        }

        guard let envelope = try? JSONDecoder().decode(OmniDeskEncryptedEnvelope.self, from: data),
              envelope.format == "omnidesk-encrypted-backup" else {
            throw OmniDeskBackupError.invalidFileFormat
        }
        guard envelope.version >= 1 && envelope.version <= currentEnvelopeVersion else {
            throw OmniDeskBackupError.unsupportedVersion(envelope.version)
        }
        guard envelope.kdf == exportKDF,
              envelope.iterations >= minDecryptIterations,
              envelope.iterations <= maxDecryptIterations else {
            throw OmniDeskBackupError.invalidFileFormat
        }

        // Perform heavy PBKDF2 + AES-GCM decryption off @MainActor.
        let passCopy = passphrase
        let plaintext: Data = try await Task.detached(priority: .userInitiated) {
            // Backward compatibility: older exports trimmed surrounding whitespace from passphrases.
            do {
                return try Self.decryptOffMain(envelope: envelope, passphrase: passCopy)
            } catch {
                let trimmed = passCopy.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed != passCopy && !trimmed.isEmpty {
                    return try Self.decryptOffMain(envelope: envelope, passphrase: trimmed)
                }
                throw error
            }
        }.value

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let bundle: OmniDeskBackupBundle
        do {
            bundle = try decoder.decode(OmniDeskBackupBundle.self, from: plaintext)
        } catch {
            AppLogger.shared.error("backup", "Backup JSON decode failed: \(error.localizedDescription)")
            throw OmniDeskBackupError.corruptedPayload
        }
        guard bundle.version >= 1 && bundle.version <= currentBundleVersion else {
            throw OmniDeskBackupError.unsupportedVersion(bundle.version)
        }

        var summary = OmniDeskBackupSummary()

        // 0. Tailscale config (do NOT clobber OAuth/Headscale users in merge mode)
        if let ts = bundle.tailscale {
            let tsStore = UnifiedTailscaleStore.shared
            let isUnconfigured = tsStore.authKey.isEmpty
                && tsStore.oauthClientID.isEmpty
                && tsStore.controlUrl.isEmpty
                && tsStore.hostname.isEmpty
            if mode == .overwrite || isUnconfigured {
                tsStore.hostname = ts.hostname
                tsStore.authKey = ts.authKey
                tsStore.controlUrl = ts.controlUrl
                tsStore.acceptRoutes = ts.acceptRoutes
                tsStore.autoStart = ts.autoStart
                tsStore.oauthClientID = ts.oauthClientID
                tsStore.oauthClientSecret = ts.oauthClientSecret
                tsStore.oauthTag = ts.oauthTag
                tsStore.authKeyExpiresAt = ts.authKeyExpiresAt
                tsStore.authKeyGeneratedViaOAuth = ts.authKeyGeneratedViaOAuth
                tsStore.saveSettings()
                pveAppState.tsHostname = ts.hostname
                pveAppState.tsAuthKey = ts.authKey
                pveAppState.tsControlUrl = ts.controlUrl
            }
        }

        // 1. LinkDesk (batch persist + synchronous ActionManager replace + UI reload notification)
        summary.linkDeskCount = SessionManager.shared.replaceNonSSHSessionsFromBackup(
            bundle.linkDeskSessions,
            overwrite: mode == .overwrite
        )
        ActionManager.shared.replaceAllActionsFromBackup(
            bundle.linkDeskActions,
            overwrite: mode == .overwrite
        )

        // 2. NodePilot (PVE)
        summary.pveCount = await pveAppState.replaceAllServersFromBackup(
            servers: bundle.pveServers,
            secrets: bundle.pveSecrets,
            activeServerId: bundle.pveActiveServerId,
            overwrite: mode == .overwrite
        )

        // 3. ProxyWeb (preserves exact order, IDs, incognito fingerprint prefs, active profile, & re-applies relay once)
        summary.proxyCount = await ProxyWebStore.shared.replaceAllFromBackup(
            profiles: bundle.proxyProfiles,
            passwords: bundle.proxyPasswords,
            bookmarks: bundle.proxyBookmarks,
            activeProfileId: bundle.proxyActiveProfileId,
            isIncognito: bundle.proxyIsIncognito,
            allowSelfSignedWebCert: bundle.proxyAllowSelfSignedWebCert,
            defaultDesktopMode: bundle.proxyDefaultDesktopMode,
            incognitoTimezone: bundle.proxyIncognitoTimezone,
            incognitoLanguage: bundle.proxyIncognitoLanguage,
            incognitoBlockWebRTC: bundle.proxyIncognitoBlockWebRTC,
            overwrite: mode == .overwrite
        )

        // 4. DockerPilot (no per-host connect stall during wipe, resets Go bridge, reconnects once if mounted)
        var dockerSecretMap: [String: DockerHostSecrets] = [:]
        for (id, s) in bundle.dockerSecrets {
            dockerSecretMap[id] = DockerHostSecrets(
                sshPassword: s.sshPassword,
                sshPrivateKey: s.sshPrivateKey,
                sshPassphrase: s.sshPassphrase,
                authHeaderValue: s.authHeaderValue
            )
        }
        summary.dockerCount = await DockerPilotStore.shared.replaceAllFromBackup(
            hosts: bundle.dockerHosts,
            secrets: dockerSecretMap,
            activeHostId: bundle.dockerActiveHostId,
            overwrite: mode == .overwrite
        )

        // 5. ShellPilot + Extra Keys + Known Hosts
        var shellHostSecMap: [String: ShellHostSecrets] = [:]
        for (id, s) in bundle.shellHostSecrets {
            shellHostSecMap[id] = ShellHostSecrets(
                password: s.password,
                inlinePrivateKey: s.inlinePrivateKey,
                inlinePassphrase: s.inlinePassphrase
            )
        }
        var shellKeySecMap: [String: ShellKeySecrets] = [:]
        for (id, s) in bundle.shellKeySecrets {
            shellKeySecMap[id] = ShellKeySecrets(
                privateKeyPEM: s.privateKeyPEM,
                passphrase: s.passphrase
            )
        }
        let shellRes = await ShellPilotStore.shared.replaceAllFromBackup(
            hosts: bundle.shellHosts,
            hostSecrets: shellHostSecMap,
            keys: bundle.shellKeys,
            keySecrets: shellKeySecMap,
            snippets: bundle.shellSnippets,
            forwards: bundle.shellForwards,
            overwrite: mode == .overwrite
        )
        summary.shellHostCount = shellRes.hosts
        summary.shellKeyCount = shellRes.keys
        summary.snippetCount = shellRes.snippets

        if !bundle.shellExtraKeys.isEmpty {
            if mode == .overwrite {
                SSHExtraKeyStore.shared.keys = bundle.shellExtraKeys
                SSHExtraKeyStore.shared.save()
            } else {
                var existingKeyIds = Set(SSHExtraKeyStore.shared.keys.map(\.id))
                var changed = false
                for k in bundle.shellExtraKeys where existingKeyIds.insert(k.id).inserted {
                    SSHExtraKeyStore.shared.keys.append(k)
                    changed = true
                }
                if changed {
                    SSHExtraKeyStore.shared.save()
                }
            }
        }
        if let knownHosts = bundle.sshKnownHosts {
            SSHKeyStore.shared.restoreKnownHosts(knownHosts, overwrite: mode == .overwrite)
        }

        // 6. VaultPilot (safe merge secret handling + re-lock + Photo Sync config + preferences)
        if let vSources = bundle.vaultSources {
            let vCrypts = bundle.vaultCrypts ?? []
            let vaultRes = await VaultPilotStore.shared.replaceAllFromBackup(
                sources: vSources,
                sourceSecrets: bundle.vaultSourceSecrets ?? [:],
                crypts: vCrypts,
                cryptSecrets: bundle.vaultCryptSecrets ?? [:],
                overwrite: mode == .overwrite
            )
            summary.vaultCount = vaultRes.addedSources + vaultRes.addedCrypts
        } else if mode == .overwrite {
            _ = await VaultPilotStore.shared.replaceAllFromBackup(
                sources: [],
                sourceSecrets: [:],
                crypts: [],
                cryptSecrets: [:],
                overwrite: true
            )
        }
        if mode == .overwrite {
            VaultPilotStore.shared.applyRestoredPreferences(
                requireBiometricForCrypt: bundle.vaultRequireBiometricForCrypt,
                isGridMode: bundle.vaultIsGridMode,
                sortBy: bundle.vaultSortBy,
                showThumbnails: bundle.vaultShowThumbnails,
                enableVideoPiP: bundle.vaultEnableVideoPiP
            )
        }
        VaultPhotoSyncManager.shared.handleBackupRestore(
            newConfig: bundle.vaultPhotoSyncConfig,
            overwrite: mode == .overwrite
        )

        AppLogger.shared.info("backup", "Restored OmniDesk backup (\(mode.rawValue)): \(summary.formattedLine)")
        return summary
    }

    // MARK: - AES-256-GCM + PBKDF2-HMAC-SHA256 (nonisolated for background thread execution)

    private nonisolated static func encryptOffMain(plaintext: Data, passphrase: String) throws -> OmniDeskEncryptedEnvelope {
        var saltBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes) == errSecSuccess else {
            throw OmniDeskBackupError.keyDerivationFailed
        }
        let salt = Data(saltBytes)
        let key = try deriveKeyOffMain(passphrase: passphrase, salt: salt, iterations: exportIterations)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw OmniDeskBackupError.keyDerivationFailed
        }
        return OmniDeskEncryptedEnvelope(
            format: "omnidesk-encrypted-backup",
            version: currentEnvelopeVersion,
            kdf: exportKDF,
            iterations: exportIterations,
            saltBase64: salt.base64EncodedString(),
            ciphertextBase64: combined.base64EncodedString()
        )
    }

    private nonisolated static func decryptOffMain(envelope: OmniDeskEncryptedEnvelope, passphrase: String) throws -> Data {
        guard let salt = Data(base64Encoded: envelope.saltBase64),
              salt.count >= 16,
              let combined = Data(base64Encoded: envelope.ciphertextBase64),
              !combined.isEmpty else {
            throw OmniDeskBackupError.invalidFileFormat
        }
        let key = try deriveKeyOffMain(passphrase: passphrase, salt: salt, iterations: envelope.iterations)
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw OmniDeskBackupError.decryptionFailed
        }
    }

    private nonisolated static func deriveKeyOffMain(passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        var passData = Data(passphrase.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        defer {
            for i in derived.indices { derived[i] = 0 }
            passData.resetBytes(in: 0..<passData.count)
        }
        let status: Int32 = derived.withUnsafeMutableBytes { derivedBuf in
            salt.withUnsafeBytes { saltBuf in
                passData.withUnsafeBytes { passBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBuf.baseAddress?.assumingMemoryBound(to: Int8.self),
                        passData.count,
                        saltBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        derivedBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw OmniDeskBackupError.keyDerivationFailed
        }
        return SymmetricKey(data: Data(derived))
    }
}

// MARK: - Backup & Restore UI

struct OmniDeskBackupView: View {
    @EnvironmentObject var pveAppState: AppState
    @ObservedObject private var proxyStore = ProxyWebStore.shared
    @ObservedObject private var dockerStore = DockerPilotStore.shared
    @ObservedObject private var shellStore = ShellPilotStore.shared
    @ObservedObject private var vaultStore = VaultPilotStore.shared

    @State private var exportPassphrase: String = ""
    @State private var exportPassphraseConfirm: String = ""
    @State private var importPassphrase: String = ""
    @State private var restoreMode: OmniDeskRestoreMode = .merge

    @State private var shareURL: URL? = nil
    @State private var showShareSheet: Bool = false
    @State private var showFileImporter: Bool = false
    @State private var pendingOverwriteData: Data? = nil
    @State private var showOverwriteConfirm: Bool = false

    @State private var statusNotice: String? = nil
    @State private var errorMessage: String? = nil
    @State private var isBusy: Bool = false

    private var canExport: Bool {
        exportPassphrase.count >= 6 && exportPassphrase == exportPassphraseConfirm
    }

    var body: some View {
        let inv = OmniDeskBackupManager.currentInventorySummary(pveAppState: pveAppState)

        List {
            Section("当前本机资产总览") {
                Text(inv.formattedLine)
                    .font(.caption.monospaced())
                    .foregroundStyle(Color.secondary)
            }

            if let statusNotice {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.green)
                        Text(statusNotice)
                            .font(.caption)
                    }
                }
            }

            if let errorMessage {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.red)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                    }
                }
            }

            Section {
                SecureField("设置加密口令（至少 6 位，推荐 8 位以上）", text: $exportPassphrase)
                SecureField("再次确认口令", text: $exportPassphraseConfirm)

                if !exportPassphraseConfirm.isEmpty && exportPassphrase != exportPassphraseConfirm {
                    Text("两次输入的口令不一致")
                        .font(.caption)
                        .foregroundStyle(Color.red)
                }

                Button {
                    performExport()
                } label: {
                    HStack {
                        if isBusy {
                            ProgressView().padding(.trailing, 4)
                        } else {
                            Image(systemName: "lock.doc.fill")
                        }
                        Text(isBusy ? "正在验证并加密导出…" : "生成并导出 .omnidesk 加密备份")
                            .fontWeight(.semibold)
                    }
                }
                .disabled(!canExport || isBusy)
            } header: {
                Text("导出全量加密备份")
            } footer: {
                Text("采用 60 万次 PBKDF2-HMAC-SHA256 + AES-256-GCM 加密，导出前需通过设备面容/指纹或密码验证。包含全部 6 个工作区的主机、密码、SSH 私钥与已知主机指纹、ProxyWeb 无痕指纹偏好、VaultPilot 存储源、Rclone Crypt 密钥与相册同步配置、命令片段、扩展按键及 Tailscale 配置。")
            }

            Section {
                Picker("还原策略", selection: $restoreMode) {
                    ForEach(OmniDeskRestoreMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                Text(restoreMode.description)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)

                SecureField("输入备份文件的解密口令", text: $importPassphrase)

                Button {
                    showFileImporter = true
                } label: {
                    HStack {
                        if isBusy {
                            ProgressView().padding(.trailing, 4)
                        } else {
                            Image(systemName: "arrow.down.doc.fill")
                        }
                        Text(isBusy ? "正在解密还原…" : "选择 .omnidesk 文件并还原")
                            .fontWeight(.semibold)
                    }
                }
                .disabled(importPassphrase.isEmpty || isBusy)
            } header: {
                Text("从加密备份恢复")
            }
        }
        .navigationTitle("加密备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showShareSheet, onDismiss: {
            if let old = shareURL {
                try? FileManager.default.removeItem(at: old)
                shareURL = nil
            }
        }) {
            if let url = shareURL {
                ShareSheet(activityItems: [url])
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.data, .json, .item],
            allowsMultipleSelection: false
        ) { result in
            handleImportResult(result)
        }
        .confirmationDialog(
            "确认清空并覆盖全部 6 个工作区配置？",
            isPresented: $showOverwriteConfirm,
            titleVisibility: .visible
        ) {
            Button("验证身份并覆盖还原", role: .destructive) {
                guard let data = pendingOverwriteData else { return }
                pendingOverwriteData = nil
                executeImport(data: data, mode: .overwrite, requireAuth: true)
            }
            Button("取消", role: .cancel) {
                pendingOverwriteData = nil
            }
        } message: {
            Text("覆盖还原将清空本机现有的所有主机、SSH 密钥、代理配置与 VaultPilot 存储源及加密视图，并完全以备份文件内容替换。")
        }
    }

    private func performExport() {
        errorMessage = nil
        statusNotice = nil
        Task {
            isBusy = true
            defer { isBusy = false }

            let auth = await AppLockManager.shared.authenticateOwner(
                reason: "验证身份以导出包含服务器凭据与加密密钥的 OmniDesk 备份"
            )
            guard auth.success else {
                errorMessage = auth.errorMessage ?? "身份验证未通过，已取消导出"
                return
            }

            do {
                let (url, summary) = try await OmniDeskBackupManager.exportEncryptedBackup(
                    passphrase: exportPassphrase,
                    pveAppState: pveAppState
                )
                exportPassphrase = ""
                exportPassphraseConfirm = ""
                shareURL = url
                showShareSheet = true
                statusNotice = "已生成加密备份（\(summary.formattedLine)）"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let err):
            errorMessage = err.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            errorMessage = nil
            statusNotice = nil

            let granted = url.startAccessingSecurityScopedResource()
            defer {
                if granted { url.stopAccessingSecurityScopedResource() }
            }
            do {
                if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
                   let fileSize = values.fileSize,
                   Int64(fileSize) > OmniDeskBackupManager.maxImportFileBytes {
                    errorMessage = OmniDeskBackupError.fileTooLarge.localizedDescription
                    return
                }
                let data = try Data(contentsOf: url)
                if restoreMode == .overwrite {
                    pendingOverwriteData = data
                    showOverwriteConfirm = true
                } else {
                    executeImport(data: data, mode: .merge, requireAuth: false)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func executeImport(data: Data, mode: OmniDeskRestoreMode, requireAuth: Bool) {
        Task {
            isBusy = true
            errorMessage = nil
            statusNotice = nil
            defer { isBusy = false }

            if requireAuth {
                let auth = await AppLockManager.shared.authenticateOwner(
                    reason: "验证身份以清空并覆盖还原 OmniDesk 全部配置"
                )
                guard auth.success else {
                    errorMessage = auth.errorMessage ?? "身份验证未通过，已取消覆盖还原"
                    return
                }
            }

            do {
                let summary = try await OmniDeskBackupManager.importEncryptedBackup(
                    from: data,
                    passphrase: importPassphrase,
                    mode: mode,
                    pveAppState: pveAppState
                )
                statusNotice = "还原成功（\(summary.formattedLine)）"
                importPassphrase = ""
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
