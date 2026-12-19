//
//  DockerContainerDetailView.swift
//  OmniDesk
//
//  Live container stats monitor, lifecycle controls, logs/exec launchers,
//  and full inspect details (ports, mounts, networks, masked env vars, health log).
//

import SwiftUI

struct DockerContainerDetailView: View {
    @EnvironmentObject var store: DockerPilotStore
    @Environment(\.dismiss) private var dismiss

    let container: DockerContainerSummary

    @State private var detail: DockerContainerDetail? = nil
    @State private var stats: DockerContainerStats? = nil
    @State private var isLoading: Bool = true
    @State private var detailError: String? = nil
    @State private var revealSecrets: Bool = false
    @State private var showExecSheet: Bool = false
    @State private var showDeleteConfirm: Bool = false
    @State private var isActing: Bool = false

    private var currentState: String {
        detail?.state ?? container.state
    }

    private var isRunning: Bool {
        detail?.running ?? container.isRunning
    }

    private var isPaused: Bool {
        detail?.paused ?? container.isPaused
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                headerAndActionsCard

                if isRunning {
                    liveStatsCard
                }

                if let err = detailError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Color.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .pveCard()
                }

                if let d = detail {
                    basicInfoCard(d)

                    if !d.ports.isEmpty {
                        portsCard(d.ports)
                    }
                    if !d.mounts.isEmpty {
                        mountsCard(d.mounts)
                    }
                    if !d.networks.isEmpty {
                        networksCard(d.networks)
                    }
                    if !d.env.isEmpty {
                        envCard(d.env)
                    }
                    if !d.healthLog.isEmpty {
                        healthLogCard(d.healthLog)
                    }
                } else if isLoading {
                    ProgressView("正在读取容器详情…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                        .pveCard()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle(container.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await reloadAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task {
            await reloadAll()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { break }
                if isRunning {
                    if let fresh = try? await store.fetchContainerStats(id: container.id) {
                        stats = fresh
                    }
                }
            }
        }
        .sheet(isPresented: $showExecSheet) {
            NavigationStack {
                DockerExecTerminalView(container: container)
            }
        }
        .confirmationDialog("永久删除容器 \(container.name)？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("强制删除", role: .destructive) {
                Task {
                    await store.performContainerAction(id: container.id, action: "remove", force: true)
                    dismiss()
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Header & Controls

    private var headerAndActionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(container.name)
                            .font(.headline)
                        DockerContainerStateBadge(state: currentState, health: detail?.healthStatus ?? container.health)
                    }
                    Text(detail?.image ?? container.image)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.secondary)
                    Text("ID: \(container.shortId)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                if isActing {
                    ProgressView().controlSize(.small)
                }
            }

            // Lifecycle actions
            HStack(spacing: 8) {
                if isRunning {
                    actionButton("重启", icon: "arrow.clockwise", tint: .cyan) { await runAction("restart") }
                    actionButton("停止", icon: "stop.fill", tint: .orange) { await runAction("stop") }
                    actionButton("暂停", icon: "pause.fill", tint: .secondary) { await runAction("pause") }
                } else if isPaused {
                    actionButton("恢复", icon: "play.fill", tint: .green) { await runAction("unpause") }
                    actionButton("停止", icon: "stop.fill", tint: .orange) { await runAction("stop") }
                } else {
                    actionButton("启动", icon: "play.fill", tint: .green) { await runAction("start") }
                }
                actionButton("删除", icon: "trash", tint: .red) {
                    showDeleteConfirm = true
                }
            }

            Divider()

            // Logs & Exec Terminal Launchers
            HStack(spacing: 10) {
                NavigationLink {
                    DockerContainerLogsView(container: container, isModal: false)
                } label: {
                    Label("实时日志", systemImage: "doc.text.magnifyingglass")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)

                Button {
                    showExecSheet = true
                } label: {
                    Label("交互终端", systemImage: "terminal.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .disabled(!isRunning)
            }
        }
        .pveCard()
    }

    private func actionButton(_ title: String, icon: String, tint: Color, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption.weight(.bold))
                Text(title)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isActing)
    }

    // MARK: - Live Resource Stats

    private var liveStatsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("实时资源监控", systemImage: "waveform.path.ecg")
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.cyan)
                Spacer()
                Text("每 3 秒自动更新")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            if let s = stats {
                VStack(alignment: .leading, spacing: 8) {
                    // CPU bar
                    metricProgressRow(
                        title: "CPU 使用率 (\(s.onlineCpus) 核)",
                        valueText: String(format: "%.1f%%", s.cpuPercent),
                        ratio: min(max(s.cpuPercent / (Double(max(1, s.onlineCpus)) * 100.0), 0), 1),
                        tint: s.cpuPercent > 80 ? .red : .cyan
                    )

                    // Memory bar
                    let usedStr = ByteCountFormatter.string(fromByteCount: Int64(s.memoryUsage), countStyle: .memory)
                    let limitStr = ByteCountFormatter.string(fromByteCount: Int64(s.memoryLimit), countStyle: .memory)
                    metricProgressRow(
                        title: "内存占用",
                        valueText: "\(usedStr) / \(limitStr) (\(String(format: "%.1f%%", s.memoryPercent)))",
                        ratio: min(max(s.memoryPercent / 100.0, 0), 1),
                        tint: s.memoryPercent > 85 ? .orange : .green
                    )
                }

                Divider()

                HStack(spacing: 10) {
                    ioMiniBox(
                        title: "网络入/出",
                        value: "\(formatCompactBytes(s.networkRxBytes)) / \(formatCompactBytes(s.networkTxBytes))",
                        icon: "arrow.up.arrow.down"
                    )
                    ioMiniBox(
                        title: "磁盘读/写",
                        value: "\(formatCompactBytes(s.blockReadBytes)) / \(formatCompactBytes(s.blockWriteBytes))",
                        icon: "internaldrive"
                    )
                    ioMiniBox(
                        title: "进程数",
                        value: "\(s.pids) PIDs",
                        icon: "cpu"
                    )
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在采样 CPU / 内存指标…")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
        }
        .pveCard()
    }

    private func metricProgressRow(title: String, valueText: String, ratio: Double, tint: Color) -> some View {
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

    private func ioMiniBox(title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.secondary)
            Text(value)
                .font(.caption2.bold().monospacedDigit())
                .foregroundStyle(Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Inspect Cards

    private func basicInfoCard(_ d: DockerContainerDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("运行配置")
                .font(.subheadline.bold())
                .foregroundStyle(Color.secondary)
            kvRow("重启策略", d.restartPolicy.isEmpty ? "no" : d.restartPolicy)
            Divider()
            kvRow("重启次数", "\(d.restartCount)")
            Divider()
            kvRow("启动时间", d.startedAt.isEmpty ? "-" : String(d.startedAt.prefix(19)).replacingOccurrences(of: "T", with: " "))
            if !d.cmd.isEmpty {
                Divider()
                kvRow("启动命令", d.cmd.joined(separator: " "))
            }
            if !d.workingDir.isEmpty {
                Divider()
                kvRow("工作目录", d.workingDir)
            }
        }
        .pveCard()
    }

    private func portsCard(_ ports: [DockerPortMapping]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("端口映射 (\(ports.count))")
                .font(.subheadline.bold())
                .foregroundStyle(Color.secondary)
            ForEach(Array(ports.enumerated()), id: \.offset) { idx, p in
                if idx > 0 { Divider() }
                HStack {
                    Text(p.publicPort > 0 ? "\(p.ip.isEmpty ? "0.0.0.0" : p.ip):\(p.publicPort)" : "仅内部暴露")
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.primary)
                    Spacer()
                    Text("→ \(p.privatePort)/\(p.type)")
                        .font(.caption.bold().monospaced())
                        .foregroundStyle(Color.cyan)
                }
            }
        }
        .pveCard()
    }

    private func mountsCard(_ mounts: [DockerContainerMount]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("存储挂载 (\(mounts.count))")
                .font(.subheadline.bold())
                .foregroundStyle(Color.secondary)
            ForEach(Array(mounts.enumerated()), id: \.offset) { idx, m in
                if idx > 0 { Divider() }
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(m.type.uppercased())
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.cyan)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Color.cyan.opacity(0.14), in: Capsule())
                        Text(m.rw ? "读写 (RW)" : "只读 (RO)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(m.rw ? Color.green : Color.orange)
                        Spacer()
                    }
                    Text(m.destination)
                        .font(.caption.weight(.semibold).monospaced())
                        .foregroundStyle(Color.primary)
                    Text("源: \(m.source.isEmpty ? m.name : m.source)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(2)
                }
            }
        }
        .pveCard()
    }

    private func networksCard(_ nets: [DockerContainerNetworkEndpoint]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("网络 (\(nets.count))")
                .font(.subheadline.bold())
                .foregroundStyle(Color.secondary)
            ForEach(Array(nets.enumerated()), id: \.offset) { idx, n in
                if idx > 0 { Divider() }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(n.name)
                            .font(.caption.bold())
                        if !n.gateway.isEmpty {
                            Text("GW: \(n.gateway)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    Spacer()
                    Text(n.ipAddress.isEmpty ? "-" : n.ipAddress)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.cyan)
                }
            }
        }
        .pveCard()
    }

    private func envCard(_ envs: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("环境变量 (\(envs.count))")
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button(revealSecrets ? "隐藏敏感值" : "显示敏感值") {
                    revealSecrets.toggle()
                }
                .font(.caption2.weight(.semibold))
            }
            ForEach(Array(envs.enumerated()), id: \.offset) { idx, line in
                if idx > 0 { Divider() }
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = parts.first.map(String.init) ?? line
                let val = parts.count > 1 ? String(parts[1]) : ""
                let sensitive = isSensitiveEnvKey(key)
                HStack(alignment: .top, spacing: 8) {
                    Text(key)
                        .font(.caption2.weight(.semibold).monospaced())
                        .foregroundStyle(Color.primary)
                    Spacer()
                    Text((sensitive && !revealSecrets) ? "••••••••" : val)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }
        }
        .pveCard()
    }

    private func healthLogCard(_ logs: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("健康检查记录")
                .font(.subheadline.bold())
                .foregroundStyle(Color.secondary)
            ForEach(Array(logs.suffix(5).reversed().enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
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

    private func isSensitiveEnvKey(_ key: String) -> Bool {
        let up = key.uppercased()
        return up.contains("PASS") || up.contains("SECRET") || up.contains("TOKEN") || up.contains("KEY") || up.contains("PWD")
    }

    private func formatCompactBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }

    private func runAction(_ action: String) async {
        isActing = true
        await store.performContainerAction(id: container.id, action: action)
        await reloadAll()
        isActing = false
    }

    private func reloadAll() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let d = try await store.inspectContainer(id: container.id)
            detail = d
            detailError = nil
            if d.running {
                stats = try? await store.fetchContainerStats(id: container.id)
            } else {
                stats = nil
            }
        } catch {
            detailError = error.localizedDescription
        }
    }
}
