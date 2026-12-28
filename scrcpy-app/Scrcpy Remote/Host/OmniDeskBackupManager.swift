//
//  OmniDeskBackupManager.swift
//  OmniDesk
//
//  Full-app AES-256-GCM passphrase-encrypted backup & restore (.omnidesk)
//  covering all 6 workspaces (LinkDesk, NodePilot, ProxyWeb, DockerPilot, ShellPilot, VaultPilot),
//  Keychain secrets, SSH keys, Rclone Crypt keys, snippets, extra keys, and shared Tailscale settings.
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

    // 3. ProxyWeb
    var proxyProfiles: [ProxyProfile] = []
    var proxyPasswords: [String: String] = [:]
    var proxyBookmarks: [ProxyBookmark] = []

    // 4. DockerPilot
    var dockerHosts: [DockerHostProfile] = []
    var dockerSecrets: [String: OmniDeskBackupDockerSecrets] = [:]

    // 5. ShellPilot
    var shellHosts: [ShellHostProfile] = []
    var shellHostSecrets: [String: OmniDeskBackupShellHostSecrets] = [:]
    var shellKeys: [ShellKeyItem] = []
    var shellKeySecrets: [String: OmniDeskBackupShellKeySecrets] = [:]
    var shellSnippets: [ShellSnippet] = []
    var shellForwards: [ShellPortForwardProfile] = []
    var shellExtraKeys: [SSHExtraKeyItem] = []

    // 6. VaultPilot (Optional for backward compatibility with older backups)
    var vaultSources: [VaultSourceProfile]? = nil
    var vaultSourceSecrets: [String: VaultSourceSecrets]? = nil
    var vaultCrypts: [VaultCryptProfile]? = nil
    var vaultCryptSecrets: [String: VaultCryptSecrets]? = nil
}

struct OmniDeskEncryptedEnvelope: Codable {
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
        case .merge: return "保留当前已有记录，仅补充备份中不存在的新主机、密钥、片段与书签。"
        case .overwrite: return "清空各工作区当前配置后，完全按备份文件还原。"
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
    case keyDerivationFailed
    case decryptionFailed

    var errorDescription: String? {
        switch self {
        case .emptyPassphrase: return "请输入至少 4 位加密口令"
        case .invalidFileFormat: return "文件不是有效的 OmniDesk 加密备份 (.omnidesk)"
        case .keyDerivationFailed: return "密钥派生失败"
        case .decryptionFailed: return "解密失败：备份口令不正确或文件已损坏"
        }
    }
}

// MARK: - Backup & Restore Engine

@MainActor
enum OmniDeskBackupManager {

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

    static func exportEncryptedBackup(passphrase: String, pveAppState: AppState) throws -> (url: URL, summary: OmniDeskBackupSummary) {
        let trimmedPass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedPass.count >= 4 else {
            throw OmniDeskBackupError.emptyPassphrase
        }

        let tsStore = UnifiedTailscaleStore.shared
        let proxyStore = ProxyWebStore.shared
        let dockerStore = DockerPilotStore.shared
        let shellStore = ShellPilotStore.shared

        var bundle = OmniDeskBackupBundle()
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
            authKeyExpiresAt: tsStore.authKeyExpiresAt
        )

        // 1. LinkDesk
        bundle.linkDeskSessions = SessionManager.shared.loadSessions().filter { $0.deviceType != .ssh }
        bundle.linkDeskActions = ActionManager.shared.actions

        // 2. NodePilot
        bundle.pveServers = pveAppState.servers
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

        // 4. DockerPilot
        bundle.dockerHosts = dockerStore.hosts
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

        // 6. VaultPilot
        let vaultStore = VaultPilotStore.shared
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

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plaintext = try encoder.encode(bundle)

        let envelope = try encrypt(plaintext: plaintext, passphrase: trimmedPass)
        let envelopeData = try JSONEncoder().encode(envelope)

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyyMMdd-HHmm"
        let fileName = "OmniDesk-backup-\(fmt.string(from: Date())).omnidesk"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OmniDeskBackups", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outURL = dir.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: outURL)
        try envelopeData.write(to: outURL, options: .atomic)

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
        let trimmedPass = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPass.isEmpty else {
            throw OmniDeskBackupError.emptyPassphrase
        }

