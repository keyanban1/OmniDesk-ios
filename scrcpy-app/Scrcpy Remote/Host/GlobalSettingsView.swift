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

struct GlobalSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var appSettings: AppSettings
    @EnvironmentObject var pveAppState: AppState
    @ObservedObject private var workspaceManager = WorkspaceManager.shared
    @ObservedObject private var tailscale = UnifiedTailscaleStore.shared
    @ObservedObject private var logStore = OmniDeskLogStore.shared
    @ObservedObject private var lockManager = AppLockManager.shared
    @ObservedObject private var keepAlive = BackgroundKeepAliveManager.shared
    @AppStorage("app_appearance") private var appearanceRaw: String = AppAppearance.system.rawValue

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
                             : "空闲待命（零额外耗电）")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(keepAlive.activeTransferCount > 0 ? Color.green : Color.secondary)
                    }
                } header: {
                    Text("后台传输保活（ProxyWeb · VaultPilot）")
                } footer: {
                    Text("仅在存在进行中的上传或下载任务时启用混音静音保活（不打断音乐/视频播放），让 Tailscale、代理、Rclone Crypt 与 FFmpeg 封装在最小化后持续运行；任务全部结束后自动停止保活。")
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
