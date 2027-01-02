//
//  VaultPilotStore.swift
//  OmniDesk
//
//  Central @MainActor state store for VaultPilot: manages remote storage sources
//  (WebDAV / SFTP / SMB / FTP / S3), Rclone Crypt overlays, Keychain secrets,
//  Go bridge mount sync, file browser state, transfer queue, and playback history.
//

import Combine
import CryptoKit
import Foundation
import Photos
import SwiftUI
import UIKit

enum VaultBrowserSort: String, CaseIterable, Identifiable {
    case name
    case size
    case date

    var id: String { rawValue }

    var label: String {
        switch self {
        case .name: return "按名称"
        case .size: return "按大小"
        case .date: return "按时间"
        }
    }
}

@MainActor
final class VaultPilotStore: ObservableObject {
    static let shared = VaultPilotStore()

    @Published var selectedTab: VaultPilotTab = .sources

    // Stored sources & crypt overlays
    @Published var sources: [VaultSourceProfile] = []
    @Published var crypts: [VaultCryptProfile] = []
    @Published var testResults: [String: VaultTestResult] = [:]
    @Published var testingIds: Set<String> = []

    // Active Browser state
    @Published var activeMountId: String? = nil
    @Published var currentPath: String = "/"
    @Published var entries: [VaultFileEntry] = []
    @Published var isLoadingEntries: Bool = false
    @Published private(set) var loadedDirectoryKey: String? = nil
    @Published private(set) var lastLoadedAt: Date? = nil
    @Published private(set) var loadingPhaseText: String = ""
    @Published private(set) var loadingStartedAt: Date? = nil
    @Published var browserError: String? = nil
    @Published var isGridMode: Bool = false {
        didSet { UserDefaults.standard.set(isGridMode, forKey: Keys.isGridMode) }
    }
    @Published var sortBy: VaultBrowserSort = .name {
        didSet { UserDefaults.standard.set(sortBy.rawValue, forKey: Keys.sortBy) }
    }
    @Published var showThumbnails: Bool = true {
        didSet { UserDefaults.standard.set(showThumbnails, forKey: Keys.showThumbnails) }
    }
    @Published var enableVideoPiP: Bool = true {
        didSet { UserDefaults.standard.set(enableVideoPiP, forKey: Keys.enableVideoPiP) }
    }

    // Biometric lock protection for Rclone Crypt decrypted directories
    @Published private(set) var requireBiometricForCrypt: Bool = true
    @Published private(set) var unlockedCryptIds: Set<String> = []
    @Published private(set) var isAuthenticatingCrypt: Bool = false
    @Published private(set) var cryptLockEpoch: Int = 0
    @Published var cryptAuthError: String? = nil

    // Transfers & Playback History
    @Published var transfers: [VaultTransferItem] = []
    @Published var playbackHistory: [VaultPlaybackRecord] = []

    private var activeTransferTasks: [String: Task<Void, Never>] = [:]
    private var inFlightListTask: Task<Void, Never>? = nil
    private var inFlightListKey: String? = nil
    private var lifecycleCancellables: Set<AnyCancellable> = []

