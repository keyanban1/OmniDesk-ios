//
//  ProxyWebRootView.swift
//  OmniDesk
//
//  3-Tab NodePilot-styled root view for the ProxyWeb workspace:
//  - Tab 0: 浏览 (Home URL bar, active proxy quick-switch, bookmarks, recents, privacy toggles)
//  - Tab 1: 代理 (Custom SOCKS5 / HTTP / HTTPS proxy manager, Tailscale Peer picker, latency test)
//  - Tab 2: 下载 (Live download progress, QuickLook preview, Share Sheet, iOS Files integration)
//

import SwiftUI
import UIKit

private struct BrowserLaunchRequest: Identifiable {
    let id = UUID()
    let url: URL?
}

struct ProxyWebRootView: View {
    @ObservedObject private var store = ProxyWebStore.shared
    @ObservedObject private var downloadManager = ProxyDownloadManager.shared

    @State private var selectedTab: Int = 0
    @State private var browserRequest: BrowserLaunchRequest? = nil

    var body: some View {
        TabView(selection: $selectedTab) {
            ProxyWebHomeView(
                onOpenBrowser: { url in
                    browserRequest = BrowserLaunchRequest(url: url)
                },
                onOpenProxiesTab: {
                    selectedTab = 1
                }
            )
            .tabItem {
                Label("浏览", systemImage: "globe")
            }
            .tag(0)

            ProxyProfilesView()
                .tabItem {
                    Label("代理", systemImage: "network")
                }
                .tag(1)

            ProxyDownloadsTabView()
                .tabItem {
                    Label("下载", systemImage: "arrow.down.circle.fill")
                }
                .badge(downloadManager.activeCount)
                .tag(2)
        }
        .task {
            _ = await store.applyActiveProfileToRelay()
        }
        .fullScreenCover(item: $browserRequest) { req in
            ProxyBrowserView(initialURL: req.url)
        }
    }
}

// MARK: - Tab 0: Browse Home View

private struct ProxyWebHomeView: View {
    @ObservedObject private var store = ProxyWebStore.shared
    @ObservedObject private var tailscale = UnifiedTailscaleStore.shared

    let onOpenBrowser: (URL?) -> Void
    let onOpenProxiesTab: () -> Void

    @State private var urlInput: String = ""
    @State private var showAddBookmark = false
    @State private var newBookmarkTitle = ""
    @State private var newBookmarkURL = ""

