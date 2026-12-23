//
//  DockerResourcesView.swift
//  OmniDesk
//
//  Tab 3: Images, Volumes, and Networks management with pull & one-click prune.
//

import SwiftUI
import UIKit

struct DockerResourcesView: View {
    @EnvironmentObject var store: DockerPilotStore
    @Binding var showAddHostSheet: Bool

    private enum ResourceTab: String, CaseIterable, Identifiable {
        case images = "镜像"
        case volumes = "数据卷"
        case networks = "网络"
        var id: String { rawValue }
    }

    @State private var selectedTab: ResourceTab = .images
    @State private var searchText: String = ""
    @State private var showPullSheet: Bool = false
    @State private var pullImageName: String = ""
    @State private var isPulling: Bool = false
    @State private var pullError: String? = nil
    @State private var pullOutputLog: String = ""
    @State private var pullSucceeded: Bool = false
    @State private var showPruneConfirm: Bool = false

    // Create container from image & Retag image state
    @State private var createFromImage: DockerImageSummary? = nil
    @State private var retaggingImage: DockerImageSummary? = nil
    @State private var retagNewRepo: String = ""
    @State private var retagNewTag: String = ""
    @State private var retagOldRef: String = ""
    @State private var retagDeleteOld: Bool = true
    @State private var isRetagging: Bool = false
    @State private var retagError: String? = nil

