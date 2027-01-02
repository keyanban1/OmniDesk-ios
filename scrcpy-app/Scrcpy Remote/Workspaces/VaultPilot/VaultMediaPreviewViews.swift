//
//  VaultMediaPreviewViews.swift
//  OmniDesk
//
//  Full-featured media previews for VaultPilot:
//  - VaultVideoPlayerSheet (AVPlayer + FFmpeg live HLS remux for MKV/TS/FLV + Resume + Speed + External Players)
//  - VaultImageGallerySheet (Swipeable fullscreen gallery + Pinch-to-Zoom + Save to Photos)
//  - VaultAudioPlayerSheet (Online streaming audio player with scrubber & speed)
//  - VaultTextEditorSheet (Monospace viewer + online edit & save back, supporting Crypt encryption)
//

import AVFoundation
import AVKit
import Combine
import SwiftUI
import UIKit

// MARK: - 1. Native AVPlayerViewController Representable (PiP + AirPlay + HW Decode)

private struct VaultAVPlayerContainer: UIViewControllerRepresentable {
    let player: AVPlayer
    let allowsPictureInPicture: Bool

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = allowsPictureInPicture
        vc.canStartPictureInPictureAutomaticallyFromInline = allowsPictureInPicture
        vc.showsPlaybackControls = true
        vc.videoGravity = .resizeAspect
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
        if uiViewController.allowsPictureInPicturePlayback != allowsPictureInPicture {
            uiViewController.allowsPictureInPicturePlayback = allowsPictureInPicture
        }
        if uiViewController.canStartPictureInPictureAutomaticallyFromInline != allowsPictureInPicture {
            uiViewController.canStartPictureInPictureAutomaticallyFromInline = allowsPictureInPicture
        }
    }
}

// MARK: - 2. Video Player Sheet (Direct Range Stream + Live FFmpeg HLS Remux + External Handoff)

struct VaultVideoPlayerSheet: View {
    let mount: VaultMountItem
    let entry: VaultFileEntry

    @ObservedObject private var store = VaultPilotStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var player: AVPlayer? = nil
    @State private var isPreparing = true
    @State private var statusMessage = "正在建立加密视频流…"
    @State private var errorMessage: String? = nil
    @State private var activeRemuxSessionId: String? = nil
    @State private var remuxDuration: Double = 0
    @State private var remuxStartOffset: Double = 0
    @State private var playbackRate: Float = 1.0
    @State private var toastMsg: String? = nil
    @State private var progressTimer: Timer? = nil
    @State private var itemStatusCancellable: AnyCancellable? = nil
    @State private var itemFailedCancellable: AnyCancellable? = nil

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let player {
                VaultAVPlayerContainer(player: player, allowsPictureInPicture: store.enableVideoPiP)
                    .ignoresSafeArea()
            }

