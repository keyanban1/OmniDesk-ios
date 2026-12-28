//
//  WebSocketSelfSignedBridge.swift
//  Scrcpy Remote
//
//  Bridges wss:// WebSocket connections from WKWebView (main frame & iframes)
//  to native URLSessionWebSocketTask when "Allow Self-Signed HTTPS" is enabled.
//  Why: iOS 17/18 WKWebView's internal WebSocket engine often skips
//  WKNavigationDelegate.didReceive(_:challenge:) for self-signed wss:// hosts
//  (e.g. Proxmox VE noVNC/xterm, Portainer, NAS), whereas URLSessionDelegate
//  always honors server trust and supports iOS 17+ SOCKS5 ProxyConfiguration.
//  Plain ws:// connections stay untouched on native WKWebView WebSocket.
//

import Foundation
import WebKit
import Network

/// Prevents retain cycles caused by WKUserContentController strongly retaining message handlers.
@MainActor
final class WeakWKScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

@MainActor
final class WebSocketSelfSignedBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "__ldWssBridge"

    private final class BridgedSocket {
        let id: String
        weak var webView: WKWebView?
        let frameInfo: WKFrameInfo
        let task: URLSessionWebSocketTask
        var didSendClose: Bool = false

        init(id: String, webView: WKWebView, frameInfo: WKFrameInfo, task: URLSessionWebSocketTask) {
            self.id = id
            self.webView = webView
            self.frameInfo = frameInfo
            self.task = task
        }
    }

    /// Separate non-isolated delegate proxy so URLSessionDelegate methods satisfy Swift concurrency cleanly.
    private final class SessionDelegateProxy: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
        weak var owner: WebSocketSelfSignedBridge?
        var allowSelfSignedCert: Bool

        init(owner: WebSocketSelfSignedBridge, allowSelfSignedCert: Bool) {
            self.owner = owner
            self.allowSelfSignedCert = allowSelfSignedCert
            super.init()
        }

        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
               allowSelfSignedCert,
               let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
                return
            }
            completionHandler(.performDefaultHandling, nil)
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didOpenWithProtocol protocolName: String?
        ) {
            Task { @MainActor [weak self] in
                self?.owner?.handleDidOpen(task: webSocketTask, protocolName: protocolName)
            }
        }

        func urlSession(
            _ session: URLSession,
            webSocketTask: URLSessionWebSocketTask,
            didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
            reason: Data?
        ) {
            let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            Task { @MainActor [weak self] in
                self?.owner?.handleDidClose(task: webSocketTask, code: closeCode.rawValue, reason: reasonStr)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            Task { @MainActor [weak self] in
                self?.owner?.handleDidComplete(task: task, error: error)
            }
        }
    }

    private var useTailscale: Bool = false
    private var socks5Port: Int = 0
    private var allowSelfSignedCert: Bool = true

    private var urlSession: URLSession? = nil
    private var delegateProxy: SessionDelegateProxy? = nil
    private var socketsById: [String: BridgedSocket] = [:]
    private var socketIdByTaskId: [Int: String] = [:]
    private var sessionGeneration: UInt64 = 0

    func updateRoute(useTailscale: Bool, socks5Port: Int, allowSelfSignedCert: Bool) {
        let changed = (self.useTailscale != useTailscale)
            || (self.socks5Port != socks5Port)
            || (self.allowSelfSignedCert != allowSelfSignedCert)
        self.useTailscale = useTailscale
        self.socks5Port = socks5Port
        self.allowSelfSignedCert = allowSelfSignedCert
        delegateProxy?.allowSelfSignedCert = allowSelfSignedCert

        if changed {
            invalidateSession()
        }
    }

    func closeSockets(for webView: WKWebView) {
        let matching = socketsById.values.filter { $0.webView === webView || $0.webView == nil }
        for entry in matching {
            entry.didSendClose = true
            entry.task.cancel(with: .goingAway, reason: nil)
            socketsById.removeValue(forKey: entry.id)
            socketIdByTaskId.removeValue(forKey: entry.task.taskIdentifier)
        }
    }

    func teardown() {
        invalidateSession()
    }

    private func invalidateSession() {
        sessionGeneration &+= 1
        for entry in socketsById.values {
            entry.didSendClose = true
            entry.task.cancel(with: .goingAway, reason: nil)
        }
        socketsById.removeAll()
        socketIdByTaskId.removeAll()

        urlSession?.invalidateAndCancel()
        urlSession = nil
        delegateProxy = nil
    }

    private func ensureSession() -> URLSession {
        if let existing = urlSession {
            return existing
        }
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 20

        if #available(iOS 17.0, *), useTailscale, socks5Port > 0,
           let port = NWEndpoint.Port(rawValue: UInt16(socks5Port)) {
            let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
            config.proxyConfigurations = [ProxyConfiguration(socksv5Proxy: endpoint)]
        }

        let proxy = SessionDelegateProxy(owner: self, allowSelfSignedCert: allowSelfSignedCert)
        let session = URLSession(configuration: config, delegate: proxy, delegateQueue: .main)
        self.delegateProxy = proxy
        self.urlSession = session
        return session
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName,
              let body = message.body as? [String: Any],
              let action = body["action"] as? String,
              let id = body["id"] as? String else {
            return
        }

        switch action {
        case "connect":
            guard let webView = message.webView,
                  let urlStr = body["url"] as? String,
                  let url = URL(string: urlStr) else {
                return
            }
            let protocols = body["protocols"] as? [String] ?? []
            openSocket(id: id, url: url, protocols: protocols, webView: webView, frameInfo: message.frameInfo)

        case "send":
            guard let entry = socketsById[id],
                  let kind = body["type"] as? String,
                  let payload = body["data"] as? String else {
                return
            }
            if kind == "text" {
                entry.task.send(.string(payload)) { [weak self] error in
                    if let error = error {
                        Task { @MainActor [weak self] in
                            self?.handleSendError(id: id, error: error)
                        }
                    }
                }
            } else if kind == "binary", let data = Data(base64Encoded: payload) {
                entry.task.send(.data(data)) { [weak self] error in
                    if let error = error {
                        Task { @MainActor [weak self] in
                            self?.handleSendError(id: id, error: error)
                        }
                    }
                }
            }

        case "close":
            guard let entry = socketsById[id] else { return }
            let rawCode = body["code"] as? Int ?? URLSessionWebSocketTask.CloseCode.normalClosure.rawValue
            let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: rawCode) ?? .normalClosure
            let reasonData = (body["reason"] as? String)?.data(using: .utf8)
            entry.task.cancel(with: closeCode, reason: reasonData)

        default:
            break
        }
    }

    // MARK: - Socket Lifecycle

    private func openSocket(
        id: String,
        url: URL,
        protocols: [String],
        webView: WKWebView,
        frameInfo: WKFrameInfo
    ) {
        let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
        let userAgent = webView.customUserAgent
        let originHeader = Self.originString(from: frameInfo.securityOrigin)
        let expectedGen = sessionGeneration

        cookieStore.getAllCookies { [weak self, weak webView] allCookies in
            Task { @MainActor [weak self, weak webView] in
                guard let self = self,
                      self.sessionGeneration == expectedGen,
                      let webView = webView else { return }
                var request = URLRequest(url: url)
                request.timeoutInterval = 20

                if let origin = originHeader {
                    request.setValue(origin, forHTTPHeaderField: "Origin")
                }
                if let ua = userAgent, !ua.isEmpty {
                    request.setValue(ua, forHTTPHeaderField: "User-Agent")
                }
                if !protocols.isEmpty {
                    request.setValue(protocols.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
                }

                let matchedCookies = Self.matchingCookies(allCookies, for: url)
                if !matchedCookies.isEmpty {
                    let headers = HTTPCookie.requestHeaderFields(with: matchedCookies)
                    for (k, v) in headers {
                        request.setValue(v, forHTTPHeaderField: k)
                    }
                }

                let session = self.ensureSession()
                let task = session.webSocketTask(with: request)
                task.maximumMessageSize = 64 * 1024 * 1024

                let entry = BridgedSocket(id: id, webView: webView, frameInfo: frameInfo, task: task)
                self.socketsById[id] = entry
                self.socketIdByTaskId[task.taskIdentifier] = id
                task.resume()
            }
        }
    }

    private func handleDidOpen(task: URLSessionWebSocketTask, protocolName: String?) {
        guard let id = socketIdByTaskId[task.taskIdentifier],
              let entry = socketsById[id] else {
            return
        }
        dispatchToJS(entry: entry, payload: [
            "id": id,
            "event": "open",
            "protocol": protocolName ?? ""
        ])
        receiveNextMessage(for: entry)
    }

    private func receiveNextMessage(for entry: BridgedSocket) {
        let socketId = entry.id
        let expectedTaskId = entry.task.taskIdentifier
        entry.task.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self = self,
                      let liveEntry = self.socketsById[socketId],
                      liveEntry.task.taskIdentifier == expectedTaskId else {
                    return
                }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        self.dispatchToJS(entry: liveEntry, payload: [
                            "id": socketId,
                            "event": "message",
                            "type": "text",
                            "data": text
                        ])
                    case .data(let data):
                        self.dispatchToJS(entry: liveEntry, payload: [
                            "id": socketId,
                            "event": "message",
                            "type": "binary",
                            "data": data.base64EncodedString()
                        ])
                    @unknown default:
                        break
                    }
                    self.receiveNextMessage(for: liveEntry)

                case .failure:
                    // Completion / close delegate handles final close notification cleanly
                    break
                }
            }
        }
    }

    private func handleSendError(id: String, error: Error) {
        guard let entry = socketsById[id], !entry.didSendClose else { return }
        dispatchToJS(entry: entry, payload: [
            "id": id,
            "event": "error",
            "message": error.localizedDescription
        ])
    }

    private func handleDidClose(task: URLSessionWebSocketTask, code: Int, reason: String) {
        guard let id = socketIdByTaskId[task.taskIdentifier],
              let entry = socketsById[id] else {
            return
        }
        emitCloseAndRemove(entry: entry, code: code, reason: reason, wasClean: true)
    }

    private func handleDidComplete(task: URLSessionTask, error: Error?) {
        guard let id = socketIdByTaskId[task.taskIdentifier],
              let entry = socketsById[id] else {
            return
        }
        if let error = error, !entry.didSendClose {
            dispatchToJS(entry: entry, payload: [
                "id": id,
                "event": "error",
                "message": error.localizedDescription
            ])
        }
        let closeCode = (task as? URLSessionWebSocketTask)?.closeCode.rawValue ?? 1006
        let normalizedCode = closeCode == 0 ? (error == nil ? 1000 : 1006) : closeCode
        emitCloseAndRemove(
            entry: entry,
            code: normalizedCode,
            reason: error?.localizedDescription ?? "",
            wasClean: error == nil
        )
    }

    private func emitCloseAndRemove(entry: BridgedSocket, code: Int, reason: String, wasClean: Bool) {
        if !entry.didSendClose {
            entry.didSendClose = true
            dispatchToJS(entry: entry, payload: [
                "id": entry.id,
                "event": "close",
                "code": code,
                "reason": reason,
                "wasClean": wasClean
            ])
        }
        socketsById.removeValue(forKey: entry.id)
        socketIdByTaskId.removeValue(forKey: entry.task.taskIdentifier)
    }

    private func dispatchToJS(entry: BridgedSocket, payload: [String: Any]) {
        guard let webView = entry.webView,
              let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: []),
              var jsonStr = String(data: jsonData, encoding: .utf8) else {
            return
        }
        jsonStr = jsonStr
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        let js = "window.__ldWssDispatch && window.__ldWssDispatch(\(jsonStr));"
        webView.evaluateJavaScript(js, in: entry.frameInfo, in: .page, completionHandler: nil)
    }

    // MARK: - Helpers

    private static func originString(from origin: WKSecurityOrigin) -> String? {
        guard !origin.protocol.isEmpty, !origin.host.isEmpty else { return nil }
        let isDefaultPort = (origin.protocol == "https" && origin.port == 443)
            || (origin.protocol == "http" && origin.port == 80)
            || origin.port == 0
        if isDefaultPort {
            return "\(origin.protocol)://\(origin.host)"
        }
        return "\(origin.protocol)://\(origin.host):\(origin.port)"
    }

    private static func matchingCookies(_ cookies: [HTTPCookie], for url: URL) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        let now = Date()

        return cookies.filter { cookie in
            if let exp = cookie.expiresDate, exp < now {
                return false
            }
            let cookieDomain = cookie.domain.lowercased()
            let domainMatches: Bool
            if cookieDomain.hasPrefix(".") {
                let bare = String(cookieDomain.dropFirst())
                domainMatches = (host == bare) || host.hasSuffix(cookieDomain)
            } else {
                domainMatches = (host == cookieDomain) || host.hasSuffix("." + cookieDomain)
            }
            guard domainMatches else { return false }

            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            return path == cookiePath || path.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/")
        }
    }

    // MARK: - Injected JavaScript Shim (intercepts wss:// only; leaves ws:// native)

    static let shimScriptSource = """
    (function() {
        if (window.__ldWssShimInstalled) return;
        window.__ldWssShimInstalled = true;

        var NativeWebSocket = window.WebSocket;
        if (!NativeWebSocket) return;

        var registry = Object.create(null);
        var framePrefix = Math.random().toString(36).slice(2, 10) + '_';
        var nextId = 1;

        function postBridge(msg) {
            try {
                window.webkit.messageHandlers.\(handlerName).postMessage(msg);
            } catch (e) {}
        }

        function bytesToBase64(bytes) {
            var chunkSize = 0x8000;
            var chunks = [];
            for (var i = 0; i < bytes.length; i += chunkSize) {
                var sub = bytes.subarray(i, Math.min(i + chunkSize, bytes.length));
                chunks.push(String.fromCharCode.apply(null, sub));
            }
            return btoa(chunks.join(''));
        }

        function base64ToBytes(b64) {
            var bin = atob(b64);
            var len = bin.length;
            var out = new Uint8Array(len);
            for (var i = 0; i < len; i++) {
                out[i] = bin.charCodeAt(i);
            }
            return out;
        }

        function makeEvent(type, props) {
            var evt;
            try {
                if (type === 'message') {
                    evt = new MessageEvent('message', props || {});
                } else if (type === 'close' && typeof CloseEvent === 'function') {
                    evt = new CloseEvent('close', props || {});
                } else {
                    evt = new Event(type);
                    if (props) {
                        for (var k in props) {
                            try { evt[k] = props[k]; } catch (e) {}
                        }
                    }
                }
            } catch (e) {
                evt = { type: type };
                if (props) {
                    for (var k2 in props) { evt[k2] = props[k2]; }
                }
            }
            return evt;
        }

        function BridgedWebSocket(url, protocols) {
            var resolvedUrl;
            try {
                resolvedUrl = new URL(String(url), window.location.href).href;
            } catch (e) {
                resolvedUrl = String(url);
            }

            if (!/^wss:/i.test(resolvedUrl)) {
                return protocols === undefined
                    ? new NativeWebSocket(url)
                    : new NativeWebSocket(url, protocols);
            }

            var id = framePrefix + String(nextId++);
            this.__id = id;
            this.url = resolvedUrl;
            this.readyState = 0; // CONNECTING
            this.bufferedAmount = 0;
            this.extensions = '';
            this.protocol = '';
            this.binaryType = 'blob';
            this.onopen = null;
            this.onmessage = null;
            this.onerror = null;
            this.onclose = null;
            this.__listeners = Object.create(null);

            var protoList = [];
            if (typeof protocols === 'string') {
                protoList = [protocols];
            } else if (Array.isArray(protocols)) {
                protoList = protocols.map(function(p) { return String(p); });
            }

            registry[id] = this;
            postBridge({
                action: 'connect',
                id: id,
                url: resolvedUrl,
                protocols: protoList
            });
        }

        BridgedWebSocket.CONNECTING = 0;
        BridgedWebSocket.OPEN = 1;
        BridgedWebSocket.CLOSING = 2;
        BridgedWebSocket.CLOSED = 3;

        BridgedWebSocket.prototype.CONNECTING = 0;
        BridgedWebSocket.prototype.OPEN = 1;
        BridgedWebSocket.prototype.CLOSING = 2;
        BridgedWebSocket.prototype.CLOSED = 3;

        BridgedWebSocket.prototype.addEventListener = function(type, listener, options) {
            if (typeof listener !== 'function') return;
            var list = this.__listeners[type] || (this.__listeners[type] = []);
            var once = !!(options && typeof options === 'object' ? options.once : false);
            for (var i = 0; i < list.length; i++) {
                if (list[i].fn === listener) return;
            }
            list.push({ fn: listener, once: once });
        };

        BridgedWebSocket.prototype.removeEventListener = function(type, listener) {
            var list = this.__listeners[type];
            if (!list) return;
            this.__listeners[type] = list.filter(function(item) { return item.fn !== listener; });
        };

        BridgedWebSocket.prototype.dispatchEvent = function(evt) {
            if (!evt || !evt.type) return false;
            var handler = this['on' + evt.type];
            if (typeof handler === 'function') {
                try { handler.call(this, evt); } catch (e) {}
            }
            var list = this.__listeners[evt.type];
            if (list && list.length) {
                var snapshot = list.slice();
                for (var i = 0; i < snapshot.length; i++) {
                    var item = snapshot[i];
                    if (item.once) {
                        this.removeEventListener(evt.type, item.fn);
                    }
                    try { item.fn.call(this, evt); } catch (e) {}
                }
            }
            return true;
        };

        BridgedWebSocket.prototype.send = function(data) {
            if (this.readyState === 0) {
                throw new DOMException('Failed to execute send on WebSocket: Still in CONNECTING state.', 'InvalidStateError');
            }
            if (this.readyState !== 1) return;

            var id = this.__id;
            if (typeof data === 'string') {
                postBridge({ action: 'send', id: id, type: 'text', data: data });
            } else if (data instanceof ArrayBuffer) {
                postBridge({ action: 'send', id: id, type: 'binary', data: bytesToBase64(new Uint8Array(data)) });
            } else if (ArrayBuffer.isView(data)) {
                var view = new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
                postBridge({ action: 'send', id: id, type: 'binary', data: bytesToBase64(view) });
            } else if (typeof Blob !== 'undefined' && data instanceof Blob) {
                var reader = new FileReader();
                var selfWs = this;
                reader.onload = function() {
                    if (selfWs.readyState === 1 && reader.result instanceof ArrayBuffer) {
                        postBridge({ action: 'send', id: id, type: 'binary', data: bytesToBase64(new Uint8Array(reader.result)) });
                    }
                };
                reader.readAsArrayBuffer(data);
            } else {
                postBridge({ action: 'send', id: id, type: 'text', data: String(data) });
            }
        };

        BridgedWebSocket.prototype.close = function(code, reason) {
            if (this.readyState === 2 || this.readyState === 3) return;
            this.readyState = 2; // CLOSING
            postBridge({
                action: 'close',
                id: this.__id,
                code: typeof code === 'number' ? code : 1000,
                reason: typeof reason === 'string' ? reason : ''
            });
        };

        window.__ldWssDispatch = function(msg) {
            if (!msg || !msg.id) return;
            var ws = registry[msg.id];
            if (!ws) return;

            if (msg.event === 'open') {
                ws.protocol = msg.protocol || '';
                ws.readyState = 1; // OPEN
                ws.dispatchEvent(makeEvent('open'));
            } else if (msg.event === 'message') {
                var data = msg.data;
                if (msg.type === 'binary') {
                    var bytes = base64ToBytes(msg.data || '');
                    data = (ws.binaryType === 'arraybuffer') ? bytes.buffer : new Blob([bytes]);
                }
                var originStr = '';
                try { originStr = new URL(ws.url).origin; } catch (e) {}
                ws.dispatchEvent(makeEvent('message', { data: data, origin: originStr }));
            } else if (msg.event === 'error') {
                ws.dispatchEvent(makeEvent('error', { message: msg.message || '' }));
            } else if (msg.event === 'close') {
                ws.readyState = 3; // CLOSED
                delete registry[msg.id];
                ws.dispatchEvent(makeEvent('close', {
                    code: typeof msg.code === 'number' ? msg.code : 1000,
                    reason: msg.reason || '',
                    wasClean: !!msg.wasClean
                }));
            }
        };

        window.addEventListener('pagehide', function() {
            for (var id in registry) {
                try {
                    postBridge({ action: 'close', id: id, code: 1001, reason: 'pagehide' });
                } catch (e) {}
            }
            registry = Object.create(null);
        });

        window.WebSocket = BridgedWebSocket;
    })();
    """
}
