//
//  ProxyBrowserEngine.swift
//  OmniDesk
//
//  Isolated multi-tab WKWebView engine for ProxyWeb workspace.
//  Routes traffic through Go's loopback SOCKS5 relay (iOS 17+ ProxyConfiguration),
//  supports file uploads (<input type="file">), intercepts file downloads via
//  WKDownloadDelegate -> ProxyDownloadManager, and isolates cookies/cache from LinkDesk.
//

import Foundation
import SwiftUI
import WebKit
import Network
import UIKit

@MainActor
final class ProxyBrowserTab: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    @Published var webView: WKWebView

    @Published var title: String
    @Published var urlString: String
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isLoading: Bool = false
    @Published var estimatedProgress: Double = 0
    @Published var isDesktopMode: Bool
    @Published var pageZoom: Double
    @Published var isSecure: Bool = false
    @Published var lastError: String? = nil

    private var kvoObservations: [NSKeyValueObservation] = []

    init(
        webView: WKWebView,
        initialURL: String,
        isDesktopMode: Bool,
        pageZoom: Double
    ) {
        self.webView = webView
        self.title = initialURL.isEmpty ? "新标签页" : initialURL
        self.urlString = initialURL
        self.isDesktopMode = isDesktopMode
        self.pageZoom = pageZoom
        self.isSecure = initialURL.lowercased().hasPrefix("https://")
        super.init()
        bindObservations(to: webView)
    }

    deinit {
        kvoObservations.forEach { $0.invalidate() }
        kvoObservations.removeAll()
    }

    func replaceWebView(_ newWebView: WKWebView) {
        kvoObservations.forEach { $0.invalidate() }
        kvoObservations.removeAll()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView = newWebView
        bindObservations(to: newWebView)
    }

    private func bindObservations(to wv: WKWebView) {
        let titleObs = wv.observe(\.title, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let t = view.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !t.isEmpty {
                    self.title = t
                } else if let host = view.url?.host, !host.isEmpty {
                    self.title = host
                }
            }
        }
        let urlObs = wv.observe(\.url, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let abs = view.url?.absoluteString, !abs.isEmpty {
                    self.urlString = abs
                    self.isSecure = view.url?.scheme?.lowercased() == "https"
                }
            }
        }
        let backObs = wv.observe(\.canGoBack, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in self?.canGoBack = view.canGoBack }
        }
        let fwdObs = wv.observe(\.canGoForward, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in self?.canGoForward = view.canGoForward }
        }
        let loadingObs = wv.observe(\.isLoading, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in self?.isLoading = view.isLoading }
        }
        let progObs = wv.observe(\.estimatedProgress, options: [.new]) { [weak self] view, _ in
            Task { @MainActor [weak self] in self?.estimatedProgress = view.estimatedProgress }
        }

        kvoObservations = [titleObs, urlObs, backObs, fwdObs, loadingObs, progObs]
    }
}