            if isPreparing {
                VStack(spacing: 14) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.2)
                    Text(statusMessage)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                    if mount.isCrypt {
                        Text("Rclone Crypt 64KB 分块实时解密 · 支持拖拽进度条")
                            .font(.caption2)
                            .foregroundStyle(Color.white.opacity(0.65))
                    }
                }
                .padding(24)
                .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            } else if let err = errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text("无法内置播放此视频")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Color.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        Button("重试") {
                            Task { await startPlayback() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        if let rawURL = store.streamURL(mountId: mount.id, remotePath: entry.path) {
                            Menu("外部播放器打开") {
                                externalPlayerButtons(streamURL: rawURL)
                            }
                            .buttonStyle(.bordered)
                            .tint(.white)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(24)
                .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.horizontal, 24)
            }

            // Floating top bar (Title, Crypt badge, Speed, External Player, Close)
            VStack {
                HStack(spacing: 10) {
                    Button {
                        closePlayer()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.black.opacity(0.62), in: Circle())
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            if mount.isCrypt {
                                Text("CRYPT 解密流")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.purple)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.purple.opacity(0.28), in: Capsule())
                            }
                            if activeRemuxSessionId != nil {
                                Text("FFmpeg 实时转封装")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.28), in: Capsule())
                            }
                        }
                    }

                    Spacer()

                    Menu {
                        Section("播放倍速") {
                            ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                                Button {
                                    playbackRate = r
                                    player?.rate = r
                                    showToast("倍速：\(String(format: "%.2gx", r))")
                                } label: {
                                    HStack {
                                        Text("\(String(format: "%.2gx", r))")
                                        if abs(playbackRate - r) < 0.01 { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        }

                        Section("画中画") {
                            Button {
                                store.enableVideoPiP.toggle()
                                showToast(store.enableVideoPiP ? "已开启画中画（小窗播放）" : "已关闭画中画（小窗播放）")
                            } label: {
                                Label(
                                    store.enableVideoPiP ? "关闭小窗播放（画中画）" : "开启小窗播放（画中画）",
                                    systemImage: store.enableVideoPiP ? "pip.fill" : "pip"
                                )
                            }
                        }

                        if let rawURL = store.streamURL(mountId: mount.id, remotePath: entry.path) {
                            Section("外部播放器 / 链接") {
                                externalPlayerButtons(streamURL: rawURL)
                            }
                        }

                        Section {
                            Button {
                                store.startDownload(mount: mount, entry: entry)
                                showToast("已加入下载队列")
                            } label: {
                                Label("下载到本地", systemImage: "arrow.down.circle")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.black.opacity(0.62), in: Circle())
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                Spacer()

                if let msg = toastMsg {
                    Text(msg)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color.black.opacity(0.80)))
                        .padding(.bottom, 28)
                }
            }
        }
        .task {
            await startPlayback()
        }
        .onDisappear {
            cleanupPlayback()
        }
    }

    private static let rfc3986QueryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    @ViewBuilder
    private func externalPlayerButtons(streamURL: URL) -> some View {
        // Strictly percent-encode the entire stream URL (including '&', '=', '?', ':', '/')
        // so x-callback-url parsers in Infuse and VLC do not truncate &path=...&token=...
        let encoded = streamURL.absoluteString.addingPercentEncoding(withAllowedCharacters: Self.rfc3986QueryValueAllowed) ?? streamURL.absoluteString
        Button {
            launchExternalPlayer("vlc-x-callback://x-callback-url/stream?url=\(encoded)")
        } label: {
            Label("使用 VLC 播放", systemImage: "play.tv")
        }
        Button {
            launchExternalPlayer("infuse://x-callback-url/play?url=\(encoded)")
        } label: {
            Label("使用 Infuse 播放", systemImage: "film")
        }
        Button {
            Task {
                await store.syncMountsToGo()
                BackgroundKeepAliveManager.shared.activateExternalStreamKeepAlive()
                UIPasteboard.general.string = streamURL.absoluteString
                showToast("已复制本地解密流地址（后台串流保活已开启）")
            }
        } label: {
            Label("复制本地解密流地址", systemImage: "doc.on.doc")
        }
    }

    private func launchExternalPlayer(_ raw: String) {
        Task {
            await store.syncMountsToGo()
            BackgroundKeepAliveManager.shared.activateExternalStreamKeepAlive()
            guard let u = URL(string: raw) else { return }
            UIApplication.shared.open(u) { ok in
                if !ok {
                    showToast("未安装该播放器，可先复制本地解密流地址")
                }
            }
        }
    }

    private func startPlayback() async {
        isPreparing = true
        errorMessage = nil
        await stopExistingRemux()

        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {}

        await store.syncMountsToGo()
        guard !Task.isCancelled else { return }
        guard let rawStreamURL = store.streamURL(mountId: mount.id, remotePath: entry.path) else {
            isPreparing = false
            errorMessage = "Go 桥接服务未就绪"
            return
        }

        let resumeAt = store.savedPosition(mountId: mount.id, remotePath: entry.path)
        var playURL = rawStreamURL
        remuxStartOffset = 0

        if entry.needsLiveRemux {
            statusMessage = "正在通过 FFmpeg 实时无损转封装 (\(entry.fileExtension.uppercased()) → HLS)…"
            do {
                let startOff = resumeAt > 5 ? resumeAt : 0
                let ready = try await VaultRemuxManager.shared.startLiveHLS(
                    sourceStreamURL: rawStreamURL,
                    startSeconds: startOff
                )
                if Task.isCancelled {
                    await VaultRemuxManager.shared.stopSession(ready.sessionId)
                    return
                }
                activeRemuxSessionId = ready.sessionId
                remuxDuration = ready.durationSeconds
                remuxStartOffset = startOff
                playURL = ready.playlistURL
            } catch {
                if Task.isCancelled { return }
                isPreparing = false
                errorMessage = error.localizedDescription
                return
            }
        } else {
            statusMessage = mount.isCrypt ? "正在解密并缓冲视频流…" : "正在加载视频流…"
        }

        guard !Task.isCancelled else {
            await stopExistingRemux()
            return
        }

        let item = AVPlayerItem(url: playURL)
        let avPlayer = AVPlayer(playerItem: item)
        self.player = avPlayer
        isPreparing = false

        itemStatusCancellable = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { status in
                guard status == .failed else { return }
                let baseErr = item.error?.localizedDescription ?? "播放器解码或读取视频流失败"
                let comment = item.errorLog()?.events.last?.errorComment
                let detail = (comment?.isEmpty == false) ? "\(baseErr) (\(comment!))" : baseErr
                AppLogger.shared.error("vaultpilot", "AVPlayer item failed for \(entry.name): \(detail)")
                errorMessage = detail
            }
        itemFailedCancellable = NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main)
            .sink { note in
                let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                let msg = err?.localizedDescription ?? "播放中断，请重试或使用外部播放器"
                AppLogger.shared.error("vaultpilot", "AVPlayer failed to play to end for \(entry.name): \(msg)")
                errorMessage = msg
            }

        if !entry.needsLiveRemux && resumeAt > 5 {
            await avPlayer.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
            guard !Task.isCancelled else {
                avPlayer.pause()
                self.player = nil
                return
            }
            showToast("已从 \(formatTime(resumeAt)) 续播")
        } else if entry.needsLiveRemux && remuxStartOffset > 5 {
            showToast("已从 \(formatTime(remuxStartOffset)) 续播")
        }
        guard !Task.isCancelled else {
            avPlayer.pause()
            self.player = nil
            await stopExistingRemux()
            return
        }
        avPlayer.play()
        avPlayer.rate = playbackRate
        startProgressTimer()
    }

    private func startProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { _ in
            Task { @MainActor in
                saveCurrentProgress()
            }
        }
    }

    private func saveCurrentProgress() {
        guard let player else { return }
        let rawCur = player.currentTime().seconds
        let cur = rawCur.isFinite ? (rawCur + remuxStartOffset) : 0
        let itemDur = player.currentItem?.duration.seconds ?? 0
        let total = (remuxDuration > 0) ? remuxDuration : ((itemDur.isFinite && itemDur > 0) ? itemDur : 0)
        if cur.isFinite && cur >= 3 {
            store.recordPlayback(mount: mount, entry: entry, position: cur, duration: total)
        }
    }

    private func closePlayer() {
        cleanupPlayback()
        dismiss()
    }

    private func cleanupPlayback() {
        saveCurrentProgress()
        progressTimer?.invalidate()
        progressTimer = nil
        itemStatusCancellable = nil
        itemFailedCancellable = nil
        player?.pause()
        player = nil
        let sid = activeRemuxSessionId
        activeRemuxSessionId = nil
        if let sid {
            Task { await VaultRemuxManager.shared.stopSession(sid) }
        }
    }

    private func stopExistingRemux() async {
        if let sid = activeRemuxSessionId {
            activeRemuxSessionId = nil
            await VaultRemuxManager.shared.stopSession(sid)
        }
    }

    private func showToast(_ msg: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toastMsg = msg }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if toastMsg == msg {
                withAnimation(.easeOut(duration: 0.2)) { toastMsg = nil }
            }
        }
    }

    private func formatTime(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded()))
        let h = s / 3600
        let m = (s % 3600) / 60
        let rem = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, rem) : String(format: "%02d:%02d", m, rem)
    }
}

