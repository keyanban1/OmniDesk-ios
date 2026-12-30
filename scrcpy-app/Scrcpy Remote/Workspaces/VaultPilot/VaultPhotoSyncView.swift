//
//  VaultPhotoSyncView.swift
//  OmniDesk
//
//  Tab 4 of VaultPilot: incremental one-way iOS Photo Library backup to any
//  configured storage source (WebDAV/SFTP/SMB/FTP/S3) or Rclone Crypt mount.
//

import Photos
import SwiftUI
import UIKit

struct VaultPhotoSyncView: View {
    @ObservedObject private var store = VaultPilotStore.shared
    @ObservedObject private var syncManager = VaultPhotoSyncManager.shared

    @State private var showResetLedgerConfirm = false
    @State private var toastMsg: String? = nil

    private static let dateTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        return df
    }()

    var body: some View {
        NavigationStack {
            ZStack {
                AppTheme.canvas.ignoresSafeArea()

                ScrollView {
                    LazyVStack(spacing: 14) {
                        TailscaleStatusBanner()

                        permissionBannerIfNeeded

                        heroStatusCard

                        targetConfigCard

                        syncOptionsCard

                        if !syncManager.failedItems.isEmpty {
                            failedItemsCard
                        }

                        if !syncManager.recentEvents.isEmpty {
                            recentEventsCard
                        }

                        maintenanceCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }

                if let msg = toastMsg {
                    VStack {
                        Spacer()
                        Text(msg)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.black.opacity(0.82)))
                            .padding(.bottom, 16)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .navigationTitle("相册同步")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .onAppear {
                syncManager.refreshAuthorizationStatus()
            }
            .confirmationDialog(
                "清空当前目标的已同步记录？",
                isPresented: $showResetLedgerConfirm,
                titleVisibility: .visible
            ) {
                Button("清空本地索引（重新扫描）", role: .destructive) {
                    syncManager.resetCurrentTargetLedger()
                    showToast("已清空当前目标同步记录")
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("仅重置本机增量同步记录，绝不会删除远端已备份文件或手机相册原图；若开启了远端同名跳过，再次扫描时仍会自动跳过远端已有文件。")
            }
        }
    }

    // MARK: - Permission Banner

    @ViewBuilder
    private var permissionBannerIfNeeded: some View {
        switch syncManager.authorizationStatus {
        case .denied, .restricted:
            HStack(spacing: 12) {
                Image(systemName: "photo.badge.exclamationmark.fill")
                    .font(.title3)
                    .foregroundStyle(Color.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("尚未开启相册访问权限")
                        .font(.subheadline.weight(.semibold))
                    Text("请前往系统「设置 → OmniDesk → 照片」允许访问照片，以增量备份手机相册。")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Button("去设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
            .pveCard(padding: 13, cornerRadius: 16)

        case .limited:
            HStack(spacing: 12) {
                Image(systemName: "photo.stack")
                    .font(.title3)
                    .foregroundStyle(Color.blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text("当前为「仅限选定照片」权限")
                        .font(.subheadline.weight(.semibold))
                    Text("增量同步仅能扫描已授权的照片；如需同步全部相册，可在系统设置中切换为「完全访问」。")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Button("修改") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .pveCard(padding: 13, cornerRadius: 16)

        default:
            EmptyView()
        }
    }

    // MARK: - Hero Status & Controls

    private var heroStatusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.22))
                        .frame(width: 46, height: 46)
                    if syncManager.phase.isRunning {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: heroIconName)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(syncManager.phase.displayTitle)
                            .font(.headline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                        HStack(spacing: 4) {
                            Image(systemName: syncManager.isOnWiFi ? "wifi" : "antenna.radiowaves.left.and.right")
                                .font(.system(size: 10, weight: .bold))
                            Text(syncManager.isOnWiFi ? "Wi-Fi" : "蜂窝")
                                .font(.system(size: 10.5, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(syncManager.isOnWiFi ? 0.22 : 0.32), in: Capsule())
                    }

                    if let target = syncManager.targetMount {
                        Text("\(target.isCrypt ? "🔒 " : "")\(target.name) · \(syncManager.config.normalizedRootPath)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                    } else {
                        Text("请在下方选择目标存储源或 Rclone Crypt 加密盘")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.84))
                    }
                }
            }

            if syncManager.phase == .syncing && syncManager.totalPendingCount > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: syncManager.overallProgress)
                        .tint(.white)

                    HStack {
                        Text("进度 \(syncManager.processedCount) / \(syncManager.totalPendingCount)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                        Spacer()
                        if syncManager.currentSpeedBytesPerSec > 0 {
                            Text("\(Formatters.bytes(syncManager.currentSpeedBytesPerSec))/s")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.9))
                        }
                    }

                    if !syncManager.currentFilename.isEmpty {
                        HStack(spacing: 6) {
                            Text("正在上传：\(syncManager.currentFilename)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.white.opacity(0.85))
                                .lineLimit(1)
                            Spacer()
                            if syncManager.currentFileTotalBytes > 0 {
                                Text("\(Formatters.bytes(syncManager.currentFileSentBytes)) / \(Formatters.bytes(syncManager.currentFileTotalBytes))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                        }
                    }
                }
                .padding(10)
                .background(Color.black.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            // 4-metric strip
            HStack(spacing: 8) {
                heroMetricTile(title: "已同步索引", value: "\(syncManager.currentTargetSyncedCount)")
                heroMetricTile(title: "本次新增", value: "\(syncManager.uploadedCount)")
                heroMetricTile(title: "跳过云端", value: "\(syncManager.skippedCloudCount)")
                heroMetricTile(title: "失败项", value: "\(syncManager.failedItems.count)")
            }

            // Action Buttons
            HStack(spacing: 8) {
                if syncManager.phase.isRunning {
                    Button {
                        syncManager.pauseSync()
                    } label: {
                        Label("暂停同步", systemImage: "pause.fill")
                            .font(.caption.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.24), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                } else {
                    Button {
                        syncManager.startSync(retryOnlyFailures: false)
                    } label: {
                        Label("开始增量同步", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.24), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .disabled(syncManager.targetMount == nil)

                    if !syncManager.failedItems.isEmpty {
                        Button {
                            syncManager.startSync(retryOnlyFailures: true)
                        } label: {
                            Label("重试失败 (\(syncManager.failedItems.count))", systemImage: "exclamationmark.arrow.circlepath")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Color.orange.opacity(0.85), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .foregroundStyle(.white)
                        }
                    }
                }
            }

            if let last = syncManager.lastSyncCompletedAt {
                Text("上次完成：\(Self.dateTimeFormatter.string(from: last)) · 支持切后台持续同步")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.78))
            }
        }
        .padding(18)
        .background(AppTheme.heroGradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var heroIconName: String {
        switch syncManager.phase {
        case .completed: return "checkmark.icloud.fill"
        case .paused: return "pause.circle.fill"
        case .failed: return "exclamationmark.icloud.fill"
        default: return "photo.on.rectangle.angled"
        }
    }

    private func heroMetricTile(title: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.subheadline.monospacedDigit().bold())
                .foregroundStyle(.white)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.8))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Target Configuration Card

    private var targetConfigCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("目标存储与归档目录", systemImage: "externaldrive.fill.badge.icloud")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if let target = syncManager.targetMount {
                    Text(target.isCrypt ? "Crypt 实时加密" : target.protocolType.shortLabel)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(target.isCrypt ? Color.purple : target.protocolType.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((target.isCrypt ? Color.purple : target.protocolType.accentColor).opacity(0.14), in: Capsule())
                }
            }

            if store.allMounts.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(Color.secondary)
                    Text("请先在「存储源」中添加网盘或 Rclone Crypt 加密盘。")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    Button("去添加") {
                        store.selectedTab = .sources
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else {
                Menu {
                    let cryptMounts = store.allMounts.filter { $0.isCrypt }
                    let plainMounts = store.allMounts.filter { !$0.isCrypt }

                    if !cryptMounts.isEmpty {
                        Section("Rclone Crypt 加密盘") {
                            ForEach(cryptMounts) { m in
                                Button {
                                    Task {
                                        let ok = await syncManager.selectTargetMount(m)
                                        if ok {
                                            showToast("已切换到加密盘「\(m.name)」")
                                        }
                                    }
                                } label: {
                                    HStack {
                                        Text("🔒 \(m.name)")
                                        if m.id == syncManager.config.targetMountId {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if !plainMounts.isEmpty {
                        Section("普通存储源") {
                            ForEach(plainMounts) { m in
                                Button {
                                    Task {
                                        let ok = await syncManager.selectTargetMount(m)
                                        if ok {
                                            showToast("已切换到「\(m.name)」")
                                        }
                                    }
                                } label: {
                                    HStack {
                                        Text("\(m.name) (\(m.protocolType.shortLabel))")
                                        if m.id == syncManager.config.targetMountId {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill((syncManager.targetMount?.isCrypt == true ? Color.purple : Color.accentColor).opacity(0.16))
                                .frame(width: 34, height: 34)
                            Image(systemName: syncManager.targetMount?.isCrypt == true ? "lock.shield.fill" : (syncManager.targetMount?.protocolType.systemImage ?? "externaldrive"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(syncManager.targetMount?.isCrypt == true ? Color.purple : Color.accentColor)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(syncManager.targetMount?.name ?? "请选择备份目标盘")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.primary)
                            Text(syncManager.targetMount?.subtitle ?? "支持明文网盘与 Rclone Crypt 加密视图")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(10)
                    .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .disabled(syncManager.phase.isRunning)
            }

            // Remote root folder path
            VStack(alignment: .leading, spacing: 6) {
                Text("远端根目录")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    TextField("/iPhonePhotos", text: $syncManager.config.remoteRootPath)
                        .font(.subheadline.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(syncManager.phase.isRunning)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Text("归档示例：\(syncManager.config.folderLayout.samplePath(root: syncManager.config.remoteRootPath))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }

            // Folder layout selector
            VStack(alignment: .leading, spacing: 6) {
                Text("目录组织方式")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Picker("目录组织方式", selection: $syncManager.config.folderLayout) {
                    ForEach(VaultPhotoFolderLayout.allCases) { layout in
                        Text(layout.shortLabel).tag(layout)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(syncManager.phase.isRunning)
            }

            if let target = syncManager.targetMount {
                Button {
                    Task {
                        await store.openMount(target, initialPath: syncManager.config.normalizedRootPath)
                    }
                } label: {
                    Label(
                        target.isCrypt ? "在文件浏览中查看加密备份目录" : "在文件浏览中查看备份目录",
                        systemImage: target.isCrypt ? "lock.shield" : "folder"
                    )
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(target.isCrypt ? .purple : .accentColor)
                .controlSize(.small)
            }
        }
        .pveCard(padding: 15, cornerRadius: 18)
    }

    // MARK: - Sync Options Card

    private var syncOptionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("同步策略与范围", systemImage: "slider.horizontal.3")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(Color.secondary)

            Toggle(isOn: $syncManager.config.autoSyncOnEnter) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("进入 VaultPilot 时自动增量同步")
                        .font(.subheadline)
                    Text("自动检测本地新增照片与视频并静默开始上传")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }

            Divider()

            Toggle(isOn: $syncManager.config.wifiOnly) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("仅在 Wi-Fi 下同步")
                        .font(.subheadline)
                    Text("切换至蜂窝流量时自动暂停，防止消耗移动流量")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }

            Divider()

            Toggle(isOn: $syncManager.config.includeLivePhotoVideo) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("连带备份 Live Photo 动态视频 (.MOV)")
                        .font(.subheadline)
                    Text("开启后同时上传实况照片的静态主图与配套短视频")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }
            .disabled(syncManager.phase.isRunning)

            Divider()

            Toggle(isOn: $syncManager.config.skipRemoteExisting) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("远端同名同大小自动跳过")
                        .font(.subheadline)
                    Text("重装 App 或换机后避免重复上传；同名不同大小自动加后缀防覆盖")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }
            .disabled(syncManager.phase.isRunning)

            Divider()

            Toggle(isOn: $syncManager.config.filterStartDateEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("仅同步指定日期之后的照片")
                        .font(.subheadline)
                    Text("关闭时同步手机相册全部本地历史照片与视频")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }
            .disabled(syncManager.phase.isRunning)

            if syncManager.config.filterStartDateEnabled {
                DatePicker(
                    "起始拍摄日期",
                    selection: $syncManager.config.filterStartDate,
                    displayedComponents: [.date]
                )
                .font(.subheadline)
                .disabled(syncManager.phase.isRunning)
            }

            Text("单向增量备份：绝不删除或修改手机相册原图；仅存在于 iCloud 云端未下载的项目会自动跳过；若同步到 Crypt 加密盘，上传过程无需反复验证 Face ID。")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
                .padding(.top, 2)
        }
        .pveCard(padding: 15, cornerRadius: 18)
    }

    // MARK: - Failed Items Card

    private var failedItemsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("失败项目 (\(syncManager.failedItems.count))", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color.orange)
                Spacer()
                if !syncManager.phase.isRunning {
                    Button("全部重试") {
                        syncManager.startSync(retryOnlyFailures: true)
                    }
                    .font(.caption.weight(.semibold))
                }
            }

            ForEach(syncManager.failedItems.prefix(20)) { item in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.red)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.filename)
                            .font(.caption.monospaced().weight(.semibold))
                            .lineLimit(1)
                        Text(item.errorMessage)
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                }
                if item.id != syncManager.failedItems.prefix(20).last?.id {
                    Divider()
                }
            }
        }
        .pveCard(padding: 15, cornerRadius: 18)
    }

    // MARK: - Recent Events Card

    private var recentEventsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("本次同步动态 (\(syncManager.recentEvents.count))", systemImage: "list.bullet.rectangle")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if syncManager.sessionUploadedBytes > 0 {
                    Text("已传 \(Formatters.bytes(syncManager.sessionUploadedBytes))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                }
            }

            ForEach(syncManager.recentEvents.prefix(20)) { ev in
                HStack(spacing: 8) {
                    Image(systemName: iconForOutcome(ev.outcome))
                        .font(.caption)
                        .foregroundStyle(colorForOutcome(ev.outcome))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ev.filename)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                        Text(ev.detail)
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                if ev.id != syncManager.recentEvents.prefix(20).last?.id {
                    Divider()
                }
            }
        }
        .pveCard(padding: 15, cornerRadius: 18)
    }

    // MARK: - Maintenance Card

    private var maintenanceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("增量索引管理", systemImage: "tray.full")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(Color.secondary)

            HStack {
                Text("当前目标已记录条目")
                    .font(.subheadline)
                Spacer()
                Text("\(syncManager.currentTargetSyncedCount) 项")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.secondary)
            }

            Button(role: .destructive) {
                showResetLedgerConfirm = true
            } label: {
                Label("清空当前目标同步记录（重新扫描）", systemImage: "arrow.counterclockwise")
                    .font(.caption.weight(.semibold))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(syncManager.phase.isRunning || syncManager.currentTargetSyncedCount == 0)
        }
        .pveCard(padding: 15, cornerRadius: 18)
    }

    private func iconForOutcome(_ outcome: VaultPhotoSyncEvent.Outcome) -> String {
        switch outcome {
        case .uploaded: return "checkmark.circle.fill"
        case .skippedRemote: return "arrow.uturn.right.circle.fill"
        case .skippedCloud: return "icloud.slash.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    private func colorForOutcome(_ outcome: VaultPhotoSyncEvent.Outcome) -> Color {
        switch outcome {
        case .uploaded: return .green
        case .skippedRemote: return .teal
        case .skippedCloud: return .secondary
        case .failed: return .red
        }
    }

    private func showToast(_ message: String) {
        withAnimation { toastMsg = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toastMsg == message {
                withAnimation { toastMsg = nil }
            }
        }
    }
}
