import Foundation

enum BridgeError: LocalizedError {
    case notStarted
    case startupFailed(String)
    case httpError(Int, String)

    var errorDescription: String? {
        switch self {
        case .notStarted: return "内置 Go 网络核心尚未启动"
        case .startupFailed(let msg): return "启动 Go 网络核心失败: \(msg)"
        case .httpError(let code, let msg): return "Bridge HTTP \(code): \(msg)"
        }
    }
}

final class BridgeClient {
    static let shared = BridgeClient()

    private let stateLock = NSLock()
    private(set) var port: Int = 0
    private(set) var token: String = ""
    private let session: URLSession
    private let longSession: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 35
        cfg.timeoutIntervalForResource = 60
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)

        let longCfg = URLSessionConfiguration.ephemeral
        longCfg.timeoutIntervalForRequest = 300
        longCfg.timeoutIntervalForResource = 3600
        longCfg.urlCache = nil
        longCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.longSession = URLSession(configuration: longCfg)
    }

    private func sessionFor(timeoutSeconds: TimeInterval?) -> URLSession {
        if let t = timeoutSeconds, t > 60 {
            return longSession
        }
        return session
    }

    private func shouldRetryBridgeDisconnect(_ error: Error, method: String, allowRecoveryRetry: Bool) -> Bool {
        guard allowRecoveryRetry, let urlErr = error as? URLError else { return false }
        if urlErr.code == .cannotConnectToHost {
            return true
        }
        if urlErr.code == .networkConnectionLost && method.uppercased() == "GET" {
            return true
        }
        return false
    }

    var isStarted: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return port > 0 && !token.isEmpty
    }

    var baseURLString: String {
        stateLock.lock()
        let p = port
        stateLock.unlock()
        return "http://127.0.0.1:\(p)"
    }

    var currentToken: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return token
    }

    func start() throws {
        if isStarted { return }
        try startOrRecover(isRecovery: false)
    }

    /// Re-verifies the Go loopback TCP listener (which iOS may reclaim during background
    /// suspension) and transparently rebinds it if needed while keeping Tailscale alive.
    func ensureRunning() throws {
        try startOrRecover(isRecovery: isStarted)
    }

    func isLocalBridgeDisconnectError(_ error: Error) -> Bool {
        guard let urlErr = error as? URLError else { return false }
        return urlErr.code == .cannotConnectToHost || urlErr.code == .networkConnectionLost
    }

    private func startOrRecover(isRecovery: Bool) throws {
        stateLock.lock()
        defer { stateLock.unlock() }

        let tsStatePath = OmniDeskSharedPaths.tailscaleStateDirectory

        let payload: [String: Any] = [
            "stateDir": tsStatePath,
            "logDir": AppLogger.shared.logDirectory.path,
            "bindAddr": "127.0.0.1:0",
            "loggingEnabled": AppLogger.shared.isEnabled
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let jsonStr = String(data: data, encoding: .utf8) ?? "{}"

        let rawResponse: String = jsonStr.withCString { cStr in
            let mutablePtr = UnsafeMutablePointer(mutating: cStr)
            guard let outPtr = PveBridgeStart(mutablePtr) else { return "" }
            defer { PveBridgeFreeString(outPtr) }
            return String(cString: outPtr)
        }

        guard let respData = rawResponse.data(using: .utf8),
              let info = try? JSONDecoder().decode(BridgeStartInfo.self, from: respData) else {
            AppLogger.shared.error("bridge", "Invalid PveBridgeStart response: \(rawResponse)")
            throw BridgeError.startupFailed("无法解析启动响应")
        }
        if let err = info.error, !err.isEmpty {
            AppLogger.shared.error("bridge", "PveBridgeStart error: \(err)")
            throw BridgeError.startupFailed(err)
        }

        let prevPort = self.port
        self.port = info.port
        self.token = info.token
        if isRecovery {
            if prevPort != info.port {
                AppLogger.shared.warn("bridge", "Recovered Go bridge on new port 127.0.0.1:\(info.port) (prev=\(prevPort))")
            } else {
                AppLogger.shared.info("bridge", "Verified/recovered Go bridge on 127.0.0.1:\(info.port)")
            }
        } else {
            AppLogger.shared.info("bridge", "Go bridge started on 127.0.0.1:\(info.port)")
        }
    }

    func stop() {
        stateLock.lock()
        PveBridgeStop()
        port = 0
        token = ""
        stateLock.unlock()
        AppLogger.shared.info("bridge", "Go bridge stopped")
    }

    // MARK: - Tailscale Controls

    func startTailscale(hostname: String, authKey: String, controlUrl: String, acceptRoutes: Bool = true) async throws -> TsStatus {
        AppLogger.shared.info("tailscale", "Requesting tsnet start hostname=\(hostname) controlUrl=\(controlUrl) acceptRoutes=\(acceptRoutes)")
        return try await requestJSON(
            method: "POST",
            path: "/_bridge/ts/start",
            body: [
                "hostname": hostname,
                "authKey": authKey,
                "controlUrl": controlUrl,
                "ephemeral": false,
                "acceptRoutes": acceptRoutes
            ]
        )
    }

    func stopTailscale() async throws -> TsStatus {
        AppLogger.shared.info("tailscale", "Stopping tsnet node")
        return try await requestJSON(method: "POST", path: "/_bridge/ts/stop")
    }

    func logoutTailscale() async throws -> TsStatus {
        AppLogger.shared.warn("tailscale", "Logging out and resetting tsnet node")
        return try await requestJSON(method: "POST", path: "/_bridge/ts/logout")
    }

    func wakeTailscale(forceReconnectIfIdle: Bool = false) async throws -> TsStatus {
        try await requestJSON(
            method: "POST",
            path: "/_bridge/ts/wake",
            body: ["forceReconnectIfIdle": forceReconnectIfIdle]
        )
    }

    func fetchTailscaleStatus() async throws -> TsStatus {
        try await requestJSON(method: "GET", path: "/_bridge/ts/status")
    }

    // MARK: - Routing & Target Controls

    func configureTarget(
        profile: ServerProfile,
        secret: ServerSecret,
        ticket: String = "",
        csrfToken: String = ""
    ) async throws -> RouteState {
        let authDict: [String: Any]
        switch profile.authMode {
        case .token:
            authDict = [
                "type": "token",
                "tokenId": profile.fullTokenId,
                "tokenSecret": secret.tokenSecret
            ]
        case .password:
            authDict = [
                "type": ticket.isEmpty ? "none" : "ticket",
                "ticket": ticket,
                "csrfToken": csrfToken
            ]
        }

        let body: [String: Any] = [
            "serverId": profile.id,
            "name": profile.name,
            "lanUrl": profile.lanUrl,
            "tailscaleUrl": profile.tailscaleUrl,
            "publicUrl": profile.publicUrl,
            "routeMode": profile.routeMode.rawValue,
            "allowInsecureTls": profile.allowInsecureTls,
            "expectedFingerprint": profile.expectedFingerprint,
            "auth": authDict
        ]
        return try await requestJSON(method: "POST", path: "/_bridge/target/configure", body: body)
    }

    func updateTicketAuth(ticket: String, csrfToken: String) async throws {
        let _: [String: Bool] = try await requestJSON(
            method: "POST",
            path: "/_bridge/target/auth",
            body: [
                "type": "ticket",
                "ticket": ticket,
                "csrfToken": csrfToken
            ]
        )
    }

    func probeRoutes() async throws -> RouteState {
        try await requestJSON(method: "POST", path: "/_bridge/route/probe")
    }

    func setRouteMode(_ mode: RouteMode) async throws -> RouteState {
        try await requestJSON(method: "POST", path: "/_bridge/route/mode", body: ["mode": mode.rawValue])
    }

    func fetchRouteState() async throws -> RouteState {
        try await requestJSON(method: "GET", path: "/_bridge/route/state")
    }

    // MARK: - ProxyWeb Relay Controls

    func configureProxyWebRelay(
        mode: String,
        transport: String,
        host: String,
        port: Int,
        username: String,
        password: String,
        allowInsecureTLS: Bool
    ) async throws -> ProxyRelayState {
        let body: [String: Any] = [
            "mode": mode,
            "transport": transport,
            "host": host,
            "port": port,
            "username": username,
            "password": password,
            "allowInsecureTls": allowInsecureTLS
        ]
        return try await requestJSON(method: "POST", path: "/_bridge/proxyweb/configure", body: body)
    }

    func fetchProxyWebRelayState() async throws -> ProxyRelayState {
        try await requestJSON(method: "GET", path: "/_bridge/proxyweb/state")
    }

    func testProxyWebUpstream(
        mode: String,
        transport: String,
        host: String,
        port: Int,
        username: String,
        password: String,
        allowInsecureTLS: Bool
    ) async throws -> ProxyTestResult {
        let body: [String: Any] = [
            "mode": mode,
            "transport": transport,
            "host": host,
            "port": port,
            "username": username,
            "password": password,
            "allowInsecureTls": allowInsecureTLS
        ]
        return try await requestJSON(method: "POST", path: "/_bridge/proxyweb/test", body: body)
    }

    func probeProxyWebMedia(
        url: String,
        referer: String,
        userAgent: String,
        cookies: String,
        allowInsecureTLS: Bool
    ) async throws -> ProxyMediaProbeResult {
        let body: [String: Any] = [
            "url": url,
            "referer": referer,
            "userAgent": userAgent,
            "cookies": cookies,
            "allowInsecureTls": allowInsecureTLS
        ]
        return try await requestJSON(method: "POST", path: "/_bridge/proxyweb/media/probe", body: body)
    }

    // MARK: - Logs

    func fetchGoLogs(limit: Int = 500) async throws -> GoLogSnapshot {
        try await requestJSON(method: "GET", path: "/_bridge/logs?limit=\(limit)")
    }

    func clearGoLogs() async throws {
        let _: [String: Bool] = try await requestJSON(method: "POST", path: "/_bridge/logs/clear")
    }

    func setGoLoggingEnabled(_ enabled: Bool) async throws {
        let _: [String: Bool] = try await requestJSON(
            method: "POST",
            path: "/_bridge/logs/config",
            body: ["enabled": enabled]
        )
    }

    // MARK: - Console URL Builders

    private static let strictQueryAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()

    private static func strictEncodeQuery(_ items: [(String, String)]) -> String {
        items.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: strictQueryAllowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: strictQueryAllowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
    }

    func buildNoVncURL(targetPath: String, vncPort: Int, vncTicket: String) -> URL? {
        let query = Self.strictEncodeQuery([
            ("targetPath", targetPath),
            ("port", "\(vncPort)"),
            ("vncticket", vncTicket),
            ("password", vncTicket),
            ("token", currentToken),
            ("scale", "1")
        ])
        return URL(string: "\(baseURLString)/_bridge/novnc/index.html?\(query)")
    }

    func buildXtermURL(targetPath: String, termPort: Int, termTicket: String, user: String) -> URL? {
        let query = Self.strictEncodeQuery([
            ("targetPath", targetPath),
            ("port", "\(termPort)"),
            ("vncticket", termTicket),
            ("user", user),
            ("token", currentToken)
        ])
        return URL(string: "\(baseURLString)/_bridge/xterm/index.html?\(query)")
    }

    func buildDockerLogsWSURL(containerId: String, tail: Int = 200, timestamps: Bool = true) -> URL? {
        guard isStarted else { return nil }
        let wsBase = baseURLString.replacingOccurrences(of: "http://", with: "ws://")
        let query = Self.strictEncodeQuery([
            ("container", containerId),
            ("tail", "\(tail)"),
            ("timestamps", timestamps ? "1" : "0"),
            ("token", currentToken)
        ])
        return URL(string: "\(wsBase)/_bridge/docker/ws/logs?\(query)")
    }

    func buildDockerExecWSURL(containerId: String, cmd: String, cols: Int, rows: Int) -> URL? {
        guard isStarted else { return nil }
        let wsBase = baseURLString.replacingOccurrences(of: "http://", with: "ws://")
        let query = Self.strictEncodeQuery([
            ("container", containerId),
            ("cmd", cmd),
            ("cols", "\(cols)"),
            ("rows", "\(rows)"),
            ("token", currentToken)
        ])
        return URL(string: "\(wsBase)/_bridge/docker/ws/exec?\(query)")
    }

    func buildShellTerminalWSURL() -> URL? {
        guard isStarted else { return nil }
        let wsBase = baseURLString.replacingOccurrences(of: "http://", with: "ws://")
        let query = Self.strictEncodeQuery([
            ("token", currentToken)
        ])
        return URL(string: "\(wsBase)/_bridge/shell/ws/terminal?\(query)")
    }

    // MARK: - Internal HTTP Helper

    func requestRawData<B: Encodable>(
        method: String,
        path: String,
        body: B,
        timeoutSeconds: TimeInterval = 120,
        allowRecoveryRetry: Bool = true
    ) async throws -> Data {
        guard isStarted, let url = URL(string: "\(baseURLString)\(path)") else {
            throw BridgeError.notStarted
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeoutSeconds
        req.setValue(currentToken, forHTTPHeaderField: "X-Bridge-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        let activeSession = sessionFor(timeoutSeconds: timeoutSeconds)
        do {
            (data, response) = try await activeSession.data(for: req)
        } catch {
            if shouldRetryBridgeDisconnect(error, method: method, allowRecoveryRetry: allowRecoveryRetry) {
                AppLogger.shared.warn("bridge", "Loopback socket disconnected on \(method) \(path); recovering and retrying")
                try ensureRunning()
                return try await requestRawData(
                    method: method,
                    path: path,
                    body: body,
                    timeoutSeconds: timeoutSeconds,
                    allowRecoveryRetry: false
                )
            }
            throw error
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errMsg = obj["error"] as? String,
               !errMsg.isEmpty {
                throw BridgeError.httpError(status, errMsg)
            }
            let msg = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw BridgeError.httpError(status, msg)
        }
        return data
    }

    func uploadMultipartJSON<T: Decodable, B: Encodable>(
        path: String,
        meta: B,
        fileData: Data,
        fileName: String,
        timeoutSeconds: TimeInterval = 180,
        allowRecoveryRetry: Bool = true
    ) async throws -> T {
        guard isStarted, let url = URL(string: "\(baseURLString)\(path)") else {
            throw BridgeError.notStarted
        }
        let boundary = "OmniDeskBoundary-\(UUID().uuidString)"
        let metaData = try JSONEncoder().encode(meta)
        let safeFileName = fileName.replacingOccurrences(of: "\"", with: "_")

        var body = Data()
        func append(_ string: String) {
            if let d = string.data(using: .utf8) {
                body.append(d)
            }
        }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"meta\"\r\n")
        append("Content-Type: application/json\r\n\r\n")
        body.append(metaData)
        append("\r\n")

        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeFileName)\"\r\n")
        append("Content-Type: application/octet-stream\r\n\r\n")
        body.append(fileData)
        append("\r\n--\(boundary)--\r\n")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue(currentToken, forHTTPHeaderField: "X-Bridge-Token")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let data: Data
        let response: URLResponse
        let activeSession = sessionFor(timeoutSeconds: timeoutSeconds)
        do {
            (data, response) = try await activeSession.data(for: req)
        } catch {
            if shouldRetryBridgeDisconnect(error, method: "POST", allowRecoveryRetry: allowRecoveryRetry) {
                AppLogger.shared.warn("bridge", "Loopback socket disconnected on multipart POST \(path); recovering and retrying")
                try ensureRunning()
                return try await uploadMultipartJSON(
                    path: path,
                    meta: meta,
                    fileData: fileData,
                    fileName: fileName,
                    timeoutSeconds: timeoutSeconds,
                    allowRecoveryRetry: false
                )
            }
            throw error
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errMsg = obj["error"] as? String,
               !errMsg.isEmpty {
                throw BridgeError.httpError(status, errMsg)
            }
            let msg = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw BridgeError.httpError(status, msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Streams a local file to a Go multipart endpoint using a disk-staged temporary body file,
    /// avoiding loading the entire payload into RAM.
    func uploadMultipartFileJSON<T: Decodable, B: Encodable>(
        path: String,
        meta: B,
        fileURL: URL,
        fileName: String,
        timeoutSeconds: TimeInterval = 3600,
        allowRecoveryRetry: Bool = true
    ) async throws -> T {
        guard isStarted, let url = URL(string: "\(baseURLString)\(path)") else {
            throw BridgeError.notStarted
        }
        let boundary = "OmniDeskBoundary-\(UUID().uuidString)"
        let metaData = try JSONEncoder().encode(meta)
        let safeFileName = fileName.replacingOccurrences(of: "\"", with: "_")

        let stageDir = FileManager.default.temporaryDirectory.appendingPathComponent("ShellPilotDownloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let stagedBodyURL = stageDir.appendingPathComponent("multipart-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: stagedBodyURL) }

        try await Task.detached(priority: .utility) {
            FileManager.default.createFile(atPath: stagedBodyURL.path, contents: nil)
            let outHandle = try FileHandle(forWritingTo: stagedBodyURL)
            defer { try? outHandle.close() }

            func writeString(_ s: String) throws {
                if let d = s.data(using: .utf8) {
                    try outHandle.write(contentsOf: d)
                }
            }

            try writeString("--\(boundary)\r\n")
            try writeString("Content-Disposition: form-data; name=\"meta\"\r\n")
            try writeString("Content-Type: application/json\r\n\r\n")
            try outHandle.write(contentsOf: metaData)
            try writeString("\r\n")

            try writeString("--\(boundary)\r\n")
            try writeString("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeFileName)\"\r\n")
            try writeString("Content-Type: application/octet-stream\r\n\r\n")

            let inHandle = try FileHandle(forReadingFrom: fileURL)
            defer { try? inHandle.close() }
            while true {
                let chunk = try inHandle.read(upToCount: 256 * 1024) ?? Data()
                if chunk.isEmpty { break }
                try outHandle.write(contentsOf: chunk)
            }
            try writeString("\r\n--\(boundary)--\r\n")
        }.value

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue(currentToken, forHTTPHeaderField: "X-Bridge-Token")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await longSession.upload(for: req, fromFile: stagedBodyURL)
        } catch {
            if shouldRetryBridgeDisconnect(error, method: "POST", allowRecoveryRetry: allowRecoveryRetry) {
                AppLogger.shared.warn("bridge", "Loopback socket disconnected on file upload POST \(path); recovering and retrying")
                try ensureRunning()
                return try await uploadMultipartFileJSON(
                    path: path,
                    meta: meta,
                    fileURL: fileURL,
                    fileName: fileName,
                    timeoutSeconds: timeoutSeconds,
                    allowRecoveryRetry: false
                )
            }
            throw error
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errMsg = obj["error"] as? String,
               !errMsg.isEmpty {
                throw BridgeError.httpError(status, errMsg)
            }
            let msg = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw BridgeError.httpError(status, msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Streams a Go binary download directly to a local file without buffering the body in RAM.
    func downloadRawToFile<B: Encodable>(
        method: String,
        path: String,
        body: B,
        destinationURL: URL,
        timeoutSeconds: TimeInterval = 3600,
        allowRecoveryRetry: Bool = true
    ) async throws {
        guard isStarted, let url = URL(string: "\(baseURLString)\(path)") else {
            throw BridgeError.notStarted
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeoutSeconds
        req.setValue(currentToken, forHTTPHeaderField: "X-Bridge-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)

        let tmpURL: URL
        let response: URLResponse
        do {
            (tmpURL, response) = try await longSession.download(for: req)
        } catch {
            if shouldRetryBridgeDisconnect(error, method: method, allowRecoveryRetry: allowRecoveryRetry) {
                AppLogger.shared.warn("bridge", "Loopback socket disconnected on download \(method) \(path); recovering and retrying")
                try ensureRunning()
                try await downloadRawToFile(
                    method: method,
                    path: path,
                    body: body,
                    destinationURL: destinationURL,
                    timeoutSeconds: timeoutSeconds,
                    allowRecoveryRetry: false
                )
                return
            }
            throw error
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let errData = (try? Data(contentsOf: tmpURL, options: .mappedIfSafe).prefix(8192)) ?? Data()
            try? FileManager.default.removeItem(at: tmpURL)
            if let obj = try? JSONSerialization.jsonObject(with: Data(errData)) as? [String: Any],
               let errMsg = obj["error"] as? String,
               !errMsg.isEmpty {
                throw BridgeError.httpError(status, errMsg)
            }
            let msg = String(data: Data(errData), encoding: .utf8) ?? "Unknown error"
            throw BridgeError.httpError(status, msg)
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        try fm.moveItem(at: tmpURL, to: destinationURL)
    }

    func requestEncodableJSON<T: Decodable, B: Encodable>(
        method: String,
        path: String,
        body: B,
        timeoutSeconds: TimeInterval? = nil,
        allowRecoveryRetry: Bool = true
    ) async throws -> T {
        let payloadData = try JSONEncoder().encode(body)
        return try await requestRawJSON(
            method: method,
            path: path,
            bodyData: payloadData,
            timeoutSeconds: timeoutSeconds,
            allowRecoveryRetry: allowRecoveryRetry
        )
    }

    func streamNDJSONLines<B: Encodable>(
        path: String,
        body: B,
        timeoutSeconds: TimeInterval = 320,
        allowRecoveryRetry: Bool = true,
        onLine: @escaping @MainActor (String) -> Void
    ) async throws {
        guard isStarted, let url = URL(string: "\(baseURLString)\(path)") else {
            throw BridgeError.notStarted
        }
        let payloadData = try JSONEncoder().encode(body)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSeconds
        req.setValue(currentToken, forHTTPHeaderField: "X-Bridge-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = payloadData

        // Use a dedicated session with an extended resource timeout so multi-minute image pulls
        // are never cut off by the default 60s resource timeout.
        let streamCfg = URLSessionConfiguration.ephemeral
        streamCfg.timeoutIntervalForRequest = timeoutSeconds
        streamCfg.timeoutIntervalForResource = max(timeoutSeconds, 360)
        let streamSession = URLSession(configuration: streamCfg)
        defer {
            if Task.isCancelled {
                streamSession.invalidateAndCancel()
            } else {
                streamSession.finishTasksAndInvalidate()
            }
        }

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await streamSession.bytes(for: req)
        } catch {
            if shouldRetryBridgeDisconnect(error, method: "POST", allowRecoveryRetry: allowRecoveryRetry) {
                AppLogger.shared.warn("bridge", "Loopback socket disconnected on stream POST \(path); recovering and retrying")
                try ensureRunning()
                try await streamNDJSONLines(
                    path: path,
                    body: body,
                    timeoutSeconds: timeoutSeconds,
                    allowRecoveryRetry: false,
                    onLine: onLine
                )
                return
            }
            throw error
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            var errData = Data()
            for try await byte in bytes {
                errData.append(byte)
                if errData.count >= 8192 { break }
            }
            if let obj = try? JSONSerialization.jsonObject(with: errData) as? [String: Any],
               let errMsg = obj["error"] as? String,
               !errMsg.isEmpty {
                throw BridgeError.httpError(status, errMsg)
            }
            let msg = String(data: errData, encoding: .utf8) ?? "Unknown error"
            throw BridgeError.httpError(status, msg)
        }

        for try await line in bytes.lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                await onLine(trimmed)
            }
        }
    }

    func requestRawJSON<T: Decodable>(
        method: String,
        path: String,
        bodyData: Data? = nil,
        timeoutSeconds: TimeInterval? = nil,
        allowRecoveryRetry: Bool = true
    ) async throws -> T {
        guard isStarted, let url = URL(string: "\(baseURLString)\(path)") else {
            throw BridgeError.notStarted
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let timeoutSeconds {
            req.timeoutInterval = timeoutSeconds
        }
        req.setValue(currentToken, forHTTPHeaderField: "X-Bridge-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyData

        let data: Data
        let response: URLResponse
        let activeSession = sessionFor(timeoutSeconds: timeoutSeconds)
        do {
            (data, response) = try await activeSession.data(for: req)
        } catch {
            if shouldRetryBridgeDisconnect(error, method: method, allowRecoveryRetry: allowRecoveryRetry) {
                AppLogger.shared.warn("bridge", "Loopback socket disconnected on \(method) \(path); recovering and retrying")
                try ensureRunning()
                return try await requestRawJSON(
                    method: method,
                    path: path,
                    bodyData: bodyData,
                    timeoutSeconds: timeoutSeconds,
                    allowRecoveryRetry: false
                )
            }
            throw error
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errMsg = obj["error"] as? String,
               !errMsg.isEmpty {
                throw BridgeError.httpError(status, errMsg)
            }
            let msg = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw BridgeError.httpError(status, msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func requestJSON<T: Decodable>(
        method: String,
        path: String,
        body: [String: Any]? = nil,
        allowRecoveryRetry: Bool = true
    ) async throws -> T {
        guard isStarted, let url = URL(string: "\(baseURLString)\(path)") else {
            throw BridgeError.notStarted
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(currentToken, forHTTPHeaderField: "X-Bridge-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            if allowRecoveryRetry && isLocalBridgeDisconnectError(error) {
                AppLogger.shared.warn("bridge", "Loopback socket disconnected on \(method) \(path); recovering and retrying")
                try ensureRunning()
                return try await requestJSON(method: method, path: path, body: body, allowRecoveryRetry: false)
            }
            throw error
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw BridgeError.httpError(status, msg)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