    private var filteredImages: [DockerImageSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return store.images }
        return store.images.filter { img in
            img.repoTags.contains { $0.lowercased().contains(q) } || img.shortId.lowercased().contains(q)
        }
    }

    private var filteredVolumes: [DockerVolumeSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return store.volumes }
        return store.volumes.filter { $0.name.lowercased().contains(q) || $0.mountpoint.lowercased().contains(q) }
    }

    private var filteredBindMounts: [DockerBindMountSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return store.bindMounts }
        return store.bindMounts.filter {
            $0.source.lowercased().contains(q)
                || $0.destination.lowercased().contains(q)
                || $0.containers.contains { $0.lowercased().contains(q) }
        }
    }

    private var filteredNetworks: [DockerNetworkSummary] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return store.networks }
        return store.networks.filter { $0.name.lowercased().contains(q) || $0.subnet.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    if store.hosts.isEmpty {
                        DockerEmptyHostCard { showAddHostSheet = true }
                    } else {
                        if let notice = store.actionNotice {
                            DockerOperationNoticeBanner(message: notice)
                        }

                        if let err = store.errorMessage, !err.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(Color.red)
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(3)
                                Spacer()
                                if let latest = store.operationLogs.first {
                                    Button("日志") {
                                        store.openOperationLogs(entry: latest)
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        Picker("资源类型", selection: $selectedTab) {
                            ForEach(ResourceTab.allCases) { tab in
                                Text(tab.rawValue).tag(tab)
                            }
                        }
                        .pickerStyle(.segmented)

                        actionStripCard

                        switch selectedTab {
                        case .images:
                            imagesSection
                        case .volumes:
                            volumesSection
                        case .networks:
                            networksSection
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 26)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("资源管理")
            .searchable(text: $searchText, prompt: "搜索镜像、数据卷或网络")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    WorkspaceSwitcherButton(compact: true)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    DockerHostPickerButton { showAddHostSheet = true }
                    DockerLogsToolbarButton()
                    Button {
                        Task { await store.refreshResources() }
                    } label: {
                        ZStack {
                            Image(systemName: "arrow.clockwise")
                                .opacity(store.isLoadingResources ? 0 : 1)
                            ProgressView()
                                .controlSize(.small)
                                .opacity(store.isLoadingResources ? 1 : 0)
                        }
                    }
                    .disabled(store.isLoadingResources)
                }
            }
            .refreshable {
                await store.refreshResources()
            }
            .task {
                if store.activeHost != nil && store.images.isEmpty && store.volumes.isEmpty && store.networks.isEmpty {
                    await store.refreshResources()
                }
            }
            .onChange(of: store.activeHostId) { _ in
                Task { await store.refreshResources() }
            }
            .onChange(of: selectedTab) { tab in
                if tab == .volumes && store.volumes.isEmpty && store.bindMounts.isEmpty && store.activeHost != nil {
                    Task { await store.refreshResources() }
                }
            }
            .sheet(isPresented: $showPullSheet) {
                pullImageSheet
            }
            .sheet(item: $createFromImage) { img in
                DockerCreateContainerView(initialImage: img.primaryTag)
                    .environmentObject(store)
            }
            .sheet(item: $retaggingImage) { img in
                retagImageSheet(img)
            }
            .confirmationDialog(pruneDialogTitle, isPresented: $showPruneConfirm, titleVisibility: .visible) {
                Button("立即清理", role: .destructive) {
                    Task {
                        switch selectedTab {
                        case .images: await store.pruneImages()
                        case .volumes: await store.pruneVolumes()
                        case .networks: await store.pruneNetworks()
                        }
                    }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var pruneDialogTitle: String {
        switch selectedTab {
        case .images: return "清理悬空无用镜像（docker image prune）？"
        case .volumes: return "清理所有未被容器使用的数据卷？"
        case .networks: return "清理所有未使用的自定义网络？"
        }
    }

    private var actionStripCard: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                switch selectedTab {
                case .images:
                    let totalSize = store.images.reduce(Int64(0)) { $0 + $1.size }
                    Text("共 \(store.images.count) 个镜像")
                        .font(.subheadline.bold())
                    Text("总占用 \(ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file))")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                case .volumes:
                    Text("命名卷 \(store.volumes.count) · 绑定目录 \(store.bindMounts.count)")
                        .font(.subheadline.bold())
                    Text("清理仅移除未被容器挂载的孤立命名卷，不影响宿主机目录")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                case .networks:
                    Text("共 \(store.networks.count) 个网络")
                        .font(.subheadline.bold())
                    Text("内置 bridge/host/none 不会被清理")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }
            Spacer()
            if selectedTab == .images {
                Button {
                    pullError = nil
                    pullOutputLog = ""
                    pullSucceeded = false
                    showPullSheet = true
                } label: {
                    Label("拉取", systemImage: "arrow.down.circle.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(.cyan)
                .controlSize(.small)
            } else {
                Button(role: .destructive) {
                    showPruneConfirm = true
                } label: {
                    Label("清理", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .pveCard()
    }

    // MARK: - Images

    @ViewBuilder
    private var imagesSection: some View {
        if filteredImages.isEmpty {
            emptyResourceCard("暂无镜像记录")
        } else {
            VStack(spacing: 0) {
                ForEach(Array(filteredImages.enumerated()), id: \.element.id) { idx, img in
                    if idx > 0 { Divider() }
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(img.primaryTag)
                                    .font(.caption.weight(.bold).monospaced())
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                if img.dangling {
                                    Text("悬空")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(Color.orange)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.orange.opacity(0.15), in: Capsule())
                                }
                            }
                            HStack(spacing: 8) {
                                Text(img.shortId)
                                Text("·")
                                Text(ByteCountFormatter.string(fromByteCount: img.size, countStyle: .file))
                            }
                            .font(.caption2.monospaced())
                            .foregroundStyle(Color.secondary)

                            if !img.formattedCreated.isEmpty {
                                HStack(spacing: 4) {
                                    Image(systemName: "clock")
                                        .font(.system(size: 9.5))
                                    Text("创建于 \(img.formattedCreated)")
                                }
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.secondary)
                            }
                        }
                        Spacer()
                        Menu {
                            if !img.dangling {
                                Button {
                                    createFromImage = img
                                } label: {
                                    Label("以此镜像创建容器", systemImage: "plus.square.on.square")
                                }
                            }
                            Button {
                                let copyText = img.dangling ? img.shortId : img.primaryTag
                                UIPasteboard.general.string = copyText
                                store.flashNotice("已复制镜像名称：\(copyText)")
                            } label: {
                                Label(img.dangling ? "复制镜像 ID" : "复制镜像名称", systemImage: "doc.on.doc")
                            }
                            Button {
                                openRetagSheet(for: img)
                            } label: {
                                Label("修改 Tag", systemImage: "tag")
                            }
                            Divider()
                            Button(role: .destructive) {
                                Task { await store.removeImage(id: img.id, force: false) }
                            } label: {
                                Label("删除镜像", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle.fill")
                                .font(.title3)
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .padding(.vertical, 7)
                }
            }
            .pveCard()
        }
    }

    // MARK: - Volumes & Bind Mounts

    @ViewBuilder
    private var volumesSection: some View {
        if filteredVolumes.isEmpty && filteredBindMounts.isEmpty {
            emptyResourceCard("暂无 Docker 命名卷或容器绑定目录记录")
        } else {
            VStack(spacing: 12) {
                if !filteredVolumes.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Docker 命名数据卷 (\(filteredVolumes.count))")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.secondary)
                            .padding(.bottom, 2)
                        ForEach(Array(filteredVolumes.enumerated()), id: \.element.id) { idx, vol in
                            if idx > 0 { Divider() }
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(vol.name)
                                            .font(.caption.weight(.bold).monospaced())
                                            .foregroundStyle(Color.primary)
                                            .lineLimit(1)
                                        Text(vol.driver)
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(Color.cyan)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.cyan.opacity(0.14), in: Capsule())
                                    }
                                    Text(vol.mountpoint)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    Task { await store.removeVolume(name: vol.name, force: false) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundStyle(Color.red)
                                        .padding(7)
                                        .background(Color.red.opacity(0.1), in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.vertical, 6)
                        }
                    }
                    .pveCard()
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Color.cyan)
                        Text("宿主机暂无 Docker 命名卷（docker volume ls 为空），下方列出容器实际挂载的宿主机绑定目录。")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if !filteredBindMounts.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("容器绑定目录 · Bind Mounts (\(filteredBindMounts.count))")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.secondary)
                            .padding(.bottom, 2)
                        ForEach(Array(filteredBindMounts.enumerated()), id: \.element.id) { idx, mt in
                            if idx > 0 { Divider() }
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(mt.rw ? "读写" : "只读")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(mt.rw ? Color.green : Color.orange)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background((mt.rw ? Color.green : Color.orange).opacity(0.14), in: Capsule())
                                    Text(mt.containers.joined(separator: ", "))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.cyan)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                Text("宿主机：\(mt.source)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(2)
                                Text("容器内：\(mt.destination)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.vertical, 5)
                        }
                    }
                    .pveCard()
                }
            }
        }
    }

    // MARK: - Networks

    @ViewBuilder
    private var networksSection: some View {
        if filteredNetworks.isEmpty {
            emptyResourceCard("暂无网络记录")
        } else {
            VStack(spacing: 0) {
                ForEach(Array(filteredNetworks.enumerated()), id: \.element.id) { idx, net in
                    if idx > 0 { Divider() }
                    let isBuiltin = net.name == "bridge" || net.name == "host" || net.name == "none"
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(net.name)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Color.primary)
                                Text(net.driver)
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.cyan)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.cyan.opacity(0.14), in: Capsule())
                                Text("\(net.containerCount) 容器")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.secondary)
                            }
                            Text(net.subnet.isEmpty ? "ID: \(net.shortId)" : "\(net.subnet) · GW \(net.gateway)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        if !isBuiltin {
                            Button(role: .destructive) {
                                Task { await store.removeNetwork(id: net.id, name: net.name) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(Color.red)
                                    .padding(7)
                                    .background(Color.red.opacity(0.1), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 7)
                }
            }
            .pveCard()
        }
    }

    private func emptyResourceCard(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(Color.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)
            .pveCard()
    }

    private var pullImageSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("例如：dockerimages.isong.fun/calciumion/new-api 或 nginx:alpine", text: $pullImageName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                } header: {
                    Text("镜像名称与标签")
                } footer: {
                    Text("支持自定义镜像仓库/加速地址与私有仓库凭证；未填写 Tag 时自动补全为 :latest。拉取大型镜像可能需要数十秒至数分钟，请保持应用在前台。")
                }

                if isPulling {
                    Section("拉取状态") {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在拉取 \(pullImageName.trimmingCharacters(in: .whitespacesAndNewlines))…")
                                .font(.caption.monospaced())
                                .foregroundStyle(Color.secondary)
                        }
                    }
                }

                if pullSucceeded {
                    Section {
                        Label("镜像拉取完成", systemImage: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.green)
                    }
                }

                if let err = pullError {
                    Section("错误信息") {
                        Text(err)
                            .font(.caption.monospaced())
                            .foregroundStyle(Color.red)
                            .textSelection(.enabled)
                    }
                }

                if isPulling || !pullOutputLog.isEmpty {
                    Section {
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(pullOutputLog.isEmpty ? "正在连接宿主机并启动拉取…" : pullOutputLog)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(Color(red: 0.88, green: 0.93, blue: 0.96))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                        .padding(10)
                                    Color.clear
                                        .frame(height: 1)
                                        .id("pull-log-end")
                                }
                            }
                            .onChange(of: pullOutputLog) { _ in
                                withAnimation(.easeOut(duration: 0.12)) {
                                    proxy.scrollTo("pull-log-end", anchor: .bottom)
                                }
                            }
                        }
                        .frame(minHeight: 160, maxHeight: 300)
                        .background(Color(red: 0.06, green: 0.08, blue: 0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .listRowInsets(EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10))
                    } header: {
                        HStack(spacing: 6) {
                            Text("实时拉取日志")
                            if isPulling {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 6, height: 6)
                                Text("实时刷新中")
                                    .font(.caption2)
                                    .foregroundStyle(Color.green)
                            }
                            Spacer()
                            if !pullOutputLog.isEmpty {
                                Button("复制") {
                                    UIPasteboard.general.string = pullOutputLog
                                }
                                .font(.caption2.weight(.semibold))
                            }
                            Button("日志中心") {
                                showPullSheet = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                    store.openOperationLogs()
                                }
                            }
                            .font(.caption2.weight(.semibold))
                        }
                    }
                }
            }
            .navigationTitle("拉取 Docker 镜像")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(pullSucceeded ? "完成" : "取消") { showPullSheet = false }
                        .disabled(isPulling)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            isPulling = true
                            pullError = nil
                            pullSucceeded = false
                            pullOutputLog = ""
                            do {
                                let res = try await store.pullImage(pullImageName) { line in
                                    if pullOutputLog.isEmpty {
                                        pullOutputLog = line
                                    } else {
                                        pullOutputLog += "\n" + line
                                    }
                                }
                                if pullOutputLog.isEmpty {
                                    pullOutputLog = res.output.isEmpty ? res.message : res.output
                                }
                                pullSucceeded = true
                            } catch {
                                pullError = error.localizedDescription
                                if pullOutputLog.isEmpty {
                                    pullOutputLog = store.operationLogs.first?.output ?? error.localizedDescription
                                }
                            }
                            isPulling = false
                        }
                    } label: {
                        if isPulling {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("开始拉取").fontWeight(.semibold)
                        }
                    }
                    .disabled(isPulling || pullImageName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    // MARK: - Retag Image Sheet

    private func openRetagSheet(for img: DockerImageSummary) {
        let primary = img.primaryTag
        retagError = nil
        retagDeleteOld = !img.dangling
        if primary == "<none>:<none>" {
            retagOldRef = ""
            retagNewRepo = ""
            retagNewTag = "latest"
        } else {
            retagOldRef = primary
            let parts = splitImageRepoTag(primary)
            retagNewRepo = parts.repo
            retagNewTag = parts.tag
        }
        retaggingImage = img
    }

    /// Splits a Docker image reference into (repo, tag) safely even when registry includes a port (e.g. host:5000/ns/app:v1).
    private func splitImageRepoTag(_ ref: String) -> (repo: String, tag: String) {
        let lastSlash = ref.lastIndex(of: "/")
        let lastColon = ref.lastIndex(of: ":")
        if let colon = lastColon, lastSlash == nil || colon > lastSlash! {
            let repo = String(ref[..<colon])
            let tag = String(ref[ref.index(after: colon)...])
            return (repo, tag.isEmpty ? "latest" : tag)
        }
        return (ref, "latest")
    }

    private func retagImageSheet(_ img: DockerImageSummary) -> some View {
        NavigationStack {
            Form {
                Section("原镜像信息") {
                    HStack {
                        Text("镜像 ID")
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Text(img.shortId)
                            .font(.caption.monospaced())
                    }
                    HStack {
                        Text("原 Tag")
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Text(retagOldRef.isEmpty ? "<none>:<none>" : retagOldRef)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                    }
                }

                Section {
                    TextField("新仓库名（如 nginx 或 registry/app）", text: $retagNewRepo)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                    TextField("新版本号 / Tag（如 v1.2 或 latest）", text: $retagNewTag)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())

                    if !retagOldRef.isEmpty {
                        Toggle("删除原 Tag（重命名）", isOn: $retagDeleteOld)
                    }
                } header: {
                    Text("目标 Tag")
                } footer: {
                    Text(
                        retagDeleteOld && !retagOldRef.isEmpty
                        ? "开启后将打上新 Tag 并移除原 Tag 引用（底层镜像层保留）；关闭则保留原 Tag 作为新增别名。"
                        : "将为该镜像新增一个 Tag 别名，原镜像引用不受影响。"
                    )
                }

                if let err = retagError {
                    Section {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                    }
                }
            }
            .navigationTitle("修改镜像 Tag")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { retaggingImage = nil }
                        .disabled(isRetagging)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            isRetagging = true
                            retagError = nil
                            do {
                                _ = try await store.retagImage(
                                    id: img.id,
                                    newRepo: retagNewRepo.trimmingCharacters(in: .whitespaces),
                                    newTag: retagNewTag.trimmingCharacters(in: .whitespaces),
                                    oldRef: retagOldRef,
                                    deleteOldTag: retagDeleteOld
                                )
                                retaggingImage = nil
                            } catch {
                                retagError = error.localizedDescription
                            }
                            isRetagging = false
                        }
                    } label: {
                        if isRetagging {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存").fontWeight(.semibold)
                        }
                    }
                    .disabled(isRetagging || retagNewRepo.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