        guard let envelope = try? JSONDecoder().decode(OmniDeskEncryptedEnvelope.self, from: data),
              envelope.format == "omnidesk-encrypted-backup" else {
            throw OmniDeskBackupError.invalidFileFormat
        }

        let plaintext = try decrypt(envelope: envelope, passphrase: trimmedPass)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let bundle = try? decoder.decode(OmniDeskBackupBundle.self, from: plaintext) else {
            throw OmniDeskBackupError.decryptionFailed
        }

        var summary = OmniDeskBackupSummary()

        // 0. Tailscale config
        if let ts = bundle.tailscale {
            let tsStore = UnifiedTailscaleStore.shared
            if mode == .overwrite || tsStore.authKey.isEmpty {
                tsStore.hostname = ts.hostname
                tsStore.authKey = ts.authKey
                tsStore.controlUrl = ts.controlUrl
                tsStore.acceptRoutes = ts.acceptRoutes
                tsStore.autoStart = ts.autoStart
                tsStore.oauthClientID = ts.oauthClientID
                tsStore.oauthClientSecret = ts.oauthClientSecret
                tsStore.oauthTag = ts.oauthTag
                tsStore.authKeyExpiresAt = ts.authKeyExpiresAt
                tsStore.saveSettings()
            }
        }

        // 1. LinkDesk
        if mode == .overwrite {
            SessionManager.shared.clearSessions()
            for act in ActionManager.shared.actions {
                ActionManager.shared.deleteAction(id: act.id)
            }
        }
        let existingLinkIds = Set(SessionManager.shared.loadSessions().map { $0.id })
        for sess in bundle.linkDeskSessions where sess.deviceType != .ssh {
            if mode == .overwrite || !existingLinkIds.contains(sess.id) {
                SessionManager.shared.saveSession(sess)
                summary.linkDeskCount += 1
            }
        }
        let existingActionIds = Set(ActionManager.shared.actions.map { $0.id })
        for act in bundle.linkDeskActions {
            if mode == .overwrite || !existingActionIds.contains(act.id) {
                ActionManager.shared.saveAction(act)
            }
        }

        // 2. NodePilot (PVE)
        if mode == .overwrite {
            for srv in pveAppState.servers {
                KeychainStore.delete(account: "pve_secret_\(srv.id)")
            }
            pveAppState.servers = []
        }
        var pveList = pveAppState.servers
        for srv in bundle.pveServers {
            let exists = pveList.contains(where: { $0.id == srv.id })
            if mode == .overwrite || !exists {
                if let idx = pveList.firstIndex(where: { $0.id == srv.id }) {
                    pveList[idx] = srv
                } else {
                    pveList.append(srv)
                }
                if let sec = bundle.pveSecrets[srv.id],
                   let secData = try? JSONEncoder().encode(sec),
                   let secStr = String(data: secData, encoding: .utf8) {
                    KeychainStore.save(secStr, account: "pve_secret_\(srv.id)")
                }
                summary.pveCount += 1
            }
        }
        if let pveData = try? JSONEncoder().encode(pveList) {
            UserDefaults.standard.set(pveData, forKey: "pve_servers_v1")
        }
        pveAppState.loadSavedServers()

        // 3. ProxyWeb
        let proxyStore = ProxyWebStore.shared
        if mode == .overwrite {
            for p in proxyStore.customProfiles {
                await proxyStore.deleteProfile(id: p.id)
            }
            for bm in proxyStore.bookmarks {
                proxyStore.deleteBookmark(id: bm.id)
            }
        }
        let existingProxyIds = Set(proxyStore.customProfiles.map { $0.id })
        for p in bundle.proxyProfiles {
            if mode == .overwrite || !existingProxyIds.contains(p.id) {
                await proxyStore.saveProfile(p, password: bundle.proxyPasswords[p.id] ?? "")
                summary.proxyCount += 1
            }
        }
        let existingBookmarkURLs = Set(proxyStore.bookmarks.map { $0.url })
        for bm in bundle.proxyBookmarks {
            if mode == .overwrite || !existingBookmarkURLs.contains(bm.url) {
                proxyStore.addBookmark(title: bm.title, url: bm.url)
            }
        }