// MARK: - 3. Fullscreen Swipeable Image Gallery (Pinch Zoom + Save to Photos)

struct VaultImageGallerySheet: View {
    let mount: VaultMountItem
    let images: [VaultFileEntry]
    let initialPath: String

    @ObservedObject private var store = VaultPilotStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var currentIndex: Int = 0
    @State private var toastMsg: String? = nil
    @State private var isSaving = false

    private var currentEntry: VaultFileEntry? {
        guard currentIndex >= 0 && currentIndex < images.count else { return nil }
        return images[currentIndex]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $currentIndex) {
                ForEach(Array(images.enumerated()), id: \.element.id) { idx, entry in
                    VaultZoomableImagePage(
                        url: store.streamURL(mountId: mount.id, remotePath: entry.path),
                        cacheKey: "\(mount.id)::\(entry.path)::\(entry.size)"
                    )
                    .tag(idx)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .onChange(of: currentIndex) { idx in
                prefetchNeighbors(around: idx)
            }

            VStack {
                HStack(spacing: 10) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.black.opacity(0.60), in: Circle())
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(currentEntry?.name ?? "")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("\(currentIndex + 1) / \(images.count)" + (mount.isCrypt ? " · Rclone Crypt 解密" : ""))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.75))
                    }

                    Spacer()

                    Button {
                        Task { await saveCurrentToPhotos() }
                    } label: {
                        if isSaving {
                            ProgressView().tint(.white).controlSize(.small)
                                .frame(width: 34, height: 34)
                        } else {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.black.opacity(0.60), in: Circle())
                        }
                    }
                    .disabled(isSaving)
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                Spacer()

                if let msg = toastMsg {
                    Text(msg)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.black.opacity(0.82)))
                        .padding(.bottom, 26)
                }
            }
        }
        .onAppear {
            if let idx = images.firstIndex(where: { $0.path == initialPath }) {
                currentIndex = idx
            }
            prefetchNeighbors(around: currentIndex)
        }
    }

    private func prefetchNeighbors(around idx: Int) {
        for neighbor in [idx - 1, idx + 1] where neighbor >= 0 && neighbor < images.count {
            let e = images[neighbor]
            if let u = store.streamURL(mountId: mount.id, remotePath: e.path) {
                let key = "\(mount.id)::\(e.path)::\(e.size)"
                Task.detached(priority: .utility) {
                    _ = await VaultGalleryImageCache.shared.loadImage(url: u, cacheKey: key)
                }
            }
        }
    }

    private func saveCurrentToPhotos() async {
        guard let entry = currentEntry else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            let local = try await store.downloadToTempCache(mountId: mount.id, entry: entry)
            try await store.saveMediaToPhotos(url: local, isVideo: false)
            try? FileManager.default.removeItem(at: local)
            showToast("已保存到系统相册")
        } catch {
            showToast("保存失败：\(error.localizedDescription)")
        }
    }

    private func showToast(_ msg: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toastMsg = msg }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if toastMsg == msg {
                withAnimation(.easeOut(duration: 0.2)) { toastMsg = nil }
            }
        }
    }
}

