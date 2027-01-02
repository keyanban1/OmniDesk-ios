//
//  VaultPhotoSyncManager.swift
//  OmniDesk
//
//  Incremental one-way iOS Photo Library sync engine for VaultPilot.
//  Supports all VaultPilot storage backends (WebDAV / SFTP / SMB / FTP / S3)
//  and transparent Rclone Crypt encrypted mounts over LAN or Tailscale,
//  using zero-RAM PHAssetResourceManager disk staging, per-target incremental
//  ledgers, remote duplicate detection, Wi-Fi-only guard, and background keep-alive.
//

import Combine
import CryptoKit
import Foundation
import Network
import Photos
import SwiftUI
import UniformTypeIdentifiers

enum VaultPhotoFolderLayout: String, Codable, CaseIterable, Identifiable, Sendable {
    case yearMonth = "year_month"
    case year = "year"
    case flat = "flat"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .yearMonth: return "按年月归档（YYYY/YYYY-MM）"
        case .year: return "按年归档（YYYY）"
        case .flat: return "平铺直存（不建子目录）"
        }
    }

    var shortLabel: String {
        switch self {
        case .yearMonth: return "按年月"
        case .year: return "按年"
        case .flat: return "平铺"
        }
    }

    func samplePath(root: String) -> String {
        let base = VaultPhotoSyncConfig.normalizeRootPath(root)
        let prefix = base == "/" ? "" : base
        switch self {
        case .yearMonth: return "\(prefix)/2026/2026-12/IMG_1234.HEIC"
        case .year: return "\(prefix)/2026/IMG_1234.HEIC"
        case .flat: return "\(prefix)/IMG_1234.HEIC"
        }
    }
}

struct VaultPhotoSyncConfig: Codable, Equatable, Sendable {
    var targetMountId: String = ""
    var remoteRootPath: String = "/iPhonePhotos"
    var folderLayout: VaultPhotoFolderLayout = .yearMonth
    var includeLivePhotoVideo: Bool = true
    var wifiOnly: Bool = true
    var autoSyncOnEnter: Bool = false
    var filterStartDateEnabled: Bool = false
    var filterStartDate: Date = Date()
    var skipRemoteExisting: Bool = true

    static func normalizeRootPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" {
            return "/"
        }
        var parts = trimmed.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        if parts.isEmpty {
            return "/"
        }
        // Sanitize illegal control characters
        parts = parts.map { $0.replacingOccurrences(of: "\0", with: "") }
        return "/" + parts.joined(separator: "/")
    }

    var normalizedRootPath: String {
        Self.normalizeRootPath(remoteRootPath)
    }

    var targetLedgerKey: String {
        "\(targetMountId)::\(normalizedRootPath)"
    }
}

struct VaultPhotoSyncedRecord: Codable, Equatable, Sendable {
    let remotePath: String
    let sizeBytes: Int64
    let modTimestamp: TimeInterval
    let syncedAt: Date
}

enum VaultPhotoSyncPhase: Equatable, Sendable {
    case idle
    case scanning
    case syncing
    case paused(String)
    case completed
    case failed(String)

    var isRunning: Bool {
        switch self {
        case .scanning, .syncing: return true
        default: return false
        }
    }

    var displayTitle: String {
        switch self {
        case .idle: return "就绪"
        case .scanning: return "正在扫描手机相册…"
        case .syncing: return "正在增量同步…"
        case .paused(let reason): return reason.isEmpty ? "已暂停" : reason
        case .completed: return "同步完成"
        case .failed(let msg): return msg.isEmpty ? "同步中断" : msg
        }
    }
}

struct VaultPhotoSyncFailure: Identifiable, Equatable, Sendable {
    let id: String
    let assetLocalIdentifier: String
    let role: String
    let filename: String
    let remoteDir: String
    let errorMessage: String
    let occurredAt: Date
}

struct VaultPhotoSyncEvent: Identifiable, Equatable, Sendable {
    enum Outcome: String, Sendable {
        case uploaded
        case skippedRemote
        case skippedCloud
        case failed
    }

    let id = UUID()
    let filename: String
    let remotePath: String
    let outcome: Outcome
    let detail: String
    let timestamp: Date
}

private struct VaultPhotoSyncCandidate: Sendable {
    let ledgerItemKey: String
    let assetLocalIdentifier: String
    let role: String          // "primary" or "liveVideo"
    let modTimestamp: TimeInterval
    let creationDate: Date
    let preferredFilename: String
    let expectedSize: Int64   // 0 if unknown ahead of export
}

private enum VaultPhotoExportError: LocalizedError {
    case resourceUnavailable
    case icloudOnly
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .resourceUnavailable: return "无法读取该相册资源"
        case .icloudOnly: return "仅保存在 iCloud 云端，已按设置跳过"
        case .exportFailed(let msg): return msg
        }
    }
}

@MainActor
final class VaultPhotoSyncManager: ObservableObject {
    static let shared = VaultPhotoSyncManager()

    private enum Keys {
        static let config = "omnidesk.vaultpilot.photosync.config_v1"
        static let lastSyncDate = "omnidesk.vaultpilot.photosync.last_sync_date"
    }

