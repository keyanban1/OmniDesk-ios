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
                        DockerOperationNoticeBanner(message: notice)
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

                    DockerLogsToolbarButton()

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

    private var scopeMatchedContainers: [DockerContainerSummary] {
        store.containers.filter { c in
            switch store.composeFilter {
            case .all:
                return true
            case .composeOnly:
                return !c.composeProject.isEmpty
            case .excludeCompose:
                return c.composeProject.isEmpty
            case .project(let targetName):
                return c.composeProject.lowercased() == targetName.lowercased()
            }
        }
    }

    private func count(for statusFilter: StatusFilter) -> Int {
        switch statusFilter {
        case .all: return scopeMatchedContainers.count
        case .running: return scopeMatchedContainers.filter(\.isRunning).count
        case .stopped: return scopeMatchedContainers.filter { !$0.isRunning }.count
        case .issue: return scopeMatchedContainers.filter(\.isProblematic).count
        }
    }

    private func color(for statusFilter: StatusFilter) -> Color {
        switch statusFilter {
        case .all: return .cyan
        case .running: return .green
        case .stopped: return .secondary
        case .issue: return .red
        }
    }

    private func icon(for statusFilter: StatusFilter) -> String {
        switch statusFilter {
        case .all: return "shippingbox.fill"
        case .running: return "play.circle.fill"
        case .stopped: return "stop.circle.fill"
        case .issue: return "exclamationmark.octagon.fill"
        }
    }

    private func splitImageDisplay(_ raw: String) -> (repo: String, tag: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("<none>", "") }
        if trimmed.hasPrefix("sha256:") {
            return (String(trimmed.prefix(19)), "digest")
        }
        let lastSlash = trimmed.lastIndex(of: "/")
        let lastColon = trimmed.lastIndex(of: ":")
        if let colon = lastColon, lastSlash == nil || colon > lastSlash! {
            let repo = String(trimmed[..<colon])
            let tag = String(trimmed[trimmed.index(after: colon)...])
            return (repo, tag)
        }
        return (trimmed, "")
    }

    private func accentColor(for c: DockerContainerSummary) -> Color {
        if c.isProblematic { return .red }
        if c.isRunning { return .green }
        if c.isPaused { return .orange }
        return .secondary
    }

    private func statusIcon(for c: DockerContainerSummary) -> String {
        if c.isProblematic { return "exclamationmark.triangle.fill" }
        if c.isRunning { return "shippingbox.fill" }
        if c.isPaused { return "pause.circle.fill" }
        return "shippingbox"
    }

    private func composeSectionHeader(_ block: ComposeGroupBlock) -> some View {
        let total = block.containers.count + block.unstartedServices.count
        let running = block.containers.filter(\.isRunning).count
        let isComposeBlock = block.project != nil || block.title.hasPrefix("Compose ·")

        return HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill((isComposeBlock ? Color.cyan : Color.indigo).opacity(0.16))
                    .frame(width: 26, height: 26)
                Image(systemName: isComposeBlock ? "square.stack.3d.down.right.fill" : "cube.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isComposeBlock ? Color.cyan : Color.indigo)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(block.title)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)

                    Text("\(running)/\(total)")
                        .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(running == total && total > 0 ? Color.green : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            (running == total && total > 0 ? Color.green : Color.secondary).opacity(0.14),
                            in: Capsule()
                        )

                    if !block.unstartedServices.isEmpty {
                        Text("\(block.unstartedServices.count) 未创建")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(Color.orange)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                    }
                }

                if let dir = block.project?.workingDir, !dir.isEmpty {
                    Text(dir)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if let proj = block.project, proj.canControl {
                let busy = store.busyComposeKey == proj.projectName
                    || (store.busyComposeKey?.hasPrefix("\(proj.projectName)/") == true)
                if busy {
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
                            Task { await store.runComposeAction(project: proj, action: "pull_up") }
                        } label: { Label("拉取并更新 (pull + up -d)", systemImage: "arrow.down.circle.fill") }
                        Button {
                            Task { await store.runComposeAction(project: proj, action: "restart") }
                        } label: { Label("重启整栈 (restart)", systemImage: "arrow.clockwise") }
                        Divider()
                        Button(role: .destructive) {
                            Task { await store.runComposeAction(project: proj, action: "down") }
                        } label: { Label("停止并清理 (down)", systemImage: "stop.circle") }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "ellipsis.circle.fill")
                            Text("整栈")
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.cyan)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4.5)
                        .background(Color.cyan.opacity(0.14), in: Capsule())
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }

    private var filterHeaderCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 4-column interactive status stat tiles
            HStack(spacing: 8) {
                ForEach(StatusFilter.allCases) { item in
                    let active = filter == item
                    let tint = color(for: item)
                    let cnt = count(for: item)
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            filter = item
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: icon(for: item))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(active ? Color.white : tint)
                            Text("\(cnt)")
                                .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(active ? Color.white : Color.primary)
                            Text(item.rawValue)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(active ? Color.white.opacity(0.92) : Color.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(active ? tint : AppTheme.cardElevated)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(active ? tint.opacity(0.6) : AppTheme.border, lineWidth: 1)
                        )
                        .shadow(color: active ? tint.opacity(0.26) : Color.clear, radius: 6, y: 3)
                    }
                    .buttonStyle(.plain)
                }
            }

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
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(
                        store.composeFilter == .all ? AppTheme.cardElevated : Color.cyan.opacity(0.14),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .stroke(store.composeFilter == .all ? AppTheme.border : Color.cyan.opacity(0.35), lineWidth: 1)
                    )
                }

                Spacer()

                if store.composeFilter != .all {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            store.composeFilter = .all
                        }
                    } label: {
                        Label("重置", systemImage: "xmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Text("显示 \(totalVisibleItemsCount) 项")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color.secondary)
            }
        }
        .pveCard(padding: 13, cornerRadius: 20)
    }

    private func unstartedComposeServiceCard(
        project: DockerComposeProjectSummary,
        service: DockerComposeServiceSummary
    ) -> some View {
        let busyKey = "\(project.projectName)/\(service.serviceName)"
        let isBusy = store.busyComposeKey == busyKey || store.busyComposeKey == project.projectName
        let imgParts = splitImageDisplay(service.image)

        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.secondary.opacity(0.12))
                    .frame(width: 40, height: 40)
                Image(systemName: "cube.transparent")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(service.containerName.isEmpty ? service.serviceName : service.containerName)
                        .font(.subheadline.bold())
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 5.5, height: 5.5)
                        Text("未创建")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Color.orange)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.14), in: Capsule())
                }

                if !service.image.isEmpty {
                    HStack(spacing: 5) {
                        Text(imgParts.repo)
                            .font(.caption2.monospaced())
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                        if !imgParts.tag.isEmpty {
                            Text(":\(imgParts.tag)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color.cyan)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.cyan.opacity(0.12), in: Capsule())
                        }
                    }
                }

                Text("服务 \(service.serviceName) · \(project.projectName)")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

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
        .padding(14)
        .background(AppTheme.card.opacity(0.85), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.secondary.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
    }

    private func containerCard(_ c: DockerContainerSummary) -> some View {
        let accent = accentColor(for: c)
        let imgParts = splitImageDisplay(c.image)
        let uniquePorts = Array(Set(c.ports.map(\.displayLabel))).sorted()

        return HStack(spacing: 0) {
            // Left vertical semantic status accent bar
            Capsule()
                .fill(accent)
                .frame(width: 3.5)
                .padding(.vertical, 12)
                .padding(.leading, 7)

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    NavigationLink {
                        DockerContainerDetailView(container: c)
                    } label: {
                        HStack(alignment: .top, spacing: 11) {
                            // Leading status icon tile
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(accent.opacity(0.15))
                                    .frame(width: 42, height: 42)
                                Image(systemName: statusIcon(for: c))
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(accent)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(c.name)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                    DockerContainerStateBadge(state: c.state, health: c.health)
                                }

                                // Split repo + tag pill
                                HStack(spacing: 5) {
                                    Text(imgParts.repo)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                    if !imgParts.tag.isEmpty {
                                        Text(":\(imgParts.tag)")
                                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(Color.cyan)
                                            .padding(.horizontal, 5.5)
                                            .padding(.vertical, 1.5)
                                            .background(Color.cyan.opacity(0.14), in: Capsule())
                                            .lineLimit(1)
                                    }
                                }

                                HStack(spacing: 6) {
                                    Image(systemName: "clock")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(c.isRunning ? Color.green : Color.secondary)
                                    Text(c.status)
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 4)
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
                            .foregroundStyle(Color.secondary.opacity(0.85))
                            .padding(.top, 2)
                    }
                }

                // Bottom metadata strip: ports, networks & quick action pills
                HStack(spacing: 6) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 5) {
                            if !groupByCompose && !c.composeProject.isEmpty {
                                HStack(spacing: 3) {
                                    Image(systemName: "square.stack.3d.down.right.fill")
                                        .font(.system(size: 8.5))
                                    Text(c.composeProject)
                                }
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.indigo)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.indigo.opacity(0.13), in: Capsule())
                            }

                            ForEach(uniquePorts.prefix(4), id: \.self) { portText in
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.left.arrow.right")
                                        .font(.system(size: 8))
                                    Text(portText)
                                }
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color.cyan)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.cyan.opacity(0.13), in: Capsule())
                            }

                            if let net = c.networks.first, !net.isEmpty {
                                HStack(spacing: 3) {
                                    Image(systemName: "network")
                                        .font(.system(size: 8.5))
                                    Text(c.networks.count > 1 ? "\(net) +\(c.networks.count - 1)" : net)
                                }
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Color.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(AppTheme.cardElevated, in: Capsule())
                            }
                        }
                    }

                    // Compact quick logs / exec buttons
                    HStack(spacing: 6) {
                        Button {
                            logsSheetContainer = c
                        } label: {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Color.cyan)
                                .frame(width: 28, height: 26)
                                .background(Color.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("查看容器日志")

                        if c.isRunning {
                            Button {
                                execSheetContainer = c
                            } label: {
                                Image(systemName: "terminal.fill")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Color.mint)
                                    .frame(width: 28, height: 26)
                                    .background(Color.mint.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("打开交互终端")
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 13)
        }
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(c.isProblematic ? Color.red.opacity(0.4) : AppTheme.border, lineWidth: 1)
        )
    }
}
