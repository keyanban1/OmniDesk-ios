//
//  DockerHostDetailView.swift
//  OmniDesk
//
//  Dedicated host monitoring & Docker daemon management page:
//  live CPU/Load/RAM/Disk telemetry over SSH + start / stop / restart / daemon-reload controls.
//

import SwiftUI

struct DockerHostDetailView: View {
    @EnvironmentObject var store: DockerPilotStore

    @State private var metrics: DockerHostMetrics? = nil
    @State private var isLoading: Bool = true
    @State private var metricsError: String? = nil
    @State private var pendingAction: String? = nil

    private var hostTitle: String {
        store.activeHost?.name ?? store.hostInfo?.name ?? "宿主机管理"
    }

    private var isSSHMode: Bool {
        store.activeHost?.mode == .sshSocket
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if let notice = store.actionNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.green)
                        Text(notice)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.primary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if let err = metricsError ?? store.errorMessage, !err.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.red)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                daemonControlCard

                if let activeHost = store.activeHost {
                    shellQuickJumpCard(activeHost)
                }

                if let m = metrics {
                    if m.supported {
                        hostTelemetryCard(m)
                        systemDetailsCard(m)
                    } else if !m.message.isEmpty {
                        unsupportedNoticeCard(m.message)
                    }
                } else if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("正在采集宿主机 CPU / 内存 / 磁盘监控…")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                    .pveCard()
                }

                if let info = store.hostInfo {
                    dockerEngineInfoCard(info)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle(hostTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await reloadMetrics(showSpinner: true) }
                } label: {
                    ZStack {
                        Image(systemName: "arrow.clockwise")
                            .opacity(isLoading ? 0 : 1)
                        ProgressView()
                            .controlSize(.small)
                            .opacity(isLoading ? 1 : 0)
                    }
                }
                .disabled(isLoading)
            }
        }
        .refreshable {
            await Task { @MainActor in
                await reloadMetrics(showSpinner: false)
            }.value
        }
        .task {
            await reloadMetrics(showSpinner: true)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                guard WorkspaceManager.shared.activeWorkspace == .dockerPilot,
                      UIApplication.shared.applicationState == .active else { continue }
                if !store.isDaemonBusy {
                    await reloadMetrics(showSpinner: false)
                }
            }
        }
        .confirmationDialog(
            confirmTitle(for: pendingAction ?? ""),
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { pendingAction = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let act = pendingAction {
                Button(
                    confirmButtonLabel(for: act),
                    role: (act == "stop" || act == "restart") ? .destructive : nil
                ) {
                    Task {
                        pendingAction = nil
                        await store.runDaemonAction(act)
                        await reloadMetrics(showSpinner: false)
                    }
                }
            }
            Button("取消", role: .cancel) { pendingAction = nil }
        } message: {
            Text(confirmMessage(for: pendingAction ?? ""))
        }
    }

    // MARK: - Cross-Workspace ShellPilot Jump Card

    private func shellQuickJumpCard(_ host: DockerHostProfile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "terminal.fill")
                    .foregroundStyle(Color.mint)
                Text("跨工作区直达 ShellPilot")
                    .font(.subheadline.bold())
                Spacer()
                Text("复用 SSH 凭据")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    jumpToShellPilot(from: host, openSFTP: false)
                } label: {
                    Label("打开 SSH 终端", systemImage: "terminal.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.mint))
                        .foregroundStyle(Color.black)
                }
                .buttonStyle(.plain)

                Button {
                    jumpToShellPilot(from: host, openSFTP: true)
                } label: {
                    Label("打开 SFTP 文件", systemImage: "folder.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.mint.opacity(0.16)))
                        .foregroundStyle(Color.mint)
                }
                .buttonStyle(.plain)
            }
        }
        .pveCard(padding: 14, cornerRadius: 16)
    }

    private func jumpToShellPilot(from host: DockerHostProfile, openSFTP: Bool) {
        let dockerSecrets = store.loadSecrets(for: host.id)
        let route: ShellRouteMode
        switch host.routeMode {
        case .auto: route = .auto
        case .lan: route = .lan
        case .tailscale: route = .tailscale
        }
        let auth: ShellAuthMode = (host.sshAuthType == .privateKey) ? .inlineKey : .password
        let shellHost = ShellPilotStore.shared.findOrCreateHost(
            name: host.name,
            groupName: "Docker 宿主机",
            routeMode: route,
            lanHost: host.lanHost,
            tailscaleHost: host.tailscaleHost,
            port: host.mode == .sshSocket ? host.port : 22,
            username: host.sshUser.isEmpty ? "root" : host.sshUser,
            authMode: auth,
            secrets: ShellHostSecrets(
                password: dockerSecrets.sshPassword,
                inlinePrivateKey: dockerSecrets.sshPrivateKey,
                inlinePassphrase: dockerSecrets.sshPassphrase
            )
        )
        WorkspaceManager.shared.switchTo(.shellPilot)
        if openSFTP {
            ShellPilotStore.shared.openSFTP(for: shellHost)
        } else {
            ShellPilotStore.shared.openTerminal(for: shellHost, forceNewTab: false)
        }
    }

    // MARK: - Docker Daemon Service Control Card

    private var daemonControlCard: some View {
        let svcStatus = metrics?.serviceStatus ?? (store.status.connected ? "active" : "unknown")
        let badge = serviceStatusBadge(svcStatus)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Docker 服务控制")
                            .font(.subheadline.bold())
                        HStack(spacing: 4) {
                            Circle()
                                .fill(badge.color)
                                .frame(width: 6, height: 6)
                            Text(badge.label)
                                .font(.caption2.bold())
                                .foregroundStyle(badge.color)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(badge.color.opacity(0.14), in: Capsule())
                    }
                    Text(
                        isSSHMode
                        ? "通过 SSH 管理宿主机 systemd / Docker 服务进程"
                        : "当前为 Remote API 模式，服务启停与重载需切换至 SSH 隧道模式"
                    )
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                }
                Spacer()
                if store.isDaemonBusy {
                    ProgressView().controlSize(.small)
                }
            }

            if isSSHMode {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    daemonButton(title: "启动 (start)", icon: "play.fill", tint: .green) {
                        pendingAction = "start"
                    }
                    daemonButton(title: "停止 (stop)", icon: "stop.fill", tint: .red) {
                        pendingAction = "stop"
                    }
                    daemonButton(title: "重启 (restart)", icon: "power.circle", tint: .orange) {
                        pendingAction = "restart"
                    }
                    daemonButton(title: "重载 (daemon-reload)", icon: "arrow.triangle.2.circlepath", tint: .cyan) {
                        pendingAction = "reload"
                    }
                }
            }
        }
        .pveCard()
    }

    private func daemonButton(title: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption.weight(.bold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(store.isDaemonBusy)
    }

    // MARK: - Live Host OS Telemetry Card

    private func hostTelemetryCard(_ m: DockerHostMetrics) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("宿主服务器实时监控", systemImage: "waveform.path.ecg")
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.cyan)
                Spacer()
                Text("每 5 秒刷新")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            // CPU
            progressRow(
                title: "CPU 使用率（\(max(1, m.cpuCores)) 核）",
                valueText: String(format: "%.1f%%", m.cpuPercent),
                ratio: min(max(m.cpuPercent / 100.0, 0), 1),
                tint: m.cpuPercent > 85 ? .red : .cyan
            )

            // Memory
            let memUsedStr = formatBytes(m.memUsedBytes)
            let memTotalStr = formatBytes(m.memTotalBytes)
            progressRow(
                title: "内存占用",
                valueText: "\(memUsedStr) / \(memTotalStr) (\(String(format: "%.1f%%", m.memPercent)))",
                ratio: min(max(m.memPercent / 100.0, 0), 1),
                tint: m.memPercent > 85 ? .orange : .green
            )

            // Root Disk
            if m.diskTotalBytes > 0 {
                progressRow(
                    title: "根分区磁盘 (/)",
                    valueText: "\(formatBytes(m.diskUsedBytes)) / \(formatBytes(m.diskTotalBytes)) (\(String(format: "%.1f%%", m.diskPercent)))",
                    ratio: min(max(m.diskPercent / 100.0, 0), 1),
                    tint: m.diskPercent > 85 ? .red : .blue
                )
            }

            // Docker Data Disk (if separate mount or distinct stats)
            if m.dockerDiskTotal > 0 && (m.dockerDiskTotal != m.diskTotalBytes || m.dockerDiskUsed != m.diskUsedBytes) {
                progressRow(
                    title: "Docker 数据盘 (/var/lib/docker)",
                    valueText: "\(formatBytes(m.dockerDiskUsed)) / \(formatBytes(m.dockerDiskTotal)) (\(String(format: "%.1f%%", m.dockerDiskPct)))",
                    ratio: min(max(m.dockerDiskPct / 100.0, 0), 1),
                    tint: m.dockerDiskPct > 85 ? .red : .indigo
                )
            }

            Divider()

            HStack(spacing: 10) {
                loadPill(label: "Load 1m", value: String(format: "%.2f", m.load1))
                loadPill(label: "Load 5m", value: String(format: "%.2f", m.load5))
                loadPill(label: "Load 15m", value: String(format: "%.2f", m.load15))
            }
        }
        .pveCard()
    }

    private func progressRow(title: String, valueText: String, ratio: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                Spacer()
                Text(valueText)
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(Color.primary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(AppTheme.cardElevated)
                    Capsule()
                        .fill(tint)
                        .frame(width: max(4, geo.size.width * ratio))
                }
            }
            .frame(height: 6)
        }
    }

    private func loadPill(label: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.secondary)
            Text(value)
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(Color.primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Host System Details Card

    private func systemDetailsCard(_ m: DockerHostMetrics) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("宿主机系统信息")
                .font(.subheadline.bold())
                .foregroundStyle(Color.secondary)
            kvRow("主机名", m.hostname.isEmpty ? "-" : m.hostname)
            Divider()
            kvRow("操作系统", m.osName.isEmpty ? "-" : m.osName)
            Divider()
            kvRow("内核版本", m.kernel.isEmpty ? "-" : "\(m.kernel) (\(m.arch))")
            Divider()
            kvRow("连续运行时长", formatUptime(m.uptimeSeconds))
            if !m.ipAddresses.isEmpty {
                Divider()
                kvRow("宿主机 IP", m.ipAddresses)
            }
            Divider()
            kvRow("当前路由", store.status.routeBadgeLabel)
        }
        .pveCard()
    }

    private func dockerEngineInfoCard(_ info: DockerHostInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Docker Engine 信息")
                .font(.subheadline.bold())
                .foregroundStyle(Color.secondary)
            kvRow("Engine 版本", info.serverVersion.isEmpty ? "-" : info.serverVersion)
            if !info.apiVersion.isEmpty {
                Divider()
                kvRow("API 版本", info.apiVersion)
            }
            Divider()
            kvRow("容器统计", "运行 \(info.containersRunning) · 停止 \(info.containersStopped) · 总计 \(info.containersTotal)")
            Divider()
            kvRow("本地镜像", "\(info.imagesCount) 个")
            if !info.storageDriver.isEmpty {
                Divider()
                kvRow("存储驱动", info.storageDriver)
            }
            if let socket = store.activeHost?.socketPath, isSSHMode {
                Divider()
                kvRow("Socket 路径", socket)
            }
        }
        .pveCard()
    }

    private func unsupportedNoticeCard(_ msg: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(Color.cyan)
            Text(msg)
                .font(.caption)
                .foregroundStyle(Color.secondary)
            Spacer()
        }
        .pveCard()
    }

    private func kvRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(key)
                .font(.caption)
                .foregroundStyle(Color.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospaced())
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    // MARK: - Helpers

    private func serviceStatusBadge(_ raw: String) -> (label: String, color: Color) {
        switch raw.lowercased() {
        case "active": return ("运行中 (active)", .green)
        case "activating": return ("启动中", .yellow)
        case "inactive", "dead": return ("已停止 (inactive)", .secondary)
        case "failed": return ("异常 (failed)", .red)
        default: return (store.status.connected ? "运行中" : "未知", store.status.connected ? .green : .secondary)
        }
    }

    private func confirmTitle(for action: String) -> String {
        switch action {
        case "start": return "确认启动 Docker 服务？"
        case "stop": return "确认停止 Docker 服务？"
        case "restart": return "确认重启 Docker 服务？"
        case "reload": return "确认执行 systemctl daemon-reload？"
        default: return "确认执行操作？"
        }
    }

    private func confirmButtonLabel(for action: String) -> String {
        switch action {
        case "start": return "启动服务 (start)"
        case "stop": return "停止服务 (stop)"
        case "restart": return "重启服务 (restart)"
        case "reload": return "执行 daemon-reload"
        default: return "确认"
        }
    }

    private func confirmMessage(for action: String) -> String {
        switch action {
        case "start": return "将执行 systemctl start docker 启动宿主机 Docker 引擎。"
        case "stop": return "将执行 systemctl stop docker，宿主机上所有运行中的容器都会停止运行！"
        case "restart": return "将执行 systemctl restart docker，运行中的容器会短暂中断并按重启策略恢复。"
        case "reload": return "将执行 systemctl daemon-reload 重载 systemd 单元配置（不会中断运行中的容器）。"
        default: return ""
        }
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }

    private func formatUptime(_ seconds: Int64) -> String {
        guard seconds > 0 else { return "-" }
        let days = seconds / 86400
        let hours = (seconds % 86400) / 3600
        let mins = (seconds % 3600) / 60
        if days > 0 {
            return "\(days) 天 \(hours) 小时 \(mins) 分钟"
        } else if hours > 0 {
            return "\(hours) 小时 \(mins) 分钟"
        }
        return "\(mins) 分钟"
    }

    private func reloadMetrics(showSpinner: Bool) async {
        if showSpinner { isLoading = true }
        defer { if showSpinner { isLoading = false } }
        do {
            let m = try await store.fetchHostMetrics()
            metrics = m
            metricsError = nil
        } catch {
            if DockerPilotStore.isCancellationError(error) { return }
            metricsError = error.localizedDescription
        }
    }
}
