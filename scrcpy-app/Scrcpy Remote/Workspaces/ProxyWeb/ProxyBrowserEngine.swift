//
//  ProxyBrowserEngine.swift
//  OmniDesk
//
//  Isolated multi-tab WKWebView engine for ProxyWeb workspace.
//  Routes traffic through Go's loopback SOCKS5 relay (iOS 17+ ProxyConfiguration),
//  supports file uploads (<input type="file">), intercepts file downloads via
//  WKDownloadDelegate -> ProxyDownloadManager, and isolates cookies/cache from LinkDesk.
//

import Combine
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
    @Published var sniffedMedia: [ProxySniffedMedia] = []

    private var kvoObservations: [NSKeyValueObservation] = []

    func recordSniffedMedia(_ item: ProxySniffedMedia) {
        if let idx = sniffedMedia.firstIndex(where: { $0.id == item.id }) {
            var existing = sniffedMedia[idx]
            if existing.title.isEmpty && !item.title.isEmpty {
                existing.title = item.title
            }
            if existing.mimeType.isEmpty && !item.mimeType.isEmpty {
                existing.mimeType = item.mimeType
            }
            if existing.kind == .directVideo && item.kind == .hls {
                existing.kind = .hls
            }
            sniffedMedia[idx] = existing
            return
        }
        sniffedMedia.insert(item, at: 0)
        if sniffedMedia.count > 60 {
            sniffedMedia = Array(sniffedMedia.prefix(60))
        }
    }

    func clearSniffedMedia() {
        if !sniffedMedia.isEmpty {
            sniffedMedia.removeAll()
        }
    }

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
final class ProxyBrowserEngine: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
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

    private static let mediaSnifferHandlerName = "proxyMediaSniffer"

    /// Multi-layer JS video sniffer injected into all frames at document start.
    /// Captures HLS (.m3u8) playlists and direct video streams (.mp4/.m4v/.mov/.webm/.mkv/.flv)
    /// from fetch(), XMLHttpRequest, <video>/<source> DOM elements, and PerformanceObserver,
    /// while skipping blob:/data: URLs and individual .ts/.m4s segment chunks.
    private static let mediaSnifferScriptSource = """
    (function() {
        if (window.__omniDeskMediaSnifferInstalled) return;
        window.__omniDeskMediaSnifferInstalled = true;

        var seen = Object.create(null);
        var videoExtRe = /\\.(m3u8|mp4|m4v|mov|webm|mkv|flv)(?:$|[?#&])/i;
        var chunkExtRe = /\\.(ts|m2ts|m4s|aac|vtt|srt|jpg|jpeg|png|gif|webp|svg|css|js|woff2?|ico)(?:$|[?#&])/i;
        var hlsMimeRe = /(mpegurl|x-mpegurl)/i;
        var videoMimeRe = /^video\\/(mp4|webm|quicktime|x-m4v|x-flv|x-matroska|ogg)/i;

        function resolveAbs(raw) {
            if (!raw || typeof raw !== 'string') return '';
            var trimmed = raw.trim();
            if (!trimmed || /^(blob:|data:|javascript:|about:|mailto:)/i.test(trimmed)) return '';
            try { return new URL(trimmed, location.href).href; } catch (e) { return ''; }
        }

        function inferKindAndExt(absUrl, mime) {
            var lowMime = (mime || '').toLowerCase();
            if (hlsMimeRe.test(lowMime) || /\\.m3u8(?:$|[?#&])/i.test(absUrl)) {
                return { kind: 'hls', ext: 'm3u8' };
            }
            if (chunkExtRe.test(absUrl) && !videoMimeRe.test(lowMime)) {
                return null;
            }
            var m = absUrl.match(videoExtRe);
            if (m) {
                var ext = m[1].toLowerCase();
                return { kind: ext === 'm3u8' ? 'hls' : 'direct', ext: ext };
            }
            if (videoMimeRe.test(lowMime)) {
                var sub = lowMime.split('/')[1] || 'mp4';
                sub = sub.split(';')[0].replace(/^x-/, '');
                if (sub === 'quicktime') sub = 'mov';
                if (sub === 'matroska') sub = 'mkv';
                return { kind: 'direct', ext: sub };
            }
            return null;
        }

        function report(rawUrl, mime, sourceHint) {
            try {
                var abs = resolveAbs(rawUrl);
                if (!abs) return;
                var info = inferKindAndExt(abs, mime);
                if (!info) return;
                var key = abs.split('#')[0];
                if (seen[key] && (!mime || seen[key] === mime)) return;
                seen[key] = mime || '1';
                var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.proxyMediaSniffer;
                if (!handler) return;
                handler.postMessage({
                    url: abs,
                    kind: info.kind,
                    ext: info.ext,
                    mimeType: mime || '',
                    title: (document.title || '').trim(),
                    referer: location.href || '',
                    userAgent: navigator.userAgent || '',
                    source: sourceHint || 'dom'
                });
            } catch (e) {}
        }

        function scanMediaElements(root) {
            try {
                var scope = root && root.querySelectorAll ? root : document;
                var nodes = scope.querySelectorAll('video, source');
                for (var i = 0; i < nodes.length; i++) {
                    var el = nodes[i];
                    var s1 = el.currentSrc || el.src || el.getAttribute('src') || el.getAttribute('data-src');
                    var t = el.getAttribute('type') || '';
                    if (s1) report(s1, t, 'dom');
                }
            } catch (e) {}
        }

        function scanPerformanceEntries() {
            try {
                if (window.performance && performance.getEntriesByType) {
                    var entries = performance.getEntriesByType('resource') || [];
                    for (var j = 0; j < entries.length; j++) {
                        if (entries[j] && entries[j].name) {
                            report(entries[j].name, '', 'perf');
                        }
                    }
                }
            } catch (e) {}
        }

        window.__omniDeskScanMedia = function() {
            seen = Object.create(null);
            scanMediaElements(document);
            scanPerformanceEntries();
        };

        // Reset dedup cache on SPA navigation so videos on newly routed views are reported cleanly.
        try {
            var resetSeenForSPA = function() { seen = Object.create(null); };
            if (window.history && history.pushState) {
                var origPush = history.pushState;
                history.pushState = function() {
                    resetSeenForSPA();
                    return origPush.apply(this, arguments);
                };
            }
            if (window.history && history.replaceState) {
                var origReplace = history.replaceState;
                history.replaceState = function() {
                    resetSeenForSPA();
                    return origReplace.apply(this, arguments);
                };
            }
            window.addEventListener('popstate', resetSeenForSPA);
        } catch (e) {}

        // 1. Hook fetch()
        if (typeof window.fetch === 'function') {
            var origFetch = window.fetch;
            window.fetch = function(input, init) {
                var reqUrl = (typeof input === 'string') ? input : (input && input.url ? input.url : '');
                if (reqUrl) report(reqUrl, '', 'fetch');
                return origFetch.apply(this, arguments).then(function(resp) {
                    try {
                        var ct = (resp && resp.headers && resp.headers.get) ? (resp.headers.get('content-type') || '') : '';
                        var finalUrl = (resp && resp.url) ? resp.url : reqUrl;
                        if (finalUrl) report(finalUrl, ct, 'fetch');
                    } catch (e) {}
                    return resp;
                });
            };
        }

        // 2. Hook XMLHttpRequest
        if (window.XMLHttpRequest && XMLHttpRequest.prototype) {
            var origOpen = XMLHttpRequest.prototype.open;
            var origSend = XMLHttpRequest.prototype.send;
            XMLHttpRequest.prototype.open = function(method, url) {
                this.__omniDeskUrl = url;
                if (url) report(url, '', 'xhr');
                return origOpen.apply(this, arguments);
            };
            XMLHttpRequest.prototype.send = function() {
                this.addEventListener('readystatechange', function() {
                    try {
                        if (this.readyState >= 2) {
                            var ct = this.getResponseHeader ? (this.getResponseHeader('Content-Type') || '') : '';
                            var u = this.responseURL || this.__omniDeskUrl || '';
                            if (u) report(u, ct, 'xhr');
                        }
                    } catch (e) {}
                });
                return origSend.apply(this, arguments);
            };
        }

        // 3. Hook HTMLMediaElement src property & play events
        try {
            var desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
            if (desc && desc.set) {
                Object.defineProperty(HTMLMediaElement.prototype, 'src', {
                    get: desc.get,
                    set: function(val) {
                        if (val) report(val, '', 'media-src');
                        return desc.set.call(this, val);
                    },
                    configurable: true
                });
            }
        } catch (e) {}

        document.addEventListener('play', function(ev) {
            if (ev && ev.target) {
                var el = ev.target;
                report(el.currentSrc || el.src || '', '', 'play');
            }
        }, true);

        document.addEventListener('loadedmetadata', function(ev) {
            if (ev && ev.target) {
                var el = ev.target;
                report(el.currentSrc || el.src || '', '', 'meta');
            }
        }, true);

        // 4. PerformanceObserver for dynamic network requests
        try {
            if (window.PerformanceObserver) {
                var po = new PerformanceObserver(function(list) {
                    var entries = list.getEntries ? list.getEntries() : [];
                    for (var i = 0; i < entries.length; i++) {
                        if (entries[i] && entries[i].name) {
                            report(entries[i].name, '', 'perf');
                        }
                    }
                });
                po.observe({ entryTypes: ['resource'] });
            }
        } catch (e) {}

        // 5. MutationObserver & DOM scans
        document.addEventListener('DOMContentLoaded', function() {
            scanMediaElements(document);
            scanPerformanceEntries();
            try {
                if (window.MutationObserver && document.documentElement) {
                    var mo = new MutationObserver(function(mutations) {
                        for (var i = 0; i < mutations.length; i++) {
                            var m = mutations[i];
                            if (m.type === 'attributes' && m.target) {
                                var tag = (m.target.tagName || '').toLowerCase();
                                if (tag === 'video' || tag === 'source') {
                                    report(m.target.currentSrc || m.target.src || m.target.getAttribute('src') || '', m.target.getAttribute('type') || '', 'dom');
                                }
                            } else if (m.addedNodes && m.addedNodes.length) {
                                for (var j = 0; j < m.addedNodes.length; j++) {
                                    var node = m.addedNodes[j];
                                    if (node && node.nodeType === 1) {
                                        var nt = (node.tagName || '').toLowerCase();
                                        if (nt === 'video' || nt === 'source') {
                                            report(node.currentSrc || node.src || node.getAttribute('src') || '', node.getAttribute('type') || '', 'dom');
                                        } else if (node.querySelectorAll) {
                                            scanMediaElements(node);
                                        }
                                    }
                                }
                            }
                        }
                    });
                    mo.observe(document.documentElement, {
                        childList: true,
                        subtree: true,
                        attributes: true,
                        attributeFilter: ['src', 'data-src']
                    });
                }
            } catch (e) {}
        });
        window.addEventListener('load', function() {
            scanMediaElements(document);
            scanPerformanceEntries();
        });
    })();
    """

    @Published var tabs: [ProxyBrowserTab] = []
    @Published var activeTabId: UUID? = nil
    @Published var isPreparingRelay: Bool = false
    @Published var relayErrorMessage: String? = nil
    @Published var toastMessage: String? = nil
    @Published var incognitoFingerprint: ProxyBrowserFingerprintProfile

    private var activeRelayPort: Int = 0
    private var incognitoDataStore: WKWebsiteDataStore? = nil
    private var toastWorkItem: DispatchWorkItem? = nil
    private var relaySyncCancellable: AnyCancellable? = nil
    private let wssBridge = WebSocketSelfSignedBridge()

    override init() {
        let store = ProxyWebStore.shared
        self.incognitoFingerprint = ProxyBrowserFingerprintProfile.generate(
            timezoneId: store.incognitoFingerprintTimezone,
            languageId: store.incognitoFingerprintLanguage,
            blockWebRTC: store.incognitoBlockWebRTC
        )
        super.init()
        relaySyncCancellable = ProxyWebStore.shared.$relayState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newState in
                Task { @MainActor [weak self] in
                    self?.handleExternalRelayStateUpdate(newState)
                }
            }
    }

    private func handleExternalRelayStateUpdate(_ newState: ProxyRelayState) {
        guard !tabs.isEmpty, needsLoopbackRelay else { return }
        guard newState.listening, newState.localPort > 0, newState.localPort != activeRelayPort else { return }
        activeRelayPort = newState.localPort
        _ = resolvedWebsiteDataStore()
        wssBridge.updateRoute(
            useTailscale: true,
            socks5Port: activeRelayPort,
            allowSelfSignedCert: ProxyWebStore.shared.allowSelfSignedWebCert
        )
        AppLogger.shared.info("proxyweb", "Synced rebound loopback relay port \(activeRelayPort) to active browser engine")
    }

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
        let store = ProxyWebStore.shared
        store.isIncognito.toggle()
        incognitoDataStore = nil
        if store.isIncognito {
            incognitoFingerprint = ProxyBrowserFingerprintProfile.generate(
                timezoneId: store.incognitoFingerprintTimezone,
                languageId: store.incognitoFingerprintLanguage,
                blockWebRTC: store.incognitoBlockWebRTC,
                excludingSeed: incognitoFingerprint.seed
            )
        }
        Task {
            await syncRelayAndRebuildTabs(showSwitchToast: false)
            if store.isIncognito {
                showToast("已开启无痕模式 · 指纹 #\(incognitoFingerprint.id)")
            } else {
                showToast("已关闭无痕模式")
            }
        }
    }

    /// Resets the incognito browser identity to a brand-new WKWebsiteDataStore.nonPersistent()
    /// and freshly randomized fingerprint profile.
    func resetIncognitoFingerprint(mode: ProxyFingerprintResetMode) {
        let store = ProxyWebStore.shared
        if !store.isIncognito {
            store.isIncognito = true
        }
        let nextProfile = ProxyBrowserFingerprintProfile.generate(
            timezoneId: store.incognitoFingerprintTimezone,
            languageId: store.incognitoFingerprintLanguage,
            blockWebRTC: store.incognitoBlockWebRTC,
            excludingSeed: incognitoFingerprint.seed
        )
        incognitoFingerprint = nextProfile
        incognitoDataStore = nil

        AppLogger.shared.info(
            "proxyweb",
            "Reset incognito fingerprint -> #\(nextProfile.id) mode=\(mode.rawValue) tz=\(nextProfile.timezoneId) lang=\(nextProfile.languageId) blockWebRTC=\(nextProfile.blockWebRTC)"
        )

        switch mode {
        case .reloadCurrentTabs:
            rebuildAllTabsInPlace()
            showToast("已重置指纹 #\(nextProfile.id) 并重载页面")
        case .freshBlankSession:
            for tab in tabs {
                wssBridge.closeSockets(for: tab.webView)
                tab.webView.stopLoading()
                tab.webView.navigationDelegate = nil
                tab.webView.uiDelegate = nil
            }
            tabs.removeAll()
            activeTabId = nil
            _ = openNewTab(url: nil, switchToTab: true)
            showToast("已重置指纹 #\(nextProfile.id) 并开启全新空白会话")
        }
    }

    /// Applies updated timezone / language / WebRTC preferences to the current incognito fingerprint
    /// and rebuilds incognito tabs so changes take effect immediately.
    func applyIncognitoFingerprintPreferences() {
        let store = ProxyWebStore.shared
        guard store.isIncognito else { return }
        incognitoFingerprint.timezoneId = store.incognitoFingerprintTimezone
        incognitoFingerprint.languageId = store.incognitoFingerprintLanguage
        incognitoFingerprint.blockWebRTC = store.incognitoBlockWebRTC
        rebuildAllTabsInPlace()
        showToast("已应用指纹环境配置（#\(incognitoFingerprint.id)）")
    }

    private func rebuildAllTabsInPlace() {
        let previousActiveId = activeTabId
        for tab in tabs {
            wssBridge.closeSockets(for: tab.webView)
            tab.clearSniffedMedia()
            tab.lastError = nil
            let newWV = makeWebView(isDesktopMode: tab.isDesktopMode, pageZoom: tab.pageZoom)
            tab.replaceWebView(newWV)
            if let url = URL(string: tab.urlString), !tab.urlString.isEmpty {
                loadURL(url, in: tab)
            }
        }
        if let previousActiveId, tabs.contains(where: { $0.id == previousActiveId }) {
            activeTabId = previousActiveId
        }
    }

    func toggleSelfSignedCertAndReload() {
        ProxyWebStore.shared.allowSelfSignedWebCert.toggle()
        Task {
            await syncRelayAndRebuildTabs(showSwitchToast: false)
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

    private func syncRelayAndRebuildTabs(showSwitchToast: Bool = true) async {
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

        rebuildAllTabsInPlace()
        if showSwitchToast {
            showToast("已切换到：\(ProxyWebStore.shared.activeProfile.name)")
        }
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
            if needsLoopbackRelay {
                if activeRelayPort > 0,
                   let port = NWEndpoint.Port(rawValue: UInt16(activeRelayPort)) {
                    let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
                    store.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: endpoint)]
                } else {
                    // Fail-closed: never silently fall back to direct network when a proxy profile is active.
                    let failClosedEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(integerLiteral: 1))
                    store.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: failClosedEndpoint)]
                }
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
        if ProxyWebStore.shared.isIncognito {
            userContent.addUserScript(WKUserScript(
                source: incognitoFingerprint.makeInjectionScript(isDesktop: isDesktopMode),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
        }

        userContent.addUserScript(WKUserScript(
            source: Self.viewportZoomUnlockScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))

        userContent.addUserScript(WKUserScript(
            source: Self.mediaSnifferScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        userContent.add(WeakWKScriptMessageHandler(target: self), name: Self.mediaSnifferHandlerName)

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
        if ProxyWebStore.shared.isIncognito {
            wv.customUserAgent = incognitoFingerprint.userAgent(isDesktop: isDesktopMode)
        } else {
            wv.customUserAgent = isDesktopMode ? Self.desktopUserAgent : nil
        }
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
        var req = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 35)
        if ProxyWebStore.shared.isIncognito,
           let acceptLang = incognitoFingerprint.acceptLanguageHeader() {
            req.setValue(acceptLang, forHTTPHeaderField: "Accept-Language")
        }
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
        if ProxyWebStore.shared.isIncognito {
            wssBridge.closeSockets(for: tab.webView)
            let newWV = makeWebView(isDesktopMode: tab.isDesktopMode, pageZoom: tab.pageZoom)
            tab.replaceWebView(newWV)
        } else {
            tab.webView.customUserAgent = tab.isDesktopMode ? Self.desktopUserAgent : nil
        }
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
        guard let t = tab(for: webView) else { return }
        t.lastError = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        wssBridge.closeSockets(for: webView)
        tab(for: webView)?.clearSniffedMedia()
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

    // MARK: - Media Sniffer Actions & Cookie Extraction

    func rescanActiveTabMedia() {
        guard let tab = activeTab else { return }
        tab.webView.evaluateJavaScript("window.__omniDeskScanMedia && window.__omniDeskScanMedia();", completionHandler: nil)
    }

    func collectCookieHeader(for mediaURL: URL, in tab: ProxyBrowserTab) async -> String {
        let store = tab.webView.configuration.websiteDataStore.httpCookieStore
        let cookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            store.getAllCookies { list in
                continuation.resume(returning: list)
            }
        }
        let targetHost = (mediaURL.host ?? "").lowercased()
        let targetPath = mediaURL.path.isEmpty ? "/" : mediaURL.path
        let isHTTPS = mediaURL.scheme?.lowercased() == "https"
        let now = Date()

        var pairs: [String] = []
        var seenNames = Set<String>()
        for c in cookies {
            if let exp = c.expiresDate, exp < now { continue }
            if c.isSecure && !isHTTPS { continue }
            let dom = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !dom.isEmpty else { continue }
            // Strict target-host + path match (never leak pageHost cookies to third-party CDN domains)
            let matchesTarget = targetHost == dom || targetHost.hasSuffix("." + dom)
            let cookiePath = c.path.isEmpty ? "/" : c.path
            let matchesPath = targetPath == cookiePath
                || targetPath.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/")
            if matchesTarget && matchesPath {
                if seenNames.insert(c.name).inserted {
                    pairs.append("\(c.name)=\(c.value)")
                }
            }
        }
        return pairs.joined(separator: "; ")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let tab = tabs.first(where: { $0.webView === webView }) {
            AppLogger.shared.warn("proxyweb", "WebContent process terminated; reloading tab \(tab.urlString)")
            webView.reload()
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

    // MARK: - WKScriptMessageHandler (Media Sniffer)

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.mediaSnifferHandlerName,
              let payload = message.body as? [String: Any],
              let rawURL = payload["url"] as? String else {
            return
        }
        let trimmedURL = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty,
              let parsed = URL(string: trimmedURL),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return
        }
        guard let targetTab = message.webView.flatMap({ tab(for: $0) }) ?? activeTab else {
            return
        }

        let kindRaw = (payload["kind"] as? String)?.lowercased() ?? "direct"
        let kind: ProxySniffedMediaKind = (kindRaw == "hls") ? .hls : .directVideo
        let ext = (payload["ext"] as? String ?? "").lowercased()
        let mime = (payload["mimeType"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let jsTitle = (payload["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let title = !jsTitle.isEmpty ? jsTitle : targetTab.title
        let referer = (payload["referer"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveReferer = !referer.isEmpty ? referer : targetTab.urlString
        let ua = (payload["userAgent"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceHint = (payload["source"] as? String ?? "dom")

        // Normalize ID by stripping URL fragment
        let normalizedID = trimmedURL.components(separatedBy: "#").first ?? trimmedURL
        let item = ProxySniffedMedia(
            id: normalizedID,
            url: trimmedURL,
            title: title,
            kind: kind,
            mimeType: mime,
            fileExtension: ext,
            referer: effectiveReferer,
            userAgent: ua,
            sourceHint: sourceHint,
            detectedAt: Date()
        )
        targetTab.recordSniffedMedia(item)
    }
}