    private let bookmarkColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 14) {
                    if tailscale.isConnecting || tailscale.needsLogin {
                        TailscaleStatusBanner(
                            subtitle: "若所选代理位于 Tailscale 内网，节点上线后即可通过隧道访问"
                        )
                    }

                    activeProxyHeroCard
                    urlEntryCard
                    quickOptionsCard
                    bookmarksSection

                    if !store.recentURLs.isEmpty {
                        recentVisitsSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("代理网页")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        onOpenBrowser(nil)
                    } label: {
                        Image(systemName: "safari")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("打开空白浏览器")
                }
            }
            .sheet(isPresented: $showAddBookmark) {
                NavigationStack {
                    Form {
                        Section("书签信息") {
                            TextField("名称（可选）", text: $newBookmarkTitle)
                            TextField("网址，例如 https://example.com", text: $newBookmarkURL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                        }
                    }
                    .navigationTitle("添加书签")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("取消") { showAddBookmark = false }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("保存") {
                                store.addBookmark(title: newBookmarkTitle, url: newBookmarkURL)
                                newBookmarkTitle = ""
                                newBookmarkURL = ""
                                showAddBookmark = false
                            }
                            .fontWeight(.semibold)
                            .disabled(newBookmarkURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }
        }
    }

    private var activeProxyHeroCard: some View {
        let profile = store.activeProfile
        let testRes = store.testResults[profile.id]
        let isTesting = store.testingProfileIds.contains(profile.id)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("ACTIVE PROXY ROUTE")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.72))
                    .tracking(0.8)
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: profile.transportMode.systemImage)
                        .font(.caption2)
                    Text(profile.transportMode.shortLabel)
                        .font(.caption2.weight(.bold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .background(Color.white.opacity(0.20), in: Capsule())
            }

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(profile.name)
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(profile.endpointSummary)
                        .font(.caption.monospaced())
                        .foregroundStyle(.white.opacity(0.82))
                        .lineLimit(1)
                }
                Spacer()
            }

            if let res = testRes {
                Text(res.reachable ? "● \(res.message)" : "● 测试失败：\(res.error)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(res.reachable ? Color(red: 0.53, green: 0.94, blue: 0.67) : Color(red: 1.0, green: 0.72, blue: 0.72))
            } else if let err = store.relayError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.72))
            }

            HStack(spacing: 10) {
                Menu {
                    if !store.customProfiles.isEmpty {
                        Section("自定义代理") {
                            ForEach(store.customProfiles) { p in
                                Button {
                                    Task { await store.selectProfile(id: p.id) }
                                } label: {
                                    HStack {
                                        Text("\(p.name) (\(p.protocolType.label))")
                                        if p.id == profile.id { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        }
                    }
                    Section("内置出口") {
                        ForEach(store.builtinProfiles) { p in
                            Button {
                                Task { await store.selectProfile(id: p.id) }
                            } label: {
                                HStack {
                                    Text(p.name)
                                    if p.id == profile.id { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        onOpenProxiesTab()
                    } label: {
                        Label("管理或新增代理服务器…", systemImage: "plus.circle")
                    }
                } label: {
                    Label("切换代理", systemImage: "arrow.triangle.swap")
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.20), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.white)
                }

                Button {
                    Task { _ = await store.testProfile(profile) }
                } label: {
                    HStack(spacing: 5) {
                        if isTesting {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "bolt.horizontal.fill")
                        }
                        Text(isTesting ? "测速中" : "测速")
                    }
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(.white)
                }
                .disabled(isTesting)
            }
        }
        .padding(18)
        .background(AppTheme.heroGradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var urlEntryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("打开网页")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .foregroundStyle(.secondary)

                TextField("输入网址或内网 IP（支持上传下载）", text: $urlInput)
                    .font(.subheadline.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .onSubmit { openEnteredURL() }

                if !urlInput.isEmpty {
                    Button { urlInput = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            Button {
                openEnteredURL()
            } label: {
                Label("通过当前代理打开浏览器", systemImage: "safari.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
        }
        .pveCard()
    }

    private var quickOptionsCard: some View {
        VStack(spacing: 10) {
            Toggle(isOn: $store.isIncognito) {
                Label("无痕浏览模式（不保存 Cookie 与历史）", systemImage: "eye.slash")
                    .font(.subheadline)
            }
            Divider()
            Toggle(isOn: $store.allowSelfSignedWebCert) {
                Label("允许自签名 HTTPS 网页证书", systemImage: "checkmark.shield")
                    .font(.subheadline)
            }
            Divider()
            Toggle(isOn: $store.defaultDesktopMode) {
                Label("默认使用桌面版 User-Agent", systemImage: "desktopcomputer")
                    .font(.subheadline)
            }
        }
        .pveCard()
    }

    private var bookmarksSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("常用书签 (\(store.bookmarks.count))")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showAddBookmark = true
                } label: {
                    Label("添加", systemImage: "plus")
                        .font(.caption.weight(.bold))
                }
            }
            .padding(.horizontal, 2)

            if store.bookmarks.isEmpty {
                Text("暂无书签，点击右上角添加常用网址")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                    .pveCard()
            } else {
                LazyVGrid(columns: bookmarkColumns, spacing: 12) {
                    ForEach(store.bookmarks) { bm in
                        Button {
                            if let url = URL(string: bm.url) {
                                onOpenBrowser(url)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(Color.teal.opacity(0.16))
                                            .frame(width: 32, height: 32)
                                        Image(systemName: "bookmark.fill")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.teal)
                                    }
                                    Spacer()
                                    Menu {
                                        Button("打开") {
                                            if let url = URL(string: bm.url) { onOpenBrowser(url) }
                                        }
                                        Button("复制链接") {
                                            UIPasteboard.general.string = bm.url
                                        }
                                        Divider()
                                        Button("删除", role: .destructive) {
                                            store.deleteBookmark(id: bm.id)
                                        }
                                    } label: {
                                        Image(systemName: "ellipsis")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .frame(width: 24, height: 24)
                                    }
                                }
                                Text(bm.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(bm.hostDisplay)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .pveCard(padding: 13, cornerRadius: 16)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var recentVisitsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近访问")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("清空") {
                    store.clearRecentURLs()
                }
                .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 2)

            VStack(spacing: 0) {
                ForEach(Array(store.recentURLs.enumerated()), id: \.element) { idx, raw in
                    if idx > 0 { Divider() }
                    HStack(spacing: 8) {
                        Button {
                            if let url = URL(string: raw) {
                                onOpenBrowser(url)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "clock")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(raw)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                            }
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                store.deleteRecentURL(raw)
                            }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(Color.secondary.opacity(0.75))
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("删除此条访问记录")
                    }
                    .contextMenu {
                        Button {
                            if let url = URL(string: raw) {
                                onOpenBrowser(url)
                            }
                        } label: {
                            Label("打开", systemImage: "safari")
                        }
                        Button {
                            UIPasteboard.general.string = raw
                        } label: {
                            Label("复制链接", systemImage: "doc.on.doc")
                        }
                        Divider()
                        Button(role: .destructive) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                store.deleteRecentURL(raw)
                            }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
            .pveCard(padding: 14, cornerRadius: 18)
        }
    }

    private func openEnteredURL() {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            onOpenBrowser(nil)
            return
        }
        if let normalized = ProxyWebStore.normalizeInputURL(trimmed), let url = URL(string: normalized) {
            onOpenBrowser(url)
        }
    }
}

// MARK: - Tab 1: Proxy Profiles Manager

private struct ProxyProfilesView: View {
    @ObservedObject private var store = ProxyWebStore.shared
    @State private var showAddSheet = false
    @State private var editingProfile: ProxyProfile? = nil

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 14) {
                    SectionLabelRow(
                        title: "自定义代理服务器 (\(store.customProfiles.count))",
                        trailing: "支持 SOCKS5 / HTTP / HTTPS"
                    )

                    if store.customProfiles.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "network.badge.shield.half.filled")
                                .font(.largeTitle)
                                .foregroundStyle(.teal)
                            Text("尚未添加自定义代理")
                                .font(.headline)
                            Text("支持配置公网代理或 Tailscale 内网/子网代理地址，并支持账号密码认证与一键测速。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button {
                                showAddSheet = true
                            } label: {
                                Label("添加代理服务器", systemImage: "plus")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .pveCard()
                    } else {
                        ForEach(store.customProfiles) { profile in
                            profileCard(profile)
                        }
                    }

                    SectionLabelRow(title: "内置无代理出口", trailing: "无需外部代理")

                    ForEach(store.builtinProfiles) { profile in
                        profileCard(profile)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("代理配置")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAddSheet = true
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                ProxyProfileEditSheet(existing: nil)
            }
            .sheet(item: $editingProfile) { p in
                ProxyProfileEditSheet(existing: p)
            }
        }
    }

    private func profileCard(_ profile: ProxyProfile) -> some View {
        let isActive = profile.id == store.activeProfile.id
        let isTesting = store.testingProfileIds.contains(profile.id)
        let testRes = store.testResults[profile.id]

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    Task { await store.selectProfile(id: profile.id) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(profile.name)
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Text(profile.protocolType.label)
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(profile.protocolType.badgeColor)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(profile.protocolType.badgeColor.opacity(0.14), in: Capsule())

                                Text(profile.transportMode.shortLabel)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(profile.transportMode.tintColor)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(profile.transportMode.tintColor.opacity(0.14), in: Capsule())
                            }

                            Text(profile.endpointSummary)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !profile.isBuiltin {
                    Menu {
                        Button("设为当前代理") {
                            Task { await store.selectProfile(id: profile.id) }
                        }
                        Button("编辑") {
                            editingProfile = profile
                        }
                        Button("复制") {
                            Task { await store.duplicateProfile(profile) }
                        }
                        Divider()
                        Button("删除", role: .destructive) {
                            Task { await store.deleteProfile(id: profile.id) }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(AppTheme.cardElevated, in: Circle())
                    }
                }
            }

            Divider()

            HStack {
                if let res = testRes {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(res.reachable ? Color.green : Color.red)
                            .frame(width: 7, height: 7)
                        Text(res.reachable ? "\(res.latencyMs) ms · 经 \(res.usedRoute)" : res.error)
                            .font(.caption2.monospaced())
                            .foregroundStyle(res.reachable ? Color.secondary : Color.red)
                            .lineLimit(1)
                    }
                } else {
                    Text(isActive ? "当前生效中" : "点击选择或测速")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    Task { _ = await store.testProfile(profile) }
                } label: {
                    HStack(spacing: 4) {
                        if isTesting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "bolt.horizontal")
                        }
                        Text(isTesting ? "测速中" : "测速")
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(AppTheme.cardElevated, in: Capsule())
                }
                .disabled(isTesting)
            }
        }
        .pveCard(padding: 14, cornerRadius: 18)
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(isActive ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1.2)
        )
    }
}