final class VaultGalleryImageCache: @unchecked Sendable {
    static let shared = VaultGalleryImageCache()

    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 12
        cache.totalCostLimit = 96 * 1024 * 1024
    }

    func cached(for key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func clear() {
        cache.removeAllObjects()
    }

    func loadImage(url: URL, cacheKey: String) async -> UIImage? {
        if let hit = cache.object(forKey: cacheKey as NSString) {
            return hit
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.httpMethod = "GET"
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let img = UIImage(data: data) else {
            return nil
        }
        let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
        cache.setObject(img, forKey: cacheKey as NSString, cost: max(1, cost))
        return img
    }
}

private struct VaultZoomableImagePage: View {
    let url: URL?
    let cacheKey: String

    @State private var loadedImage: UIImage? = nil
    @State private var isLoading = true
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let img = loadedImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .offset(offset)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { val in
                                    let next = min(max(1.0, lastScale * val), 5.0)
                                    scale = next
                                    if next <= 1.01 {
                                        offset = .zero
                                        lastOffset = .zero
                                    }
                                }
                                .onEnded { _ in
                                    lastScale = scale
                                    if scale <= 1.01 {
                                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                            scale = 1.0
                                            lastScale = 1.0
                                            offset = .zero
                                            lastOffset = .zero
                                        }
                                    }
                                }
                        )
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { val in
                                    guard scale > 1.01 else { return }
                                    let maxX = geo.size.width * (scale - 1.0) * 0.5
                                    let maxY = geo.size.height * (scale - 1.0) * 0.5
                                    let nextW = min(max(lastOffset.width + val.translation.width, -maxX), maxX)
                                    let nextH = min(max(lastOffset.height + val.translation.height, -maxY), maxY)
                                    offset = CGSize(width: nextW, height: nextH)
                                }
                                .onEnded { _ in
                                    guard scale > 1.01 else { return }
                                    lastOffset = offset
                                },
                            including: scale > 1.01 ? .all : .none
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                if scale > 1.2 {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                } else {
                                    scale = 2.5
                                    lastScale = 2.5
                                }
                            }
                        }
                } else if isLoading {
                    ProgressView().tint(.white)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.largeTitle)
                            .foregroundStyle(.orange)
                        Text("图片加载或解密失败")
                            .font(.caption)
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .task(id: cacheKey) {
            if let hit = VaultGalleryImageCache.shared.cached(for: cacheKey) {
                loadedImage = hit
                isLoading = false
                return
            }
            isLoading = true
            if let url {
                loadedImage = await VaultGalleryImageCache.shared.loadImage(url: url, cacheKey: cacheKey)
            }
            isLoading = false
        }
    }
}