        // 4. DockerPilot
        let dockerStore = DockerPilotStore.shared
        if mode == .overwrite {
            for h in dockerStore.hosts {
                await dockerStore.deleteHost(h)
            }
        }
        let existingDockerIds = Set(dockerStore.hosts.map { $0.id })
        for h in bundle.dockerHosts {
            if mode == .overwrite || !existingDockerIds.contains(h.id) {
                let s = bundle.dockerSecrets[h.id] ?? OmniDeskBackupDockerSecrets()
                await dockerStore.saveHost(
                    h,
                    secrets: DockerHostSecrets(
                        sshPassword: s.sshPassword,
                        sshPrivateKey: s.sshPrivateKey,
                        sshPassphrase: s.sshPassphrase,
                        authHeaderValue: s.authHeaderValue
                    ),
                    activate: false
                )
                summary.dockerCount += 1
            }
        }

        // 5. ShellPilot
        let shellStore = ShellPilotStore.shared
        if mode == .overwrite {
            for h in shellStore.hosts { shellStore.deleteHost(h.id) }
            for k in shellStore.keys { shellStore.deleteKey(k.id) }
            for s in shellStore.snippets { shellStore.deleteSnippet(s.id) }
            for f in shellStore.forwardRules { shellStore.deleteForwardRule(f.id) }
        }
        let existingShellKeyIds = Set(shellStore.keys.map { $0.id })
        for k in bundle.shellKeys {
            if mode == .overwrite || !existingShellKeyIds.contains(k.id) {
                shellStore.keys.append(k)
                if let ks = bundle.shellKeySecrets[k.id] {
                    shellStore.saveKeySecrets(
                        ShellKeySecrets(privateKeyPEM: ks.privateKeyPEM, passphrase: ks.passphrase),
                        for: k.id
                    )
                }
                summary.shellKeyCount += 1
            }
        }
        if let kData = try? JSONEncoder().encode(shellStore.keys) {
            UserDefaults.standard.set(kData, forKey: "omnidesk.shellpilot.keys_v1")
        }

        let existingShellHostIds = Set(shellStore.hosts.map { $0.id })
        for h in bundle.shellHosts {
            if mode == .overwrite || !existingShellHostIds.contains(h.id) {
                let s = bundle.shellHostSecrets[h.id] ?? OmniDeskBackupShellHostSecrets()
                shellStore.saveHost(
                    h,
                    secrets: ShellHostSecrets(
                        password: s.password,
                        inlinePrivateKey: s.inlinePrivateKey,
                        inlinePassphrase: s.inlinePassphrase
                    )
                )
                summary.shellHostCount += 1
            }
        }

        let existingSnippetIds = Set(shellStore.snippets.map { $0.id })
        for sn in bundle.shellSnippets {
            if mode == .overwrite || !existingSnippetIds.contains(sn.id) {
                shellStore.saveSnippet(sn)
                summary.snippetCount += 1
            }
        }

        let existingForwardIds = Set(shellStore.forwardRules.map { $0.id })
        for fw in bundle.shellForwards {
            if mode == .overwrite || !existingForwardIds.contains(fw.id) {
                shellStore.saveForwardRule(fw)
            }
        }

        if !bundle.shellExtraKeys.isEmpty && (mode == .overwrite || SSHExtraKeyStore.shared.keys.isEmpty) {
            SSHExtraKeyStore.shared.keys = bundle.shellExtraKeys
            SSHExtraKeyStore.shared.save()
        }

        // 6. VaultPilot
        if let vSources = bundle.vaultSources {
            let vCrypts = bundle.vaultCrypts ?? []
            await VaultPilotStore.shared.replaceAllFromBackup(
                sources: vSources,
                sourceSecrets: bundle.vaultSourceSecrets ?? [:],
                crypts: vCrypts,
                cryptSecrets: bundle.vaultCryptSecrets ?? [:],
                overwrite: mode == .overwrite
            )
            summary.vaultCount = vSources.count + vCrypts.count
        }