private struct ProxyProfileEditSheet: View {
    let existing: ProxyProfile?

    @ObservedObject private var store = ProxyWebStore.shared
    @ObservedObject private var tailscale = UnifiedTailscaleStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var protocolType: ProxyProtocolType = .socks5
    @State private var transportMode: ProxyTransportMode = .auto
    @State private var host: String = ""
    @State private var portText: String = "1080"
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var allowInsecureTLS: Bool = false
    @State private var showPeerPicker = false
    @State private var testResult: ProxyTestResult? = nil
    @State private var isTesting = false
    @State private var validationError: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("备注名称（如：家里旁路由 / 公网代理）", text: $name)

                    Picker("代理协议", selection: $protocolType) {
                        ForEach(ProxyProtocolType.customProtocols) { proto in
                            Text(proto.label).tag(proto)
                        }
                    }
                    .onChange(of: protocolType) { newProto in
                        if existing == nil {
                            portText = "\(newProto.defaultPort)"
                        }
                    }

                    Picker("连接代理的出口路径", selection: $transportMode) {
                        ForEach(ProxyTransportMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                }

                Section {
                    HStack {
                        TextField("主机 IP 或域名（支持 100.x / 192.168.x / 公网）", text: $host)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                    }

                    if !tailscale.status.peers.isEmpty {
                        Button {
                            showPeerPicker = true
                        } label: {
                            Label("从 Tailnet 在线设备选填 IP (\(tailscale.status.peers.count))", systemImage: "network.badge.shield.half.filled")
                                .font(.subheadline)
                        }
                    }

                    TextField("端口（如 7890 / 1080 / 8080）", text: $portText)
                        .keyboardType(.numberPad)
                        .font(.subheadline.monospaced())

                    if protocolType == .https {
                        Toggle("允许自签名 HTTPS 代理证书", isOn: $allowInsecureTLS)
                    }
                } header: {
                    Text("代理服务器地址")
                } footer: {
                    Text("选择「自动」时：100.x / *.ts.net 自动走 Tailscale；内网 IP 先尝试局域网直连，失败自动回退 Tailscale 子网路由；公网地址优先直连。")
                }

                Section("认证凭据（可选）") {
                    TextField("用户名（无密码留空）", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("密码（安全存入 iOS 钥匙串）", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    Button {
                        Task { await runConnectionTest() }
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "bolt.horizontal.fill")
                            }
                            Text(isTesting ? "正在测试连通性…" : "测试代理连通性")
                        }
                    }
                    .disabled(isTesting || host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let res = testResult {
                        HStack(spacing: 8) {
                            Image(systemName: res.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(res.reachable ? Color.green : Color.red)
                            Text(res.reachable ? res.message : res.error)
                                .font(.caption)
                                .foregroundStyle(res.reachable ? Color.primary : Color.red)
                        }
                    }

                    if let err = validationError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加代理服务器" : "编辑代理服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        Task { await save() }
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                if let p = existing {
                    name = p.name
                    protocolType = p.protocolType == .builtin ? .socks5 : p.protocolType
                    transportMode = p.transportMode
                    host = p.host
                    portText = "\(p.port)"
                    username = p.username
                    password = store.loadPassword(for: p.id)
                    allowInsecureTLS = p.allowInsecureTLS
                }
            }
            .sheet(isPresented: $showPeerPicker) {
                NavigationStack {
                    List(tailscale.status.peers) { peer in
                        Button {
                            if let ip = peer.ips.first, !ip.isEmpty {
                                host = ip
                                if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    name = peer.hostName
                                }
                            }
                            showPeerPicker = false
                        } label: {
                            HStack {
                                Circle()
                                    .fill(peer.online ? Color.green : Color.gray.opacity(0.4))
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.hostName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(peer.ips.joined(separator: " · "))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                    }
                    .navigationTitle("选择 Tailnet 节点")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("取消") { showPeerPicker = false }
                        }
                    }
                }
            }
        }
    }

    private func buildDraftProfile() -> ProxyProfile? {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else {
            validationError = "请输入代理服务器地址"
            return nil
        }
        guard let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(port) else {
            validationError = "端口必须是 1 到 65535 之间的整数"
            return nil
        }
        validationError = nil
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProxyProfile(
            id: existing?.id ?? UUID().uuidString,
            name: cleanName.isEmpty ? "\(protocolType.label) \(cleanHost)" : cleanName,
            protocolType: protocolType,
            transportMode: transportMode,
            host: cleanHost,
            port: port,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            allowInsecureTLS: allowInsecureTLS,
            isBuiltin: false
        )
    }

    private func runConnectionTest() async {
        guard let draft = buildDraftProfile() else { return }
        isTesting = true
        testResult = await store.testProfile(draft, overridePassword: password)
        isTesting = false
    }

    private func save() async {
        guard let draft = buildDraftProfile() else { return }
        let isNew = (existing == nil)
        await store.saveProfile(draft, password: password)
        if isNew {
            await store.selectProfile(id: draft.id)
        }
        dismiss()
    }
}

