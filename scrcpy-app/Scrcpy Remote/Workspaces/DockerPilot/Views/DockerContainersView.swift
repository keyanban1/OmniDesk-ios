//
//  DockerContainersView.swift
//  OmniDesk
//
//  Tab 2: Searchable container list with status filters, Compose grouping
//  (including unstarted/down Compose services discovered via SSH),
//  create-container launcher, and quick lifecycle/logs/exec actions.
//

import SwiftUI

struct DockerContainersView: View {
    @EnvironmentObject var store: DockerPilotStore
    @Binding var showAddHostSheet: Bool

    private enum StatusFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case running = "运行中"
        case stopped = "已停止"
        case issue = "异常"
        var id: String { rawValue }
    }

    private struct ComposeGroupBlock: Identifiable {
        var id: String { title }
        let title: String
        let project: DockerComposeProjectSummary?
        let containers: [DockerContainerSummary]
        let unstartedServices: [DockerComposeServiceSummary]
    }

    @State private var searchText: String = ""
    @State private var filter: StatusFilter = .all
    @State private var groupByCompose: Bool = true
    @State private var containerToDelete: DockerContainerSummary? = nil
    @State private var logsSheetContainer: DockerContainerSummary? = nil
    @State private var execSheetContainer: DockerContainerSummary? = nil
    @State private var showCreateSheet: Bool = false
    @State private var editingComposeProject: DockerComposeProjectSummary? = nil

    private var allComposeProjectNames: [String] {
        var names = Set<String>()
        for p in store.composeProjects where !p.projectName.isEmpty {
            names.insert(p.projectName)
        }
        for c in store.containers where !c.composeProject.isEmpty {
            names.insert(c.composeProject)
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private var filteredContainers: [DockerContainerSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.containers.filter { c in
            // Compose scope filter
            switch store.composeFilter {
            case .all:
                break
            case .composeOnly:
                if c.composeProject.isEmpty { return false }
            case .excludeCompose:
                if !c.composeProject.isEmpty { return false }
            case .project(let targetName):
                if c.composeProject.lowercased() != targetName.lowercased() { return false }
            }

            // Status filter
            switch filter {
            case .all: break
            case .running: if !c.isRunning { return false }
            case .stopped: if c.isRunning { return false }
            case .issue: if !c.isProblematic { return false }
            }
            if !q.isEmpty {
                let matchName = c.name.lowercased().contains(q)
                let matchImage = c.image.lowercased().contains(q)
                let matchProject = c.composeProject.lowercased().contains(q)
                let matchPort = c.ports.contains { "\($0.publicPort)".contains(q) || "\($0.privatePort)".contains(q) }
                return matchName || matchImage || matchProject || matchPort
            }
            return true
        }
    }

    private var groupedBlocks: [ComposeGroupBlock] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let showMissingForFilter = (filter == .all || filter == .stopped)
            && store.composeFilter != .excludeCompose

        if !groupByCompose {
            // Even in flat list mode, when filtering a specific Compose project, show its unstarted services too.
            var extraMissing: [DockerComposeServiceSummary] = []
            var matchedProj: DockerComposeProjectSummary? = nil
            if case .project(let targetName) = store.composeFilter, showMissingForFilter {
                if let proj = store.composeProjects.first(where: { $0.projectName.lowercased() == targetName.lowercased() }) {
                    matchedProj = proj
                    extraMissing = proj.services.filter { svc in
                        guard svc.isNotCreated else { return false }
                        if q.isEmpty { return true }
                        return svc.serviceName.lowercased().contains(q) || svc.image.lowercased().contains(q)
                    }
                }
            }
            if filteredContainers.isEmpty && extraMissing.isEmpty { return [] }
            return [
                ComposeGroupBlock(
                    title: store.composeFilter.displayLabel,
                    project: matchedProj,
                    containers: filteredContainers,
                    unstartedServices: extraMissing
                )
            ]
        }

        var projectsByLower: [String: DockerComposeProjectSummary] = [:]
        for p in store.composeProjects {
            projectsByLower[p.projectName.lowercased()] = p
        }

        var containersByProject: [String: [DockerContainerSummary]] = [:]
        var standalone: [DockerContainerSummary] = []

        for c in filteredContainers {
            if c.composeProject.isEmpty {
                standalone.append(c)
            } else {
                containersByProject[c.composeProject.lowercased(), default: []].append(c)
            }
        }

        var allProjectKeys = Set(containersByProject.keys)
        if showMissingForFilter {
            switch store.composeFilter {
            case .all, .composeOnly:
                for p in store.composeProjects {
                    allProjectKeys.insert(p.projectName.lowercased())
                }
            case .project(let targetName):
                let targetLower = targetName.lowercased()
                if projectsByLower[targetLower] != nil {
                    allProjectKeys.insert(targetLower)
                }
            case .excludeCompose:
                break
            }
        }

        var blocks: [ComposeGroupBlock] = []
        for key in allProjectKeys.sorted() {
            let proj = projectsByLower[key]
            let liveList = containersByProject[key] ?? []
            var missingList: [DockerComposeServiceSummary] = []
            if showMissingForFilter, let proj {
                missingList = proj.services.filter { svc in
                    guard svc.isNotCreated else { return false }
                    if q.isEmpty { return true }
                    return svc.serviceName.lowercased().contains(q)
                        || svc.image.lowercased().contains(q)
                        || proj.projectName.lowercased().contains(q)
                }
            }
            if liveList.isEmpty && missingList.isEmpty { continue }
            let displayName = proj?.projectName ?? liveList.first?.composeProject ?? key
            blocks.append(
                ComposeGroupBlock(
                    title: "Compose · \(displayName)",
                    project: proj,
                    containers: liveList,
                    unstartedServices: missingList
                )
            )
        }

        if !standalone.isEmpty {
            blocks.append(
                ComposeGroupBlock(
                    title: "独立容器",
                    project: nil,
                    containers: standalone,
                    unstartedServices: []
                )
            )
        }
        return blocks
    }

    private var totalVisibleItemsCount: Int {
        groupedBlocks.reduce(0) { $0 + $1.containers.count + $1.unstartedServices.count }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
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
                        filterHeaderCard

                        if let active = store.activeHost,
                           active.mode == .sshSocket,
                           active.composePaths.isEmpty,
                           groupByCompose {
                            HStack(spacing: 8) {
                                Image(systemName: "folder.badge.questionmark")
                                    .foregroundStyle(Color.cyan)
                                Text("提示：在「宿主机」配置中填写 Compose 扫描目录（如 /opt/docker）即可显示未启动/已 down 的服务。")
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if totalVisibleItemsCount == 0 {
                            VStack(spacing: 10) {
                                Image(systemName: "shippingbox")
                                    .font(.system(size: 34))
                                    .foregroundStyle(Color.secondary)
                                Text("暂无匹配的容器或服务")
                                    .font(.subheadline.bold())
                                Text("尝试切换筛选条件、点击右上角 + 创建新容器，或下拉刷新")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                            .pveCard()
                        } else {
                            ForEach(groupedBlocks) { block in
                                VStack(alignment: .leading, spacing: 8) {
                                    if groupByCompose {
                                        composeSectionHeader(block)
                                    }

                                    ForEach(block.containers) { container in
                                        containerCard(container)
                                    }

                                    if let proj = block.project {
                                        ForEach(block.unstartedServices) { svc in
                                            unstartedComposeServiceCard(project: proj, service: svc)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 26)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("容器")
            .searchable(text: $searchText, prompt: "搜索容器名、镜像、Compose 或端口")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    WorkspaceSwitcherButton(compact: true)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if store.activeHost != nil {
                        Button {
                            showCreateSheet = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("创建容器")
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            groupByCompose.toggle()
                        }
                    } label: {
                        Image(systemName: groupByCompose ? "square.grid.2x2.fill" : "list.bullet")
                    }
                    .accessibilityLabel("切换 Compose 分组视图")

                    DockerHostPickerButton { showAddHostSheet = true }
                }
            }
            .refreshable {
                await store.refreshOverview()
            }
            .sheet(isPresented: $showCreateSheet) {
                DockerCreateContainerView()
                    .environmentObject(store)
            }
            .sheet(item: $editingComposeProject) { proj in
                DockerComposeEditorView(project: proj)
                    .environmentObject(store)
            }
            .sheet(item: $logsSheetContainer) { c in
                NavigationStack {
                    DockerContainerLogsView(container: c, isModal: true)
                        .environmentObject(store)
                }
            }
            .sheet(item: $execSheetContainer) { c in
                NavigationStack {
                    DockerExecTerminalView(container: c)
                }
            }
            .confirmationDialog(
                "确认删除容器 \(containerToDelete?.name ?? "")？",
                isPresented: Binding(
                    get: { containerToDelete != nil },
                    set: { if !$0 { containerToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = containerToDelete {
                    Button("强制删除容器", role: .destructive) {
                        Task {
                            await store.performContainerAction(id: target.id, action: "remove", force: true)
                            containerToDelete = nil
                        }
                    }
                }
                Button("取消", role: .cancel) { containerToDelete = nil }
            } message: {
                Text("将停止并永久移除该容器（挂载的数据卷不会被删除）。")
            }
        }
    }

    private func composeSectionHeader(_ block: ComposeGroupBlock) -> some View {
        let total = block.containers.count + block.unstartedServices.count
        return HStack(spacing: 8) {
            Text(block.title)
                .font(.caption.weight(.bold))
                .foregroundStyle(Color.secondary)
            if !block.unstartedServices.isEmpty {
                Text("\(block.unstartedServices.count) 未创建")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
            }
            Spacer()
            Text("\(total) 项")
                .font(.caption2)
                .foregroundStyle(Color.secondary)

            if let proj = block.project, proj.canControl {
                if store.busyComposeKey == proj.projectName {
                    ProgressView().controlSize(.mini)
                } else {
                    Menu {
                        if !proj.composeFile.isEmpty {
                            Button {
                                editingComposeProject = proj
                            } label: { Label("编辑 Compose 文件", systemImage: "pencil.and.outline") }
                            Divider()
                        }
                        Button {
                            Task { await store.runComposeAction(project: proj, action: "up") }
                        } label: { Label("整栈启动 (up -d)", systemImage: "play.fill") }
                        Button {
                            Task { await store.runComposeAction(project: proj, action: "pull") }
                        } label: { Label("拉取更新 (pull)", systemImage: "arrow.down.circle") }
                        Button {
                            Task { await store.runComposeAction(project: proj, action: "restart") }
                        } label: { Label("重启整栈 (restart)", systemImage: "arrow.clockwise") }
                        Divider()
                        Button(role: .destructive) {
                            Task { await store.runComposeAction(project: proj, action: "down") }
                        } label: { Label("停止并清理 (down)", systemImage: "stop.circle") }
                    } label: {
                        Label("整栈操作", systemImage: "ellipsis.circle")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.cyan)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
    }

    private var filterHeaderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(StatusFilter.allCases) { item in
                    let active = filter == item
                    Button {
                        filter = item
                    } label: {
                        Text(item.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(active ? Color.white : Color.primary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(active ? Color.cyan : AppTheme.cardElevated, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Text("\(totalVisibleItemsCount)")
                    .font(.caption.bold().monospacedDigit())
                    .foregroundStyle(Color.secondary)
            }

            Divider()

            // Compose scope filter bar
            HStack(spacing: 8) {
                Menu {
                    Button {
                        store.composeFilter = .all
                    } label: {
                        HStack {
                            Text("全部容器")
                            if store.composeFilter == .all { Image(systemName: "checkmark") }
                        }
                    }
                    Button {
                        store.composeFilter = .composeOnly
                    } label: {
                        HStack {
                            Text("仅 Compose 项目")
                            if store.composeFilter == .composeOnly { Image(systemName: "checkmark") }
                        }
                    }
                    Button {
                        store.composeFilter = .excludeCompose
                    } label: {
                        HStack {
                            Text("不含 Compose（仅独立容器）")
                            if store.composeFilter == .excludeCompose { Image(systemName: "checkmark") }
                        }
                    }

                    if !allComposeProjectNames.isEmpty {
                        Divider()
                        Section("按 Compose 项目栈筛选") {
                            ForEach(allComposeProjectNames, id: \.self) { projName in
                                Button {
                                    store.composeFilter = .project(projName)
                                } label: {
                                    HStack {
                                        Text(projName)
                                        if store.composeFilter == .project(projName) {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "line.3.horizontal.decrease.circle.fill")
                            .foregroundStyle(store.composeFilter == .all ? Color.secondary : Color.cyan)
                        Text("范围：\(store.composeFilter.displayLabel)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(store.composeFilter == .all ? Color.primary : Color.cyan)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5.5)
                    .background(
                        store.composeFilter == .all ? AppTheme.cardElevated : Color.cyan.opacity(0.14),
                        in: Capsule()
                    )
                }

                Spacer()

                if store.composeFilter != .all {
                    Button {
                        store.composeFilter = .all
                    } label: {
                        Label("显示全部", systemImage: "xmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .pveCard()
    }

    private func unstartedComposeServiceCard(
        project: DockerComposeProjectSummary,
        service: DockerComposeServiceSummary
    ) -> some View {
        let busyKey = "\(project.projectName)/\(service.serviceName)"
        let isBusy = store.busyComposeKey == busyKey || store.busyComposeKey == project.projectName
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(service.containerName.isEmpty ? service.serviceName : service.containerName)
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.secondary)
                            .frame(width: 6, height: 6)
                        Text("未创建")
                            .font(.caption2.bold())
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.secondary.opacity(0.14), in: Capsule())
                }
                if !service.image.isEmpty {
                    Text(service.image)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                Text("Compose 服务：\(service.serviceName) · \(project.workingDir)")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if project.canControl {
                Button {
                    Task {
                        await store.runComposeAction(
                            project: project,
                            action: "up",
                            service: service.serviceName
                        )
                    }
                } label: {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("启动", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)
                .disabled(isBusy)
            }
        }
        .pveCard()
        .opacity(0.92)
    }

    private func containerCard(_ c: DockerContainerSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                NavigationLink {
                    DockerContainerDetailView(container: c)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(c.name)
                                    .font(.subheadline.bold())
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                DockerContainerStateBadge(state: c.state, health: c.health)
                            }
                            Text(c.image)
                                .font(.caption.monospaced())
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                            Text(c.status)
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Menu {
                    if c.isRunning {
                        Button {
                            Task { await store.performContainerAction(id: c.id, action: "restart") }
                        } label: { Label("重启", systemImage: "arrow.clockwise") }
                        Button {
                            Task { await store.performContainerAction(id: c.id, action: "stop") }
                        } label: { Label("停止", systemImage: "stop.fill") }
                        Button {
                            Task { await store.performContainerAction(id: c.id, action: "pause") }
                        } label: { Label("暂停", systemImage: "pause.fill") }
                    } else if c.isPaused {
                        Button {
                            Task { await store.performContainerAction(id: c.id, action: "unpause") }
                        } label: { Label("恢复运行", systemImage: "play.fill") }
                    } else {
                        Button {
                            Task { await store.performContainerAction(id: c.id, action: "start") }
                        } label: { Label("启动", systemImage: "play.fill") }
                    }

                    Divider()

                    Button {
                        logsSheetContainer = c
                    } label: { Label("实时日志", systemImage: "doc.text.magnifyingglass") }

                    if c.isRunning {
                        Button {
                            execSheetContainer = c
                        } label: { Label("交互终端 (exec)", systemImage: "terminal.fill") }
                    }

                    Divider()

                    Button(role: .destructive) {
                        containerToDelete = c
                    } label: { Label("删除容器", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.secondary)
                }
            }

            if !c.ports.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(Set(c.ports.map(\.displayLabel))).sorted().prefix(5), id: \.self) { portText in
                            Text(portText)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color.cyan)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Color.cyan.opacity(0.12), in: Capsule())
                        }
                    }
                }
            }
        }
        .pveCard()
    }
}
