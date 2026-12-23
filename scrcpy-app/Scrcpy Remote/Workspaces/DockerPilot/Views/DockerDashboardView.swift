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

    @State private var editingComposeProject: DockerComposeProjectSummary? = nil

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
                            NavigationLink {
                                DockerHostDetailView()
                            } label: {
                                heroHostCard(info)
                            }
                            .buttonStyle(.plain)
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
                        } else if store.activeHost?.mode == .sshSocket {
                            NavigationLink {
                                DockerHostDetailView()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "server.rack")
                                        .font(.title3)
                                        .foregroundStyle(Color.cyan)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("进入宿主机管理与服务控制")
                                            .font(.subheadline.bold())
                                            .foregroundStyle(Color.primary)
                                        Text("查看宿主机监控，或执行 Docker start / restart / daemon-reload")
                                            .font(.caption2)
                                            .foregroundStyle(Color.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.secondary)
                                }
                                .pveCard()
                            }
                            .buttonStyle(.plain)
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
                        ZStack {
                            Image(systemName: "arrow.clockwise")
                                .opacity(store.isLoadingOverview ? 0 : 1)
                            ProgressView()
                                .controlSize(.small)
                                .opacity(store.isLoadingOverview ? 1 : 0)
                        }
                    }
                    .disabled(store.isLoadingOverview)
                }
            }
            .refreshable {
                await store.refreshOverview()
            }
            .sheet(item: $editingComposeProject) { proj in
                DockerComposeEditorView(project: proj)
                    .environmentObject(store)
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
                HStack(spacing: 4) {
                    Text("宿主机管理")
                        .font(.caption2.weight(.semibold))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(Color.white.opacity(0.88))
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
                        || (store.busyComposeKey?.hasPrefix("\(stack.projectName)/") == true)
                    let stackServices = resolvedServices(for: stack)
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
                                    if !stack.composeFile.isEmpty {
                                        Button {
                                            editingComposeProject = stack
                                        } label: { Label("编辑 Compose 文件", systemImage: "pencil.and.outline") }
                                        Divider()
                                    }
                                    Button {
                                        Task { await store.runComposeAction(project: stack, action: "up") }
                                    } label: { Label("整栈启动 (up -d)", systemImage: "play.fill") }
                                    Button {
                                        Task { await store.runComposeAction(project: stack, action: "pull_up") }
                                    } label: { Label("拉取并更新 (pull + up -d)", systemImage: "arrow.down.circle.fill") }
                                    Button {
                                        Task { await store.runComposeAction(project: stack, action: "pull") }
                                    } label: { Label("仅拉取镜像 (pull)", systemImage: "arrow.down.circle") }
                                    Button {
                                        Task { await store.runComposeAction(project: stack, action: "restart") }
                                    } label: { Label("重启整栈 (restart)", systemImage: "arrow.clockwise") }

                                    if !stackServices.isEmpty {
                                        Divider()
                                        Menu {
                                            ForEach(stackServices) { svc in
                                                Button {
                                                    Task {
                                                        await store.runComposeAction(
                                                            project: stack,
                                                            action: "up",
                                                            service: svc.serviceName
                                                        )
                                                    }
                                                } label: {
                                                    Label(
                                                        composeServiceMenuLabel(svc),
                                                        systemImage: svc.isRunning ? "checkmark.circle.fill" : (svc.isNotCreated ? "plus.circle" : "play.circle")
                                                    )
                                                }
                                            }
                                        } label: {
                                            Label("单实例启动 (up -d)", systemImage: "play.square")
                                        }

                                        Menu {
                                            ForEach(stackServices) { svc in
                                                Button {
                                                    Task {
                                                        await store.runComposeAction(
                                                            project: stack,
                                                            action: "pull_up",
                                                            service: svc.serviceName
                                                        )
                                                    }
                                                } label: {
                                                    Label(
                                                        composeServiceMenuLabel(svc),
                                                        systemImage: "arrow.down.circle"
                                                    )
                                                }
                                            }
                                        } label: {
                                            Label("单实例拉取更新 (pull + up -d)", systemImage: "arrow.down.square")
                                        }

                                        Menu {
                                            ForEach(stackServices) { svc in
                                                Button {
                                                    Task {
                                                        await store.runComposeAction(
                                                            project: stack,
                                                            action: "restart",
                                                            service: svc.serviceName
                                                        )
                                                    }
                                                } label: {
                                                    Label(
                                                        composeServiceMenuLabel(svc),
                                                        systemImage: "arrow.clockwise.circle"
                                                    )
                                                }
                                            }
                                        } label: {
                                            Label("单实例重启 (restart)", systemImage: "arrow.clockwise.square")
                                        }
                                    }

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

    private func resolvedServices(for stack: DockerComposeProjectSummary) -> [DockerComposeServiceSummary] {
        var result = stack.services.filter { !$0.serviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var seen = Set(result.map { $0.serviceName.lowercased() })
        for c in store.containers where c.composeProject.caseInsensitiveCompare(stack.projectName) == .orderedSame {
            let svcName = c.composeService.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !svcName.isEmpty, !seen.contains(svcName.lowercased()) else { continue }
            seen.insert(svcName.lowercased())
            result.append(
                DockerComposeServiceSummary(
                    serviceName: svcName,
                    image: c.image,
                    containerName: c.name,
                    containerId: c.id,
                    state: c.state,
                    status: c.status,
                    health: c.health
                )
            )
        }
        return result.sorted { $0.serviceName.localizedCaseInsensitiveCompare($1.serviceName) == .orderedAscending }
    }

    private func composeServiceMenuLabel(_ svc: DockerComposeServiceSummary) -> String {
        let stateText: String
        if svc.isRunning {
            stateText = "运行中"
        } else if svc.isNotCreated {
            stateText = "未创建"
        } else {
            stateText = "已停止"
        }
        let cname = svc.containerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cname.isEmpty && cname.caseInsensitiveCompare(svc.serviceName) != .orderedSame {
            return "\(svc.serviceName) (\(cname)) · \(stateText)"
        }
        return "\(svc.serviceName) · \(stateText)"
    }
}
