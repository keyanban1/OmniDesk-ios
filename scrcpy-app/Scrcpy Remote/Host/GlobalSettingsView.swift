//
//  GlobalSettingsView.swift
//  OmniDesk
//
//  Host-level shared settings for appearance, shared Tailscale node,
//  workspace launch preferences, and future workspace extensibility.
//

import SwiftUI

enum OmniDeskThemeSync {
    static func apply(appAppearance: AppAppearance, to appSettings: AppSettings) {
        UserDefaults.standard.set(appAppearance.rawValue, forKey: "app_appearance")
        let mapped: Appearance
        switch appAppearance {
        case .system: mapped = .system
        case .light: mapped = .light
        case .dark: mapped = .dark
        }
        if appSettings.apperance != mapped {
            appSettings.apperance = mapped
        } else {
            appSettings.applyTheme()
        }
    }

    static func syncFromLinkDesk(_ appearance: Appearance) {
        let mapped: AppAppearance
        switch appearance {
        case .system: mapped = .system
        case .light: mapped = .light
        case .dark: mapped = .dark
        }
        if UserDefaults.standard.string(forKey: "app_appearance") != mapped.rawValue {
            UserDefaults.standard.set(mapped.rawValue, forKey: "app_appearance")
        }
    }
}

enum OmniDeskCacheManager {
    struct CacheFootprint: Equatable {
        var tempCacheBytes: Int64 = 0
        var offlineDownloadsBytes: Int64 = 0

        var formattedTempCache: String {
            ByteCountFormatter.string(fromByteCount: tempCacheBytes, countStyle: .file)
        }

        var formattedOfflineDownloads: String {
            ByteCountFormatter.string(fromByteCount: offlineDownloadsBytes, countStyle: .file)
        }
    }

    private static let tempSubdirectories = [
        "VaultPreviewCache",
        "VaultHLS",
        "VaultUploadStage",
        "VaultPhotoSyncStage",
        "ProxyMediaStage",
        "OmniDeskBackups",
        "ShellPilotDownloads",
        "ShellPilotLogs"
    ]

    /// Safe to run at app launch when no active uploads/previews/remux jobs exist.
    static func cleanupStaleTempCachesOnLaunch() {
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let tmp = fm.temporaryDirectory
            for name in tempSubdirectories {
                let dir = tmp.appendingPathComponent(name, isDirectory: true)
                if fm.fileExists(atPath: dir.path) {
                    try? fm.removeItem(at: dir)
                }
            }
            if let entries = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
                for url in entries {
                    let n = url.lastPathComponent
                    if n == "scrcpy_ui_dump.xml" || (n.hasPrefix("docker-") && n.hasSuffix("-logs.log")) {
                        try? fm.removeItem(at: url)
                    }
                }
            }
        }
    }

    static func measureFootprint() async -> CacheFootprint {
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let tmp = fm.temporaryDirectory
            var tempTotal: Int64 = Int64(URLCache.shared.currentDiskUsage)
            for name in tempSubdirectories {
                tempTotal += directorySize(at: tmp.appendingPathComponent(name, isDirectory: true), fm: fm)
            }

            var downloadsTotal: Int64 = 0
            if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
                downloadsTotal += directorySize(at: docs.appendingPathComponent("Downloads", isDirectory: true), fm: fm)
                downloadsTotal += directorySize(at: docs.appendingPathComponent("VaultDownloads", isDirectory: true), fm: fm)
            }
            return CacheFootprint(tempCacheBytes: tempTotal, offlineDownloadsBytes: downloadsTotal)
        }.value
    }

    static func clearTempAndMemoryCaches(skipUploadStage: Bool) async -> CacheFootprint {
        VaultThumbnailCache.shared.clear()
        VaultGalleryImageCache.shared.clear()
        URLCache.shared.removeAllCachedResponses()

        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let tmp = fm.temporaryDirectory
            for name in tempSubdirectories {
                if skipUploadStage && (name == "VaultUploadStage" || name == "VaultPhotoSyncStage") {
                    continue
                }
                let dir = tmp.appendingPathComponent(name, isDirectory: true)
                if fm.fileExists(atPath: dir.path) {
                    try? fm.removeItem(at: dir)
                }
            }
        }.value

        return await measureFootprint()
    }

    private static func directorySize(at url: URL, fm: FileManager) -> Int64 {
        guard fm.fileExists(atPath: url.path) else { return 0 }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else {
                continue
            }
            total += Int64(vals.fileSize ?? 0)
        }
        return total
    }
}

