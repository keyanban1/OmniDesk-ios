//
//  ProxyBrowserView.swift
//  OmniDesk
//
//  Full-screen multi-tab browser UI for ProxyWeb with quick proxy switcher,
//  editable URL bar, live download badge, tab manager, and bookmark capture.
//

import SwiftUI
import WebKit
import UIKit

private struct ProxyWebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        container.backgroundColor = .systemBackground
        attach(webView, to: container)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if uiView.subviews.first !== webView {
            for sub in uiView.subviews {
                sub.removeFromSuperview()
            }
            attach(webView, to: uiView)
        }
    }

    private func attach(_ wv: WKWebView, to container: UIView) {
        wv.removeFromSuperview()
        wv.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: container.topAnchor),
            wv.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            wv.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])
    }
}

struct ProxyBrowserView: View {
    let initialURL: URL?

    @StateObject private var engine = ProxyBrowserEngine()
    @ObservedObject private var store = ProxyWebStore.shared
    @ObservedObject private var downloadManager = ProxyDownloadManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var addressText: String = ""
    @FocusState private var isAddressFocused: Bool
    @State private var showTabSwitcher = false
    @State private var showDownloadsSheet = false
    @State private var showSniffedMediaSheet = false
    @State private var showFingerprintSheet = false

    var body: some View {
        ZStack {
            AppTheme.canvas.ignoresSafeArea()

            VStack(spacing: 0) {
                topAddressBar

                ZStack {
                    if let tab = engine.activeTab {
                        ProxyActiveTabContent(
                            tab: tab,
                            onRetry: { engine.reloadOrStop() }
                        )
                    } else {
                        AppTheme.canvas
                    }

                    if engine.isPreparingRelay {
                        VStack(spacing: 12) {
                            ProgressView()
                            Text("正在配置代理通道…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(24)
                        .pveCard()
                    } else if let err = engine.relayErrorMessage {
                        VStack(spacing: 12) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.title)
                                .foregroundStyle(.orange)
                            Text("代理通道暂不可用")
                                .font(.headline)
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("重试") {
                                engine.retryRelaySetup()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(22)
                        .pveCard()
                        .padding(.horizontal, 24)
                    }

                    if let toast = engine.toastMessage {
                        VStack {
                            Text(toast)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.black.opacity(0.80)))
                                .padding(.top, 12)
                            Spacer()
                        }
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomToolbar
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .onAppear {
            addressText = initialURL?.absoluteString ?? ""
            engine.start(initialURL: initialURL)
        }
        .onDisappear {
            engine.teardown()
        }
        .onChange(of: engine.activeTabId) { _ in
            if !isAddressFocused, let url = engine.activeTab?.urlString {
                addressText = url
            }
        }
        .sheet(isPresented: $showTabSwitcher) {
            ProxyTabSwitcherSheet(
                engine: engine,
                onSelect: { tab in
                    engine.selectTab(tab)
                    addressText = tab.urlString
                    showTabSwitcher = false
                },
                onNewTab: {
                    let tab = engine.openNewTab(url: nil, switchToTab: true)
                    addressText = tab.urlString
                    showTabSwitcher = false
                    isAddressFocused = true
                }
            )
        }
        .sheet(isPresented: $showDownloadsSheet) {
            NavigationStack {
                ProxyDownloadsListContent()
                    .navigationTitle("下载管理")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { showDownloadsSheet = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showSniffedMediaSheet) {
            if let tab = engine.activeTab {
                ProxySniffedMediaSheet(
                    tab: tab,
                    engine: engine,
                    onOpenDownloads: {
                        showSniffedMediaSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            showDownloadsSheet = true
                        }
                    }
                )
            }
        }
        .sheet(isPresented: $showFingerprintSheet) {
            ProxyFingerprintSheet(
                engine: engine,
                onBlankSessionReset: {
                    addressText = ""
                    showFingerprintSheet = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        isAddressFocused = true
                    }
                }
            )
        }
    }

    // MARK: - Top Address Bar

    private var topAddressBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                // Quick Proxy Switcher Menu
                Menu {
                    if !store.customProfiles.isEmpty {
                        Section("自定义代理") {
                            ForEach(store.customProfiles) { profile in
                                Button {
                                    engine.switchProfileAndReload(profileId: profile.id)
                                } label: {
                                    HStack {
                                        Text("\(profile.name) (\(profile.protocolType.label))")
                                        if profile.id == store.activeProfile.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Section("内置模式") {
                        ForEach(store.builtinProfiles) { profile in
                            Button {
                                engine.switchProfileAndReload(profileId: profile.id)
                            } label: {
                                HStack {
                                    Text(profile.name)
                                    if profile.id == store.activeProfile.id {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(store.activeProfile.protocolType.badgeColor)
                            .frame(width: 6.5, height: 6.5)
                        Text(store.activeProfile.protocolType == .builtin ? store.activeProfile.transportMode.shortLabel : store.activeProfile.protocolType.label)
                            .font(.system(size: 10.5, weight: .bold, design: .rounded))
                            .foregroundStyle(store.activeProfile.protocolType.badgeColor)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(store.activeProfile.protocolType.badgeColor.opacity(0.14), in: Capsule())
                }

                // Editable URL Input
                HStack(spacing: 6) {
                    if store.isIncognito {
                        Button {
                            isAddressFocused = false
                            showFingerprintSheet = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "eye.slash.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text("#\(engine.incognitoFingerprint.id)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                            }
                            .foregroundStyle(Color.purple)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.purple.opacity(0.14), in: Capsule())
                        }
                        .accessibilityLabel("无痕指纹面板")
                    } else {
                        Image(systemName: (engine.activeTab?.isSecure == true) ? "lock.fill" : "globe")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle((engine.activeTab?.isSecure == true) ? Color.green : Color.secondary)
                    }

                    TextField("输入网址或 IP", text: $addressText)
                        .font(.system(size: 13.5, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .focused($isAddressFocused)
                        .onSubmit {
                            isAddressFocused = false
                            engine.loadURLString(addressText)
                        }

                    if isAddressFocused && !addressText.isEmpty {
                        Button { addressText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                // Downloads Sheet Trigger
                Button {
                    isAddressFocused = false
                    showDownloadsSheet = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(downloadManager.activeCount > 0 ? Color.accentColor : Color.primary)
                            .frame(width: 28, height: 28)

                        if downloadManager.activeCount > 0 {
                            Text("\(downloadManager.activeCount)")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.accentColor, in: Capsule())
                                .offset(x: 4, y: -2)
                        }
                    }
                }

                // Close Button
                Button {
                    isAddressFocused = false
                    engine.teardown()
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.82), in: Circle())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(AppTheme.card)

            if let tab = engine.activeTab {
                ProxyTabProgressSyncBar(tab: tab, addressText: $addressText, isAddressFocused: isAddressFocused)
            } else {
                Divider()
            }
        }
    }

    // MARK: - Bottom Toolbar

    private var bottomToolbar: some View {
        HStack {
            Button { engine.goBack() } label: {
                Image(systemName: "chevron.backward")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
            .disabled(!(engine.activeTab?.canGoBack ?? false))

            Button { engine.goForward() } label: {
                Image(systemName: "chevron.forward")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
            .disabled(!(engine.activeTab?.canGoForward ?? false))

            Button { engine.reloadOrStop() } label: {
                Image(systemName: (engine.activeTab?.isLoading == true) ? "xmark" : "arrow.clockwise")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }

            if let tab = engine.activeTab {
                ProxySniffedMediaToolbarButton(tab: tab) {
                    isAddressFocused = false
                    engine.rescanActiveTabMedia()
                    showSniffedMediaSheet = true
                }
            } else {
                Button {
                    isAddressFocused = false
                    showSniffedMediaSheet = true
                } label: {
                    Image(systemName: "film.stack")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
            }

            Button {
                if let tab = engine.activeTab, !tab.urlString.isEmpty {
                    store.addBookmark(title: tab.title, url: tab.urlString)
                    engine.showToast("已收藏到书签")
                }
            } label: {
                Image(systemName: "star")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }

            Button {
                isAddressFocused = false
                showTabSwitcher = true
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(Color.primary, lineWidth: 1.5)
                        .frame(width: 20, height: 20)
                    Text("\(engine.tabs.count)")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                }
                .frame(maxWidth: .infinity, minHeight: 40)
            }

            Menu {
                Button {
                    engine.toggleDesktopMode()
                } label: {
                    Label(
                        (engine.activeTab?.isDesktopMode == true) ? "切换为移动版网页" : "切换为桌面版网页",
                        systemImage: (engine.activeTab?.isDesktopMode == true) ? "iphone" : "desktopcomputer"
                    )
                }

                Menu("页面缩放") {
                    ForEach([0.75, 0.85, 1.0, 1.15, 1.3], id: \.self) { scale in
                        Button("\(Int(round(scale * 100)))%") {
                            engine.setPageZoom(scale)
                        }
                    }
                }

                Divider()

                Button {
                    engine.toggleIncognitoAndReload()
                } label: {
                    Label(
                        store.isIncognito ? "关闭无痕模式" : "开启无痕模式",
                        systemImage: store.isIncognito ? "eye" : "eye.slash"
                    )
                }

                if store.isIncognito {
                    Section("无痕指纹 #\(engine.incognitoFingerprint.id)") {
                        Button {
                            isAddressFocused = false
                            showFingerprintSheet = true
                        } label: {
                            Label("无痕指纹配置与详情…", systemImage: "person.badge.shield.checkmark")
                        }

                        Button {
                            engine.resetIncognitoFingerprint(mode: .reloadCurrentTabs)
                        } label: {
                            Label("重置指纹并重载当前页", systemImage: "arrow.triangle.2.circlepath")
                        }

                        Button(role: .destructive) {
                            engine.resetIncognitoFingerprint(mode: .freshBlankSession)
                            addressText = ""
                        } label: {
                            Label("重置指纹并新建空白会话", systemImage: "sparkles")
                        }
                    }
                }

                Button {
                    engine.toggleSelfSignedCertAndReload()
                } label: {
                    Label(
                        store.allowSelfSignedWebCert ? "关闭自签名证书信任" : "允许自签名 HTTPS 证书",
                        systemImage: "checkmark.shield"
                    )
                }

                Divider()

                Button {
                    if let urlStr = engine.activeTab?.urlString, !urlStr.isEmpty {
                        UIPasteboard.general.string = urlStr
                        engine.showToast("已复制当前网址")
                    }
                } label: {
                    Label("复制当前网址", systemImage: "doc.on.doc")
                }

                Button(role: .destructive) {
                    engine.clearWebsiteData()
                } label: {
                    Label("清除 ProxyWeb 缓存与 Cookie", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(maxWidth: .infinity, minHeight: 40)
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(AppTheme.card)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct ProxyActiveTabContent: View {
    @ObservedObject var tab: ProxyBrowserTab
    let onRetry: () -> Void

    var body: some View {
        ZStack {
            if tab.urlString.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "globe")
                        .font(.system(size: 38))
                        .foregroundStyle(.secondary)
                    Text("请在上方地址栏输入网址")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppTheme.canvas)
            } else {
                ProxyWebViewContainer(webView: tab.webView)
            }

            if let err = tab.lastError {
                VStack(spacing: 12) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.title)
                        .foregroundStyle(.orange)
                    Text("页面加载失败")
                        .font(.headline)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("重新加载", action: onRetry)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(22)
                .pveCard()
                .padding(.horizontal, 24)
            }
        }
    }
}

private struct ProxyTabProgressSyncBar: View {
    @ObservedObject var tab: ProxyBrowserTab
    @Binding var addressText: String
    let isAddressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if tab.isLoading && tab.estimatedProgress < 1.0 {
                ProgressView(value: max(0.05, tab.estimatedProgress))
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
                    .frame(height: 2)
            } else {
                Divider()
            }
        }
        .onChange(of: tab.urlString) { newURL in
            if !isAddressFocused {
                addressText = newURL
            }
        }
    }
}

private struct ProxyTabSwitcherSheet: View {
    @ObservedObject var engine: ProxyBrowserEngine
    let onSelect: (ProxyBrowserTab) -> Void
    let onNewTab: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(engine.tabs) { tab in
                    Button {
                        onSelect(tab)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: tab.id == engine.activeTabId ? "checkmark.circle.fill" : "doc.text")
                                .foregroundStyle(tab.id == engine.activeTabId ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tab.title.isEmpty ? "新标签页" : tab.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(tab.urlString.isEmpty ? "空白页" : tab.urlString)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                engine.closeTab(tab)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .navigationTitle("标签页 (\(engine.tabs.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        onNewTab()
                    } label: {
                        Label("新建", systemImage: "plus")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Media Sniffer Toolbar Badge & Sheet

private struct ProxySniffedMediaToolbarButton: View {
    @ObservedObject var tab: ProxyBrowserTab
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: tab.sniffedMedia.isEmpty ? "film.stack" : "film.stack.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tab.sniffedMedia.isEmpty ? Color.primary : Color.teal)
                    .frame(maxWidth: .infinity, minHeight: 40)

                if !tab.sniffedMedia.isEmpty {
                    Text("\(min(tab.sniffedMedia.count, 99))")
                        .font(.system(size: 9, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Color.teal, in: Capsule())
                        .offset(x: -6, y: 4)
                }
            }
        }
    }
}

private struct ProxySniffedMediaSheet: View {
    @ObservedObject var tab: ProxyBrowserTab
    @ObservedObject var engine: ProxyBrowserEngine
    @ObservedObject private var store = ProxyWebStore.shared
    @ObservedObject private var downloadManager = ProxyDownloadManager.shared
    let onOpenDownloads: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var localToast: String? = nil

    var body: some View {
        NavigationStack {
            ZStack {
                AppTheme.canvas.ignoresSafeArea()

                ScrollView {
                    LazyVStack(spacing: 12) {
                        HStack(spacing: 10) {
                            Image(systemName: "network.badge.shield.half.filled")
                                .foregroundStyle(store.activeProfile.protocolType.badgeColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("下载出口：\(store.activeProfile.name)")
                                    .font(.caption.bold())
                                Text("自动复用当前代理/Tailscale 通道，M3U8 分片下载后无损封装为 MP4")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if downloadManager.activeCount > 0 {
                                Button {
                                    onOpenDownloads()
                                } label: {
                                    Text("下载中 \(downloadManager.activeCount)")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.accentColor.opacity(0.16), in: Capsule())
                                }
                            }
                        }
                        .pveCard(padding: 12, cornerRadius: 16)

                        if tab.sniffedMedia.isEmpty {
                            VStack(spacing: 12) {
                                Image(systemName: "film.stack")
                                    .font(.system(size: 38))
                                    .foregroundStyle(.secondary)
                                Text("暂未嗅探到可下载的视频")
                                    .font(.headline)
                                Text("请先在网页中点击播放视频，系统会自动探测 MP4 / M3U8 视频流。部分加密或 DRM 流媒体页面不支持直接下载。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                Button {
                                    engine.rescanActiveTabMedia()
                                    showLocalToast("已重新扫描当前页面")
                                } label: {
                                    Label("重新扫描页面", systemImage: "arrow.clockwise")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                            .padding(.horizontal, 16)
                            .pveCard()
                        } else {
                            ForEach(tab.sniffedMedia) { media in
                                ProxySniffedMediaRow(
                                    media: media,
                                    tab: tab,
                                    engine: engine,
                                    onDownloadStarted: { label in
                                        showLocalToast("已开始下载：\(label)")
                                    },
                                    onCopied: {
                                        showLocalToast("已复制视频链接")
                                    }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                }

                if let msg = localToast {
                    VStack {
                        Spacer()
                        Text(msg)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.black.opacity(0.82)))
                            .padding(.bottom, 18)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .navigationTitle("视频嗅探 (\(tab.sniffedMedia.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        engine.rescanActiveTabMedia()
                        showLocalToast("正在重新扫描页面…")
                    } label: {
                        Label("扫描", systemImage: "arrow.clockwise")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func showLocalToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            localToast = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if localToast == message {
                withAnimation(.easeOut(duration: 0.2)) {
                    localToast = nil
                }
            }
        }
    }
}

private struct ProxySniffedMediaRow: View {
    let media: ProxySniffedMedia
    @ObservedObject var tab: ProxyBrowserTab
    @ObservedObject var engine: ProxyBrowserEngine
    let onDownloadStarted: (String) -> Void
    let onCopied: () -> Void

    @State private var probeResult: ProxyMediaProbeResult? = nil
    @State private var isProbing: Bool = false
    @State private var selectedVariantURL: String? = nil

    private var badgeColor: Color {
        media.kind == .hls ? .purple : .blue
    }

    private var activeVariant: ProxyHLSVariant? {
        guard let variants = probeResult?.variants, !variants.isEmpty else { return nil }
        if let sel = selectedVariantURL, let match = variants.first(where: { $0.url == sel }) {
            return match
        }
        return variants.first
    }

    private var effectiveDownloadURL: String {
        activeVariant?.url ?? media.url
    }

    private var isUnsupportedDRM: Bool {
        guard let p = probeResult, p.isEncrypted else { return false }
        let m = p.encryptionMethod.uppercased()
        return !m.isEmpty && m != "AES-128" && m != "NONE"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Text(media.badgeText)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(badgeColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                VStack(alignment: .leading, spacing: 3) {
                    Text(media.displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)

                    Text(media.url)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 0)
            }

            // Probe metadata row
            if isProbing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("正在探测画质与文件信息…")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else if let probe = probeResult {
                if !probe.error.isEmpty {
                    Text("探测提示：\(probe.error)")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                } else {
                    probeBadgesView(probe)
                }
            }

            // Master Playlist Quality Picker
            if let variants = probeResult?.variants, variants.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(variants) { variant in
                            let isSelected = (activeVariant?.url == variant.url)
                            Button {
                                selectedVariantURL = variant.url
                            } label: {
                                Text(variant.label)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(
                                        isSelected ? Color.purple : AppTheme.cardElevated,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Action Buttons
            HStack(spacing: 8) {
                Button {
                    Task { await triggerDownload() }
                } label: {
                    Label(isUnsupportedDRM ? "DRM 加密暂不支持" : "下载视频", systemImage: "arrow.down.circle.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(media.kind == .hls ? .purple : .accentColor)
                .controlSize(.small)
                .disabled(isUnsupportedDRM)

                Button {
                    UIPasteboard.general.string = effectiveDownloadURL
                    onCopied()
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    Task { await runProbe(force: true) }
                } label: {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isProbing)
            }
        }
        .pveCard(padding: 14, cornerRadius: 16)
        .task(id: media.id) {
            await runProbe(force: false)
        }
    }

    @ViewBuilder
    private func probeBadgesView(_ probe: ProxyMediaProbeResult) -> some View {
        HStack(spacing: 6) {
            if probe.kind == "hls" {
                if probe.isMaster {
                    metaPill("\(probe.variants.count) 种清晰度", color: .purple)
                } else {
                    if probe.durationSeconds > 0 {
                        metaPill(formatDuration(probe.durationSeconds), color: .teal)
                    }
                    if probe.segmentCount > 0 {
                        metaPill("\(probe.segmentCount) 分片", color: .secondary)
                    }
                }
                if probe.isEncrypted {
                    metaPill(
                        probe.encryptionMethod.isEmpty ? "加密" : probe.encryptionMethod,
                        color: isUnsupportedDRM ? .red : .orange
                    )
                }
                if probe.isFmp4 {
                    metaPill("fMP4", color: .blue)
                }
            } else {
                if probe.contentLength > 0 {
                    metaPill(Formatters.bytes(probe.contentLength), color: .teal)
                }
                if !probe.contentType.isEmpty {
                    metaPill(probe.contentType.components(separatedBy: ";").first ?? probe.contentType, color: .secondary)
                }
            }
        }
    }

    private func metaPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    private static let probeGate = ProxyProbeConcurrencyGate(limit: 3)

    private func runProbe(force: Bool) async {
        if !force && probeResult != nil { return }
        guard let parsedURL = URL(string: media.url) else { return }
        isProbing = true
        defer { isProbing = false }

        await Self.probeGate.acquire()
        defer { Task { await Self.probeGate.release() } }
        if Task.isCancelled { return }

        do {
            try BridgeClient.shared.ensureRunning()
            let cookies = await engine.collectCookieHeader(for: parsedURL, in: tab)
            let res = try await BridgeClient.shared.probeProxyWebMedia(
                url: media.url,
                referer: media.referer,
                userAgent: media.userAgent,
                cookies: cookies,
                allowInsecureTLS: ProxyWebStore.shared.allowSelfSignedWebCert
            )
            probeResult = res
            if selectedVariantURL == nil, let first = res.variants.first {
                selectedVariantURL = first.url
            }
        } catch {
            if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                var errRes = ProxyMediaProbeResult()
                errRes.error = error.localizedDescription
                probeResult = errRes
            }
        }
    }

    private func triggerDownload() async {
        let targetURLStr = effectiveDownloadURL
        let parsedURL = URL(string: targetURLStr) ?? URL(string: media.url)
        let cookies: String
        if let u = parsedURL {
            cookies = await engine.collectCookieHeader(for: u, in: tab)
        } else {
            cookies = ""
        }
        let qualityLabel = activeVariant?.label
        ProxyDownloadManager.shared.startSniffedMediaDownload(
            media: media,
            overrideURL: targetURLStr,
            qualityLabel: qualityLabel,
            cookies: cookies,
            allowInsecureTLS: ProxyWebStore.shared.allowSelfSignedWebCert
        )
        onDownloadStarted(qualityLabel ?? media.displayTitle)
    }
}

private actor ProxyProbeConcurrencyGate {
    private let limit: Int
    private var active: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            active = max(0, active - 1)
        }
    }
}

// MARK: - Incognito Fingerprint Control Sheet

private struct ProxyFingerprintSheet: View {
    @ObservedObject var engine: ProxyBrowserEngine
    @ObservedObject private var store = ProxyWebStore.shared
    @Environment(\.dismiss) private var dismiss

    let onBlankSessionReset: () -> Void

    private var isDesktop: Bool {
        engine.activeTab?.isDesktopMode ?? store.defaultDesktopMode
    }

    private var fp: ProxyBrowserFingerprintProfile {
        engine.incognitoFingerprint
    }

    private var hasPendingEnvChanges: Bool {
        fp.timezoneId != store.incognitoFingerprintTimezone
            || fp.languageId != store.incognitoFingerprintLanguage
            || fp.blockWebRTC != store.incognitoBlockWebRTC
    }

    var body: some View {
        NavigationStack {
            List {
                // 1. Current Identity Card
                Section {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.purple.opacity(0.16))
                                .frame(width: 46, height: 46)
                            Image(systemName: "person.badge.shield.checkmark.fill")
                                .font(.title3)
                                .foregroundStyle(Color.purple)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("无痕身份 #\(fp.id)")
                                    .font(.headline.monospaced())
                                Text(isDesktop ? "桌面" : "移动")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.purple.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Color.purple)
                            }
                            Text(fp.summaryTitle(isDesktop: isDesktop))
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            Text("独立非持久化容器 · Canvas/WebGL/Audio/Rects 噪点已生效")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    fingerprintInfoRow(label: "模拟内核", value: fp.summaryTitle(isDesktop: isDesktop))
                    fingerprintInfoRow(label: "屏幕规格", value: fp.screenSummary(isDesktop: isDesktop))
                    fingerprintInfoRow(label: "CPU 线程", value: "\(fp.hardwareConcurrency) 核")
                    fingerprintInfoRow(label: "WebGL GPU", value: fp.webGLRenderer(isDesktop: isDesktop))
                    fingerprintInfoRow(label: "当前时区", value: ProxyFingerprintTimezoneOption.label(for: fp.timezoneId))
                    fingerprintInfoRow(label: "当前语言", value: ProxyFingerprintLanguageOption.label(for: fp.languageId))
                    fingerprintInfoRow(label: "WebRTC 保护", value: fp.blockWebRTC ? "已屏蔽（防 IP 泄露）" : "未屏蔽")
                } header: {
                    Text("当前无痕指纹")
                }

                // 2. One-Tap Fingerprint Reset Actions (Two Modes)
                Section {
                    Button {
                        engine.resetIncognitoFingerprint(mode: .reloadCurrentTabs)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .foregroundStyle(Color.purple)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("重置指纹并重载当前页")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                Text("清空全部 Cookie 与缓存、换新种子并重新加载当前打开的网页")
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    Button(role: .destructive) {
                        engine.resetIncognitoFingerprint(mode: .freshBlankSession)
                        onBlankSessionReset()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "sparkles")
                                .foregroundStyle(Color.red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("重置指纹并新建空白会话")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.red)
                                Text("关闭全部旧标签页，销毁存储并开启一个全新无痕浏览器")
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("一键重置浏览器指纹")
                }

                // 3. Timezone / Language / WebRTC Configuration
                Section {
                    Picker("时区伪装", selection: $store.incognitoFingerprintTimezone) {
                        ForEach(ProxyFingerprintTimezoneOption.presets) { opt in
                            Text(opt.label).tag(opt.id)
                        }
                    }

                    Picker("语言与 Accept-Language", selection: $store.incognitoFingerprintLanguage) {
                        ForEach(ProxyFingerprintLanguageOption.presets) { opt in
                            Text(opt.label).tag(opt.id)
                        }
                    }

                    Toggle(isOn: $store.incognitoBlockWebRTC) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("屏蔽 WebRTC 防 IP 泄露")
                                .font(.subheadline)
                            Text("阻止网页通过 RTCPeerConnection 探测本机或非代理出口 IP")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                    }

                    if hasPendingEnvChanges {
                        Button {
                            engine.applyIncognitoFingerprintPreferences()
                            dismiss()
                        } label: {
                            Label("应用环境配置并刷新页面", systemImage: "checkmark.circle.fill")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.purple)
                    }
                } header: {
                    Text("无痕指纹环境偏好")
                } footer: {
                    Text("每次重置都会创建全新隔离的无痕存储容器，并重新随机化 UA 版本、屏幕/硬件特征以及 Canvas/WebGL/Audio/ClientRects 噪点种子。受限于 iOS 系统 WebKit 内核，底层 TLS 特征无法修改；若目标站点按 IP 关联，建议配合切换代理节点使用。")
                }
            }
            .navigationTitle("无痕浏览器指纹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func fingerprintInfoRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(Color.secondary)
            Spacer()
            Text(value)
                .font(.caption.monospaced())
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.trailing)
        }
    }
}
