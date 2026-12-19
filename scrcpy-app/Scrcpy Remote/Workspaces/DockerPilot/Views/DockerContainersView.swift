//
//  DockerContainersView.swift
//  OmniDesk
//
//  Tab 2: Searchable container list with status filters, Compose grouping,
//  and quick lifecycle/logs/exec actions.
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

    @State private var searchText: String = ""
    @State private var filter: StatusFilter = .all
    @State private var groupByCompose: Bool = true
    @State private var containerToDelete: DockerContainerSummary? = nil
    @State private var logsSheetContainer: DockerContainerSummary? = nil
    @State private var execSheetContainer: DockerContainerSummary? = nil

    private var filteredContainers: [DockerContainerSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.containers.filter { c in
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

    private var groupedSections: [(title: String, items: [DockerContainerSummary])] {
        if !groupByCompose {
            return [(title: "全部容器", items: filteredContainers)]
        }
        let dict = Dictionary(grouping: filteredContainers) { c in
            c.composeProject.isEmpty ? "独立容器" : "Compose · \(c.composeProject)"
        }
        let keys = dict.keys.sorted { lhs, rhs in
            if lhs == "独立容器" { return false }
            if rhs == "独立容器" { return true }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
        return keys.map { (title: $0, items: dict[$0] ?? []) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if store.hosts.isEmpty {
                        DockerEmptyHostCard { showAddHostSheet = true }
                    } else {
                        filterHeaderCard

                        if filteredContainers.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "shippingbox")
                                    .font(.system(size: 34))
                                    .foregroundStyle(Color.secondary)
                                Text("暂无匹配的容器")
                                    .font(.subheadline.bold())
                                Text("尝试切换筛选条件或下拉刷新容器列表")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 36)
                            .pveCard()
                        } else {
                            ForEach(groupedSections, id: \.title) { section in
                                VStack(alignment: .leading, spacing: 8) {
                                    if groupByCompose {
                                        HStack {
                                            Text(section.title)
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(Color.secondary)
                                            Spacer()
                                            Text("\(section.items.count) 个")
                                                .font(.caption2)
                                                .foregroundStyle(Color.secondary)
                                        }
                                        .padding(.horizontal, 4)
                                    }

                                    ForEach(section.items) { container in
                                        containerCard(container)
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

    private var filterHeaderCard: some View {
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
            Text("\(filteredContainers.count)")
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(Color.secondary)
        }
        .pveCard()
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