    @Published var config: VaultPhotoSyncConfig {
        didSet { persistConfig() }
    }
    @Published private(set) var authorizationStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @Published private(set) var isOnWiFi: Bool = true
    @Published private(set) var isNetworkAvailable: Bool = true

    // Live sync state
    @Published private(set) var phase: VaultPhotoSyncPhase = .idle
    @Published private(set) var totalLibraryAssets: Int = 0
    @Published private(set) var totalPendingCount: Int = 0
    @Published private(set) var processedCount: Int = 0
    @Published private(set) var uploadedCount: Int = 0
    @Published private(set) var skippedAlreadySyncedCount: Int = 0
    @Published private(set) var skippedRemoteCount: Int = 0
    @Published private(set) var skippedCloudCount: Int = 0
    @Published private(set) var failedItems: [VaultPhotoSyncFailure] = []
    @Published private(set) var recentEvents: [VaultPhotoSyncEvent] = []

    // Active file progress
    @Published private(set) var currentFilename: String = ""
    @Published private(set) var currentRemotePath: String = ""
    @Published private(set) var currentFileSentBytes: Int64 = 0
    @Published private(set) var currentFileTotalBytes: Int64 = 0
    @Published private(set) var currentSpeedBytesPerSec: Int64 = 0
    @Published private(set) var sessionUploadedBytes: Int64 = 0
    @Published private(set) var lastSyncCompletedAt: Date? = nil

