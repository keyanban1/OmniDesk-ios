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

                        resourceTabSelector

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

    private var resourceTabSelector: some View {
        HStack(spacing: 8) {
            resourceTabButton(.images, icon: "opticaldiscdrive.fill", count: store.images.count, tint: .cyan)
            resourceTabButton(.volumes, icon: "externaldrive.fill", count: store.volumes.count + store.bindMounts.count, tint: .mint)
            resourceTabButton(.networks, icon: "network", count: store.networks.count, tint: .indigo)
        }
        .padding(5)
        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppTheme.border, lineWidth: 1)
        )
    }

    private func resourceTabButton(_ tab: ResourceTab, icon: String, count: Int, tint: Color) -> some View {
        let active = selectedTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                Text(tab.rawValue)
                    .font(.caption.weight(.bold))
                Text("\(count)")
                    .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(
                        active ? Color.white.opacity(0.22) : tint.opacity(0.14),
                        in: Capsule()
                    )
            }
            .foregroundStyle(active ? Color.white : Color.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(active ? tint : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    private var heroGradientColors: [Color] {
        switch selectedTab {
        case .images:
            return [Color(red: 0.04, green: 0.31, blue: 0.52), Color(red: 0.05, green: 0.48, blue: 0.62)]
        case .volumes:
            return [Color(red: 0.04, green: 0.34, blue: 0.34), Color(red: 0.06, green: 0.50, blue: 0.44)]
        case .networks:
            return [Color(red: 0.16, green: 0.19, blue: 0.48), Color(red: 0.25, green: 0.23, blue: 0.60)]
        }
    }

    private var heroShadowColor: Color {
        switch selectedTab {
        case .images: return .cyan
        case .volumes: return .mint
        case .networks: return .indigo
        }
    }

    private var actionStripCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    switch selectedTab {
                    case .images:
                        let totalSize = store.images.reduce(Int64(0)) { $0 + $1.size }
                        Text("DOCKER IMAGES")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(Color.white.opacity(0.74))
                        Text(ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file))
                            .font(.title2.bold().monospacedDigit())
                            .foregroundStyle(Color.white)
                        Text("共 \(store.images.count) 个镜像 · 支持拉取自定义镜像与修改 Tag")
                            .font(.caption2)
                            .foregroundStyle(Color.white.opacity(0.82))
                    case .volumes:
                        Text("VOLUMES & BIND MOUNTS")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(Color.white.opacity(0.74))
                        Text("\(store.volumes.count) 命名卷 · \(store.bindMounts.count) 绑定目录")
                            .font(.title3.bold().monospacedDigit())
                            .foregroundStyle(Color.white)
                        Text("清理仅移除未被挂载的孤立命名卷，不影响宿主机目录")
                            .font(.caption2)
                            .foregroundStyle(Color.white.opacity(0.82))
                    case .networks:
                        let customCount = store.networks.filter { !["bridge", "host", "none"].contains($0.name) }.count
                        Text("DOCKER NETWORKS")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(Color.white.opacity(0.74))
                        Text("\(store.networks.count) 个网络 · \(customCount) 个自定义")
                            .font(.title3.bold().monospacedDigit())
                            .foregroundStyle(Color.white)
                        Text("内置 bridge / host / none 网络受保护不会被清理")
                            .font(.caption2)
                            .foregroundStyle(Color.white.opacity(0.82))
                    }
                }

                Spacer(minLength: 6)

                if selectedTab == .images {
                    Button {
                        pullError = nil
                        pullOutputLog = ""
                        pullSucceeded = false
                        showPullSheet = true
                    } label: {
                        Label("拉取", systemImage: "arrow.down.circle.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.22), in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.32), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        showPruneConfirm = true
                    } label: {
                        Label("清理", systemImage: "sparkles")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.20), in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.30), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }

            // Mini metrics footer strip inside hero card
            HStack(spacing: 8) {
                switch selectedTab {
                case .images:
                    let danglingCount = store.images.filter(\.dangling).count
                    let taggedCount = max(0, store.images.count - danglingCount)
                    heroMiniPill(label: "已标记", value: "\(taggedCount)")
                    heroMiniPill(label: "悬空 (<none>)", value: "\(danglingCount)")
                    heroMiniPill(label: "筛选结果", value: "\(filteredImages.count)")
                case .volumes:
                    heroMiniPill(label: "命名卷", value: "\(store.volumes.count)")
                    heroMiniPill(label: "读写挂载", value: "\(store.bindMounts.filter(\.rw).count)")
                    heroMiniPill(label: "只读挂载", value: "\(store.bindMounts.filter { !$0.rw }.count)")
                case .networks:
                    let endpoints = store.networks.reduce(0) { $0 + $1.containerCount }
                    heroMiniPill(label: "接入容器端点", value: "\(endpoints)")
                    heroMiniPill(label: "驱动类型", value: "\(Set(store.networks.map(\.driver)).count)")
                    heroMiniPill(label: "筛选结果", value: "\(filteredNetworks.count)")
                }
            }
        }
        .padding(16)
        .background(
            LinearGradient(
                colors: heroGradientColors,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .shadow(color: heroShadowColor.opacity(0.22), radius: 12, y: 5)
    }

    private func heroMiniPill(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(Color.white)
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(Color.white.opacity(0.75))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Images

    private var maxImageSize: Int64 {
        max(1, store.images.map(\.size).max() ?? 1)
    }

    private func splitRegistryAndName(_ repo: String) -> (registry: String?, name: String) {
        let comps = repo.split(separator: "/", maxSplits: 1)
        if comps.count == 2 {
            let first = String(comps[0])
            if first.contains(".") || first.contains(":") || first == "localhost" {
                return (first, String(comps[1]))
            }
        }
        return (nil, repo)
    }

    @ViewBuilder
    private var imagesSection: some View {
        if filteredImages.isEmpty {
            emptyResourceCard("暂无镜像记录", icon: "opticaldiscdrive")
        } else {
            LazyVStack(spacing: 10) {
                ForEach(filteredImages) { img in
                    imageCard(img)
                }
            }
        }
    }

    private func imageCard(_ img: DockerImageSummary) -> some View {
        let parts = splitImageRepoTag(img.primaryTag)
        let repoInfo = splitRegistryAndName(parts.repo)
        let ratio = min(1.0, max(0.05, Double(img.size) / Double(maxImageSize)))
        let accent: Color = img.dangling ? .orange : .cyan

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(accent.opacity(0.15))
                        .frame(width: 40, height: 40)
                    Image(systemName: img.dangling ? "exclamationmark.triangle.fill" : "opticaldiscdrive.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(accent)
                }

                VStack(alignment: .leading, spacing: 4) {
                    if img.dangling {
                        HStack(spacing: 6) {
                            Text("<none>:<none>")
                                .font(.subheadline.weight(.bold).monospaced())
                                .foregroundStyle(Color.primary)
                            Text("悬空")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundStyle(Color.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.16), in: Capsule())
                        }
                    } else {
                        HStack(spacing: 6) {
                            Text(repoInfo.name)
                                .font(.subheadline.weight(.bold).monospaced())
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                            Text(":\(parts.tag)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color.cyan)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(Color.cyan.opacity(0.14), in: Capsule())
                                .lineLimit(1)
                        }

                        if let reg = repoInfo.registry {
                            HStack(spacing: 4) {
                                Image(systemName: "globe")
                                    .font(.system(size: 9))
                                Text(reg)
                                    .lineLimit(1)
                            }
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color.indigo)
                        }
                    }

                    // Size progress bar + formatted size
                    HStack(spacing: 8) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(AppTheme.cardElevated)
                                Capsule()
                                    .fill(accent.opacity(0.85))
                                    .frame(width: max(8, geo.size.width * ratio))
                            }
                        }
                        .frame(height: 5)

                        Text(ByteCountFormatter.string(fromByteCount: img.size, countStyle: .file))
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(Color.primary)
                    }
                }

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
                        .foregroundStyle(Color.secondary.opacity(0.85))
                }
            }

            // Metadata footer pills
            HStack(spacing: 6) {
                Text("#\(img.shortId)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(AppTheme.cardElevated, in: Capsule())

                if !img.formattedCreated.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "clock")
                            .font(.system(size: 9))
                        Text(img.formattedCreated)
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(AppTheme.cardElevated, in: Capsule())
                }

                if img.repoTags.count > 1 {
                    Text("+\(img.repoTags.count - 1) Tag")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(Color.indigo)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2.5)
                        .background(Color.indigo.opacity(0.14), in: Capsule())
                }

                Spacer()

                if img.containers > 0 {
                    HStack(spacing: 3) {
                        Circle().fill(Color.green).frame(width: 5, height: 5)
                        Text("\(img.containers) 容器使用")
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.green)
                }
            }
        }
        .pveCard(padding: 13, cornerRadius: 18)
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(img.dangling ? Color.orange.opacity(0.32) : Color.clear, lineWidth: 1)
        )
    }

    // MARK: - Volumes & Bind Mounts

    @ViewBuilder
    private var volumesSection: some View {
        if filteredVolumes.isEmpty && filteredBindMounts.isEmpty {
            emptyResourceCard("暂无 Docker 命名卷或容器绑定目录记录", icon: "externaldrive")
        } else {
            LazyVStack(spacing: 12) {
                if !filteredVolumes.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "externaldrive.fill")
                            .font(.caption)
                            .foregroundStyle(Color.mint)
                        Text("Docker 命名数据卷 (\(filteredVolumes.count))")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 4)

                    ForEach(filteredVolumes) { vol in
                        HStack(alignment: .top, spacing: 11) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.mint.opacity(0.15))
                                    .frame(width: 38, height: 38)
                                Image(systemName: "externaldrive.fill")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Color.mint)
                            }

                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Text(vol.name)
                                        .font(.caption.weight(.bold).monospaced())
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                    Text(vol.driver)
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(Color.mint)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(Color.mint.opacity(0.15), in: Capsule())
                                }
                                Text(vol.mountpoint)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(2)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }

                            Button(role: .destructive) {
                                Task { await store.removeVolume(name: vol.name, force: false) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(Color.red)
                                    .padding(8)
                                    .background(Color.red.opacity(0.12), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .pveCard(padding: 13, cornerRadius: 18)
                    }
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Color.mint)
                        Text("宿主机暂无 Docker 命名卷（docker volume ls 为空），下方列出容器实际挂载的宿主机绑定目录。")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AppTheme.border, lineWidth: 1))
                }

                if !filteredBindMounts.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                            .font(.caption)
                            .foregroundStyle(Color.cyan)
                        Text("容器绑定目录 · Bind Mounts (\(filteredBindMounts.count))")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 4)

                    ForEach(filteredBindMounts) { mt in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill((mt.rw ? Color.green : Color.orange).opacity(0.15))
                                        .frame(width: 28, height: 28)
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(mt.rw ? Color.green : Color.orange)
                                }

                                Text(mt.rw ? "读写 RW" : "只读 RO")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(mt.rw ? Color.green : Color.orange)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background((mt.rw ? Color.green : Color.orange).opacity(0.14), in: Capsule())

                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 4) {
                                        ForEach(mt.containers, id: \.self) { cname in
                                            Text(cname)
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(Color.cyan)
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 2)
                                                .background(Color.cyan.opacity(0.13), in: Capsule())
                                        }
                                    }
                                }
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .top, spacing: 6) {
                                    Text("宿主机")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(Color.secondary)
                                        .frame(width: 36, alignment: .leading)
                                    Text(mt.source)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(2)
                                }
                                Divider()
                                HStack(alignment: .top, spacing: 6) {
                                    Text("容器内")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(Color.secondary)
                                        .frame(width: 36, alignment: .leading)
                                    Text(mt.destination)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Color.cyan)
                                        .lineLimit(2)
                                }
                            }
                            .padding(9)
                            .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .pveCard(padding: 13, cornerRadius: 18)
                    }
                }
            }
        }
    }

    // MARK: - Networks

    @ViewBuilder
    private var networksSection: some View {
        if filteredNetworks.isEmpty {
            emptyResourceCard("暂无网络记录", icon: "network")
        } else {
            LazyVStack(spacing: 10) {
                ForEach(filteredNetworks) { net in
                    let isBuiltin = net.name == "bridge" || net.name == "host" || net.name == "none"
                    let accent: Color = isBuiltin ? .secondary : .indigo

                    VStack(alignment: .leading, spacing: 9) {
                        HStack(alignment: .center, spacing: 11) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(accent.opacity(0.15))
                                    .frame(width: 38, height: 38)
                                Image(systemName: isBuiltin ? "network.badge.shield.half.filled" : "network")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(accent)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(net.name)
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                    Text(net.driver)
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(Color.indigo)
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.indigo.opacity(0.15), in: Capsule())
                                    if isBuiltin {
                                        Text("内置")
                                            .font(.system(size: 9.5, weight: .bold))
                                            .foregroundStyle(Color.secondary)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(Color.secondary.opacity(0.15), in: Capsule())
                                    }
                                }
                                HStack(spacing: 8) {
                                    Label("\(net.containerCount) 容器", systemImage: "shippingbox")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(net.containerCount > 0 ? Color.green : Color.secondary)
                                    Text("·")
                                        .foregroundStyle(Color.secondary)
                                    Text("#\(net.shortId)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(Color.secondary)
                                }
                            }

                            Spacer()

                            if !isBuiltin {
                                Button(role: .destructive) {
                                    Task { await store.removeNetwork(id: net.id, name: net.name) }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundStyle(Color.red)
                                        .padding(8)
                                        .background(Color.red.opacity(0.12), in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if !net.subnet.isEmpty || !net.gateway.isEmpty {
                            HStack(spacing: 8) {
                                if !net.subnet.isEmpty {
                                    HStack(spacing: 4) {
                                        Text("子网")
                                            .font(.system(size: 9.5, weight: .bold))
                                            .foregroundStyle(Color.secondary)
                                        Text(net.subnet)
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(Color.primary)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4.5)
                                    .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                if !net.gateway.isEmpty {
                                    HStack(spacing: 4) {
                                        Text("网关")
                                            .font(.system(size: 9.5, weight: .bold))
                                            .foregroundStyle(Color.secondary)
                                        Text(net.gateway)
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(Color.cyan)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4.5)
                                    .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                Spacer()
                            }
                        }
                    }
                    .pveCard(padding: 13, cornerRadius: 18)
                }
            }
        }
    }

    private func emptyResourceCard(_ text: String, icon: String = "tray") -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 30))
                .foregroundStyle(Color.secondary.opacity(0.75))
            Text(text)
                .font(.caption)
                .foregroundStyle(Color.secondary)
        }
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
            .interactiveDismissDisabled(isPulling)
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