// MARK: - Tab 2: Downloads Manager View

private struct ProxyDownloadsTabView: View {
    @ObservedObject private var downloadManager = ProxyDownloadManager.shared
    @State private var showClearConfirm = false

    var body: some View {
        NavigationStack {
            ProxyDownloadsListContent()
                .navigationTitle("下载管理")
                .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
                .toolbar {
                    if !downloadManager.items.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("清理") {
                                showClearConfirm = true
                            }
                        }
                    }
                }
                .confirmationDialog("清理下载记录", isPresented: $showClearConfirm) {
                    Button("仅清空历史记录（保留本地文件）") {
                        downloadManager.clearFinishedItems(deleteFiles: false)
                    }
                    Button("清空记录并删除本地文件", role: .destructive) {
                        downloadManager.clearFinishedItems(deleteFiles: true)
                    }
                    Button("取消", role: .cancel) {}
                }
        }
    }
}

struct ProxyDownloadsListContent: View {
    @ObservedObject private var downloadManager = ProxyDownloadManager.shared
    @State private var previewURL: URL? = nil
    @State private var shareURL: URL? = nil
    @State private var savingPhotoItemID: String? = nil
    @State private var photoAlertTitle: String = ""
    @State private var photoAlertMessage: String = ""
    @State private var showPhotoAlert: Bool = false

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已与 iOS「文件」App 互通")
                            .font(.caption.bold())
                        Text("保存路径：我的 iPhone → OmniDesk → Downloads")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .pveCard(padding: 12, cornerRadius: 16)

