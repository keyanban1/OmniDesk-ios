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
                        Image(systemName: "eye.slash.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.purple)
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