struct GlobalSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var appSettings: AppSettings
    @EnvironmentObject var pveAppState: AppState
    @ObservedObject private var workspaceManager = WorkspaceManager.shared
    @ObservedObject private var tailscale = UnifiedTailscaleStore.shared
    @ObservedObject private var logStore = OmniDeskLogStore.shared
    @ObservedObject private var lockManager = AppLockManager.shared
    @ObservedObject private var keepAlive = BackgroundKeepAliveManager.shared
    @ObservedObject private var vaultStore = VaultPilotStore.shared
    @AppStorage("app_appearance") private var appearanceRaw: String = AppAppearance.system.rawValue
    @State private var cacheFootprint = OmniDeskCacheManager.CacheFootprint()
    @State private var isClearingCache = false
    @State private var cacheClearNotice: String? = nil

    private var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            List {
                // 1. Shared Tailscale Center
                Section {
                    NavigationLink {
                        UnifiedTailscaleView()
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill((tailscale.isRunning ? Color.green : Color.purple).opacity(0.16))
                                    .frame(width: 38, height: 38)
                                Image(systemName: "network.badge.shield.half.filled")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(tailscale.isRunning ? Color.green : Color.purple)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("Tailscale 共享节点")
                                        .font(.headline)
                                    Text(tailscale.isRunning ? "已连接" : tailscale.status.backendState)
                                        .font(.caption2.bold())
                                        .foregroundStyle(tailscale.isRunning ? Color.green : Color.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background((tailscale.isRunning ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                                }
                                Text(
                                    tailscale.isRunning
                                    ? (tailscale.status.selfIps.first ?? tailscale.status.selfHostname)
                                    : "网页登录 · Auth Key · OAuth · Headscale · 设备发现"
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("共享网络底座")
                } footer: {
                    Text("所有工作区共用同一个内置 Tailscale 节点，登录一次即可全局互通。")
                }

                // 2. Installed Workspaces & Launch Behavior
                Section {
                    Picker("启动默认工作区", selection: $workspaceManager.launchBehavior) {
                        ForEach(WorkspaceLaunchBehavior.allCases) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    }

                    Toggle("跳过启动过渡动画", isOn: $workspaceManager.skipLaunchSplash)

                    ForEach(workspaceManager.workspaces) { ws in
                        Button {
                            workspaceManager.switchTo(ws.id)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(ws.accentColor.opacity(0.15))
                                        .frame(width: 34, height: 34)
                                    Image(systemName: ws.systemImage)
                                        .foregroundStyle(ws.accentColor)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(ws.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        if ws.id == workspaceManager.activeWorkspace {
                                            Text("当前")
                                                .font(.caption2.bold())
                                                .foregroundStyle(ws.accentColor)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(ws.accentColor.opacity(0.14), in: Capsule())
                                        } else if workspaceManager.isMounted(ws.id) {
                                            Text("保活中")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Color.secondary.opacity(0.12), in: Capsule())
                                        }
                                    }
                                    Text(ws.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.right.circle")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("工作区管理 (\(workspaceManager.workspaces.count))")
                } footer: {
                    Text("工作区采用按需懒加载并在切换时保持内存状态，支持自由扩展更多独立运维模块。")
                }

                // 2.5 Security Lock & Encrypted Backup
                Section {
                    Toggle(isOn: Binding(
                        get: { lockManager.isLockEnabled },
                        set: { desired in
                            Task { _ = await lockManager.setLockEnabled(desired) }
                        }
                    )) {
                        Label("\(lockManager.biometryDisplayName) 应用安全锁", systemImage: lockManager.biometryIconName)
                    }

                    if lockManager.isLockEnabled {
                        Picker("自动上锁延时", selection: $lockManager.lockTimeout) {
                            ForEach(AppLockTimeout.allCases) { opt in
                                Text(opt.label).tag(opt)
                            }
                        }
                    }

                    Toggle(isOn: $lockManager.isPrivacyBlurEnabled) {
                        Label("后台多任务高斯模糊遮罩", systemImage: "eye.slash.fill")
                    }

                    NavigationLink {
                        OmniDeskBackupView()
                            .environmentObject(pveAppState)
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.mint.opacity(0.16))
                                    .frame(width: 38, height: 38)
                                Image(systemName: "externaldrive.badge.checkmark")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(Color.mint)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("加密备份与恢复")
                                    .font(.headline)
                                Text("AES-256-GCM 全工作区配置与密钥一键导出/还原")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("安全与数据备份")
                } footer: {
                    Text("安全锁支持自动回退系统设备密码；加密备份文件 (.omnidesk) 可用于侧载重签或换机迁移。")
                }

                // 2.6 Background Transfer Keep-Alive & Completion Notifications
                Section {
                    Toggle(isOn: $keepAlive.transferKeepAliveEnabled) {
                        Label("允许上传/下载后台保活", systemImage: "arrow.down.circle.fill")
                    }

                    Toggle(isOn: $keepAlive.transferNotificationsEnabled) {
                        Label("后台传输完成发送系统通知", systemImage: "bell.badge.fill")
                    }

                    HStack {
                        Label("当前保活状态", systemImage: keepAlive.silentAudioActive ? "bolt.fill" : "moon.zzz")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Text(keepAlive.activeTransferCount > 0
                             ? "进行中 \(keepAlive.activeTransferCount) 项 · 保活运行中"
                             : (keepAlive.externalStreamActive ? "外部串流保活中（空闲 4 分钟自动停）" : "空闲待命（零额外耗电）"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle((keepAlive.activeTransferCount > 0 || keepAlive.externalStreamActive) ? Color.green : Color.secondary)
                    }

                    if keepAlive.externalStreamActive {
                        Button(role: .destructive) {
                            keepAlive.stopExternalStreamKeepAlive()
                        } label: {
                            Label("停止外部播放器后台串流保活", systemImage: "stop.circle")
                        }
                    }
                } header: {
                    Text("后台传输保活（ProxyWeb · VaultPilot）")
                } footer: {
                    Text("仅在存在进行中的上传/下载或外部播放器串流时启用混音静音保活（不打断音乐/视频播放），让 Tailscale、代理、Rclone Crypt 与 FFmpeg 封装在最小化后持续运行；上传/下载完成后立即停止，外部串流每 2 分钟监测一次流量，空闲满 4 分钟自动关闭。")
                }

                // 2.65 VaultPilot Playback Preferences
                Section {
                    Toggle(isOn: $vaultStore.enableVideoPiP) {
                        Label("视频画中画（小窗播放）", systemImage: "pip.fill")
                    }
                } header: {
                    Text("VaultPilot 媒体播放")
                } footer: {
                    Text("关闭后，内置视频播放器将隐藏画中画按钮，切换应用或返回桌面时也不会自动弹出小窗播放。")
                }

                // 2.7 Storage & Temporary Cache Management
                Section {
                    HStack {
                        Label("临时预览与转码缓存", systemImage: "internaldrive")
                        Spacer()
                        Text(cacheFootprint.formattedTempCache)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }

                    HStack {
                        Label("已保存离线下载", systemImage: "arrow.down.doc")
                        Spacer()
                        Text(cacheFootprint.formattedOfflineDownloads)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }

                    Button {
                        Task {
                            isClearingCache = true
                            let beforeBytes = cacheFootprint.tempCacheBytes
                            let skipStage = keepAlive.activeTransferCount > 0
                            let after = await OmniDeskCacheManager.clearTempAndMemoryCaches(skipUploadStage: skipStage)
                            cacheFootprint = after
                            isClearingCache = false
                            let freed = max(0, beforeBytes - after.tempCacheBytes)
                            cacheClearNotice = freed > 0
                                ? "已释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)) 临时缓存并清空图片内存缓存"
                                : "临时缓存与图片内存缓存已清理完毕"
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if isClearingCache {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "trash")
                            }
                            Text(isClearingCache ? "正在清理..." : "清理临时缓存与图片内存缓存")
                        }
                        .foregroundStyle(Color.orange)
                    }
                    .disabled(isClearingCache)

                    if let notice = cacheClearNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(Color.green)
                    }
                } header: {
                    Text("存储与缓存")
                } footer: {
                    Text("应用每次冷启动会自动回收上次残留的 HLS 转码切片、媒体预览与上传暂存文件；此清理不会删除您的离线下载文件或工作区配置。")
                }

                // 3. Unified Logs Center
                Section {
                    NavigationLink {
                        UnifiedLogsView()
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.orange.opacity(0.16))
                                    .frame(width: 38, height: 38)
                                Image(systemName: "doc.text.magnifyingglass")
                                    .font(.system(size: 17, weight: .semibold))
                                    .foregroundStyle(Color.orange)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("日志管理中心")
                                        .font(.headline)
                                    Text(logStore.isLoggingEnabled ? "收集中" : "已关闭")
                                        .font(.caption2.bold())
                                        .foregroundStyle(logStore.isLoggingEnabled ? Color.green : Color.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background((logStore.isLoggingEnabled ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                                }
                                Text("应用全部运行日志 · 控制台流 · Go 内核 · 占用 \(logStore.formattedTotalSize)")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("诊断与日志")
                } footer: {
                    Text("统一收集 LinkDesk、NodePilot、ProxyWeb、DockerPilot、ShellPilot、Tailscale 与 Go 内核的全部运行日志，支持按源筛选、脱敏导出与一键清理。")
                }

                // 4. Unified Appearance
                Section("全局外观") {
                    Picker("外观主题", selection: Binding(
                        get: { AppAppearance(rawValue: appearanceRaw) ?? .system },
                        set: { newVal in
                            appearanceRaw = newVal.rawValue
                            OmniDeskThemeSync.apply(appAppearance: newVal, to: appSettings)
                        }
                    )) {
                        ForEach(AppAppearance.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                // 4. About OmniDesk
                Section("关于 OmniDesk") {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(appVersion)
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Bundle ID")
                        Spacer()
                        Text(Bundle.main.bundleIdentifier ?? "fun.isong.omnidesk")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    NavigationLink("开源组件许可") {
                        OpenSourceLicensesView()
                    }
                }
            }
            .navigationTitle("OmniDesk 全局设置")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                await logStore.refreshFootprint()
                cacheFootprint = await OmniDeskCacheManager.measureFootprint()
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}