@MainActor
final class ProxyBrowserEngine: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    /// Dedicated persistent data store UUID completely isolated from LinkDesk's WebBrowserTabManager.
    private static let persistentDataStoreUUID = UUID(uuidString: "A4E8C912-3D7B-4F1A-9E60-8B2C5D1E4F7A")!

    private static let viewportZoomUnlockScript = """
    (function() {
        try {
            var meta = document.querySelector('meta[name="viewport"]');
            if (meta) {
                var content = meta.getAttribute('content') || '';
                content = content.replace(/user-scalable\\s*=\\s*(no|0)/gi, 'user-scalable=yes');
                content = content.replace(/maximum-scale\\s*=\\s*[0-9.]+/gi, 'maximum-scale=5.0');
                if (!/user-scalable/i.test(content)) {
                    content = (content ? content + ', ' : '') + 'user-scalable=yes';
                }
                if (!/maximum-scale/i.test(content)) {
                    content = (content ? content + ', ' : '') + 'maximum-scale=5.0';
                }
                meta.setAttribute('content', content);
            }
        } catch (e) {}
    })();
    """

    @Published var tabs: [ProxyBrowserTab] = []
    @Published var activeTabId: UUID? = nil
    @Published var isPreparingRelay: Bool = false
    @Published var relayErrorMessage: String? = nil
    @Published var toastMessage: String? = nil

    private var activeRelayPort: Int = 0
    private var incognitoDataStore: WKWebsiteDataStore? = nil
    private var toastWorkItem: DispatchWorkItem? = nil
    private let wssBridge = WebSocketSelfSignedBridge()

    var activeTab: ProxyBrowserTab? {
        if let id = activeTabId, let match = tabs.first(where: { $0.id == id }) {
            return match
        }
        return tabs.first
    }

    var needsLoopbackRelay: Bool {
        let profile = ProxyWebStore.shared.activeProfile
        return !(profile.protocolType == .builtin && profile.transportMode == .direct)
    }

    func start(initialURL: URL?) {
        Task {
            await prepareRelayAndOpen(initialURL: initialURL)
        }
    }

    func teardown() {
        toastWorkItem?.cancel()
        toastWorkItem = nil
        wssBridge.teardown()

        for tab in tabs {
            tab.webView.stopLoading()
            tab.webView.navigationDelegate = nil
            tab.webView.uiDelegate = nil
        }
        tabs.removeAll()
        activeTabId = nil
        incognitoDataStore = nil
    }

    func switchProfileAndReload(profileId: String) {
        Task {
            isPreparingRelay = true
            relayErrorMessage = nil
            await ProxyWebStore.shared.selectProfile(id: profileId)
            await syncRelayAndRebuildTabs()
        }
    }

    func toggleIncognitoAndReload() {
        ProxyWebStore.shared.isIncognito.toggle()
        incognitoDataStore = nil
        Task {
            await syncRelayAndRebuildTabs()
            showToast(ProxyWebStore.shared.isIncognito ? "已开启无痕模式" : "已关闭无痕模式")
        }
    }

    func toggleSelfSignedCertAndReload() {
        ProxyWebStore.shared.allowSelfSignedWebCert.toggle()
        Task {
            await syncRelayAndRebuildTabs()
            showToast(ProxyWebStore.shared.allowSelfSignedWebCert ? "已允许自签名 HTTPS 证书" : "已恢复严格证书校验")
        }
    }

    func retryRelaySetup() {
        let currentURL = activeTab.flatMap { URL(string: $0.urlString) }
        Task {
            await prepareRelayAndOpen(initialURL: currentURL)
        }
    }

    // MARK: - Relay Setup & Data Store

    private func prepareRelayAndOpen(initialURL: URL?) async {
        isPreparingRelay = true
        relayErrorMessage = nil

        if needsLoopbackRelay {
            guard #available(iOS 17.0, *) else {
                isPreparingRelay = false
                relayErrorMessage = "代理网页转发需要 iOS 17.0 或更高版本（当前系统仅支持内置直连模式）。"
                return
            }

            let state = await ProxyWebStore.shared.applyActiveProfileToRelay()
            guard let state, state.listening, state.localPort > 0 else {
                isPreparingRelay = false
                relayErrorMessage = ProxyWebStore.shared.relayError ?? "无法启动本地代理中继，请检查配置。"
                return
            }
            activeRelayPort = state.localPort
        } else {
            activeRelayPort = 0
        }

        wssBridge.updateRoute(
            useTailscale: needsLoopbackRelay && activeRelayPort > 0,
            socks5Port: activeRelayPort,
            allowSelfSignedCert: ProxyWebStore.shared.allowSelfSignedWebCert
        )
        isPreparingRelay = false

        if tabs.isEmpty {
            _ = openNewTab(url: initialURL, switchToTab: true)
        } else if let url = initialURL, let tab = activeTab {
            loadURL(url, in: tab)
        }
    }

    private func syncRelayAndRebuildTabs() async {
        isPreparingRelay = true
        relayErrorMessage = nil

        if needsLoopbackRelay {
            guard #available(iOS 17.0, *) else {
                isPreparingRelay = false
                relayErrorMessage = "代理网页转发需要 iOS 17.0 或更高版本。"
                return
            }
            let state = await ProxyWebStore.shared.applyActiveProfileToRelay()
            guard let state, state.listening, state.localPort > 0 else {
                isPreparingRelay = false
                relayErrorMessage = ProxyWebStore.shared.relayError ?? "无法更新代理中继配置。"
                return
            }
            activeRelayPort = state.localPort
        } else {
            activeRelayPort = 0
        }

        wssBridge.updateRoute(
            useTailscale: needsLoopbackRelay && activeRelayPort > 0,
            socks5Port: activeRelayPort,
            allowSelfSignedCert: ProxyWebStore.shared.allowSelfSignedWebCert
        )
        isPreparingRelay = false

        let previousActiveId = activeTabId
        for tab in tabs {
            wssBridge.closeSockets(for: tab.webView)
            let newWV = makeWebView(isDesktopMode: tab.isDesktopMode, pageZoom: tab.pageZoom)
            tab.replaceWebView(newWV)
            if let url = URL(string: tab.urlString) {
                loadURL(url, in: tab)
            }
        }
        if let previousActiveId, tabs.contains(where: { $0.id == previousActiveId }) {
            activeTabId = previousActiveId
        }
        showToast("已切换到：\(ProxyWebStore.shared.activeProfile.name)")
    }

    private func resolvedWebsiteDataStore() -> WKWebsiteDataStore {
        let store: WKWebsiteDataStore
        if ProxyWebStore.shared.isIncognito {
            if let existing = incognitoDataStore {
                store = existing
            } else {
                let fresh = WKWebsiteDataStore.nonPersistent()
                incognitoDataStore = fresh
                store = fresh
            }
        } else if #available(iOS 17.0, *) {
            store = WKWebsiteDataStore(forIdentifier: Self.persistentDataStoreUUID)
        } else {
            store = WKWebsiteDataStore.default()
        }

        if #available(iOS 17.0, *) {
            if needsLoopbackRelay,
               activeRelayPort > 0,
               let port = NWEndpoint.Port(rawValue: UInt16(activeRelayPort)) {
                let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
                store.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: endpoint)]
            } else {
                store.proxyConfigurations = []
            }
        }
        return store
    }

    private func makeWebViewConfiguration(isDesktopMode: Bool) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = resolvedWebsiteDataStore()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = isDesktopMode ? .desktop : .mobile

        let userContent = WKUserContentController()
        userContent.addUserScript(WKUserScript(
            source: Self.viewportZoomUnlockScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))

        if ProxyWebStore.shared.allowSelfSignedWebCert {
            userContent.addUserScript(WKUserScript(
                source: WebSocketSelfSignedBridge.shimScriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
            userContent.add(WeakWKScriptMessageHandler(target: wssBridge), name: WebSocketSelfSignedBridge.handlerName)
        }

        config.userContentController = userContent
        return config
    }

    private func makeWebView(
        configuration: WKWebViewConfiguration? = nil,
        isDesktopMode: Bool,
        pageZoom: Double
    ) -> WKWebView {
        let cfg = configuration ?? makeWebViewConfiguration(isDesktopMode: isDesktopMode)
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.customUserAgent = isDesktopMode ? Self.desktopUserAgent : nil
        wv.pageZoom = CGFloat(min(max(pageZoom, 0.5), 2.0))
        wv.scrollView.bouncesZoom = true
        wv.scrollView.maximumZoomScale = 5.0
        wv.scrollView.minimumZoomScale = 0.5
        wv.isOpaque = true
        return wv
    }

    // MARK: - Tabs & Navigation

    @discardableResult
    func openNewTab(url: URL? = nil, switchToTab: Bool = true) -> ProxyBrowserTab {
        let desktop = activeTab?.isDesktopMode ?? ProxyWebStore.shared.defaultDesktopMode
        let zoom = activeTab?.pageZoom ?? 1.0
        let wv = makeWebView(isDesktopMode: desktop, pageZoom: zoom)
        let tab = ProxyBrowserTab(
            webView: wv,
            initialURL: url?.absoluteString ?? "",
            isDesktopMode: desktop,
            pageZoom: zoom
        )
        tabs.append(tab)
        if switchToTab {
            activeTabId = tab.id
        }
        if let url {
            loadURL(url, in: tab)
        }
        return tab
    }

    func selectTab(_ tab: ProxyBrowserTab) {
        activeTabId = tab.id
    }

    func closeTab(_ tab: ProxyBrowserTab) {
        guard let idx = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        wssBridge.closeSockets(for: tab.webView)
        tab.webView.stopLoading()
        tab.webView.navigationDelegate = nil
        tab.webView.uiDelegate = nil
        tabs.remove(at: idx)

        if tabs.isEmpty {
            _ = openNewTab(url: nil, switchToTab: true)
        } else if activeTabId == tab.id {
            let nextIdx = min(idx, tabs.count - 1)
            activeTabId = tabs[nextIdx].id
        }
    }

    func loadURLString(_ rawInput: String) {
        guard let tab = activeTab else { return }
        guard let normalized = ProxyWebStore.normalizeInputURL(rawInput),
              let url = URL(string: normalized) else {
            showToast("网址格式无效")
            return
        }
        loadURL(url, in: tab)
    }

    func loadURL(_ url: URL, in tab: ProxyBrowserTab) {
        tab.lastError = nil
        tab.urlString = url.absoluteString
        tab.isSecure = (url.scheme?.lowercased() == "https")
        if !ProxyWebStore.shared.isIncognito {
            ProxyWebStore.shared.recordRecentURL(url.absoluteString)
        }
        let req = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 35)
        tab.webView.load(req)
    }

    func goBack() { activeTab?.webView.goBack() }
    func goForward() { activeTab?.webView.goForward() }

    func reloadOrStop() {
        guard let tab = activeTab else { return }
        if tab.isLoading {
            tab.webView.stopLoading()
        } else {
            tab.lastError = nil
            if tab.webView.url != nil {
                tab.webView.reload()
            } else if let url = URL(string: tab.urlString) {
                loadURL(url, in: tab)
            }
        }
    }

    func toggleDesktopMode() {
        guard let tab = activeTab else { return }
        tab.isDesktopMode.toggle()
        tab.webView.customUserAgent = tab.isDesktopMode ? Self.desktopUserAgent : nil
        if let url = tab.webView.url ?? URL(string: tab.urlString) {
            loadURL(url, in: tab)
        }
        showToast(tab.isDesktopMode ? "已切换为桌面版网页" : "已切换为移动版网页")
    }

    func setPageZoom(_ zoom: Double) {
        guard let tab = activeTab else { return }
        let clamped = min(max(zoom, 0.5), 2.0)
        tab.pageZoom = clamped
        tab.webView.pageZoom = CGFloat(clamped)
        showToast("页面缩放：\(Int(round(clamped * 100)))%")
    }

    func clearWebsiteData() {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let store = resolvedWebsiteDataStore()
        store.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor [weak self] in
                self?.showToast("已清除 ProxyWeb 的 Cookie 与缓存")
                self?.reloadOrStop()
            }
        }
    }

    func showToast(_ message: String) {
        toastWorkItem?.cancel()
        toastMessage = message
        let item = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.2)) {
                self?.toastMessage = nil
            }
        }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: item)
    }

    private func tab(for webView: WKWebView) -> ProxyBrowserTab? {
        tabs.first(where: { $0.webView === webView })
    }

    // MARK: - WKNavigationDelegate (incl. File Download Interception)

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        let isDesktop = tab(for: webView)?.isDesktopMode ?? ProxyWebStore.shared.defaultDesktopMode
        preferences.preferredContentMode = isDesktop ? .desktop : .mobile
        preferences.allowsContentJavaScript = true

        if navigationAction.shouldPerformDownload {
            decisionHandler(.download, preferences)
            return
        }
        decisionHandler(.allow, preferences)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if let httpResp = navigationResponse.response as? HTTPURLResponse {
            let disposition = (httpResp.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased()
            if disposition.contains("attachment") {
                decisionHandler(.download)
                return
            }
        }
        if !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        let src = navigationAction.request.url?.absoluteString
        ProxyDownloadManager.shared.attach(download: download, sourceURL: src)
        showToast("已开始下载，可在下载中心查看")
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        let src = navigationResponse.response.url?.absoluteString
        ProxyDownloadManager.shared.attach(download: download, sourceURL: src)
        showToast("已开始下载，可在下载中心查看")
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           ProxyWebStore.shared.allowSelfSignedWebCert,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        tab(for: webView)?.lastError = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        wssBridge.closeSockets(for: webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let t = tab(for: webView) else { return }
        t.lastError = nil
        webView.pageZoom = CGFloat(t.pageZoom)
        webView.scrollView.maximumZoomScale = 5.0
        webView.scrollView.bouncesZoom = true
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        // Ignore cancelled navigations and frame load interruptions triggered by WKDownload handover.
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
        if nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102 { return }
        tab(for: webView)?.lastError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
        if nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102 { return }
        tab(for: webView)?.lastError = error.localizedDescription
    }

    // MARK: - WKUIDelegate (window.open & JS dialogs)

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let parentTab = tab(for: webView)
        let desktop = parentTab?.isDesktopMode ?? ProxyWebStore.shared.defaultDesktopMode
        let zoom = parentTab?.pageZoom ?? 1.0
        let childWV = makeWebView(configuration: configuration, isDesktopMode: desktop, pageZoom: zoom)
        let reqURL = navigationAction.request.url?.absoluteString ?? ""
        let childTab = ProxyBrowserTab(
            webView: childWV,
            initialURL: reqURL,
            isDesktopMode: desktop,
            pageZoom: zoom
        )
        tabs.append(childTab)
        activeTabId = childTab.id
        return childWV
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let t = tab(for: webView) {
            closeTab(t)
        }
    }

    private func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        guard let vc = topMostViewController() else { completionHandler(); return }
        let alert = UIAlertController(title: frame.request.url?.host, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler() })
        vc.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        guard let vc = topMostViewController() else { completionHandler(false); return }
        let alert = UIAlertController(title: frame.request.url?.host, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        vc.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        guard let vc = topMostViewController() else { completionHandler(nil); return }
        let alert = UIAlertController(title: frame.request.url?.host, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        vc.present(alert, animated: true)
    }
}