    nonisolated static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
    }

    private enum Keys {
        static let sources = "omnidesk.vaultpilot.sources_v1"
        static let crypts = "omnidesk.vaultpilot.crypts_v1"
        static let transfers = "omnidesk.vaultpilot.transfers_v1"
        static let history = "omnidesk.vaultpilot.playback_history_v1"
        static let isGridMode = "omnidesk.vaultpilot.grid_mode"
        static let sortBy = "omnidesk.vaultpilot.sort_by"
        static let showThumbnails = "omnidesk.vaultpilot.show_thumbs"
        static let enableVideoPiP = "omnidesk.vaultpilot.video_pip"
        static let requireBiometricForCrypt = "omnidesk.vaultpilot.crypt_biometric_lock"
    }

    private init() {
        ensureDownloadsDir()
        loadAll()
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.lockAllCryptMounts()
                    }
                } else {
                    DispatchQueue.main.async {
                        self?.lockAllCryptMounts()
                    }
                }
            }
            .store(in: &lifecycleCancellables)
    }

    var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("VaultDownloads", isDirectory: true)
    }

    private func ensureDownloadsDir() {
        try? FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
    }

    var activeTransferCount: Int {
        transfers.filter { $0.state == .running }.count
    }

    var allMounts: [VaultMountItem] {
        var list: [VaultMountItem] = []
        for crypt in crypts {
            if let src = sources.first(where: { $0.id == crypt.sourceId }) {
                list.append(VaultMountItem(
                    id: crypt.id,
                    name: crypt.name,
                    subtitle: "\(src.name) · \(crypt.basePath.isEmpty ? "/" : crypt.basePath) · Crypt",
                    protocolType: src.protocolType,
                    isCrypt: true,
                    source: src,
                    crypt: crypt
                ))
            }
        }
        for src in sources {
            list.append(VaultMountItem(
                id: src.id,
                name: src.name,
                subtitle: src.endpointSummary,
                protocolType: src.protocolType,
                isCrypt: false,
                source: src,
                crypt: nil
            ))
        }
        return list
    }

    var activeMount: VaultMountItem? {
        if let id = activeMountId, let match = allMounts.first(where: { $0.id == id }) {
            return match
        }
        return allMounts.first
    }

    var currentDirectoryKey: String? {
        guard let mount = activeMount else { return nil }
        return "\(mount.id)::\(currentPath)"
    }

    /// True when the currently displayed `entries` have not yet been loaded for `(activeMount, currentPath)`.
    var isAwaitingCurrentDirectory: Bool {
        guard let key = currentDirectoryKey else { return false }
        return loadedDirectoryKey != key
    }

    /// Resets transient directory list state cleanly (used when switching mounts/paths or locking Crypt).
    private func resetDirectoryState(keepError: Bool = false) {
        entries = []
        loadedDirectoryKey = nil
        lastLoadedAt = nil
        isLoadingEntries = false
        loadingPhaseText = ""
        loadingStartedAt = nil
        if !keepError {
            browserError = nil
        }
    }

    // MARK: - Crypt Biometric Lock (Face ID / Touch ID + System Passcode)

    func isMountLocked(_ mount: VaultMountItem) -> Bool {
        guard requireBiometricForCrypt, mount.isCrypt else { return false }
        return !unlockedCryptIds.contains(mount.id)
    }

    func isCryptIdLocked(_ cryptId: String) -> Bool {
        guard requireBiometricForCrypt else { return false }
        return !unlockedCryptIds.contains(cryptId)
    }

    func authenticateCryptMount(_ mount: VaultMountItem) async -> Bool {
        guard isMountLocked(mount) else { return true }
        guard !isAuthenticatingCrypt else { return false }

        isAuthenticatingCrypt = true
        cryptAuthError = nil
        defer { isAuthenticatingCrypt = false }

        let reason = "验证身份以打开加密目录「\(mount.name)」"
        let res = await AppLockManager.shared.authenticateOwner(reason: reason)
        if res.success {
            unlockedCryptIds.insert(mount.id)
            cryptAuthError = nil
            AppLogger.shared.info("vaultpilot", "Biometric unlock succeeded for crypt mount \(mount.name)")
            return true
        } else {
            cryptAuthError = res.errorMessage
            AppLogger.shared.warn("vaultpilot", "Biometric unlock denied for crypt mount \(mount.name): \(res.errorMessage ?? "unknown")")
            return false
        }
    }

    func setRequireBiometricForCrypt(_ enabled: Bool) async -> Bool {
        guard !isAuthenticatingCrypt else { return false }
        isAuthenticatingCrypt = true
        defer { isAuthenticatingCrypt = false }

        let reason = enabled
            ? "验证身份以开启 Crypt 解密目录生物认证保护"
            : "验证身份以关闭 Crypt 解密目录生物认证保护"
        let res = await AppLockManager.shared.authenticateOwner(reason: reason)
        if res.success {
            requireBiometricForCrypt = enabled
            UserDefaults.standard.set(enabled, forKey: Keys.requireBiometricForCrypt)
            cryptAuthError = nil
            if enabled {
                lockAllCryptMounts()
            }
            return true
        } else {
            cryptAuthError = res.errorMessage
            return false
        }
    }

    /// Authenticates owner for sensitive Crypt operations (editing, testing, deleting, offline crypt file preview).
    func authenticateForCryptAction(cryptId: String? = nil, reason: String) async -> Bool {
        guard requireBiometricForCrypt else { return true }
        if let cid = cryptId, unlockedCryptIds.contains(cid) {
            return true
        }
        guard !isAuthenticatingCrypt else { return false }
        isAuthenticatingCrypt = true
        cryptAuthError = nil
        defer { isAuthenticatingCrypt = false }

        let res = await AppLockManager.shared.authenticateOwner(reason: reason)
        if res.success {
            if let cid = cryptId {
                unlockedCryptIds.insert(cid)
            }
            cryptAuthError = nil
            return true
        } else {
            cryptAuthError = res.errorMessage
            return false
        }
    }

    func lockAllCryptMounts() {
        let hadUnlocked = !unlockedCryptIds.isEmpty
        unlockedCryptIds.removeAll()
        cryptAuthError = nil
        if activeMount?.isCrypt == true && requireBiometricForCrypt {
            inFlightListTask?.cancel()
            inFlightListTask = nil
            inFlightListKey = nil
            resetDirectoryState()
        }
        if hadUnlocked || (activeMount?.isCrypt == true && requireBiometricForCrypt) {
            VaultThumbnailCache.shared.clear()
            VaultGalleryImageCache.shared.clear()
            let previewCacheDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("VaultPreviewCache", isDirectory: true)
            try? FileManager.default.removeItem(at: previewCacheDir)
            Task { await VaultRemuxManager.shared.stopAllSessions() }
            cryptLockEpoch &+= 1
        }
    }

    func applyRestoredPreferences(
        requireBiometricForCrypt: Bool?,
        isGridMode: Bool?,
        sortBy rawSort: String?,
        showThumbnails: Bool?,
        enableVideoPiP: Bool? = nil
    ) {
        if let bio = requireBiometricForCrypt {
            self.requireBiometricForCrypt = bio
            UserDefaults.standard.set(bio, forKey: Keys.requireBiometricForCrypt)
        }
        if let grid = isGridMode {
            self.isGridMode = grid
        }
        if let rawSort, let parsed = VaultBrowserSort(rawValue: rawSort) {
            self.sortBy = parsed
        }
        if let thumbs = showThumbnails {
            self.showThumbnails = thumbs
        }
        if let pip = enableVideoPiP {
            self.enableVideoPiP = pip
        }
    }

    // MARK: - Keychain Secrets

    private func sourceSecretsAccount(_ id: String) -> String { "omnidesk.vault.src.\(id)" }
    private func cryptSecretsAccount(_ id: String) -> String { "omnidesk.vault.crypt.\(id)" }

    func loadSourceSecrets(for id: String) -> VaultSourceSecrets {
        guard let raw = KeychainStore.load(account: sourceSecretsAccount(id)),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(VaultSourceSecrets.self, from: data) else {
            return VaultSourceSecrets()
        }
        return decoded
    }

    func saveSourceSecrets(_ secrets: VaultSourceSecrets, for id: String) {
        if let data = try? JSONEncoder().encode(secrets),
           let raw = String(data: data, encoding: .utf8) {
            KeychainStore.save(raw, account: sourceSecretsAccount(id))
        }
    }

    func loadCryptSecrets(for id: String) -> VaultCryptSecrets {
        guard let raw = KeychainStore.load(account: cryptSecretsAccount(id)),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(VaultCryptSecrets.self, from: data) else {
            return VaultCryptSecrets()
        }
        return decoded
    }

    func saveCryptSecrets(_ secrets: VaultCryptSecrets, for id: String) {
        if let data = try? JSONEncoder().encode(secrets),
           let raw = String(data: data, encoding: .utf8) {
            KeychainStore.save(raw, account: cryptSecretsAccount(id))
        }
    }

    // MARK: - CRUD for Sources & Crypt Overlays

    func saveSource(_ profile: VaultSourceProfile, secrets: VaultSourceSecrets) async {
        var updated = profile
        updated.updatedAt = Date()
        if let idx = sources.firstIndex(where: { $0.id == updated.id }) {
            sources[idx] = updated
        } else {
            sources.insert(updated, at: 0)
        }
        saveSourceSecrets(secrets, for: updated.id)
        persistSources()
        await syncMountsToGo()
    }

    func deleteSource(id: String) async {
        sources.removeAll { $0.id == id }
        KeychainStore.delete(account: sourceSecretsAccount(id))
        testResults.removeValue(forKey: id)
        // Also remove dependent crypt overlays cleanly.
        let orphanCryptIds = crypts.filter { $0.sourceId == id }.map { $0.id }
        for cid in orphanCryptIds {
            KeychainStore.delete(account: cryptSecretsAccount(cid))
            testResults.removeValue(forKey: cid)
            unlockedCryptIds.remove(cid)
        }
        crypts.removeAll { $0.sourceId == id }
        let removedIds = Set([id] + orphanCryptIds)
        if let activeId = activeMountId, removedIds.contains(activeId) {
            inFlightListTask?.cancel()
            inFlightListTask = nil
            inFlightListKey = nil
            activeMountId = allMounts.first?.id
            currentPath = "/"
            resetDirectoryState()
        }
        VaultThumbnailCache.shared.clear()
        VaultGalleryImageCache.shared.clear()
        VaultPhotoSyncManager.shared.handleMountsDeleted(removedIds)
        persistSources()
        persistCrypts()
        await syncMountsToGo()
    }

    func saveCrypt(_ profile: VaultCryptProfile, secrets: VaultCryptSecrets) async {
        var updated = profile
        updated.updatedAt = Date()
        if let idx = crypts.firstIndex(where: { $0.id == updated.id }) {
            crypts[idx] = updated
        } else {
            crypts.insert(updated, at: 0)
        }
        saveCryptSecrets(secrets, for: updated.id)
        VaultThumbnailCache.shared.clear()
        VaultGalleryImageCache.shared.clear()
        persistCrypts()
        await syncMountsToGo()
    }

    func deleteCrypt(id: String) async {
        crypts.removeAll { $0.id == id }
        KeychainStore.delete(account: cryptSecretsAccount(id))
        testResults.removeValue(forKey: id)
        unlockedCryptIds.remove(id)
        if activeMountId == id {
            inFlightListTask?.cancel()
            inFlightListTask = nil
            inFlightListKey = nil
            activeMountId = allMounts.first?.id
            currentPath = "/"
            resetDirectoryState()
        }
        VaultThumbnailCache.shared.clear()
        VaultGalleryImageCache.shared.clear()
        VaultPhotoSyncManager.shared.handleMountsDeleted([id])
        persistCrypts()
        await syncMountsToGo()
    }

    // MARK: - Go Bridge Payload & Mount Sync

    func buildGoSource(_ profile: VaultSourceProfile, overrideSecrets: VaultSourceSecrets? = nil) -> VaultGoSourcePayload {
        let sec = overrideSecrets ?? loadSourceSecrets(for: profile.id)
        return VaultGoSourcePayload(
            id: profile.id,
            name: profile.name,
            protocolType: profile.protocolType.rawValue,
            transport: profile.transport.rawValue,
            url: profile.url,
            host: profile.host,
            port: profile.port,
            username: profile.username,
            password: sec.password,
            privateKey: sec.privateKey,
            privateKeyPass: sec.privateKeyPass,
            share: profile.share,
            domain: profile.domain,
            bucket: profile.bucket,
            region: profile.region,
            accessKey: profile.accessKey,
            secretKey: sec.secretKey,
            forcePathStyle: profile.forcePathStyle,
            tlsMode: profile.tlsMode,
            basePath: profile.basePath,
            allowInsecureTls: profile.allowInsecureTLS
        )
    }

    func buildGoMount(for mount: VaultMountItem) -> VaultGoMountPayload {
        let srcPayload = buildGoSource(mount.source)
        var cryptPayload: VaultGoCryptPayload? = nil
        if let c = mount.crypt {
            let csec = loadCryptSecrets(for: c.id)
            cryptPayload = VaultGoCryptPayload(
                id: c.id,
                name: c.name,
                sourceId: c.sourceId,
                basePath: c.basePath,
                password: csec.password,
                salt: csec.salt,
                filenameEncryption: c.filenameEncryption.rawValue,
                directoryNameEncryption: c.directoryNameEncryption,
                filenameEncoding: c.filenameEncoding,
                suffix: c.suffix
            )
        }
        return VaultGoMountPayload(source: srcPayload, crypt: cryptPayload)
    }

    func syncMountsToGo() async {
        do {
            try BridgeClient.shared.ensureRunning()
            var map: [String: VaultGoMountPayload] = [:]
            for m in allMounts {
                map[m.id] = buildGoMount(for: m)
            }
            struct SyncReq: Encodable {
                let mounts: [String: VaultGoMountPayload]
            }
            struct SyncResp: Decodable {
                let ok: Bool?
            }
            let _: SyncResp = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/vault/mounts/sync",
                body: SyncReq(mounts: map)
            )
        } catch {
            AppLogger.shared.warn("vaultpilot", "Mount sync failed: \(error.localizedDescription)")
        }
    }

    func handleForegroundResume() async {
        await syncMountsToGo()
        VaultPhotoSyncManager.shared.triggerAutoSyncIfNeeded()
    }

    // MARK: - Testing & Importing

    func testSource(_ profile: VaultSourceProfile, overrideSecrets: VaultSourceSecrets? = nil) async -> VaultTestResult {
        testingIds.insert(profile.id)
        defer { testingIds.remove(profile.id) }
        do {
            try BridgeClient.shared.ensureRunning()
            let mount = VaultGoMountPayload(source: buildGoSource(profile, overrideSecrets: overrideSecrets), crypt: nil)
            let res: VaultTestResult = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/vault/test",
                body: mount,
                timeoutSeconds: 25
            )
            testResults[profile.id] = res
            return res
        } catch {
            var fail = VaultTestResult()
            fail.reachable = false
            fail.error = error.localizedDescription
            testResults[profile.id] = fail
            return fail
        }
    }

    func testCrypt(_ crypt: VaultCryptProfile, overrideSecrets: VaultCryptSecrets? = nil) async -> VaultTestResult {
        testingIds.insert(crypt.id)
        defer { testingIds.remove(crypt.id) }
        guard let src = sources.first(where: { $0.id == crypt.sourceId }) else {
            var fail = VaultTestResult()
            fail.error = "未找到关联的底层存储源"
            return fail
        }
        do {
            try BridgeClient.shared.ensureRunning()
            let csec = overrideSecrets ?? loadCryptSecrets(for: crypt.id)
            let mount = VaultGoMountPayload(
                source: buildGoSource(src),
                crypt: VaultGoCryptPayload(
                    id: crypt.id,
                    name: crypt.name,
                    sourceId: crypt.sourceId,
                    basePath: crypt.basePath,
                    password: csec.password,
                    salt: csec.salt,
                    filenameEncryption: crypt.filenameEncryption.rawValue,
                    directoryNameEncryption: crypt.directoryNameEncryption,
                    filenameEncoding: crypt.filenameEncoding,
                    suffix: crypt.suffix
                )
            )
            let res: VaultTestResult = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/vault/test",
                body: mount,
                timeoutSeconds: 25
            )
            testResults[crypt.id] = res
            return res
        } catch {
            var fail = VaultTestResult()
            fail.reachable = false
            fail.error = error.localizedDescription
            testResults[crypt.id] = fail
            return fail
        }
    }

    func parseRcloneConf(_ text: String) async throws -> VaultRcloneParseResult {
        try BridgeClient.shared.ensureRunning()
        struct ParseReq: Encodable { let content: String }
        return try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/rclone/parse",
            body: ParseReq(content: text)
        )
    }

    func importRcloneParsed(_ parsed: VaultRcloneParseResult) async -> (sources: Int, crypts: Int) {
        var sourceIDMap: [String: String] = [:]
        var addedSources = 0
        var addedCrypts = 0

        for src in parsed.sources {
            let proto = VaultProtocol(rawValue: src.protocolType) ?? .webdav
            let newId = UUID().uuidString
            sourceIDMap[src.id] = newId
            let profile = VaultSourceProfile(
                id: newId,
                name: src.name.isEmpty ? proto.label : src.name,
                protocolType: proto,
                transport: .auto,
                url: src.url,
                host: src.host,
                port: src.port,
                username: src.username,
                share: src.share,
                domain: src.domain,
                bucket: src.bucket,
                region: src.region,
                accessKey: src.accessKey,
                forcePathStyle: src.forcePathStyle,
                tlsMode: src.tlsMode,
                allowInsecureTLS: src.allowInsecureTls
            )
            let secrets = VaultSourceSecrets(
                password: src.password,
                privateKey: src.privateKey,
                privateKeyPass: src.privateKeyPass,
                secretKey: src.secretKey
            )
            sources.insert(profile, at: 0)
            saveSourceSecrets(secrets, for: newId)
            addedSources += 1
        }

        for cr in parsed.crypts {
            // Do NOT fall back to an unrelated existing source when a [crypt] remote is missing from rclone.conf.
            guard let mappedSourceId = sourceIDMap[cr.sourceId], !mappedSourceId.isEmpty else { continue }
            let newCryptId = UUID().uuidString
            let fnEnc = VaultFilenameEncryption(rawValue: cr.filenameEncryption) ?? .standard
            let profile = VaultCryptProfile(
                id: newCryptId,
                name: cr.name.isEmpty ? "Rclone Crypt" : cr.name,
                sourceId: mappedSourceId,
                basePath: cr.basePath.isEmpty ? "/" : cr.basePath,
                filenameEncryption: fnEnc,
                directoryNameEncryption: cr.directoryNameEncryption,
                filenameEncoding: cr.filenameEncoding.isEmpty ? "base32" : cr.filenameEncoding,
                suffix: cr.suffix
            )
            let secrets = VaultCryptSecrets(password: cr.password, salt: cr.salt)
            crypts.insert(profile, at: 0)
            saveCryptSecrets(secrets, for: newCryptId)
            addedCrypts += 1
        }

        persistSources()
        persistCrypts()
        await syncMountsToGo()
        return (addedSources, addedCrypts)
    }

    /// One-tap import of an existing ShellPilot SSH host as a VaultPilot SFTP source.
    func importFromShellPilotHost(_ host: ShellHostProfile) async {
        let sec = ShellPilotStore.shared.loadHostSecrets(for: host.id)
        var privKey = sec.inlinePrivateKey
        var privPass = sec.inlinePassphrase
        if privKey.isEmpty, let keyId = host.keyId, !keyId.isEmpty {
            let ksec = ShellPilotStore.shared.loadKeySecrets(for: keyId)
            privKey = ksec.privateKeyPEM
            privPass = ksec.passphrase
        }
        let resolvedHost: String = {
            if host.routeMode == .tailscale, !host.tailscaleHost.isEmpty {
                return host.tailscaleHost
            }
            if !host.lanHost.isEmpty {
                return host.lanHost
            }
            return host.tailscaleHost
        }()
        let transport: VaultTransportMode = {
            switch host.routeMode {
            case .tailscale: return .tailscale
            case .lan: return .direct
            case .auto: return .auto
            }
        }()
        let profile = VaultSourceProfile(
            name: "\(host.displayName) (SFTP)",
            protocolType: .sftp,
            transport: transport,
            host: resolvedHost,
            port: host.port,
            username: host.username,
            basePath: "/"
        )
        let secrets = VaultSourceSecrets(
            password: sec.password,
            privateKey: privKey,
            privateKeyPass: privPass
        )
        await saveSource(profile, secrets: secrets)
    }

    // MARK: - Browser Operations

    func openMount(_ mount: VaultMountItem, initialPath: String = "/") async {
        if isMountLocked(mount) {
            let unlocked = await authenticateCryptMount(mount)
            guard unlocked else { return }
        }
        inFlightListTask?.cancel()
        inFlightListTask = nil
        inFlightListKey = nil
        let cleanInitialPath = Self.cleanVirtualPath(initialPath)
        activeMountId = mount.id
        currentPath = cleanInitialPath
        entries = []
        loadedDirectoryKey = nil
        lastLoadedAt = nil
        browserError = nil
        isLoadingEntries = true
        loadingStartedAt = Date()
        loadingPhaseText = mount.isCrypt ? "正在连接并解密存储源…" : "正在连接存储源…"
        selectedTab = .browser
        await loadCurrentDirectory()
    }

    func cancelDirectoryLoad() {
        guard isLoadingEntries || inFlightListTask != nil else { return }
        inFlightListTask?.cancel()
        inFlightListTask = nil
        inFlightListKey = nil
        isLoadingEntries = false
        loadingPhaseText = ""
        loadingStartedAt = nil
        if entries.isEmpty && isAwaitingCurrentDirectory {
            browserError = "已取消加载目录"
        }
    }

    func loadCurrentDirectory() async {
        guard let mount = activeMount else {
            resetDirectoryState()
            return
        }
        if isMountLocked(mount) {
            resetDirectoryState()
            return
        }
        let targetMountId = mount.id
        let targetPath = currentPath
        let reqKey = "\(targetMountId)::\(targetPath)"
        // Coalesce duplicate requests for the same (mount, path); run in an unstructured Task
        // so SwiftUI's .refreshable gesture/layout cancellation never aborts URLSession (-999).
        if let existing = inFlightListTask, inFlightListKey == reqKey {
            await existing.value
            return
        }
        inFlightListTask?.cancel()
        inFlightListKey = reqKey
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.inFlightListKey == reqKey {
                    self.inFlightListTask = nil
                    self.inFlightListKey = nil
                }
            }
            await self.performLoadDirectory(expectedMountId: targetMountId, expectedPath: targetPath)
        }
        inFlightListTask = task
        await task.value
    }

    private func performLoadDirectory(expectedMountId: String?, expectedPath: String) async {
        guard let mount = activeMount, mount.id == expectedMountId else { return }
        guard !isMountLocked(mount) else {
            resetDirectoryState()
            return
        }
        let isRefreshingSameDir = (loadedDirectoryKey == "\(mount.id)::\(expectedPath)") && !entries.isEmpty
        var resolvedPath = expectedPath
        isLoadingEntries = true
        if loadingStartedAt == nil {
            loadingStartedAt = Date()
        }
        loadingPhaseText = isRefreshingSameDir
            ? (mount.isCrypt ? "正在刷新并解密目录…" : "正在刷新当前目录…")
            : "正在连接远程存储…"
        browserError = nil
        defer {
            if activeMount?.id == expectedMountId && currentPath == resolvedPath {
                isLoadingEntries = false
                loadingPhaseText = ""
                loadingStartedAt = nil
            }
        }

        do {
            try BridgeClient.shared.ensureRunning()
            await syncMountsToGo()
            guard !Task.isCancelled, activeMount?.id == mount.id, currentPath == expectedPath else { return }
            loadingPhaseText = isRefreshingSameDir
                ? (mount.isCrypt ? "正在重新解密文件列表…" : "正在拉取最新文件列表…")
                : (mount.isCrypt ? "正在读取并解密目录…" : "正在读取远程目录…")

            struct ListReq: Encodable {
                let mountId: String
                let path: String
            }
            let resp: VaultListResponse = try await BridgeClient.shared.requestEncodableJSON(
                method: "POST",
                path: "/_bridge/vault/list",
                body: ListReq(mountId: mount.id, path: expectedPath),
                timeoutSeconds: 30
            )
            // Ignore stale response if user navigated elsewhere while request was in flight.
            guard activeMount?.id == mount.id && currentPath == expectedPath else { return }
            let cleanRespPath = Self.cleanVirtualPath(resp.path)
            resolvedPath = cleanRespPath
            currentPath = cleanRespPath
            entries = resp.entries
            loadedDirectoryKey = "\(mount.id)::\(cleanRespPath)"
            lastLoadedAt = Date()
        } catch {
            if Self.isCancellationError(error) { return }
            guard activeMount?.id == mount.id && currentPath == expectedPath else { return }
            browserError = error.localizedDescription
        }
    }

    func navigateInto(_ dirPath: String) async {
        let normalized = Self.cleanVirtualPath(dirPath)
        if normalized == currentPath && loadedDirectoryKey == currentDirectoryKey && !isLoadingEntries {
            await loadCurrentDirectory()
            return
        }
        inFlightListTask?.cancel()
        inFlightListTask = nil
        inFlightListKey = nil
        currentPath = normalized
        entries = []
        loadedDirectoryKey = nil
        lastLoadedAt = nil
        browserError = nil
        isLoadingEntries = true
        loadingStartedAt = Date()
        loadingPhaseText = activeMount?.isCrypt == true ? "正在读取并解密目录…" : "正在读取远程目录…"
        await loadCurrentDirectory()
    }

    func navigateUp() async {
        guard currentPath != "/" else { return }
        let parent = (currentPath as NSString).deletingLastPathComponent
        let target = parent.isEmpty ? "/" : parent
        await navigateInto(target)
    }

    private static let strictQueryValueAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()

    nonisolated static func cleanVirtualPath(_ raw: String) -> String {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\\", with: "/")
        if trimmed.isEmpty || trimmed == "." {
            return "/"
        }
        var stack: [Substring] = []
        for seg in trimmed.split(separator: "/") {
            if seg.isEmpty || seg == "." { continue }
            if seg == ".." {
                if !stack.isEmpty { stack.removeLast() }
            } else {
                stack.append(seg)
            }
        }
        return stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
    }

    nonisolated static func scopedStreamToken(masterToken: String, mountId: String, remotePath: String) -> String {
        let key = SymmetricKey(data: Data(masterToken.utf8))
        let cleanMount = mountId.trimmingCharacters(in: .whitespacesAndNewlines)
        let msg = "stream\0\(cleanMount)\0\(cleanVirtualPath(remotePath))"
        let digest = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: key)
        return "vs1." + digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func scopedHLSToken(masterToken: String, sessionId: String) -> String {
        let key = SymmetricKey(data: Data(masterToken.utf8))
        let cleanSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let msg = "hls\0\(cleanSid)"
        let digest = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: key)
        return "vh1." + digest.map { String(format: "%02x", $0) }.joined()
    }

    func streamURL(mountId: String, remotePath: String) -> URL? {
        guard BridgeClient.shared.isStarted else { return nil }
        let base = BridgeClient.shared.baseURLString
        let cleanPath = Self.cleanVirtualPath(remotePath)
        let rawName = (cleanPath as NSString).lastPathComponent
        let safeName = (rawName.isEmpty || rawName == "/") ? "media" : rawName.replacingOccurrences(of: "/", with: "_")
        let scoped = Self.scopedStreamToken(
            masterToken: BridgeClient.shared.currentToken,
            mountId: mountId,
            remotePath: cleanPath
        )
        let encMount = mountId.addingPercentEncoding(withAllowedCharacters: Self.strictQueryValueAllowed) ?? mountId
        let encPath = cleanPath.addingPercentEncoding(withAllowedCharacters: Self.strictQueryValueAllowed) ?? cleanPath
        let encToken = scoped.addingPercentEncoding(withAllowedCharacters: Self.strictQueryValueAllowed) ?? scoped

        var comps = URLComponents(string: base)
        comps?.path = "/_bridge/vault/stream/\(safeName)"
        comps?.percentEncodedQuery = "mountId=\(encMount)&path=\(encPath)&token=\(encToken)"
        return comps?.url
    }

    private func ensureMountUnlockedOrThrow(_ mountId: String) throws {
        if let m = allMounts.first(where: { $0.id == mountId }), isMountLocked(m) {
            throw NSError(domain: "VaultPilotStore", code: 401, userInfo: [NSLocalizedDescriptionKey: "加密目录已锁定，请先验证身份"])
        }
    }

    func createFolder(named name: String) async throws {
        guard let mount = activeMount else { return }
        try ensureMountUnlockedOrThrow(mount.id)
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "_")
        guard !clean.isEmpty, clean != ".", clean != ".." else { return }
        let target = joinPath(currentPath, clean)
        struct MkdirReq: Encodable { let mountId: String; let path: String }
        struct OkResp: Decodable { let ok: Bool? }
        try BridgeClient.shared.ensureRunning()
        let _: OkResp = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/mkdir",
            body: MkdirReq(mountId: mount.id, path: target)
        )
        await loadCurrentDirectory()
    }

    func renameEntry(_ entry: VaultFileEntry, to newName: String) async throws {
        guard let mount = activeMount else { return }
        try ensureMountUnlockedOrThrow(mount.id)
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "_")
        guard !clean.isEmpty, clean != ".", clean != "..", clean != entry.name else { return }
        let parent = (entry.path as NSString).deletingLastPathComponent
        let newPath = joinPath(parent.isEmpty ? "/" : parent, clean)
        struct RenameReq: Encodable { let mountId: String; let oldPath: String; let newPath: String }
        struct OkResp: Decodable { let ok: Bool? }
        try BridgeClient.shared.ensureRunning()
        let _: OkResp = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/rename",
            body: RenameReq(mountId: mount.id, oldPath: entry.path, newPath: newPath)
        )
        await loadCurrentDirectory()
    }

    func deleteEntry(_ entry: VaultFileEntry) async throws {
        guard let mount = activeMount else { return }
        try ensureMountUnlockedOrThrow(mount.id)
        struct DelReq: Encodable { let mountId: String; let path: String; let isDir: Bool }
        struct OkResp: Decodable { let ok: Bool? }
        try BridgeClient.shared.ensureRunning()
        let _: OkResp = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/delete",
            body: DelReq(mountId: mount.id, path: entry.path, isDir: entry.isDir)
        )
        await loadCurrentDirectory()
    }

    func readTextFile(mountId: String, remotePath: String) async throws -> VaultTextReadResponse {
        try ensureMountUnlockedOrThrow(mountId)
        try BridgeClient.shared.ensureRunning()
        struct ReadReq: Encodable { let mountId: String; let path: String }
        return try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/text/read",
            body: ReadReq(mountId: mountId, path: remotePath),
            timeoutSeconds: 30
        )
    }

    func writeTextFile(mountId: String, remotePath: String, content: String) async throws {
        try ensureMountUnlockedOrThrow(mountId)
        try BridgeClient.shared.ensureRunning()
        struct WriteReq: Encodable { let mountId: String; let path: String; let content: String }
        struct OkResp: Decodable { let ok: Bool? }
        let _: OkResp = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/text/write",
            body: WriteReq(mountId: mountId, path: remotePath, content: content),
            timeoutSeconds: 45
        )
    }

    // MARK: - Downloads & Uploads (with Rclone Crypt Transparent Decrypt / Encrypt)

    func localFileURL(for item: VaultTransferItem) -> URL? {
        guard !item.localRelativePath.isEmpty else { return nil }
        let url = downloadsDirectory.appendingPathComponent(item.localRelativePath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func downloadToTempCache(mountId: String, entry: VaultFileEntry) async throws -> URL {
        try ensureMountUnlockedOrThrow(mountId)
        try BridgeClient.shared.ensureRunning()
        await syncMountsToGo()
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("VaultPreviewCache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let dest = cacheDir.appendingPathComponent("\(UUID().uuidString.prefix(8))_\(sanitizeFilename(entry.name))")

        struct DLReq: Encodable { let mountId: String; let path: String; let destPath: String }
        var errMsg: String?
        try await BridgeClient.shared.streamNDJSONLines(
            path: "/_bridge/vault/download-stream",
            body: DLReq(mountId: mountId, path: entry.path, destPath: dest.path),
            timeoutSeconds: 600
        ) { line in
            guard let data = line.data(using: .utf8),
                  let ev = try? JSONDecoder().decode(VaultDownloadEvent.self, from: data) else { return }
            if ev.type == "error" {
                errMsg = ev.error ?? "下载预览文件失败"
            }
        }
        if let errMsg {
            throw NSError(domain: "VaultPilotStore", code: -1, userInfo: [NSLocalizedDescriptionKey: errMsg])
        }
        return dest
    }

    @discardableResult
    func startDownload(mount: VaultMountItem, entry: VaultFileEntry) -> String {
        guard !isMountLocked(mount) else { return "" }
        ensureDownloadsDir()
        let id = UUID().uuidString
        let destURL = uniqueDestinationURL(for: sanitizeFilename(entry.name))
        let item = VaultTransferItem(
            id: id,
            direction: .download,
            filename: destURL.lastPathComponent,
            mountId: mount.id,
            mountName: mount.name,
            remotePath: entry.path,
            localRelativePath: destURL.lastPathComponent,
            receivedBytes: 0,
            totalBytes: max(0, entry.size),
            state: .running,
            isCrypt: mount.isCrypt
        )
        transfers.insert(item, at: 0)
        persistTransfers()

        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.activeTransferTasks.removeValue(forKey: id) }
            do {
                try BridgeClient.shared.ensureRunning()
                await self.syncMountsToGo()
                struct DLReq: Encodable { let mountId: String; let path: String; let destPath: String }
                var streamErr: String?
                try await BridgeClient.shared.streamNDJSONLines(
                    path: "/_bridge/vault/download-stream",
                    body: DLReq(mountId: mount.id, path: entry.path, destPath: destURL.path),
                    timeoutSeconds: 3600
                ) { [weak self] line in
                    guard let self,
                          let data = line.data(using: .utf8),
                          let ev = try? JSONDecoder().decode(VaultDownloadEvent.self, from: data) else { return }
                    switch ev.type {
                    case "progress":
                        if let idx = self.transfers.firstIndex(where: { $0.id == id }) {
                            if let rec = ev.receivedBytes { self.transfers[idx].receivedBytes = rec }
                            if let tot = ev.totalBytes, tot > 0 { self.transfers[idx].totalBytes = tot }
                            if let sp = ev.speedBytesPerSec { self.transfers[idx].speedBytesPerSec = sp }
                        }
                    case "error":
                        streamErr = ev.error ?? "下载失败"
                    default:
                        break
                    }
                }
                if Task.isCancelled {
                    self.markTransfer(id: id, state: .cancelled, error: "已取消")
                    return
                }
                if let err = streamErr {
                    self.markTransfer(id: id, state: .failed, error: err)
                    return
                }
                if let idx = self.transfers.firstIndex(where: { $0.id == id }) {
                    var finalBytes = self.transfers[idx].receivedBytes
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: destURL.path),
                       let sz = attrs[.size] as? NSNumber {
                        finalBytes = sz.int64Value
                        self.transfers[idx].receivedBytes = finalBytes
                        self.transfers[idx].totalBytes = finalBytes
                    }
                    let doneName = self.transfers[idx].filename
                    self.transfers[idx].state = .completed
                    self.transfers[idx].errorMessage = nil
                    self.persistTransfers()
                    BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                        title: "VaultPilot 下载完成",
                        body: "\(doneName)（\(Formatters.bytes(finalBytes))）"
                    )
                }
            } catch {
                if Self.isCancellationError(error) {
                    self.markTransfer(id: id, state: .cancelled, error: "已取消")
                } else {
                    self.markTransfer(id: id, state: .failed, error: error.localizedDescription)
                }
            }
        }
        activeTransferTasks[id] = task
        return id
    }

    @discardableResult
    func startUpload(localFileURL: URL, filename: String, toMount mount: VaultMountItem, remoteDir: String) -> String {
        let id = UUID().uuidString
        let cleanName = sanitizeFilename(filename)
        let remotePath = joinPath(remoteDir, cleanName)
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: localFileURL.path)[.size] as? NSNumber)?.int64Value ?? 0

        let item = VaultTransferItem(
            id: id,
            direction: .upload,
            filename: cleanName,
            mountId: mount.id,
            mountName: mount.name,
            remotePath: remotePath,
            receivedBytes: 0,
            totalBytes: fileSize,
            state: .running,
            isCrypt: mount.isCrypt
        )
        transfers.insert(item, at: 0)
        persistTransfers()

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeTransferTasks.removeValue(forKey: id)
                if localFileURL.path.contains("VaultUploadStage") {
                    try? FileManager.default.removeItem(at: localFileURL)
                }
            }
            do {
                try BridgeClient.shared.ensureRunning()
                await self.syncMountsToGo()

                let base = BridgeClient.shared.baseURLString
                let encMount = mount.id.addingPercentEncoding(withAllowedCharacters: Self.strictQueryValueAllowed) ?? mount.id
                let encPath = remotePath.addingPercentEncoding(withAllowedCharacters: Self.strictQueryValueAllowed) ?? remotePath
                var comps = URLComponents(string: "\(base)/_bridge/vault/upload")
                comps?.percentEncodedQuery = "mountId=\(encMount)&path=\(encPath)&size=\(fileSize)"
                guard let url = comps?.url else {
                    throw NSError(domain: "VaultPilotStore", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效的上传地址"])
                }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = 3600
                req.setValue(BridgeClient.shared.currentToken, forHTTPHeaderField: "X-Bridge-Token")
                req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

                let cfg = URLSessionConfiguration.ephemeral
                cfg.timeoutIntervalForRequest = 3600
                cfg.timeoutIntervalForResource = 3600
                let uploadSession = URLSession(configuration: cfg)
                defer { uploadSession.finishTasksAndInvalidate() }

                let progressDelegate = VaultUploadProgressDelegate { [weak self] sent, total, speed in
                    Task { @MainActor [weak self] in
                        guard let self,
                              let idx = self.transfers.firstIndex(where: { $0.id == id }),
                              self.transfers[idx].state == .running else { return }
                        self.transfers[idx].receivedBytes = sent
                        if total > 0 {
                            self.transfers[idx].totalBytes = total
                        }
                        self.transfers[idx].speedBytesPerSec = speed
                    }
                }

                let (data, resp) = try await uploadSession.upload(for: req, fromFile: localFileURL, delegate: progressDelegate)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(code) else {
                    let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
                        ?? "HTTP \(code)"
                    throw NSError(domain: "VaultPilotStore", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
                }

                if let idx = self.transfers.firstIndex(where: { $0.id == id }) {
                    let doneName = self.transfers[idx].filename
                    let mountLabel = self.transfers[idx].mountName
                    self.transfers[idx].receivedBytes = fileSize
                    self.transfers[idx].totalBytes = fileSize
                    self.transfers[idx].state = .completed
                    self.transfers[idx].errorMessage = nil
                    self.persistTransfers()
                    BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                        title: "VaultPilot 上传完成",
                        body: "\(doneName) 已上传至 \(mountLabel)"
                    )
                }
                if self.activeMount?.id == mount.id && self.currentPath == remoteDir {
                    await self.loadCurrentDirectory()
                }
            } catch {
                if Self.isCancellationError(error) {
                    self.markTransfer(id: id, state: .cancelled, error: "已取消")
                } else {
                    self.markTransfer(id: id, state: .failed, error: error.localizedDescription)
                }
            }
        }
        activeTransferTasks[id] = task
        return id
    }

    func cancelTransfer(id: String) {
        activeTransferTasks.removeValue(forKey: id)?.cancel()
        markTransfer(id: id, state: .cancelled, error: "已取消")
    }

    func deleteTransfer(id: String) {
        cancelTransfer(id: id)
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            let item = transfers[idx]
            if item.direction == .download, let local = localFileURL(for: item) {
                try? FileManager.default.removeItem(at: local)
            }
            transfers.remove(at: idx)
            persistTransfers()
        }
    }

    func clearFinishedTransfers(deleteFiles: Bool) {
        if deleteFiles {
            for item in transfers where item.state != .running && item.direction == .download {
                if let url = localFileURL(for: item) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        transfers.removeAll { $0.state != .running }
        persistTransfers()
    }

    func saveMediaToPhotos(url: URL, isVideo: Bool) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(
                domain: "VaultPilotStore",
                code: 403,
                userInfo: [NSLocalizedDescriptionKey: "未授予「照片」写入权限，请在系统设置中允许 OmniDesk 添加照片。"]
            )
        }
        try await PHPhotoLibrary.shared().performChanges {
            if isVideo {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } else {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
            }
        }
    }

    // MARK: - Playback Resume History

    func savedPosition(mountId: String, remotePath: String) -> Double {
        playbackHistory.first(where: { $0.mountId == mountId && $0.remotePath == remotePath })?.positionSeconds ?? 0
    }

    func recordPlayback(mount: VaultMountItem, entry: VaultFileEntry, position: Double, duration: Double) {
        guard position.isFinite && position >= 3 else { return }
        let rec = VaultPlaybackRecord(
            mountId: mount.id,
            mountName: mount.name,
            remotePath: entry.path,
            filename: entry.name,
            encrypted: entry.encrypted || mount.isCrypt,
            positionSeconds: (duration > 10 && position > duration - 8) ? 0 : position,
            durationSeconds: max(0, duration),
            updatedAt: Date()
        )
        playbackHistory.removeAll { $0.id == rec.id }
        playbackHistory.insert(rec, at: 0)
        if playbackHistory.count > 40 {
            playbackHistory = Array(playbackHistory.prefix(40))
        }
        persistHistory()
    }

    func deletePlaybackRecord(id: String) {
        playbackHistory.removeAll { $0.id == id }
        persistHistory()
    }

    func clearPlaybackHistory() {
        playbackHistory.removeAll()
        persistHistory()
    }

    // MARK: - Backup Support (for OmniDeskBackupManager)

    @discardableResult
    func replaceAllFromBackup(
        sources newSources: [VaultSourceProfile],
        sourceSecrets: [String: VaultSourceSecrets],
        crypts newCrypts: [VaultCryptProfile],
        cryptSecrets: [String: VaultCryptSecrets],
        overwrite: Bool
    ) async -> (addedSources: Int, addedCrypts: Int) {
        var addedSources = 0
        var addedCrypts = 0
        var secretSrcIdsToWrite = Set<String>()
        var secretCryptIdsToWrite = Set<String>()

        if overwrite {
            for s in sources { KeychainStore.delete(account: sourceSecretsAccount(s.id)) }
            for c in crypts { KeychainStore.delete(account: cryptSecretsAccount(c.id)) }
            var dedupSrc: [VaultSourceProfile] = []
            var seenSrc = Set<String>()
            for s in newSources where seenSrc.insert(s.id).inserted {
                dedupSrc.append(s)
                secretSrcIdsToWrite.insert(s.id)
            }
            var dedupCrypt: [VaultCryptProfile] = []
            var seenCrypt = Set<String>()
            for c in newCrypts where seenCrypt.insert(c.id).inserted {
                dedupCrypt.append(c)
                secretCryptIdsToWrite.insert(c.id)
            }
            sources = dedupSrc
            crypts = dedupCrypt
            addedSources = dedupSrc.count
            addedCrypts = dedupCrypt.count
        } else {
            var existingSrcIds = Set(sources.map(\.id))
            for s in newSources where existingSrcIds.insert(s.id).inserted {
                sources.append(s)
                secretSrcIdsToWrite.insert(s.id)
                addedSources += 1
            }
            var existingCryptIds = Set(crypts.map(\.id))
            for c in newCrypts where existingCryptIds.insert(c.id).inserted {
                crypts.append(c)
                secretCryptIdsToWrite.insert(c.id)
                addedCrypts += 1
            }
        }

        // Only save Keychain secrets for newly imported (or overwritten) IDs — never clobber existing secrets in merge mode.
        for id in secretSrcIdsToWrite {
            if let sec = sourceSecrets[id] {
                saveSourceSecrets(sec, for: id)
            }
        }
        for id in secretCryptIdsToWrite {
            if let sec = cryptSecrets[id] {
                saveCryptSecrets(sec, for: id)
            }
        }

        // Re-lock crypts and clear stale browser / cache state cleanly.
        lockAllCryptMounts()
        inFlightListTask?.cancel()
        inFlightListTask = nil
        inFlightListKey = nil
        if overwrite || activeMountId == nil || !allMounts.contains(where: { $0.id == activeMountId }) {
            activeMountId = allMounts.first?.id
            currentPath = "/"
            resetDirectoryState()
        }
        testResults = [:]

        persistSources()
        persistCrypts()
        await syncMountsToGo()
        return (addedSources, addedCrypts)
    }

    // MARK: - Persistence & Helpers

    private func markTransfer(id: String, state: VaultTransferState, error: String?) {
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            if transfers[idx].state != .cancelled || state == .cancelled {
                let name = transfers[idx].filename
                let dirLabel = transfers[idx].direction == .download ? "下载" : "上传"
                transfers[idx].state = state
                transfers[idx].errorMessage = error
                persistTransfers()
                if state == .failed {
                    BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                        title: "VaultPilot \(dirLabel)失败",
                        body: "\(name)：\(error ?? "未知错误")",
                        isError: true
                    )
                }
            }
        }
    }

    private func joinPath(_ base: String, _ name: String) -> String {
        let cleanBase = base.isEmpty ? "/" : base
        if cleanBase == "/" { return "/\(name)" }
        return cleanBase.hasSuffix("/") ? "\(cleanBase)\(name)" : "\(cleanBase)/\(name)"
    }

    private func sanitizeFilename(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: "\0", with: "")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "file-\(Int(Date().timeIntervalSince1970))"
        }
        return cleaned
    }

    private func uniqueDestinationURL(for filename: String) -> URL {
        let base = downloadsDirectory.appendingPathComponent(filename)
        if !FileManager.default.fileExists(atPath: base.path) { return base }
        let ext = base.pathExtension
        let stem = base.deletingPathExtension().lastPathComponent
        for n in 1...999 {
            let candidateName = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let candidate = downloadsDirectory.appendingPathComponent(candidateName)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return downloadsDirectory.appendingPathComponent("\(UUID().uuidString)-\(filename)")
    }

    private func loadAll() {
        let ud = UserDefaults.standard
        if let data = ud.data(forKey: Keys.sources),
           let decoded = try? JSONDecoder().decode([VaultSourceProfile].self, from: data) {
            sources = decoded
        }
        if let data = ud.data(forKey: Keys.crypts),
           let decoded = try? JSONDecoder().decode([VaultCryptProfile].self, from: data) {
            crypts = decoded
        }
        if let data = ud.data(forKey: Keys.transfers),
           var decoded = try? JSONDecoder().decode([VaultTransferItem].self, from: data) {
            for i in decoded.indices where decoded[i].state == .running {
                decoded[i].state = .cancelled
                decoded[i].errorMessage = "应用重启中断"
            }
            transfers = decoded
        }
        if let data = ud.data(forKey: Keys.history),
           let decoded = try? JSONDecoder().decode([VaultPlaybackRecord].self, from: data) {
            playbackHistory = decoded
        }
        isGridMode = ud.bool(forKey: Keys.isGridMode)
        if let rawSort = ud.string(forKey: Keys.sortBy), let s = VaultBrowserSort(rawValue: rawSort) {
            sortBy = s
        }
        if ud.object(forKey: Keys.showThumbnails) != nil {
            showThumbnails = ud.bool(forKey: Keys.showThumbnails)
        }
        if ud.object(forKey: Keys.enableVideoPiP) != nil {
            enableVideoPiP = ud.bool(forKey: Keys.enableVideoPiP)
        }
        if ud.object(forKey: Keys.requireBiometricForCrypt) != nil {
            requireBiometricForCrypt = ud.bool(forKey: Keys.requireBiometricForCrypt)
        } else {
            requireBiometricForCrypt = true
        }
        activeMountId = allMounts.first?.id
    }

    private func persistSources() {
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: Keys.sources)
        }
    }

    private func persistCrypts() {
        if let data = try? JSONEncoder().encode(crypts) {
            UserDefaults.standard.set(data, forKey: Keys.crypts)
        }
    }

    private func persistTransfers() {
        BackgroundKeepAliveManager.shared.updateTransferActivity(vaultCount: activeTransferCount)
        let capped = Array(transfers.prefix(100))
        if let data = try? JSONEncoder().encode(capped) {
            UserDefaults.standard.set(data, forKey: Keys.transfers)
        }
    }

    private func persistHistory() {
        if let data = try? JSONEncoder().encode(playbackHistory) {
            UserDefaults.standard.set(data, forKey: Keys.history)
        }
    }
}

private final class VaultUploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64, Int64, Int64) -> Void
    private let lock = NSLock()
    private var lastEmitTime = Date.distantPast
    private var lastSentBytes: Int64 = 0

    init(onProgress: @escaping @Sendable (Int64, Int64, Int64) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        let now = Date()
        let speed: Int64? = {
            lock.lock()
            defer { lock.unlock() }
            let elapsed = now.timeIntervalSince(lastEmitTime)
            if elapsed < 0.25 && totalBytesSent < totalBytesExpectedToSend {
                return nil
            }
            let delta = max(0, totalBytesSent - lastSentBytes)
            let sp = elapsed > 0 ? Int64(Double(delta) / elapsed) : 0
            lastEmitTime = now
            lastSentBytes = totalBytesSent
            return sp
        }()
        if let speed {
            onProgress(totalBytesSent, totalBytesExpectedToSend, speed)
        }
    }
}
