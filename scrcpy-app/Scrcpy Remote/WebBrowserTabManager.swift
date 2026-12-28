//
//  WebBrowserTabManager.swift
//  Scrcpy Remote
//
//  Multi-tab WKWebView browser engine for intranet PC web pages over
//  Tailscale (iOS 17+ native SOCKS5 ProxyConfiguration backed by libtsnet)
//  or direct WLAN, with persistent cookies, desktop UA, pinch-zoom unlock,
//  and optional self-signed HTTPS certificate trust.
//

import Foundation
import SwiftUI
import WebKit
import Network
import UIKit

@MainActor
final class WebBrowserTab: NSObject, ObservableObject, Identifiable {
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
        self.title = initialURL.isEmpty ? NSLocalizedString("New Tab", comment: "") : initialURL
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
                guard let self = self else { return }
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
                guard let self = self else { return }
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
final class WebBrowserTabManager: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"
    private static let tailscaleDataStoreUUID = UUID(uuidString: "7E9B4C2A-8D1F-4B5E-9A3C-6F2E1D0B8A4F")!

    /// Forces pinch-to-zoom enabled even on PC dashboards declaring `user-scalable=no` or `maximum-scale=1`.
    private static let viewportZoomUnlockScriptSource = """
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

    let sessionModel: ScrcpySessionModel

    @Published var tabs: [WebBrowserTab] = []
    @Published var activeTabId: UUID? = nil
    @Published var useTailscale: Bool
    @Published var allowSelfSignedCert: Bool
    @Published var isPreparingRoute: Bool = false
    @Published var routeStatusMessage: String = ""
    @Published var routeErrorMessage: String? = nil
    @Published var toastMessage: String? = nil
    @Published var isUsingLegacyForwardFallback: Bool = false

    private var activeSocks5Port: Int = 0
    private var configuredTailscaleProxyPort: Int = 0
    private var hasAcquiredSocks5Lease: Bool = false
    private var legacyForwardSessionId: UUID? = nil
    private var setupTask: Task<Void, Never>? = nil
    private var toastWorkItem: DispatchWorkItem? = nil
    private let wssBridge = WebSocketSelfSignedBridge()

    var activeTab: WebBrowserTab? {
        if let id = activeTabId, let match = tabs.first(where: { $0.id == id }) {
            return match
        }
        return tabs.first
    }

    init(sessionModel: ScrcpySessionModel) {
        self.sessionModel = sessionModel
        self.useTailscale = sessionModel.useTailscale
        self.allowSelfSignedCert = sessionModel.webOptions.allowSelfSignedCert
        super.init()
        self.wssBridge.updateRoute(
            useTailscale: sessionModel.useTailscale,
            socks5Port: 0,
            allowSelfSignedCert: sessionModel.webOptions.allowSelfSignedCert
        )
    }

    func start() {
        setupRouteAndInitialTab(targetURL: sessionModel.webTargetURL)
    }

    func teardown() {
        setupTask?.cancel()
        setupTask = nil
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
        configuredTailscaleProxyPort = 0

        if hasAcquiredSocks5Lease {
            hasAcquiredSocks5Lease = false
            activeSocks5Port = 0
            TailscaleManager.shared.releaseSocks5Proxy()
        }
        if let sid = legacyForwardSessionId {
            legacyForwardSessionId = nil
            DispatchQueue.global(qos: .utility).async {
                _ = SessionNetworking.shared.stopForwarding(for: sid)
            }
        }
    }

    func retryRouteSetup() {
        let currentURL = activeTab.flatMap { URL(string: $0.urlString) } ?? sessionModel.webTargetURL
        setupRouteAndInitialTab(targetURL: currentURL)
    }

    func toggleRouteMode() {
        let previousActiveId = activeTabId
        useTailscale.toggle()

        if !useTailscale {
            releaseTailscaleResources()
            rebuildTabsForCurrentRoute(activeId: previousActiveId)
            showToast(NSLocalizedString("Switched to WLAN Direct", comment: ""))
        } else {
            setupRouteAndRebuildTabs(activeId: previousActiveId)
        }
    }

    // MARK: - Route Preparation

    private func releaseTailscaleResources() {
        isUsingLegacyForwardFallback = false
        configuredTailscaleProxyPort = 0
        if hasAcquiredSocks5Lease {
            hasAcquiredSocks5Lease = false
            activeSocks5Port = 0
            TailscaleManager.shared.releaseSocks5Proxy()
        }
        wssBridge.updateRoute(
            useTailscale: useTailscale,
            socks5Port: 0,
            allowSelfSignedCert: allowSelfSignedCert
        )
        if let sid = legacyForwardSessionId {
            legacyForwardSessionId = nil
            DispatchQueue.global(qos: .utility).async {
                _ = SessionNetworking.shared.stopForwarding(for: sid)
            }
        }
    }

    private func setupRouteAndInitialTab(targetURL: URL?) {
        setupTask?.cancel()
        routeErrorMessage = nil

        if !useTailscale {
            isPreparingRoute = false
            wssBridge.updateRoute(
                useTailscale: false,
                socks5Port: 0,
                allowSelfSignedCert: allowSelfSignedCert
            )
            let initialURL = targetURL ?? URL(string: "http://192.168.1.1")!
            if tabs.isEmpty {
                _ = openNewTab(url: initialURL, switchToTab: true)
            } else if let tab = activeTab {
                loadURL(initialURL, in: tab)
            }
            return
        }

        isPreparingRoute = true
        routeStatusMessage = NSLocalizedString("Connecting to Tailscale...", comment: "")

        setupTask = Task { [weak self] in
            guard let self = self else { return }

            if #available(iOS 17.0, *) {
                let alreadyHadLease = self.hasAcquiredSocks5Lease
                let proxyPort: Int?
                if alreadyHadLease && self.activeSocks5Port > 0 {
                    proxyPort = self.activeSocks5Port
                } else {
                    proxyPort = await TailscaleManager.shared.acquireSocks5Proxy { [weak self] msg in
                        Task { @MainActor [weak self] in
                            self?.routeStatusMessage = msg
                        }
                    }
                }
                if Task.isCancelled {
                    if !alreadyHadLease, let p = proxyPort, p > 0 {
                        TailscaleManager.shared.releaseSocks5Proxy()
                    }
                    return
                }

                guard let port = proxyPort, port > 0 else {
                    self.isPreparingRoute = false
                    let detail = TailscaleManager.shared.getLastError()
                    self.routeErrorMessage = detail ?? NSLocalizedString("Failed to establish Tailscale proxy. Please verify Tailscale settings.", comment: "")
                    return
                }

                self.hasAcquiredSocks5Lease = true
                self.activeSocks5Port = port
                self.isUsingLegacyForwardFallback = false
                self.isPreparingRoute = false
                self.wssBridge.updateRoute(
                    useTailscale: true,
                    socks5Port: port,
                    allowSelfSignedCert: self.allowSelfSignedCert
                )

                let initialURL = targetURL ?? URL(string: "http://100.64.0.1")!
                if self.tabs.isEmpty {
                    _ = self.openNewTab(url: initialURL, switchToTab: true)
                } else if let tab = self.activeTab {
                    self.wssBridge.closeSockets(for: tab.webView)
                    let newWV = self.makeWebView(isDesktopMode: tab.isDesktopMode, pageZoom: tab.pageZoom)
                    tab.replaceWebView(newWV)
                    self.loadURL(initialURL, in: tab)
                }
            } else {
                // iOS 16 fallback: single-endpoint local TCP port forward via SessionNetworking
                let info = await SessionNetworking.shared.getConnectionInfo(for: self.sessionModel)
                if Task.isCancelled { return }
                guard let info = info else {
                    self.isPreparingRoute = false
                    let detail = TailscaleManager.shared.getLastError()
                    self.routeErrorMessage = detail ?? NSLocalizedString("Failed to establish Tailscale connection.", comment: "")
                    return
                }
                self.legacyForwardSessionId = self.sessionModel.id
                self.isUsingLegacyForwardFallback = true
                self.isPreparingRoute = false

                let scheme = targetURL?.scheme ?? ((info.originalPort == "443" || info.originalPort == "8443" || info.originalPort == "8006") ? "https" : "http")
                let path = targetURL?.path ?? ""
                let query = targetURL?.query.map { "?\($0)" } ?? ""
                let localURL = URL(string: "\(scheme)://\(info.host):\(info.port)\(path)\(query)") ?? targetURL ?? URL(string: "http://127.0.0.1:\(info.port)")!

                if self.tabs.isEmpty {
                    _ = self.openNewTab(url: localURL, switchToTab: true)
                } else if let tab = self.activeTab {
                    self.loadURL(localURL, in: tab)
                }
                self.showToast(NSLocalizedString("iOS 16 mode: proxying starting host only", comment: ""))
            }
        }
    }

    private func setupRouteAndRebuildTabs(activeId: UUID?) {
        setupTask?.cancel()
        routeErrorMessage = nil
        isPreparingRoute = true
        routeStatusMessage = NSLocalizedString("Connecting to Tailscale...", comment: "")

        setupTask = Task { [weak self] in
            guard let self = self else { return }

            if #available(iOS 17.0, *) {
                let alreadyHadLease = self.hasAcquiredSocks5Lease
                let proxyPort: Int?
                if alreadyHadLease && self.activeSocks5Port > 0 {
                    proxyPort = self.activeSocks5Port
                } else {
                    proxyPort = await TailscaleManager.shared.acquireSocks5Proxy { [weak self] msg in
                        Task { @MainActor [weak self] in
                            self?.routeStatusMessage = msg
                        }
                    }
                }
                if Task.isCancelled {
                    if !alreadyHadLease, let p = proxyPort, p > 0 {
                        TailscaleManager.shared.releaseSocks5Proxy()
                    }
                    return
                }

                guard let port = proxyPort, port > 0 else {
                    self.isPreparingRoute = false
                    self.useTailscale = false
                    let detail = TailscaleManager.shared.getLastError()
                    self.routeErrorMessage = detail ?? NSLocalizedString("Failed to establish Tailscale proxy. Please verify Tailscale settings.", comment: "")
                    return
                }

                self.hasAcquiredSocks5Lease = true
                self.activeSocks5Port = port
                self.isUsingLegacyForwardFallback = false
                self.isPreparingRoute = false
                self.wssBridge.updateRoute(
                    useTailscale: true,
                    socks5Port: port,
                    allowSelfSignedCert: self.allowSelfSignedCert
                )
                self.rebuildTabsForCurrentRoute(activeId: activeId)
                self.showToast(NSLocalizedString("Switched to Tailscale Proxy", comment: ""))
            } else {
                self.isPreparingRoute = false
                self.setupRouteAndInitialTab(targetURL: self.sessionModel.webTargetURL)
            }
        }
    }

    private func rebuildTabsForCurrentRoute(activeId: UUID?) {
        for tab in tabs {
            wssBridge.closeSockets(for: tab.webView)
            let newWV = makeWebView(isDesktopMode: tab.isDesktopMode, pageZoom: tab.pageZoom)
            tab.replaceWebView(newWV)
            if let url = URL(string: tab.urlString) {
                loadURL(url, in: tab)
            }
        }
        if let activeId = activeId, tabs.contains(where: { $0.id == activeId }) {
            activeTabId = activeId
        }
    }

    // MARK: - WKWebView Construction

    private func currentWebsiteDataStore() -> WKWebsiteDataStore {
        if #available(iOS 17.0, *), useTailscale, activeSocks5Port > 0,
           let port = NWEndpoint.Port(rawValue: UInt16(activeSocks5Port)) {
            let store = WKWebsiteDataStore(forIdentifier: Self.tailscaleDataStoreUUID)
            if configuredTailscaleProxyPort != activeSocks5Port {
                let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
                let proxy = ProxyConfiguration(socksv5Proxy: endpoint)
                store.proxyConfigurations = [proxy]
                configuredTailscaleProxyPort = activeSocks5Port
            }
            return store
        }
        return WKWebsiteDataStore.default()
    }

    private func makeWebViewConfiguration(isDesktopMode: Bool) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = currentWebsiteDataStore()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences.preferredContentMode = isDesktopMode ? .desktop : .mobile

        let userContent = WKUserContentController()
        let zoomScript = WKUserScript(
            source: Self.viewportZoomUnlockScriptSource,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        userContent.addUserScript(zoomScript)

        if allowSelfSignedCert {
            let wssScript = WKUserScript(
                source: WebSocketSelfSignedBridge.shimScriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
            userContent.addUserScript(wssScript)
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

    // MARK: - Tab Management

    @discardableResult
    func openNewTab(url: URL? = nil, switchToTab: Bool = true) -> WebBrowserTab {
        let desktop = activeTab?.isDesktopMode ?? sessionModel.webOptions.desktopMode
        let zoom = activeTab?.pageZoom ?? sessionModel.webOptions.defaultZoom
        let wv = makeWebView(isDesktopMode: desktop, pageZoom: zoom)
        let targetURL = url ?? sessionModel.webTargetURL
        let tab = WebBrowserTab(
            webView: wv,
            initialURL: targetURL?.absoluteString ?? "",
            isDesktopMode: desktop,
            pageZoom: zoom
        )
        tabs.append(tab)
        if switchToTab {
            activeTabId = tab.id
        }
        if let targetURL = targetURL {
            loadURL(targetURL, in: tab)
        }
        return tab
    }

    func selectTab(_ tab: WebBrowserTab) {
        activeTabId = tab.id
    }

    func closeTab(_ tab: WebBrowserTab) {
        guard let idx = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        wssBridge.closeSockets(for: tab.webView)
        tab.webView.stopLoading()
        tab.webView.navigationDelegate = nil
        tab.webView.uiDelegate = nil
        tabs.remove(at: idx)

        if tabs.isEmpty {
            _ = openNewTab(url: sessionModel.webTargetURL, switchToTab: true)
        } else if activeTabId == tab.id {
            let nextIdx = min(idx, tabs.count - 1)
            activeTabId = tabs[nextIdx].id
        }
    }

    func closeAllTabs() {
        for tab in tabs {
            wssBridge.closeSockets(for: tab.webView)
            tab.webView.stopLoading()
            tab.webView.navigationDelegate = nil
            tab.webView.uiDelegate = nil
        }
        tabs.removeAll()
        _ = openNewTab(url: sessionModel.webTargetURL, switchToTab: true)
    }

    // MARK: - Navigation & Page Controls

    func loadURLString(_ rawInput: String) {
        guard let tab = activeTab else { return }
        guard let url = ScrcpySessionModel.normalizedWebURL(from: rawInput) else {
            showToast(NSLocalizedString("Invalid URL", comment: ""))
            return
        }
        loadURL(url, in: tab)
    }

    func loadURL(_ url: URL, in tab: WebBrowserTab) {
        tab.lastError = nil
        tab.urlString = url.absoluteString
        tab.isSecure = (url.scheme?.lowercased() == "https")
        let req = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 30)
        tab.webView.load(req)
    }

    func goBack() {
        activeTab?.webView.goBack()
    }

    func goForward() {
        activeTab?.webView.goForward()
    }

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

    func toggleProtocolSchemeOnActiveTab() {
        guard let tab = activeTab, var comps = URLComponents(string: tab.urlString) else { return }
        let isHttps = comps.scheme?.lowercased() == "https"
        comps.scheme = isHttps ? "http" : "https"
        if comps.port == 443 && isHttps { comps.port = 80 }
        else if comps.port == 80 && !isHttps { comps.port = 443 }
        if let toggled = comps.url {
            loadURL(toggled, in: tab)
        }
    }

    func toggleDesktopMode() {
        guard let tab = activeTab else { return }
        tab.isDesktopMode.toggle()
        tab.webView.customUserAgent = tab.isDesktopMode ? Self.desktopUserAgent : nil
        if let currentURL = tab.webView.url ?? URL(string: tab.urlString) {
            loadURL(currentURL, in: tab)
        }
        showToast(
            tab.isDesktopMode
                ? NSLocalizedString("Switched to PC Desktop Mode", comment: "")
                : NSLocalizedString("Switched to Mobile Mode", comment: "")
        )
    }

    func setPageZoom(_ zoom: Double) {
        guard let tab = activeTab else { return }
        let clamped = min(max(zoom, 0.5), 2.0)
        tab.pageZoom = clamped
        tab.webView.pageZoom = CGFloat(clamped)
        showToast(String(format: NSLocalizedString("Zoom: %d%%", comment: ""), Int(round(clamped * 100))))
    }

    func copyCurrentURL() {
        guard let urlStr = activeTab?.urlString, !urlStr.isEmpty else { return }
        UIPasteboard.general.string = urlStr
        showToast(NSLocalizedString("URL Copied", comment: ""))
    }

    func clearCookiesAndCache() {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let activeStore = currentWebsiteDataStore()
        activeStore.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
            WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.showToast(NSLocalizedString("Cache and login data cleared", comment: ""))
                    if let tab = self.activeTab, let url = tab.webView.url ?? URL(string: tab.urlString) {
                        self.loadURL(url, in: tab)
                    }
                }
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: item)
    }

    private func tab(for webView: WKWebView) -> WebBrowserTab? {
        tabs.first(where: { $0.webView === webView })
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        let isDesktop = tab(for: webView)?.isDesktopMode ?? sessionModel.webOptions.desktopMode
        preferences.preferredContentMode = isDesktop ? .desktop : .mobile
        preferences.allowsContentJavaScript = true
        decisionHandler(.allow, preferences)
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           allowSelfSignedCert,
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
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
        tab(for: webView)?.lastError = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
        tab(for: webView)?.lastError = error.localizedDescription
    }

    // MARK: - WKUIDelegate (Multi-tab window.open / target="_blank" & JS dialogs)

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let parentTab = tab(for: webView)
        let desktop = parentTab?.isDesktopMode ?? sessionModel.webOptions.desktopMode
        let zoom = parentTab?.pageZoom ?? sessionModel.webOptions.defaultZoom
        let childWebView = makeWebView(configuration: configuration, isDesktopMode: desktop, pageZoom: zoom)
        let reqURL = navigationAction.request.url?.absoluteString ?? ""
        let childTab = WebBrowserTab(
            webView: childWebView,
            initialURL: reqURL,
            isDesktopMode: desktop,
            pageZoom: zoom
        )
        tabs.append(childTab)
        activeTabId = childTab.id
        return childWebView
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
        guard let vc = topMostViewController() else {
            completionHandler()
            return
        }
        let alert = UIAlertController(title: frame.request.url?.host, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .default) { _ in
            completionHandler()
        })
        vc.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        guard let vc = topMostViewController() else {
            completionHandler(false)
            return
        }
        let alert = UIAlertController(title: frame.request.url?.host, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel) { _ in
            completionHandler(false)
        })
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .default) { _ in
            completionHandler(true)
        })
        vc.present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        guard let vc = topMostViewController() else {
            completionHandler(nil)
            return
        }
        let alert = UIAlertController(title: frame.request.url?.host, message: prompt, preferredStyle: .alert)
        alert.addTextField { tf in
            tf.text = defaultText
        }
        alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: ""), style: .cancel) { _ in
            completionHandler(nil)
        })
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: ""), style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        vc.present(alert, animated: true)
    }
}