// MARK: - 4. Online Audio Player Sheet

struct VaultAudioPlayerSheet: View {
    let mount: VaultMountItem
    let entry: VaultFileEntry

    @ObservedObject private var store = VaultPilotStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var player: AVPlayer? = nil
    @State private var isPlaying = false
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 1
    @State private var speed: Float = 1.0
    @State private var isDraggingSlider = false
    @State private var audioErrorMsg: String? = nil
    @State private var timer: Timer? = nil
    @State private var statusCancellable: AnyCancellable? = nil
    @State private var endCancellable: AnyCancellable? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()

                ZStack {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(LinearGradient(colors: [.teal, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 140, height: 140)
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(.white)
                }

                VStack(spacing: 6) {
                    Text(entry.name)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text("\(mount.name) · \(Formatters.bytes(entry.size))" + (mount.isCrypt ? " · Crypt 解密流" : ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)

                if let err = audioErrorMsg {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                VStack(spacing: 6) {
                    Slider(
                        value: $currentSeconds,
                        in: 0...max(1, durationSeconds),
                        onEditingChanged: { editing in
                            isDraggingSlider = editing
                            if !editing {
                                player?.seek(to: CMTime(seconds: currentSeconds, preferredTimescale: 600))
                            }
                        }
                    )
                    HStack {
                        Text(formatSec(currentSeconds))
                        Spacer()
                        Text(formatSec(durationSeconds))
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 24)

                HStack(spacing: 28) {
                    Button {
                        let next = max(0, currentSeconds - 15)
                        player?.seek(to: CMTime(seconds: next, preferredTimescale: 600))
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.title2)
                    }

                    Button {
                        togglePlay()
                    } label: {
                        Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 56))
                    }

                    Button {
                        let next = min(durationSeconds, currentSeconds + 15)
                        player?.seek(to: CMTime(seconds: next, preferredTimescale: 600))
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.title2)
                    }
                }

                Button("倍速：\(String(format: "%.2gx", speed))") {
                    let speeds: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
                    if let idx = speeds.firstIndex(where: { abs($0 - speed) < 0.01 }) {
                        speed = speeds[(idx + 1) % speeds.count]
                    } else {
                        speed = 1.0
                    }
                    if isPlaying { player?.rate = speed }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("在线音频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await startAudio() }
            .onDisappear {
                timer?.invalidate()
                timer = nil
                statusCancellable?.cancel()
                statusCancellable = nil
                endCancellable?.cancel()
                endCancellable = nil
                player?.pause()
                player = nil
            }
        }
    }

    private func startAudio() async {
        audioErrorMsg = nil
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        await store.syncMountsToGo()
        guard !Task.isCancelled else { return }
        guard let url = store.streamURL(mountId: mount.id, remotePath: entry.path) else {
            audioErrorMsg = "本地流媒体服务未就绪"
            return
        }
        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item)
        player = p

        statusCancellable = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { status in
                guard status == .failed else { return }
                isPlaying = false
                audioErrorMsg = item.error?.localizedDescription ?? "音频格式不受系统原生支持或流读取失败"
            }
        endCancellable = NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                isPlaying = false
            }

        p.play()
        isPlaying = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            Task { @MainActor in
                guard let player, !isDraggingSlider else { return }
                let cur = player.currentTime().seconds
                if cur.isFinite { currentSeconds = cur }
                if let dur = player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                    durationSeconds = dur
                }
            }
        }
    }

    private func togglePlay() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            player.rate = speed
            isPlaying = true
        }
    }

    private func formatSec(_ s: Double) -> String {
        let total = max(0, Int(s.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

// MARK: - 5. Online Text / Code Viewer & Editor Sheet

struct VaultTextEditorSheet: View {
    let mount: VaultMountItem
    let entry: VaultFileEntry

    @ObservedObject private var store = VaultPilotStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var content: String = ""
    @State private var originalContent: String = ""
    @State private var truncated: Bool = false
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var isEditing = false
    @State private var errorMsg: String? = nil
    @State private var saveErrorMsg: String? = nil
    @State private var statusMsg: String? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if truncated {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.orange)
                        Text("文件超过 2 MB，仅预览前 2 MB（已禁止在线写回以免截断）")
                            .font(.caption2)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.14))
                }

                if let saveErr = saveErrorMsg {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.red)
                        Text(saveErr)
                            .font(.caption2)
                            .foregroundStyle(Color.red)
                        Spacer()
                        Button("关闭") { saveErrorMsg = nil }
                            .font(.caption2.bold())
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12))
                }

                if let msg = statusMsg {
                    Text(msg)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .background(Color.green.opacity(0.12))
                }

                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(mount.isCrypt ? "正在解密文本内容…" : "正在加载文本…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let err = errorMsg {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title)
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isEditing {
                    TextEditor(text: $content)
                        .font(.system(size: 13, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(8)
                } else {
                    ScrollView([.vertical, .horizontal]) {
                        Text(content.isEmpty ? "（空文件）" : content)
                            .font(.system(size: 13, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                    }
                }
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !isLoading && errorMsg == nil {
                        HStack(spacing: 10) {
                            if isEditing {
                                Button {
                                    Task { await saveText() }
                                } label: {
                                    if isSaving {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Text("保存")
                                            .fontWeight(.bold)
                                    }
                                }
                                .disabled(isSaving || content == originalContent)
                            } else if !truncated {
                                Button("编辑") {
                                    isEditing = true
                                }
                            }
                            Button {
                                UIPasteboard.general.string = content
                                statusMsg = "已复制全部文本"
                            } label: {
                                Image(systemName: "doc.on.doc")
                            }
                        }
                    }
                }
            }
            .task {
                await loadText()
            }
        }
    }

    private func loadText() async {
        isLoading = true
        errorMsg = nil
        saveErrorMsg = nil
        defer { isLoading = false }
        await store.syncMountsToGo()
        do {
            let res = try await store.readTextFile(mountId: mount.id, remotePath: entry.path)
            content = res.content
            originalContent = res.content
            truncated = res.truncated
        } catch {
            errorMsg = error.localizedDescription
        }
    }

    private func saveText() async {
        isSaving = true
        statusMsg = nil
        saveErrorMsg = nil
        defer { isSaving = false }
        do {
            try await store.writeTextFile(mountId: mount.id, remotePath: entry.path, content: content)
            originalContent = content
            isEditing = false
            statusMsg = mount.isCrypt ? "已实时加密并保存回远端" : "已保存回远端"
        } catch {
            saveErrorMsg = "保存失败（未丢失编辑内容）：\(error.localizedDescription)"
        }
    }
}
