//
//  VaultRemuxManager.swift
//  OmniDesk
//
//  Manages live FFmpeg HLS remux sessions so MKV / TS / FLV / AVI / WebM streams
//  (including Rclone Crypt decrypted streams) play smoothly inside iOS AVPlayer.
//

import Foundation

@MainActor
final class VaultRemuxManager {
    static let shared = VaultRemuxManager()

    struct ActiveSession {
        let id: String
        let tempDir: URL
        let cancelPtr: UnsafeMutablePointer<VaultRemuxCancelToken>
        let workerTask: Task<Void, Never>
    }

    struct ReadyPlaylist {
        let sessionId: String
        let playlistURL: URL
        let durationSeconds: Double
    }

    private var activeSessions: [String: ActiveSession] = [:]

    private init() {}

    func startLiveHLS(sourceStreamURL: URL, startSeconds: Double = 0) async throws -> ReadyPlaylist {
        try BridgeClient.shared.ensureRunning()

        let sessionId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultHLS", isDirectory: true)
            .appendingPathComponent(sessionId, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        struct RegBody: Encodable {
            let sessionId: String
            let dir: String
        }
        struct OkResp: Decodable {
            let ok: Bool?
        }
        let _: OkResp = try await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/hls/register",
            body: RegBody(sessionId: sessionId, dir: tempDir.path)
        )

        let cancelPtr = UnsafeMutablePointer<VaultRemuxCancelToken>.allocate(capacity: 1)
        cancelPtr.initialize(to: VaultRemuxCancelToken(cancelled: 0))

        let stateBox = RemuxStateBox()
        let srcString = sourceStreamURL.absoluteString
        let outDirPath = tempDir.path

        let worker = Task.detached(priority: .userInitiated) {
            var duration: Double = 0
            var errBuf = [CChar](repeating: 0, count: 512)
            let code = vault_live_remux_to_hls(
                srcString,
                outDirPath,
                startSeconds,
                cancelPtr,
                &duration,
                &errBuf,
                errBuf.count
            )
            let errMsg = String(cString: errBuf)
            stateBox.finish(code: code, duration: duration, errorMessage: errMsg)
        }

        activeSessions[sessionId] = ActiveSession(
            id: sessionId,
            tempDir: tempDir,
            cancelPtr: cancelPtr,
            workerTask: worker
        )

        // Wait until index.m3u8 exists and contains at least one .ts segment (usually ~1-2s).
        let playlistFile = tempDir.appendingPathComponent("index.m3u8")
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            if let snapshot = stateBox.snapshot(), snapshot.finished {
                if snapshot.code != 0 {
                    await stopSession(sessionId)
                    let msg = snapshot.errorMessage.isEmpty ? "FFmpeg 转封装失败 (code \(snapshot.code))" : snapshot.errorMessage
                    throw NSError(domain: "VaultRemuxManager", code: Int(snapshot.code), userInfo: [NSLocalizedDescriptionKey: msg])
                }
                break
            }
            if let text = try? String(contentsOf: playlistFile, encoding: .utf8),
               text.contains(".ts") {
                break
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }

        guard FileManager.default.fileExists(atPath: playlistFile.path) else {
            await stopSession(sessionId)
            throw NSError(
                domain: "VaultRemuxManager",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "实时转封装超时，建议点击右上角使用外部播放器打开"]
            )
        }

        let base = BridgeClient.shared.baseURLString
        let token = BridgeClient.shared.currentToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? BridgeClient.shared.currentToken
        guard let hlsURL = URL(string: "\(base)/_bridge/vault/hls/\(sessionId)/index.m3u8?token=\(token)") else {
            await stopSession(sessionId)
            throw NSError(domain: "VaultRemuxManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "无法生成本地 HLS 播放地址"])
        }

        let dur = stateBox.snapshot()?.duration ?? 0
        return ReadyPlaylist(sessionId: sessionId, playlistURL: hlsURL, durationSeconds: dur)
    }

    func stopSession(_ sessionId: String) async {
        guard let sess = activeSessions.removeValue(forKey: sessionId) else { return }
        sess.cancelPtr.pointee.cancelled = 1
        await sess.workerTask.value
        sess.cancelPtr.deinitialize(count: 1)
        sess.cancelPtr.deallocate()

        struct UnregBody: Encodable {
            let sessionId: String
        }
        struct OkResp: Decodable {
            let ok: Bool?
        }
        let _: OkResp? = try? await BridgeClient.shared.requestEncodableJSON(
            method: "POST",
            path: "/_bridge/vault/hls/unregister",
            body: UnregBody(sessionId: sessionId)
        )
        try? FileManager.default.removeItem(at: sess.tempDir)
    }

    func stopAllSessions() async {
        let ids = Array(activeSessions.keys)
        for id in ids {
            await stopSession(id)
        }
    }
}

private final class RemuxStateBox: @unchecked Sendable {
    struct Snapshot {
        let finished: Bool
        let code: Int32
        let duration: Double
        let errorMessage: String
    }

    private let lock = NSLock()
    private var state = Snapshot(finished: false, code: 0, duration: 0, errorMessage: "")

    func finish(code: Int32, duration: Double, errorMessage: String) {
        lock.lock()
        state = Snapshot(finished: true, code: code, duration: duration, errorMessage: errorMessage)
        lock.unlock()
    }

    func snapshot() -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        return state
    }
}
