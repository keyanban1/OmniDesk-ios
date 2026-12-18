import SwiftUI
import UIKit
import WebKit
import Network
import QuickLook

struct ProxyWebRootView: View {
    private enum ProxyWebSection: Hashable { case browse, profiles, downloads }

    @StateObject private var store = ProxyWebStore.shared
    @StateObject private var browser = ProxyWebBrowserModel()
    @State private var selectedSection: ProxyWebSection = .browse
    @State private var editingProfile: ProxyProfile?
    @State private var showProfileEditor = false
    @State private var previewURL: URL?
    @State private var switchingProfileID: UUID?

    var body: some View {
        NavigationStack {
            proxyWebTabs
            .navigationTitle("ProxyWeb")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { relayStatus } }
            .sheet(isPresented: $showProfileEditor) {
                ProxyProfileEditSheet(store: store, profile: editingProfile)
            }
            .task {
                if !BridgeClient.shared.isStarted { try? BridgeClient.shared.start() }
                await applySelectedProfile()
            }
            .onChange(of: store.selectedProfileID) { _ in
                Task { await applySelectedProfile() }
            }
            .onChange(of: store.relayState?.localPort) { _ in
                browser.configure(profile: store.selectedProfile, relayPort: store.relayState?.localPort ?? 0)
            }
        }
    }

    private var proxyWebTabs: some View {
        TabView(selection: $selectedSection) {
            browseTab
                .tabItem { Label("浏览", systemImage: "safari") }
                .tag(ProxyWebSection.browse)
            profilesTab
                .tabItem { Label("代理配置", systemImage: "slider.horizontal.3") }
                .tag(ProxyWebSection.profiles)
            downloadsTab
                .tabItem { Label("下载", systemImage: "arrow.down.circle") }
                .tag(ProxyWebSection.downloads)
        }
    }

    private var relayStatus: some View {
        HStack(spacing: 6) {
            Circle().fill(store.relayState?.listening == true ? Color.green : .orange).frame(width: 8, height: 8)
            Text(store.relayState?.listening == true ? "已连接" : "连接中")
                .font(.caption2.weight(.semibold))
        }
    }

    private var browseTab: some View {
        VStack(spacing: 12) {
            proxyControlDeck
                .padding(.horizontal)
                .padding(.top, 4)

            HStack(spacing: 8) {
                TextField("输入网址或搜索", text: $browser.address)
                    .textInputAutocapitalization(.never).keyboardType(.URL)
                    .submitLabel(.go).onSubmit { browser.openAddress() }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(AppTheme.cardElevated, in: Capsule())
                    .overlay(Capsule().stroke(AppTheme.border))
                Button { browser.openAddress() } label: {
                    Image(systemName: "arrow.up.right.circle.fill")
                        .font(.system(size: 30, weight: .semibold))
                }
                .accessibilityLabel("打开地址")
            }
            .padding(.horizontal)

            if let activeTab = browser.activeTab {
                ProxyWebProgressBar(tab: activeTab)
                    .padding(.horizontal)
            } else {
                Color.clear.frame(height: 2).padding(.horizontal)
            }

            HStack(spacing: 18) {
                Button { browser.goBack() } label: { Image(systemName: "chevron.left") }.disabled(!(browser.activeTab?.canGoBack ?? false))
                Button { browser.goForward() } label: { Image(systemName: "chevron.right") }.disabled(!(browser.activeTab?.canGoForward ?? false))
                Button { browser.reloadOrStop() } label: { Image(systemName: browser.activeTab?.isLoading == true ? "xmark" : "arrow.clockwise") }
                Spacer()
                Button { browser.toggleDesktopMode() } label: {
                    Label(browser.activeTab?.isDesktopMode == true ? "桌面版" : "手机版", systemImage: "desktopcomputer")
                        .labelStyle(.titleAndIcon).font(.caption)
                }
                Button { browser.toggleIncognito() } label: { Image(systemName: browser.incognito ? "eye.slash.fill" : "eye.fill") }
                Button { browser.openNewTab() } label: { Image(systemName: "plus.square") }
                Button { browser.showingTabs.toggle() } label: { Text("\(browser.tabs.count)").font(.caption.weight(.bold)).padding(6).background(AppTheme.cardElevated, in: Circle()) }
            }
            .buttonStyle(.plain)
            .font(.body.weight(.semibold))
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke(AppTheme.border))
            .padding(.horizontal)
            .id(browser.navigationRevision)

            if browser.showingTabs {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(browser.tabs) { tab in
                            HStack(spacing: 6) {
                                Button { browser.select(tab) } label: {
                                    Text(tab.title.isEmpty ? "新标签页" : tab.title).lineLimit(1).frame(maxWidth: 140)
                                }.buttonStyle(.plain)
                                Button { browser.close(tab) } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                            }
                            .font(.caption).padding(.horizontal, 10).padding(.vertical, 7)
                            .background(tab.id == browser.activeTab?.id ? AppTheme.cardElevated : Color.clear, in: Capsule())
                            .overlay(Capsule().stroke(AppTheme.border))
                        }
                    }.padding(.horizontal).id(browser.navigationRevision)
                }
            }

            HStack(spacing: 6) {
                Circle().fill(store.relayState?.listening == true ? .green : .orange).frame(width: 8, height: 8)
                Text(browser.proxyWarning ?? store.statusMessage).font(.caption).foregroundStyle(browser.proxyWarning == nil ? Color.secondary : Color.orange).lineLimit(1)
                Spacer()
                if let profile = store.selectedProfile { Text(profile.name).font(.caption.weight(.semibold)).lineLimit(1) }
            }.padding(.horizontal)

            downloadShelf

            if let warning = browser.proxyWarning {
                VStack(spacing: 12) {
                    Image(systemName: "network.slash")
                        .font(.system(size: 38))
                        .foregroundColor(.orange)
                    Text("无法安全代理")
                        .font(.headline)
                    Text(warning)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let tab = browser.activeTab {
                ProxyWebWKView(webView: tab.webView)
                    .id(tab.id)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(AppTheme.border))
                    .padding(.horizontal).padding(.bottom, 8)
            }
        }.background(AppTheme.canvas)
    }

    private var proxyControlDeck: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill((store.relayState?.listening == true ? Color.green : Color.orange).opacity(0.16))
                    Image(systemName: store.relayState?.listening == true ? "shield.checkered" : "network.badge.exclamationmark")
                        .foregroundStyle(store.relayState?.listening == true ? .green : .orange)
                }
                .frame(width: 38, height: 38)

                VStack(alignment: .leading, spacing: 2) {
                    Text(store.selectedProfile?.name ?? "选择代理")
                        .font(.headline)
                    Text(store.selectedProfile.map { "\($0.mode.label) · \($0.transport.label)" } ?? "未选择配置")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { selectedSection = .profiles } label: {
                    Label("管理", systemImage: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(store.profiles) { profile in
                        Button { activateQuickProfile(profile) } label: {
                            HStack(spacing: 6) {
                                if switchingProfileID == profile.id {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: profile.mode == .builtin ? "network" : "shield.lefthalf.filled")
                                }
                                Text(profile.name).lineLimit(1)
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 11).padding(.vertical, 8)
                            .background(store.selectedProfileID == profile.id ? Color.accentColor.opacity(0.18) : AppTheme.cardElevated, in: Capsule())
                            .overlay(Capsule().stroke(store.selectedProfileID == profile.id ? Color.accentColor.opacity(0.55) : AppTheme.border))
                        }
                        .buttonStyle(.plain)
                        .disabled(switchingProfileID != nil)
                    }
                    Button {
                        editingProfile = nil
                        showProfileEditor = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                            .padding(9)
                            .background(AppTheme.cardElevated, in: Circle())
                            .overlay(Circle().stroke(AppTheme.border))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("新建代理配置")
                }
            }
        }
        .padding(14)
        .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(AppTheme.border))
    }

    @ViewBuilder
    private var downloadShelf: some View {
        let active = ProxyDownloadManager.shared.downloads.filter { $0.state == "下载中" }
        if let download = active.first {
            Button { selectedSection = .downloads } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                        Text(download.fileName).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Spacer()
                        Text("\(Int(download.progressFraction * 100))%").font(.caption.monospacedDigit().weight(.bold))
                    }
                    ProgressView(value: download.progressFraction).tint(.accentColor)
                    HStack {
                        Text(download.byteProgressText).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if active.count > 1 { Text("另有 \(active.count - 1) 个下载").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .padding(12)
                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(AppTheme.border))
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
        }
    }

    private func activateQuickProfile(_ profile: ProxyProfile) {
        switchingProfileID = profile.id
        Task { @MainActor in
            let activated = await store.activate(profile)
            if activated {
                browser.configure(profile: store.selectedProfile, relayPort: store.relayState?.localPort ?? 0)
            }
            switchingProfileID = nil
        }
    }

    private var profilesTab: some View {
        List {
            Section {
                Button {
                    editingProfile = nil
                    showProfileEditor = true
                } label: {
                    Label("新建代理配置", systemImage: "plus.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .listRowBackground(Color.clear)
            }

            if store.profiles.isEmpty {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "network.slash")
                            .font(.system(size: 38))
                            .foregroundStyle(.secondary)
                        Text("暂无代理配置")
                            .font(.headline)
                        Text("新建代理，或恢复内置直连配置。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("恢复内置配置") { store.restoreBuiltins() }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .listRowBackground(Color.clear)
                }
            }

            ForEach(store.profiles) { profile in
                HStack {
                    Button {
                        Task { _ = await store.activate(profile) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(profile.name).font(.headline)
                                Text("\(profile.mode.label) · \(profile.transport.label)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if store.selectedProfileID == profile.id { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        }.padding(.vertical, 4)
                    }
                    Button { editingProfile = profile; showProfileEditor = true } label: {
                        Image(systemName: "pencil.circle")
                    }.buttonStyle(.plain)
                }
            }
            .onDelete { offsets in
                for index in offsets { store.delete(store.profiles[index]) }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { editingProfile = nil; showProfileEditor = true } label: { Image(systemName: "plus") }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AppTheme.canvas)
    }

    private var downloadsTab: some View {
        ScrollView {
            if ProxyDownloadManager.shared.downloads.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("暂无下载").font(.headline)
                    Text("通过代理下载的文件会显示在这里，并保存在 OmniDesk Downloads。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 88)
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(ProxyDownloadManager.shared.downloads) { record in
                        downloadCard(record)
                    }
                }
                .padding()
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !ProxyDownloadManager.shared.downloads.isEmpty {
                    Button("清空") { ProxyDownloadManager.shared.clear() }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(AppTheme.canvas)
        .quickLookPreview($previewURL)
    }

    private func downloadCard(_ record: ProxyDownloadRecord) -> some View {
        let isActive = record.state == "下载中"
        let isCompleted = record.state == "已完成"
        let tint: Color = isCompleted ? .green : (isActive ? .accentColor : .orange)
        let symbol = isCompleted ? "checkmark.circle.fill" : (isActive ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill")

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(tint)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(record.fileName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    Text(isActive ? "正在通过当前代理下载" : record.state)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if isActive {
                    Text("\(Int(record.progressFraction * 100))%")
                        .font(.caption.monospacedDigit().weight(.bold))
                        .foregroundStyle(tint)
                }
            }

            if isActive {
                ProgressView(value: record.progressFraction)
                    .tint(tint)
                Text(record.byteProgressText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                if let url = record.fileURL, isCompleted {
                    Button { previewURL = url } label: {
                        Label("预览", systemImage: "eye")
                    }
                    .buttonStyle(.bordered)

                    ShareLink(item: url) {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button(role: .destructive) {
                    ProxyDownloadManager.shared.delete(record)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("删除 \(record.fileName)")
            }
        }
        .padding(14)
        .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(AppTheme.border))
    }

    @MainActor
    private func applySelectedProfile() async {
        if let profile = store.selectedProfile { await store.configure(profile) }
        browser.configure(profile: store.selectedProfile, relayPort: store.relayState?.localPort ?? 0)
    }

}

@MainActor
final class ProxyWebTab: ObservableObject, Identifiable {
    let id = UUID()
    let webView: WKWebView
    @Published var title = "新标签页"
    @Published var address = ""
    @Published var isLoading = false
    @Published var estimatedProgress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isDesktopMode = false
    private var progressObservation: NSKeyValueObservation?

    init(webView: WKWebView, desktop: Bool) {
        self.webView = webView
        self.isDesktopMode = desktop
        self.estimatedProgress = webView.estimatedProgress
        self.progressObservation = webView.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] observedWebView, _ in
            DispatchQueue.main.async {
                self?.estimatedProgress = observedWebView.estimatedProgress
            }
        }
    }
}

@MainActor
final class ProxyWebBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    enum NavigationPolicy: Equatable {
        case allowed
        case blockedRelayUnavailable
        case blockedUnsupportedOS
    }

    private static let desktopUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"
    private static let websiteStoreID = UUID(uuidString: "A8D0C6A4-1186-4A2D-B5C5-6F81F10C31B0")!
    private static var persistentStore: WKWebsiteDataStore?

    @Published private(set) var tabs: [ProxyWebTab] = []
    @Published private(set) var activeTabID: UUID?
    @Published var address = ""
    @Published var incognito = false
    @Published var showingTabs = false
    @Published private(set) var proxyWarning: String?
    @Published private(set) var navigationRevision = 0

    private var profile: ProxyProfile?
    private var relayPort = 0
    private struct ActiveDownload {
        let record: ProxyDownloadRecord
        let destination: URL
        let progressObservation: NSKeyValueObservation
    }
    private var downloadDestinationRecords: [ObjectIdentifier: ActiveDownload] = [:]

    var activeTab: ProxyWebTab? { tabs.first(where: { $0.id == activeTabID }) }

    private var isNavigationAllowed: Bool {
        Self.navigationPolicy(profile: profile, relayPort: relayPort, iosMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion) == .allowed
    }

    static func navigationPolicy(profile: ProxyProfile?, relayPort: Int, iosMajorVersion: Int) -> NavigationPolicy {
        guard let profile else { return .blockedRelayUnavailable }
        if profile.mode == .builtin && profile.transport == .direct { return .allowed }
        guard iosMajorVersion >= 17 else { return .blockedUnsupportedOS }
        return relayPort > 0 ? .allowed : .blockedRelayUnavailable
    }

    override init() {
        super.init()
        openNewTab()
    }

    func configure(profile: ProxyProfile?, relayPort: Int) {
        let changed = self.profile != profile || self.relayPort != relayPort
        self.profile = profile
        self.relayPort = relayPort
        if #available(iOS 17.0, *) {
            if relayPort <= 0 {
                proxyWarning = "本地代理中继尚未就绪，已暂停浏览，避免请求绕过代理。"
            } else {
                proxyWarning = nil
            }
        } else if profile.map({ $0.mode != .builtin || $0.transport != .direct }) == true {
            proxyWarning = "当前系统为 iOS 16，WKWebView 不支持自定义代理。为避免请求绕过代理，浏览已暂停；请升级到 iOS 17 或更高版本。"
        } else {
            proxyWarning = nil
        }
        let policy = Self.navigationPolicy(profile: profile, relayPort: relayPort, iosMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        switch policy {
        case .allowed:
            proxyWarning = nil
        case .blockedRelayUnavailable:
            proxyWarning = "本地代理中继尚未就绪；不会以直连方式加载网页。"
        case .blockedUnsupportedOS:
            proxyWarning = "iOS 17 或更高版本才能将内置浏览器绑定到自定义代理。"
        }
        guard changed else { return }
        let saved = tabs.map { ($0.webView.url, $0.isDesktopMode) }
        tabs.removeAll()
        activeTabID = nil
        for (url, desktop) in saved {
            let tab = makeTab(desktop: desktop)
            tabs.append(tab)
            if let url { tab.webView.load(URLRequest(url: url)) }
        }
        if tabs.isEmpty { openNewTab() }
        if let activeTab { address = activeTab.webView.url?.absoluteString ?? "" }
    }

    func openNewTab(url: URL? = nil) {
        let tab = makeTab(desktop: activeTab?.isDesktopMode ?? false)
        tabs.append(tab)
        activeTabID = tab.id
        address = url?.absoluteString ?? ""
        if let url { tab.webView.load(URLRequest(url: url)) }
        showingTabs = false
    }

    func select(_ tab: ProxyWebTab) {
        guard tabs.contains(where: { $0.id == tab.id }) else { return }
        activeTabID = tab.id
        address = tab.webView.url?.absoluteString ?? ""
        showingTabs = false
    }

    func close(_ tab: ProxyWebTab) {
        guard let index = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        tab.webView.stopLoading()
        tab.webView.navigationDelegate = nil
        tab.webView.uiDelegate = nil
        tabs.remove(at: index)
        if tabs.isEmpty { openNewTab(); return }
        if activeTabID == tab.id { activeTabID = tabs[min(index, tabs.count - 1)].id }
        address = activeTab?.webView.url?.absoluteString ?? ""
    }

    func openAddress() {
        guard Self.navigationPolicy(profile: profile, relayPort: relayPort, iosMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion) == .allowed else { return }
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !text.contains("://") {
            text = text.contains(".") ? "https://" + text : "https://www.google.com/search?q=" + (text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text)
        }
        guard let url = URL(string: text), let tab = activeTab else { return }
        tab.webView.load(URLRequest(url: url))
    }

    func goBack() { guard isNavigationAllowed else { return }; if activeTab?.webView.canGoBack == true { activeTab?.webView.goBack() } }
    func goForward() { guard isNavigationAllowed else { return }; if activeTab?.webView.canGoForward == true { activeTab?.webView.goForward() } }
    func reloadOrStop() {
        guard isNavigationAllowed else { return }
        guard let webView = activeTab?.webView else { return }
        if webView.isLoading { webView.stopLoading() } else { webView.reload() }
    }

    func toggleDesktopMode() {
        guard isNavigationAllowed else { return }
        guard let tab = activeTab else { return }
        tab.isDesktopMode.toggle()
        tab.webView.customUserAgent = tab.isDesktopMode ? Self.desktopUA : nil
        if let url = tab.webView.url { tab.webView.load(URLRequest(url: url)) }
        navigationRevision &+= 1
    }

    func toggleIncognito() {
        incognito.toggle()
        let saved = tabs.map { ($0.webView.url, $0.isDesktopMode) }
        tabs.removeAll()
        activeTabID = nil
        for (url, desktop) in saved {
            let tab = makeTab(desktop: desktop)
            tabs.append(tab)
            if let url { tab.webView.load(URLRequest(url: url)) }
        }
        if tabs.isEmpty { openNewTab() }
    }

    private func makeTab(desktop: Bool, configuration suppliedConfiguration: WKWebViewConfiguration? = nil) -> ProxyWebTab {
        let configuration = suppliedConfiguration ?? WKWebViewConfiguration()
        if suppliedConfiguration == nil {
            configuration.websiteDataStore = websiteDataStore()
            configuration.defaultWebpagePreferences.preferredContentMode = desktop ? .desktop : .mobile
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = desktop ? Self.desktopUA : nil
        webView.isOpaque = false
        webView.backgroundColor = Self.canvasUIColor
        webView.scrollView.isOpaque = false
        webView.scrollView.backgroundColor = Self.canvasUIColor
        webView.underPageBackgroundColor = Self.canvasUIColor
        return ProxyWebTab(webView: webView, desktop: desktop)
    }

    private func websiteDataStore() -> WKWebsiteDataStore {
        if incognito {
            let store = WKWebsiteDataStore.nonPersistent()
            if #available(iOS 17.0, *), relayPort > 0, let port = NWEndpoint.Port(rawValue: UInt16(relayPort)) {
                store.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: NWEndpoint.hostPort(host: .ipv4(.loopback), port: port))]
            }
            return store
        }
        if #available(iOS 17.0, *) {
            let store = Self.persistentStore ?? WKWebsiteDataStore(forIdentifier: Self.websiteStoreID)
            Self.persistentStore = store
            if relayPort > 0, let port = NWEndpoint.Port(rawValue: UInt16(relayPort)) {
                store.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: NWEndpoint.hostPort(host: .ipv4(.loopback), port: port))]
            } else {
                store.proxyConfigurations = []
            }
            return store
        }
        return WKWebsiteDataStore.default()
    }

    private static var canvasUIColor: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.043, green: 0.055, blue: 0.078, alpha: 1)
                : UIColor(red: 0.949, green: 0.961, blue: 0.976, alpha: 1)
        }
    }

    private func tab(for webView: WKWebView) -> ProxyWebTab? { tabs.first(where: { $0.webView === webView }) }
    private func sync(_ webView: WKWebView) {
        guard let tab = tab(for: webView) else { return }
        tab.title = webView.title ?? webView.url?.host ?? "新标签页"
        tab.address = webView.url?.absoluteString ?? ""
        tab.isLoading = webView.isLoading
        tab.canGoBack = webView.canGoBack
        tab.canGoForward = webView.canGoForward
        if activeTabID == tab.id { address = tab.address }
        navigationRevision &+= 1
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { sync(webView) }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { sync(webView) }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { sync(webView) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { sync(webView) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { sync(webView) }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let parent = tab(for: webView) else { return nil }
        let child = makeTab(desktop: parent.isDesktopMode, configuration: configuration)
        tabs.append(child)
        activeTabID = child.id
        return child.webView
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let tab = tab(for: webView) { close(tab) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload { decisionHandler(.download) } else { decisionHandler(.allow) }
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if profile?.allowInsecureTls == true, challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else { completionHandler(.performDefaultHandling, nil) }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let record = ProxyDownloadManager.shared.begin(fileName: suggestedFilename)
        let destination = ProxyDownloadManager.shared.destination(for: record)
        let identifier = ObjectIdentifier(download)
        let observation = download.progress.observe(\.fractionCompleted, options: [.initial, .new]) { [weak self] progress, _ in
            let completed = progress.completedUnitCount
            let total = progress.totalUnitCount
            Task { @MainActor [weak self] in
                guard self?.downloadDestinationRecords[identifier] != nil else { return }
                ProxyDownloadManager.shared.updateProgress(record, completedUnitCount: completed, totalUnitCount: total)
            }
        }
        downloadDestinationRecords[identifier] = ActiveDownload(record: record, destination: destination, progressObservation: observation)
        ProxyDownloadManager.shared.updateProgress(record, completedUnitCount: download.progress.completedUnitCount, totalUnitCount: download.progress.totalUnitCount)
        completionHandler(destination)
    }
    func downloadDidFinish(_ download: WKDownload) {
        if let pair = downloadDestinationRecords.removeValue(forKey: ObjectIdentifier(download)) { ProxyDownloadManager.shared.completed(pair.record, destination: pair.destination) }
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let pair = downloadDestinationRecords.removeValue(forKey: ObjectIdentifier(download)) { ProxyDownloadManager.shared.failed(pair.record, destination: pair.destination, error: error) }
    }
}

private struct ProxyWebProgressBar: View {
    @ObservedObject var tab: ProxyWebTab

    var body: some View {
        ProgressView(value: tab.estimatedProgress)
            .progressViewStyle(.linear)
            .tint(.accentColor)
            .frame(height: 2)
            .opacity(tab.isLoading ? 1 : 0)
            .accessibilityLabel("网页加载进度")
    }
}

@available(iOS 16.0, *)
struct ProxyWebWKView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView {
        webView.removeFromSuperview()
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
