//
//  DockerDashboardView.swift
//  OmniDesk
//
//  Tab 1: Host overview, route diagnostics, Compose stack summary, and health alerts.
//

import SwiftUI

struct DockerDashboardView: View {
    @EnvironmentObject var store: DockerPilotStore
    @Binding var selectedTab: Int
    @Binding var showAddHostSheet: Bool

    @State private var pendingDaemonAction: String? = nil

    private var problematicContainers: [DockerContainerSummary] {
        store.containers.filter(\.isProblematic)
    }

    private var composeStacks: [DockerComposeProjectSummary] {
        store.composeProjects
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 14) {
                    TailscaleStatusBanner()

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

                    if store.hosts.isEmpty {
                        DockerEmptyHostCard { showAddHostSheet = true }
                    } else {
                        if let err = store.errorMessage, !err.isEmpty {
                            errorBanner(err)
                        }

                        if let info = store.hostInfo {
                            heroHostCard(info)
                            quickStatsGrid(info)
                        } else if store.isLoadingOverview || store.isApplyingHost {
                            VStack(spacing: 12) {
                                ProgressView()
                                Text("正在连接 Docker 宿主机…")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 44)
                            .pveCard()
                        }

                        if !problematicContainers.isEmpty {
                            alertsCard
                        }

                        if store.hostInfo != nil || !composeStacks.isEmpty {
                            composeStacksCard
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 26)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("Docker 总览")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    WorkspaceSwitcherButton(compact: true)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    DockerHostPickerButton { showAddHostSheet = true }
                    Button {
                        Task { await store.refreshOverview() }
                    } label: {
                        if store.isLoadingOverview {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
            }
            .refreshable {
                await store.refreshOverview()
            }
            .confirmationDialog(
                pendingDaemonAction == "restart" ? "确认重启 Docker 服务？" : "确认重载 Docker 配置？",
                isPresented: Binding(
                    get: { pendingDaemonAction != nil },
                    set: { if !$0 { pendingDaemonAction = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let action = pendingDaemonAction {
                    Button(
                        action == "restart" ? "重启 Docker 服务 (restart)" : "重载配置 (reload)",
                        role: action == "restart" ? .destructive : nil
                    ) {
                        Task {
                            pendingDaemonAction = nil
                            await store.runDaemonAction(action)
                        }
                    }
                }
                Button("取消", role: .cancel) { pendingDaemonAction = nil }
            } message: {
                if pendingDaemonAction == "restart" {
                    Text("将执行 systemctl restart docker，宿主机上所有运行中的容器会短暂中断并按重启策略恢复。")
                } else {
                    Text("将执行 systemctl reload docker（热重载 daemon.json 配置，通常不会中断运行中的容器）。")
                }
            }
        }
    }

    private func errorBanner(_ err: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("宿主机连接异常", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.bold())
                .foregroundStyle(Color.red)
            Text(err)
                .font(.caption)
                .foregroundStyle(Color.secondary)
            HStack(spacing: 10) {
                Button("重新连接") {
                    Task { await store.connectActiveHost() }
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)

                Button("查看诊断日志") {
                    WorkspaceManager.shared.openUnifiedLogs()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pveCard()
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.red.opacity(0.35), lineWidth: 1)
        )
    }

    private func heroHostCard(_ info: DockerHostInfo) -> some View {
        let hostTitle = store.activeHost?.name ?? info.name
        let running = info.containersRunning
        let total = info.containersTotal
        let memText = ByteCountFormatter.string(fromByteCount: info.memTotal, countStyle: .memory)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("DOCKER ENGINE · \(store.activeHost?.mode.shortLabel.uppercased() ?? "HOST")")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .tracking(0.8)
                    Text(hostTitle)
                        .font(.title3.bold())
                        .foregroundStyle(Color.white)
                    Text("Engine \(info.serverVersion) · \(info.operatingSystem)")
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.82))
                        .lineLimit(1)
                }
                Spacer()
                Text(store.status.routeBadgeLabel)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.18), in: Capsule())
            }

            HStack(spacing: 12) {
                heroMetric(label: "运行容器", value: "\(running)/\(total)")
                heroMetric(label: "宿主机 CPU", value: "\(info.ncpu) 核")
                heroMetric(label: "总内存", value: memText)
                heroMetric(label: "镜像", value: "\(info.imagesCount)")
            }

            HStack(spacing: 8) {
                Text("\(info.architecture) · Kernel \(info.kernelVersion)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
                Spacer()
                if !info.storageDriver.isEmpty {
                    Text(info.storageDriver)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.white.opacity(0.72))
                }
            }

            if store.activeHost?.mode == .sshSocket {
                HStack(spacing: 8) {
                    Button {
                        pendingDaemonAction = "reload"
                    } label: {
                        HStack(spacing: 5) {
                            if store.isDaemonBusy {
                                ProgressView().controlSize(.mini).tint(.white)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text("Reload 服务")
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isDaemonBusy)

                    Button {
                        pendingDaemonAction = "restart"
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "power.circle")
                            Text("Restart 服务")
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.orange.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isDaemonBusy)
                }
            }
        }
        .padding(18)
        .background(
            LinearGradient(
                colors: [Color(red: 0.04, green: 0.34, blue: 0.56), Color(red: 0.05, green: 0.50, blue: 0.64)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 22, style: .continuous)
        )
        .shadow(color: Color.cyan.opacity(0.22), radius: 14, y: 6)
    }

    private func heroMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.subheadline.bold().monospacedDigit())
                .foregroundStyle(Color.white)
                .lineLimit(1)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(Color.white.opacity(0.76))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func quickStatsGrid(_ info: DockerHostInfo) -> some View {
        HStack(spacing: 10) {
            statMiniCard(title: "运行中", count: info.containersRunning, color: .green, icon: "play.circle.fill")
            statMiniCard(title: "已停止", count: info.containersStopped, color: .secondary, icon: "stop.circle.fill")
            statMiniCard(title: "已暂停", count: info.containersPaused, color: .orange, icon: "pause.circle.fill")
            statMiniCard(title: "异常", count: problematicContainers.count, color: .red, icon: "exclamationmark.octagon.fill")
        }
    }

    private func statMiniCard(title: String, count: Int, color: Color, icon: String) -> some View {
        Button {
            store.composeFilter = .all
            selectedTab = 1
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.subheadline)
                    .foregroundStyle(color)
                Text("\(count)")
                    .font(.headline.bold().monospacedDigit())
                    .foregroundStyle(Color.primary)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AppTheme.border, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var alertsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("异常容器告警 (\(problematicContainers.count))", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.red)
                Spacer()
            }
            ForEach(Array(problematicContainers.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 { Divider() }
                NavigationLink {
                    DockerContainerDetailView(container: item)
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.primary)
                            Text(item.status)
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        DockerContainerStateBadge(state: item.state, health: item.health)
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .pveCard()
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.red.opacity(0.3), lineWidth: 1)
        )
    }

    private var composeStacksCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Compose 项目栈 (\(composeStacks.count))")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button("全部容器") {
                    store.composeFilter = .all
                    selectedTab = 1
                }
                .font(.caption.weight(.semibold))
            }

            if composeStacks.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("暂未发现 Compose 项目栈")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    Text("在「宿主机」配置中填写 Compose 扫描目录（如 /opt/docker）即可显示全部已启动与未启动项目。")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                .padding(.vertical, 6)
            } else {
                ForEach(Array(composeStacks.enumerated()), id: \.element.id) { idx, stack in
                    if idx > 0 { Divider() }
                    let allRunning = stack.runningCount == stack.totalCount && stack.totalCount > 0
                    let isBusy = store.busyComposeKey == stack.projectName
                    HStack(spacing: 10) {
                        Button {
                            store.composeFilter = .project(stack.projectName)
                            selectedTab = 1
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "square.stack.3d.down.right.fill")
                                    .foregroundStyle(allRunning ? Color.cyan : (stack.missingCount > 0 ? Color.secondary : Color.orange))
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(stack.projectName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Color.primary)
                                        if stack.missingCount > 0 {
                                            Text("\(stack.missingCount) 未创建")
                                                .font(.system(size: 9.5, weight: .bold))
                                                .foregroundStyle(Color.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(Color.secondary.opacity(0.15), in: Capsule())
                                        }
                                    }
                                    if !stack.workingDir.isEmpty {
                                        Text(stack.workingDir)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(Color.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                                Text("\(stack.runningCount)/\(stack.totalCount)")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(allRunning ? Color.green : Color.orange)
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(Color.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if stack.canControl {
                            if isBusy {
                                ProgressView().controlSize(.small)
                            } else {
                                Menu {
                                    Button {
                                        Task { await store.runComposeAction(project: stack, action: "up") }
                                    } label: { Label("整栈启动 (up -d)", systemImage: "play.fill") }
                                    Button {
                                        Task { await store.runComposeAction(project: stack, action: "pull") }
                                    } label: { Label("拉取更新 (pull)", systemImage: "arrow.down.circle") }
                                    Button {
                                        Task { await store.runComposeAction(project: stack, action: "restart") }
                                    } label: { Label("重启整栈 (restart)", systemImage: "arrow.clockwise") }
                                    Divider()
                                    Button(role: .destructive) {
                                        Task { await store.runComposeAction(project: stack, action: "down") }
                                    } label: { Label("停止并清理 (down)", systemImage: "stop.circle") }
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.body)
                                        .foregroundStyle(Color.cyan)
                                        .padding(.leading, 2)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .pveCard()
    }
}
