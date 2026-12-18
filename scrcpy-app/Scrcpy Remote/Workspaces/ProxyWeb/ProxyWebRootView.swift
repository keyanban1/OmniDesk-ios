import SwiftUI
import UIKit
import WebKit
import QuickLook

struct ProxyWebRootView: View {
    @StateObject private var store = ProxyWebStore.shared
    @State private var address: String = ""
    @State private var url: URL = URL(string: "about:blank")!
    @State private var incognito = false
    @State private var editingProfile: ProxyProfile?
    @State private var showProfileEditor = false
    @State private var previewURL: URL?

    var body: some View {
        NavigationStack {
            TabView {
                browseTab.tabItem { Label("浏览", systemImage: "safari") }
                profilesTab.tabItem { Label("代理配置", systemImage: "slider.horizontal.3") }
                downloadsTab.tabItem { Label("下载", systemImage: "arrow.down.circle") }
            }
            .navigationTitle("ProxyWeb")
            .navigationBarTitleDisplayMode(.inline)
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { relayStatus } }
            .sheet(isPresented: $showProfileEditor) {
                ProxyProfileEditSheet(store: store, profile: editingProfile)
            }
            .task {
                if !BridgeClient.shared.isStarted { try? BridgeClient.shared.start() }
                if let profile = store.selectedProfile { await store.configure(profile) }
            }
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
        VStack(spacing: 10) {
            HStack {
                TextField("输入网址或搜索", text: $address)
                    .textInputAutocapitalization(.never).keyboardType(.URL)
                    .padding(10).background(AppTheme.cardElevated).cornerRadius(12)
                Button { openAddress() } label: { Image(systemName: "arrow.right.circle.fill").font(.title2) }
                Button { incognito.toggle() } label: { Image(systemName: incognito ? "eye.slash.fill" : "eye.fill") }
            }.padding(.horizontal)

            HStack {
                Circle().fill(store.relayState?.listening == true ? .green : .orange).frame(width: 8, height: 8)
                Text(store.statusMessage).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let profile = store.selectedProfile { Text(profile.name).font(.caption.weight(.semibold)) }
            }.padding(.horizontal)

            ProxyWebWKView(url: $url, profile: store.selectedProfile, relayPort: store.relayState?.localPort ?? 0, incognito: incognito)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(AppTheme.border))
                .padding(.horizontal).padding(.bottom, 8)
        }.background(AppTheme.canvas)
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
                        store.selectedProfileID = profile.id
                        store.persist()
                        Task { await store.configure(profile) }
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
        List {
            if ProxyDownloadManager.shared.downloads.isEmpty {
                VStack(spacing: 12) {
                    Spacer(minLength: 40)
                    Image(systemName: "arrow.down.circle").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("暂无下载").font(.headline)
                    Text("文件保存在 OmniDesk Downloads，可在 Files 中访问。")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity).listRowBackground(Color.clear)
            } else {
                ForEach(ProxyDownloadManager.shared.downloads) { record in
                    HStack(spacing: 12) {
                        Image(systemName: record.state == "已完成" ? "doc.fill" : "arrow.down.doc.fill")
                            .foregroundStyle(record.state == "已完成" ? .green : .orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.fileName).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(record.state).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let url = record.fileURL {
                            Button { previewURL = url } label: { Image(systemName: "eye") }.buttonStyle(.plain)
                            ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                        }
                    }.swipeActions {
                        Button(role: .destructive) { ProxyDownloadManager.shared.delete(record) } label: { Label("删除", systemImage: "trash") }
                    }
                }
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

    private func openAddress() {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if text.contains(".") && !text.contains("://") { text = "https://" + text }
        if let normalized = URL(string: text) { url = normalized }
    }
}

@available(iOS 16.0, *)
struct ProxyWebWKView: UIViewRepresentable {
    private static let canvasUIColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.043, green: 0.055, blue: 0.078, alpha: 1)
            : UIColor(red: 0.949, green: 0.961, blue: 0.976, alpha: 1)
    }

    @Binding var url: URL
    let profile: ProxyProfile?
    let relayPort: Int
    let incognito: Bool

    func makeCoordinator() -> ProxyWebBrowserCoordinator {
        ProxyWebBrowserCoordinator(allowInsecure: profile?.allowInsecureTls ?? false)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        if incognito {
            configuration.websiteDataStore = .nonPersistent()
        } else if #available(iOS 17.0, *) {
            if let identifier = UUID(uuidString: "A8D0C6A4-1186-4A2D-B5C5-6F81F10C31B0") {
                configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: identifier)
            }
        }
        if #available(iOS 17.0, *) {
            _ = relayPort
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = Self.canvasUIColor
        view.scrollView.isOpaque = false
        view.scrollView.backgroundColor = Self.canvasUIColor
        view.underPageBackgroundColor = Self.canvasUIColor
        view.allowsBackForwardNavigationGestures = true
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        view.backgroundColor = Self.canvasUIColor
        view.scrollView.backgroundColor = Self.canvasUIColor
        view.underPageBackgroundColor = Self.canvasUIColor
        if view.url != url { view.load(URLRequest(url: url)) }
    }
}