    /// Per-target incremental ledger: [targetLedgerKey: [itemKey: VaultPhotoSyncedRecord]]
    private var ledger: [String: [String: VaultPhotoSyncedRecord]] = [:]
    private var syncTask: Task<Void, Never>? = nil
    private var lastAutoTriggerAt: Date = .distantPast
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "omnidesk.vault.photosync.net", qos: .utility)

    private init() {
        let ud = UserDefaults.standard
        if let data = ud.data(forKey: Keys.config),
           let decoded = try? JSONDecoder().decode(VaultPhotoSyncConfig.self, from: data) {
            self.config = decoded
        } else {
            self.config = VaultPhotoSyncConfig()
        }
        if let ts = ud.object(forKey: Keys.lastSyncDate) as? TimeInterval, ts > 0 {
            self.lastSyncCompletedAt = Date(timeIntervalSince1970: ts)
        }
        self.ledger = Self.loadLedgerFromDisk()
        startNetworkMonitor()
    }

    var targetMount: VaultMountItem? {
        guard !config.targetMountId.isEmpty else { return nil }
        return VaultPilotStore.shared.allMounts.first(where: { $0.id == config.targetMountId })
    }

    var currentTargetSyncedCount: Int {
        ledger[config.targetLedgerKey]?.count ?? 0
    }

    var overallProgress: Double {
        guard totalPendingCount > 0 else { return phase == .completed ? 1.0 : 0.0 }
        let base = Double(processedCount)
        let partial: Double
        if currentFileTotalBytes > 0 {
            partial = min(0.99, Double(currentFileSentBytes) / Double(currentFileTotalBytes))
        } else {
            partial = 0
        }
        return min(1.0, (base + partial) / Double(totalPendingCount))
    }

    var currentFileProgress: Double {
        guard currentFileTotalBytes > 0 else { return 0 }
        return min(1.0, max(0, Double(currentFileSentBytes) / Double(currentFileTotalBytes)))
    }

    func refreshAuthorizationStatus() {
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func requestPhotoPermission() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        authorizationStatus = status
        return status == .authorized || status == .limited
    }

    // MARK: - Network Monitor (Wi-Fi Only Guard)

    private func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
            let available = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isOnWiFi = wifi
                self.isNetworkAvailable = available
                if self.phase.isRunning && self.config.wifiOnly && !wifi {
                    self.pauseSync(reason: "已离开 Wi-Fi，自动暂停同步")
                }
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    // MARK: - Target Management & Ledger Controls

    /// Changes sync target mount. If switching onto a locked Rclone Crypt mount,
    /// verifies Face ID / Touch ID once before binding it as the sync destination.
    func selectTargetMount(_ mount: VaultMountItem) async -> Bool {
        if mount.id != config.targetMountId && VaultPilotStore.shared.isMountLocked(mount) {
            let ok = await VaultPilotStore.shared.authenticateCryptMount(mount)
            guard ok else { return false }
        }
        if phase.isRunning {
            pauseSync(reason: "切换目标存储源，已暂停同步")
        }
        config.targetMountId = mount.id
        return true
    }

    func resetCurrentTargetLedger() {
        guard !phase.isRunning else { return }
        ledger.removeValue(forKey: config.targetLedgerKey)
        saveLedgerToDisk()
        failedItems.removeAll()
        recentEvents.removeAll()
        if case .completed = phase {
            phase = .idle
        }
        AppLogger.shared.info("photosync", "Cleared incremental ledger for \(config.targetLedgerKey)")
    }

    func handleMountsDeleted(_ deletedIds: Set<String>) {
        if !config.targetMountId.isEmpty && deletedIds.contains(config.targetMountId) {
            if phase.isRunning {
                pauseSync(reason: "目标存储源已删除，已停止同步")
            }
            config.targetMountId = ""
            failedItems.removeAll()
            recentEvents.removeAll()
            phase = .idle
        }
        var changed = false
        for key in Array(ledger.keys) {
            if let sep = key.range(of: "::") {
                let mid = String(key[..<sep.lowerBound])
                if deletedIds.contains(mid) {
                    ledger.removeValue(forKey: key)
                    changed = true
                }
            }
        }
        if changed {
            saveLedgerToDisk()
        }
    }

    func handleBackupRestore(newConfig: VaultPhotoSyncConfig?, overwrite: Bool) {
        if phase.isRunning {
            pauseSync(reason: "已恢复备份，暂停相册同步")
        }
        if let newConfig {
            if overwrite || config.targetMountId.isEmpty {
                config = newConfig
            }
        } else if overwrite {
            config = VaultPhotoSyncConfig()
        }
        // Revalidate targetMountId against restored VaultPilot mounts.
        if !config.targetMountId.isEmpty && !VaultPilotStore.shared.allMounts.contains(where: { $0.id == config.targetMountId }) {
            config.targetMountId = ""
        }
        failedItems.removeAll()
        recentEvents.removeAll()
        phase = .idle
    }

    // MARK: - Trigger & Lifecycle

    func triggerAutoSyncIfNeeded() {
        guard config.autoSyncOnEnter else { return }
        guard !phase.isRunning else { return }
        guard targetMount != nil else { return }
        refreshAuthorizationStatus()
        guard authorizationStatus == .authorized || authorizationStatus == .limited else { return }
        if config.wifiOnly && !isOnWiFi { return }
        guard Date().timeIntervalSince(lastAutoTriggerAt) >= 60 else { return }

        lastAutoTriggerAt = Date()
        startSync(retryOnlyFailures: false, isAutoTrigger: true)
    }

    func startSync(retryOnlyFailures: Bool = false, isAutoTrigger: Bool = false) {
        guard !phase.isRunning else { return }
        guard let mount = targetMount else {
            phase = .failed("请先选择一个目标存储源或 Crypt 加密盘")
            return
        }
        if config.wifiOnly && !isOnWiFi {
            phase = .paused("当前非 Wi-Fi 网络（已开启仅 Wi-Fi 同步）")
            return
        }

        let snapshotConfig = config
        let retryFilter: Set<String>? = retryOnlyFailures ? Set(failedItems.map { $0.id }) : nil

        syncTask?.cancel()
        syncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runSyncPipeline(
                mount: mount,
                cfg: snapshotConfig,
                retryFilter: retryFilter,
                isAutoTrigger: isAutoTrigger
            )
        }
    }

    func pauseSync(reason: String = "已手动暂停") {
        guard phase.isRunning || syncTask != nil else { return }
        syncTask?.cancel()
        syncTask = nil
        phase = .paused(reason)
        resetActiveFileStats()
        BackgroundKeepAliveManager.shared.updateTransferActivity(photoSyncCount: 0)
        saveLedgerToDisk()
    }

    // MARK: - Core Sync Pipeline

    private func runSyncPipeline(
        mount: VaultMountItem,
        cfg: VaultPhotoSyncConfig,
        retryFilter: Set<String>?,
        isAutoTrigger: Bool
    ) async {
        defer {
            BackgroundKeepAliveManager.shared.updateTransferActivity(photoSyncCount: 0)
            saveLedgerToDisk()
            syncTask = nil
        }

        // 1. Verify / request Photo Library permission
        refreshAuthorizationStatus()
        if authorizationStatus != .authorized && authorizationStatus != .limited {
            if isAutoTrigger {
                phase = .idle
                return
            }
            let granted = await requestPhotoPermission()
            guard granted else {
                phase = .failed("未获得相册访问权限，请在系统设置中允许 OmniDesk 访问照片")
                return
            }
        }

        // 2. Keep Go bridge + Tailscale alive in background while syncing
        BackgroundKeepAliveManager.shared.updateTransferActivity(photoSyncCount: 1)

        phase = .scanning
        totalLibraryAssets = 0
        totalPendingCount = 0
        processedCount = 0
        uploadedCount = 0
        skippedAlreadySyncedCount = 0
        skippedRemoteCount = 0
        skippedCloudCount = 0
        if retryFilter == nil {
            failedItems = []
        }
        recentEvents = []
        sessionUploadedBytes = 0
        resetActiveFileStats()

        // Ensure Go bridge is running and mounts are synced
        do {
            try BridgeClient.shared.ensureRunning()
            await VaultPilotStore.shared.syncMountsToGo()
        } catch {
            phase = .failed("内置网络核心启动失败：\(error.localizedDescription)")
            return
        }

        // Clean any orphaned temp stage directory from earlier crashed runs
        Self.cleanupStageDirectory()

        // 3. Scan Photo Library off MainActor
        let ledgerKey = cfg.targetLedgerKey
        let existingLedger = ledger[ledgerKey] ?? [:]

        let scanResult = await Task.detached(priority: .userInitiated) {
            Self.scanPhotoLibrary(cfg: cfg, existingLedger: existingLedger, retryFilter: retryFilter)
        }.value

        if Task.isCancelled {
            if case .paused = phase { return }
            phase = .paused("已暂停")
            return
        }

        totalLibraryAssets = scanResult.totalAssets
        skippedAlreadySyncedCount = scanResult.alreadySyncedCount
        let candidates = scanResult.candidates
        totalPendingCount = candidates.count

        if candidates.isEmpty {
            let now = Date()
            lastSyncCompletedAt = now
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Keys.lastSyncDate)
            phase = isAutoTrigger ? .idle : .completed
            AppLogger.shared.info("photosync", "Photo sync up to date for \(mount.name) (alreadySynced=\(skippedAlreadySyncedCount))")
            return
        }

        phase = .syncing
        AppLogger.shared.info("photosync", "Starting photo sync to \(mount.name)\(cfg.normalizedRootPath): pending=\(candidates.count), alreadySynced=\(skippedAlreadySyncedCount)")

        var ensuredDirs = Set<String>()
        var remoteDirCache: [String: [String: Int64]] = [:]
        var unsavedLedgerMutations = 0
        let rootPath = cfg.normalizedRootPath

        // 4. Process candidates sequentially (zero-RAM disk stage -> upload -> delete temp)
        for item in candidates {
            if Task.isCancelled {
                if case .paused = phase { return }
                phase = .paused("已暂停")
                return
            }
            if cfg.wifiOnly && !isOnWiFi {
                phase = .paused("已离开 Wi-Fi，自动暂停同步")
                return
            }

            let remoteDir = Self.computeRemoteDirectory(
                rootPath: rootPath,
                layout: cfg.folderLayout,
                date: item.creationDate
            )
            currentFilename = item.preferredFilename
            currentRemotePath = Self.joinRemotePath(dir: remoteDir, name: item.preferredFilename)
            currentFileSentBytes = 0
            currentFileTotalBytes = item.expectedSize
            currentSpeedBytesPerSec = 0

            do {
                // Ensure nested target directory exists once per directory
                if !ensuredDirs.contains(remoteDir) {
                    try await ensureRemoteDirectory(mountId: mount.id, path: remoteDir)
                    ensuredDirs.insert(remoteDir)
                }

                // Populate remote directory listing cache once per directory for dedup & conflict check
                if remoteDirCache[remoteDir] == nil {
                    let listing = (try? await listRemoteFiles(mountId: mount.id, path: remoteDir)) ?? [:]
                    remoteDirCache[remoteDir] = listing
                }

                var dirMap = remoteDirCache[remoteDir] ?? [:]

                // Fast-path remote dedup BEFORE PhotoKit export if expected size already matches
                if cfg.skipRemoteExisting,
                   item.expectedSize > 0,
                   let remoteSize = dirMap[item.preferredFilename],
                   remoteSize == item.expectedSize {
                    let fullPath = Self.joinRemotePath(dir: remoteDir, name: item.preferredFilename)
                    recordLedger(
                        targetKey: ledgerKey,
                        itemKey: item.ledgerItemKey,
                        record: VaultPhotoSyncedRecord(
                            remotePath: fullPath,
                            sizeBytes: remoteSize,
                            modTimestamp: item.modTimestamp,
                            syncedAt: Date()
                        )
                    )
                    skippedRemoteCount += 1
                    processedCount += 1
                    failedItems.removeAll { $0.id == item.ledgerItemKey }
                    appendEvent(filename: item.preferredFilename, remotePath: fullPath, outcome: .skippedRemote, detail: "远端已存在同名同大小文件")
                    unsavedLedgerMutations += 1
                    if unsavedLedgerMutations >= 10 {
                        saveLedgerToDisk()
                        unsavedLedgerMutations = 0
                    }
                    continue
                }

                // Export asset resource directly to temp file (zero RAM spike, no iCloud download)
                let stagedURL: URL
                do {
                    stagedURL = try await Self.exportCandidateToTempFile(item)
                } catch VaultPhotoExportError.icloudOnly {
                    skippedCloudCount += 1
                    processedCount += 1
                    appendEvent(filename: item.preferredFilename, remotePath: remoteDir, outcome: .skippedCloud, detail: "仅存于 iCloud，已跳过")
                    continue
                }

                defer {
                    try? FileManager.default.removeItem(at: stagedURL)
                }

                let actualSize = (try? FileManager.default.attributesOfItem(atPath: stagedURL.path)[.size] as? Int64) ?? 0
                currentFileTotalBytes = actualSize

                // Second-chance exact size dedup after export (in case KVC fileSize wasn't available)
                if cfg.skipRemoteExisting,
                   let remoteSize = dirMap[item.preferredFilename],
                   remoteSize == actualSize {
                    let fullPath = Self.joinRemotePath(dir: remoteDir, name: item.preferredFilename)
                    recordLedger(
                        targetKey: ledgerKey,
                        itemKey: item.ledgerItemKey,
                        record: VaultPhotoSyncedRecord(
                            remotePath: fullPath,
                            sizeBytes: actualSize,
                            modTimestamp: item.modTimestamp,
                            syncedAt: Date()
                        )
                    )
                    skippedRemoteCount += 1
                    processedCount += 1
                    failedItems.removeAll { $0.id == item.ledgerItemKey }
                    appendEvent(filename: item.preferredFilename, remotePath: fullPath, outcome: .skippedRemote, detail: "远端已存在同名同大小文件")
                    unsavedLedgerMutations += 1
                    if unsavedLedgerMutations >= 10 {
                        saveLedgerToDisk()
                        unsavedLedgerMutations = 0
                    }
                    continue
                }

                // Resolve collision if another distinct photo shares the exact same filename in this folder
                let finalFilename = Self.resolveNonCollidingFilename(
                    preferred: item.preferredFilename,
                    existingNames: Set(dirMap.keys),
                    assetId: item.assetLocalIdentifier
                )
                let finalRemotePath = Self.joinRemotePath(dir: remoteDir, name: finalFilename)
                currentFilename = finalFilename
                currentRemotePath = finalRemotePath

                // Stream upload temp file directly to Go /_bridge/vault/upload
                try await uploadStagedFile(
                    localFileURL: stagedURL,
                    fileSize: actualSize,
                    mountId: mount.id,
                    remotePath: finalRemotePath
                )

                // Record success in remote cache + incremental ledger
                dirMap[finalFilename] = actualSize
                remoteDirCache[remoteDir] = dirMap

                recordLedger(
                    targetKey: ledgerKey,
                    itemKey: item.ledgerItemKey,
                    record: VaultPhotoSyncedRecord(
                        remotePath: finalRemotePath,
                        sizeBytes: actualSize,
                        modTimestamp: item.modTimestamp,
                        syncedAt: Date()
                    )
                )
                uploadedCount += 1
                sessionUploadedBytes += actualSize
                processedCount += 1
                failedItems.removeAll { $0.id == item.ledgerItemKey }
                appendEvent(
                    filename: finalFilename,
                    remotePath: finalRemotePath,
                    outcome: .uploaded,
                    detail: Formatters.bytes(actualSize)
                )
                unsavedLedgerMutations += 1
                if unsavedLedgerMutations >= 10 {
                    saveLedgerToDisk()
                    unsavedLedgerMutations = 0
                }
            } catch {
                if Task.isCancelled || VaultPilotStore.isCancellationError(error) {
                    if case .paused = phase { return }
                    phase = .paused("已暂停")
                    return
                }
                let errMsg = error.localizedDescription
                let fail = VaultPhotoSyncFailure(
                    id: item.ledgerItemKey,
                    assetLocalIdentifier: item.assetLocalIdentifier,
                    role: item.role,
                    filename: item.preferredFilename,
                    remoteDir: remoteDir,
                    errorMessage: errMsg,
                    occurredAt: Date()
                )
                failedItems.removeAll { $0.id == fail.id }
                failedItems.insert(fail, at: 0)
                processedCount += 1
                appendEvent(
                    filename: item.preferredFilename,
                    remotePath: Self.joinRemotePath(dir: remoteDir, name: item.preferredFilename),
                    outcome: .failed,
                    detail: errMsg
                )
                AppLogger.shared.warn("photosync", "Upload failed for \(item.preferredFilename): \(errMsg)")
            }
        }

        // 5. Finalize & notify if completed in background
        saveLedgerToDisk()
        resetActiveFileStats()

        let now = Date()
        lastSyncCompletedAt = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Keys.lastSyncDate)

        if failedItems.isEmpty {
            phase = .completed
            let summary = "新增上传 \(uploadedCount) 项" + (skippedRemoteCount > 0 ? "，远端跳过 \(skippedRemoteCount) 项" : "")
            AppLogger.shared.info("photosync", "Photo sync completed (\(mount.name)): \(summary)")
            if uploadedCount > 0 || !isAutoTrigger {
                BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                    title: "相册增量同步完成",
                    body: "\(mount.name)：\(summary)"
                )
            }
        } else {
            phase = .failed("同步结束，有 \(failedItems.count) 项失败可重试")
            BackgroundKeepAliveManager.shared.notifyTransferCompleted(
                title: "相册同步部分失败",
                body: "\(mount.name)：成功 \(uploadedCount) 项，失败 \(failedItems.count) 项",
                isError: true
            )
        }
    }

    private func resetActiveFileStats() {
        currentFilename = ""
        currentRemotePath = ""
        currentFileSentBytes = 0
        currentFileTotalBytes = 0
        currentSpeedBytesPerSec = 0
    }

    private func appendEvent(filename: String, remotePath: String, outcome: VaultPhotoSyncEvent.Outcome, detail: String) {
        let ev = VaultPhotoSyncEvent(
            filename: filename,
            remotePath: remotePath,
            outcome: outcome,
            detail: detail,
            timestamp: Date()
        )
        recentEvents.insert(ev, at: 0)
        if recentEvents.count > 80 {
            recentEvents = Array(recentEvents.prefix(80))
        }
    }

    private func recordLedger(targetKey: String, itemKey: String, record: VaultPhotoSyncedRecord) {
        var bucket = ledger[targetKey] ?? [:]
        bucket[itemKey] = record
        ledger[targetKey] = bucket
    }

    // MARK: - Bridge HTTP Helpers

    private func ensureRemoteDirectory(mountId: String, path: String) async throws {
        try BridgeClient.shared.ensureRunning()
        struct EnsureDirReq: Encodable {
            let mountId: String
            let path: String
        }
        struct EnsureDirResp: Decodable {
            let ok: Bool?
        }
        let _: EnsureDirResp = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/ensure-dir",
            body: EnsureDirReq(mountId: mountId, path: path),
            timeoutSeconds: 30
        )
    }

    private func listRemoteFiles(mountId: String, path: String) async throws -> [String: Int64] {
        try BridgeClient.shared.ensureRunning()
        struct ListReq: Encodable {
            let mountId: String
            let path: String
        }
        let resp: VaultListResponse = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/list",
            body: ListReq(mountId: mountId, path: path),
            timeoutSeconds: 30
        )
        var map: [String: Int64] = [:]
        for entry in resp.entries where !entry.isDir {
            map[entry.name] = entry.size
        }
        return map
    }

    private func uploadStagedFile(
        localFileURL: URL,
        fileSize: Int64,
        mountId: String,
        remotePath: String
    ) async throws {
        try BridgeClient.shared.ensureRunning()
        let base = BridgeClient.shared.baseURLString
        let token = BridgeClient.shared.currentToken

        var comps = URLComponents(string: "\(base)/_bridge/vault/upload")
        comps?.queryItems = [
            URLQueryItem(name: "mountId", value: mountId),
            URLQueryItem(name: "path", value: remotePath),
            URLQueryItem(name: "size", value: String(fileSize))
        ]
        guard let url = comps?.url else {
            throw URLError(.badURL)
        }

        var req = URLRequest(url: url, timeoutInterval: 3600)
        req.httpMethod = "POST"
        req.setValue(token, forHTTPHeaderField: "X-Bridge-Token")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 3600
        cfg.urlCache = nil
        let uploadSession = URLSession(configuration: cfg)
        defer { uploadSession.finishTasksAndInvalidate() }

        let progressDelegate = PhotoSyncUploadProgressDelegate { [weak self] sent, total, speed in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentFileSentBytes = sent
                if total > 0 {
                    self.currentFileTotalBytes = total
                }
                self.currentSpeedBytesPerSec = speed
            }
        }

        let (data, resp) = try await uploadSession.upload(for: req, fromFile: localFileURL, delegate: progressDelegate)
        guard let http = resp as? HTTPURLResponse else {
            throw BridgeError.httpError(0, "无效响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = Self.extractBridgeErrorMessage(data) ?? "HTTP \(http.statusCode)"
            throw BridgeError.httpError(http.statusCode, msg)
        }
    }

    private nonisolated static func extractBridgeErrorMessage(_ data: Data) -> String? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = obj["error"] as? String, !err.isEmpty {
            return err
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    // MARK: - PhotoKit Scanning & Zero-RAM Resource Export

    private struct ScanResult: Sendable {
        let totalAssets: Int
        let alreadySyncedCount: Int
        let candidates: [VaultPhotoSyncCandidate]
    }

    private nonisolated static func scanPhotoLibrary(
        cfg: VaultPhotoSyncConfig,
        existingLedger: [String: VaultPhotoSyncedRecord],
        retryFilter: Set<String>?
    ) -> ScanResult {
        let fetchOptions = PHFetchOptions()
        fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        if cfg.filterStartDateEnabled {
            let startOfDay = Calendar.current.startOfDay(for: cfg.filterStartDate)
            fetchOptions.predicate = NSPredicate(
                format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue,
                startOfDay as NSDate
            )
        } else {
            fetchOptions.predicate = NSPredicate(
                format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
        }

        let assets = PHAsset.fetchAssets(with: fetchOptions)
        let totalAssets = assets.count
        var alreadySynced = 0
        var pending: [VaultPhotoSyncCandidate] = []

        assets.enumerateObjects { asset, _, stop in
            if Task.isCancelled {
                stop.pointee = true
                return
            }

            let creationDate = asset.creationDate ?? asset.modificationDate ?? Date()
            let modTs = floor((asset.modificationDate ?? creationDate).timeIntervalSince1970)
            let resources = PHAssetResource.assetResources(for: asset)
            guard !resources.isEmpty else { return }

            // 1. Primary photo or video resource (prefer edited fullSize output if present)
            if let primary = selectPrimaryResource(for: asset, from: resources) {
                let itemKey = "\(asset.localIdentifier)#primary"
                if let filter = retryFilter {
                    if filter.contains(itemKey) {
                        let name = resolvePreferredFilename(primary, allResources: resources, asset: asset, creationDate: creationDate)
                        let size = (primary.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0
                        pending.append(VaultPhotoSyncCandidate(
                            ledgerItemKey: itemKey,
                            assetLocalIdentifier: asset.localIdentifier,
                            role: "primary",
                            modTimestamp: modTs,
                            creationDate: creationDate,
                            preferredFilename: name,
                            expectedSize: max(0, size)
                        ))
                    }
                } else if let rec = existingLedger[itemKey], abs(rec.modTimestamp - modTs) < 1.5 {
                    alreadySynced += 1
                } else {
                    let name = resolvePreferredFilename(primary, allResources: resources, asset: asset, creationDate: creationDate)
                    let size = (primary.value(forKey: "fileSize") as? Int64) ?? 0
                    pending.append(VaultPhotoSyncCandidate(
                        ledgerItemKey: itemKey,
                        assetLocalIdentifier: asset.localIdentifier,
                        role: "primary",
                        modTimestamp: modTs,
                        creationDate: creationDate,
                        preferredFilename: name,
                        expectedSize: max(0, size)
                    ))
                }
            }

            // 2. Optional Live Photo paired .MOV video
            if cfg.includeLivePhotoVideo,
               asset.mediaType == .image,
               asset.mediaSubtypes.contains(.photoLive),
               let liveVideo = selectLivePhotoVideoResource(from: resources) {
                let itemKey = "\(asset.localIdentifier)#liveVideo"
                if let filter = retryFilter {
                    if filter.contains(itemKey) {
                        let name = resolvePreferredFilename(liveVideo, allResources: resources, asset: asset, creationDate: creationDate)
                        let size = (liveVideo.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0
                        pending.append(VaultPhotoSyncCandidate(
                            ledgerItemKey: itemKey,
                            assetLocalIdentifier: asset.localIdentifier,
                            role: "liveVideo",
                            modTimestamp: modTs,
                            creationDate: creationDate,
                            preferredFilename: name,
                            expectedSize: max(0, size)
                        ))
                    }
                } else if let rec = existingLedger[itemKey], abs(rec.modTimestamp - modTs) < 1.5 {
                    alreadySynced += 1
                } else {
                    let name = resolvePreferredFilename(liveVideo, allResources: resources, asset: asset, creationDate: creationDate)
                    let size = (liveVideo.value(forKey: "fileSize") as? Int64) ?? 0
                    pending.append(VaultPhotoSyncCandidate(
                        ledgerItemKey: itemKey,
                        assetLocalIdentifier: asset.localIdentifier,
                        role: "liveVideo",
                        modTimestamp: modTs,
                        creationDate: creationDate,
                        preferredFilename: name,
                        expectedSize: max(0, size)
                    ))
                }
            }
        }

        return ScanResult(totalAssets: totalAssets, alreadySyncedCount: alreadySynced, candidates: pending)
    }

    private nonisolated static func selectPrimaryResource(for asset: PHAsset, from resources: [PHAssetResource]) -> PHAssetResource? {
        if asset.mediaType == .image {
            return resources.first(where: { $0.type == .fullSizePhoto })
                ?? resources.first(where: { $0.type == .photo })
                ?? resources.first(where: { $0.type == .alternatePhoto })
        } else if asset.mediaType == .video {
            return resources.first(where: { $0.type == .fullSizeVideo })
                ?? resources.first(where: { $0.type == .video })
        }
        return nil
    }

    private nonisolated static func selectLivePhotoVideoResource(from resources: [PHAssetResource]) -> PHAssetResource? {
        resources.first(where: { $0.type == .fullSizePairedVideo })
            ?? resources.first(where: { $0.type == .pairedVideo })
    }

    private nonisolated static func resolvePreferredFilename(
        _ resource: PHAssetResource,
        allResources: [PHAssetResource],
        asset: PHAsset,
        creationDate: Date
    ) -> String {
        let rawName = sanitizeFilename(resource.originalFilename)
        let isEditedFullSize = resource.type == .fullSizePhoto
            || resource.type == .fullSizeVideo
            || resource.type == .fullSizePairedVideo

        // iOS names nearly all edited photos/videos "FullSizeRender.jpg" / "FullSizeRender.mov".
        // Derive the stem from the original camera resource so filenames stay meaningful & unique.
        if isEditedFullSize && rawName.lowercased().hasPrefix("fullsizerender") {
            let ext = (rawName as NSString).pathExtension
            let origRes = allResources.first(where: { $0.type == .photo || $0.type == .video || $0.type == .pairedVideo })
            let origName = sanitizeFilename(origRes?.originalFilename ?? "")
            let origStem = (origName as NSString).deletingPathExtension
            if !origStem.isEmpty {
                let finalExt = ext.isEmpty ? inferExtension(for: resource, fallbackMediaType: asset.mediaType) : ext
                return "\(origStem).\(finalExt)"
            }
        }

        if !rawName.isEmpty {
            return rawName
        }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd_HHmmss"
        let ext = inferExtension(for: resource, fallbackMediaType: asset.mediaType)
        return "MEDIA_\(df.string(from: creationDate))_\(shortHash(asset.localIdentifier)).\(ext)"
    }

    private nonisolated static func inferExtension(for resource: PHAssetResource, fallbackMediaType: PHAssetMediaType) -> String {
        if let utType = UTType(resource.uniformTypeIdentifier),
           let ext = utType.preferredFilenameExtension, !ext.isEmpty {
            return ext.lowercased()
        }
        return fallbackMediaType == .video ? "mov" : "jpg"
    }

    private nonisolated static func sanitizeFilename(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned
    }

    private nonisolated static func exportCandidateToTempFile(_ candidate: VaultPhotoSyncCandidate) async throws -> URL {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [candidate.assetLocalIdentifier], options: nil)
        guard let asset = fetched.firstObject else {
            throw VaultPhotoExportError.resourceUnavailable
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let targetRes: PHAssetResource? = (candidate.role == "liveVideo")
            ? selectLivePhotoVideoResource(from: resources)
            : selectPrimaryResource(for: asset, from: resources)
        guard let res = targetRes else {
            throw VaultPhotoExportError.resourceUnavailable
        }

        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultPhotoSyncStage", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let destURL = stageDir.appendingPathComponent("\(UUID().uuidString.prefix(8))_\(candidate.preferredFilename)")
        if FileManager.default.fileExists(atPath: destURL.path) {
            try? FileManager.default.removeItem(at: destURL)
        }

        let opts = PHAssetResourceRequestOptions()
        // Never download iCloud-only assets over network per user preference.
        opts.isNetworkAccessAllowed = false

        return try await withCheckedThrowingContinuation { cont in
            PHAssetResourceManager.default().writeData(for: res, toFile: destURL, options: opts) { error in
                if let error {
                    try? FileManager.default.removeItem(at: destURL)
                    if Self.isCloudUnavailableError(error) {
                        cont.resume(throwing: VaultPhotoExportError.icloudOnly)
                    } else {
                        cont.resume(throwing: VaultPhotoExportError.exportFailed(error.localizedDescription))
                    }
                } else {
                    cont.resume(returning: destURL)
                }
            }
        }
    }

    private nonisolated static func isCloudUnavailableError(_ error: Error) -> Bool {
        let nsErr = error as NSError
        if nsErr.domain == PHPhotosError.errorDomain && nsErr.code == PHPhotosError.networkAccessRequired.rawValue {
            return true
        }
        if nsErr.domain == "CloudPhotoLibraryErrorDomain" {
            return true
        }
        let low = nsErr.localizedDescription.lowercased()
        if low.contains("icloud") || low.contains("cloud") || low.contains("network access") || low.contains("locally available") {
            return true
        }
        if let underlying = nsErr.userInfo[NSUnderlyingErrorKey] as? Error {
            return isCloudUnavailableError(underlying)
        }
        return false
    }

    // MARK: - Path & Collision Helpers

    private nonisolated static func computeRemoteDirectory(
        rootPath: String,
        layout: VaultPhotoFolderLayout,
        date: Date
    ) -> String {
        let base = VaultPhotoSyncConfig.normalizeRootPath(rootPath)
        let prefix = base == "/" ? "" : base
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month], from: date)
        let y = comps.year ?? 2026
        let m = comps.month ?? 1
        switch layout {
        case .yearMonth:
            return String(format: "%@/%04d/%04d-%02d", prefix, y, y, m)
        case .year:
            return String(format: "%@/%04d", prefix, y)
        case .flat:
            return base
        }
    }

    private nonisolated static func joinRemotePath(dir: String, name: String) -> String {
        let cleanDir = VaultPhotoSyncConfig.normalizeRootPath(dir)
        return cleanDir == "/" ? "/\(name)" : "\(cleanDir)/\(name)"
    }

    private nonisolated static func resolveNonCollidingFilename(
        preferred: String,
        existingNames: Set<String>,
        assetId: String
    ) -> String {
        if !existingNames.contains(preferred) {
            return preferred
        }
        let ns = preferred as NSString
        let ext = ns.pathExtension
        let stem = ns.deletingPathExtension
        let hash = shortHash(assetId)
        let firstTry = ext.isEmpty ? "\(stem)_\(hash)" : "\(stem)_\(hash).\(ext)"
        if !existingNames.contains(firstTry) {
            return firstTry
        }
        for idx in 2...99 {
            let candidate = ext.isEmpty ? "\(stem)_\(hash)_\(idx)" : "\(stem)_\(hash)_\(idx).\(ext)"
            if !existingNames.contains(candidate) {
                return candidate
            }
        }
        return "\(stem)_\(UUID().uuidString.prefix(6)).\(ext)"
    }

    private nonisolated static func shortHash(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.prefix(2).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func cleanupStageDirectory() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultPhotoSyncStage", isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Persistence

    private func persistConfig() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: Keys.config)
        }
    }

    private static var ledgerFileURL: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = appSupport.appendingPathComponent("OmniDesk", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("VaultPhotoSyncLedger.json")
    }

    private static func loadLedgerFromDisk() -> [String: [String: VaultPhotoSyncedRecord]] {
        let url = ledgerFileURL
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: [String: VaultPhotoSyncedRecord]].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveLedgerToDisk() {
        let snapshot = ledger
        let url = Self.ledgerFileURL
        DispatchQueue.global(qos: .utility).async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}

private final class PhotoSyncUploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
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