        AppLogger.shared.info("backup", "Restored OmniDesk backup (\(mode.rawValue)): \(summary.formattedLine)")
        return summary
    }

    // MARK: - AES-256-GCM + PBKDF2-HMAC-SHA256

    private static func encrypt(plaintext: Data, passphrase: String) throws -> OmniDeskEncryptedEnvelope {
        var saltBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes) == errSecSuccess else {
            throw OmniDeskBackupError.keyDerivationFailed
        }
        let salt = Data(saltBytes)
        let iterations: UInt32 = 100_000
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw OmniDeskBackupError.keyDerivationFailed
        }
        return OmniDeskEncryptedEnvelope(
            format: "omnidesk-encrypted-backup",
            version: 1,
            kdf: "PBKDF2-HMAC-SHA256",
            iterations: iterations,
            saltBase64: salt.base64EncodedString(),
            ciphertextBase64: combined.base64EncodedString()
        )
    }

    private static func decrypt(envelope: OmniDeskEncryptedEnvelope, passphrase: String) throws -> Data {
        guard let salt = Data(base64Encoded: envelope.saltBase64),
              let combined = Data(base64Encoded: envelope.ciphertextBase64) else {
            throw OmniDeskBackupError.invalidFileFormat
        }
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: max(10_000, envelope.iterations))
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw OmniDeskBackupError.decryptionFailed
        }
    }

    private static func deriveKey(passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        let passData = Data(passphrase.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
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

    @State private var exportPassphrase: String = ""
    @State private var exportPassphraseConfirm: String = ""
    @State private var importPassphrase: String = ""
    @State private var restoreMode: OmniDeskRestoreMode = .merge

    @State private var shareURL: URL? = nil
    @State private var showShareSheet: Bool = false
    @State private var showFileImporter: Bool = false

    @State private var statusNotice: String? = nil
    @State private var errorMessage: String? = nil
    @State private var isBusy: Bool = false

    private var canExport: Bool {
        let p1 = exportPassphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let p2 = exportPassphraseConfirm.trimmingCharacters(in: .whitespacesAndNewlines)
        return p1.count >= 4 && p1 == p2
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
                SecureField("设置加密口令（至少 4 位）", text: $exportPassphrase)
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
                        Image(systemName: "lock.doc.fill")
                        Text("生成并导出 .omnidesk 加密备份")
                            .fontWeight(.semibold)
                    }
                }
                .disabled(!canExport || isBusy)
            } header: {
                Text("导出全量加密备份")
            } footer: {
                Text("采用 PBKDF2-HMAC-SHA256 + AES-256-GCM 加密，包含全部 6 个工作区的主机、密码、SSH 私钥、VaultPilot 存储源与 Rclone Crypt 密钥、命令片段、扩展按键与 Tailscale 配置，适合重签或换机前保存至 iCloud / 文件 App。")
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
                .disabled(importPassphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
            } header: {
                Text("从加密备份恢复")
            }
        }
        .navigationTitle("加密备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showShareSheet) {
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
    }

    private func performExport() {
        errorMessage = nil
        statusNotice = nil
        do {
            let (url, summary) = try OmniDeskBackupManager.exportEncryptedBackup(
                passphrase: exportPassphrase,
                pveAppState: pveAppState
            )
            shareURL = url
            showShareSheet = true
            statusNotice = "已生成加密备份（\(summary.formattedLine)）"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let err):
            errorMessage = err.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            Task {
                isBusy = true
                errorMessage = nil
                statusNotice = nil
                defer { isBusy = false }

                let granted = url.startAccessingSecurityScopedResource()
                defer {
                    if granted { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let data = try Data(contentsOf: url)
                    let summary = try await OmniDeskBackupManager.importEncryptedBackup(
                        from: data,
                        passphrase: importPassphrase,
                        mode: restoreMode,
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
}