                if downloadManager.items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary)
                        Text("暂无下载文件")
                            .font(.headline)
                        Text("在代理浏览器中点击任意文件下载链接，任务将自动接管并显示实时进度。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 44)
                    .pveCard()
                } else {
                    ForEach(downloadManager.items) { item in
                        downloadCard(item)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .sheet(isPresented: Binding(get: { previewURL != nil }, set: { if !$0 { previewURL = nil } })) {
            if let url = previewURL {
                QuickLookPreviewSheet(url: url)
                    .ignoresSafeArea()
            }
        }
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
            if let url = shareURL {
                FileShareActivitySheet(items: [url])
            }
        }
        .alert(photoAlertTitle, isPresented: $showPhotoAlert) {
            Button("确定", role: .cancel) {}
        } message: {
            Text(photoAlertMessage)
        }
    }

    private func downloadCard(_ item: ProxyDownloadItem) -> some View {
        let localURL = downloadManager.fileURL(for: item)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(statusColor(item.state).opacity(0.16))
                        .frame(width: 38, height: 38)
                    Image(systemName: statusIcon(item.state))
                        .foregroundStyle(statusColor(item.state))
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.filename)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    if item.state == .downloading {
                        if let statusText = item.statusText, !statusText.isEmpty {
                            Text(statusText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            let sizeText = item.totalBytes > 0
                                ? "\(Formatters.bytes(item.receivedBytes)) / \(Formatters.bytes(item.totalBytes))"
                                : "已下载 \(Formatters.bytes(item.receivedBytes))"
                            Text(sizeText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } else if item.state == .completed {
                        Text("\(Formatters.bytes(item.totalBytes)) · 已完成")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.green)
                    } else {
                        Text(item.errorMessage ?? "已中断")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }

                Spacer()

                if item.state == .downloading {
                    Button("取消", role: .destructive) {
                        downloadManager.cancelDownload(id: item.id)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else {
                    Menu {
                        if let localURL {
                            Button {
                                previewURL = localURL
                            } label: {
                                Label("预览文件", systemImage: "eye")
                            }
                            if item.canSaveToPhotos {
                                Button {
                                    saveToPhotos(item: item, url: localURL)
                                } label: {
                                    Label("保存到相册", systemImage: "photo.on.rectangle.angled")
                                }
                            }
                            Button {
                                shareURL = localURL
                            } label: {
                                Label("分享 / 另存为", systemImage: "square.and.arrow.up")
                            }
                        }
                        if !item.sourceURL.isEmpty {
                            Button {
                                UIPasteboard.general.string = item.sourceURL
                            } label: {
                                Label("复制下载链接", systemImage: "link")
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            downloadManager.deleteItem(id: item.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(AppTheme.cardElevated, in: Circle())
                    }
                }
            }

            if item.state == .downloading {
                if item.hasDeterminateProgress {
                    ProgressView(value: item.progress)
                        .tint(.accentColor)
                } else {
                    ProgressView()
                }
            } else if item.state == .completed, let localURL {
                HStack(spacing: 8) {
                    Button {
                        previewURL = localURL
                    } label: {
                        Label("预览", systemImage: "eye")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if item.canSaveToPhotos {
                        Button {
                            saveToPhotos(item: item, url: localURL)
                        } label: {
                            if savingPhotoItemID == item.id {
                                ProgressView()
                                    .controlSize(.mini)
                                    .frame(maxWidth: .infinity)
                            } else {
                                Label("存相册", systemImage: "photo.on.rectangle.angled")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(.teal)
                        .controlSize(.small)
                        .disabled(savingPhotoItemID == item.id)
                    }

                    Button {
                        shareURL = localURL
                    } label: {
                        Label("分享", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .pveCard(padding: 14, cornerRadius: 18)
    }

    private func saveToPhotos(item: ProxyDownloadItem, url: URL) {
        savingPhotoItemID = item.id
        Task {
            defer { savingPhotoItemID = nil }
            do {
                try await downloadManager.saveVideoToPhotos(url: url)
                photoAlertTitle = "已保存到相册"
                photoAlertMessage = "「\(item.filename)」已成功添加到系统「照片」App。"
                showPhotoAlert = true
            } catch {
                photoAlertTitle = "保存相册失败"
                photoAlertMessage = error.localizedDescription
                showPhotoAlert = true
            }
        }
    }

    private func statusColor(_ state: ProxyDownloadState) -> Color {
        switch state {
        case .downloading: return .blue
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .orange
        }
    }

    private func statusIcon(_ state: ProxyDownloadState) -> String {
        switch state {
        case .downloading: return "arrow.down.circle.fill"
        case .completed: return "doc.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle.fill"
        }
    }
}
