//
//  VaultBrowserView.swift
//  OmniDesk
//
//  Tab 2 of VaultPilot: online file browser supporting WebDAV/SFTP/SMB/FTP/S3
//  and transparent Rclone Crypt views, with list/grid layouts, image thumbnails,
//  upload from Files & Photos (auto-encrypting into Crypt), CRUD, and full media preview.
//

import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Zero-RAM Transferable wrapper that copies system photo/video items directly on disk
/// instead of loading multi-hundred-MB videos into memory via `Data.self`.
private struct VaultPickedMediaFile: Transferable {
    let url: URL
    let filename: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try Self.stageCopy(from: received.file, fallbackExt: "mp4")
        }
        FileRepresentation(importedContentType: .image) { received in
            try Self.stageCopy(from: received.file, fallbackExt: "jpg")
        }
        FileRepresentation(importedContentType: .data) { received in
            try Self.stageCopy(from: received.file, fallbackExt: "bin")
        }
    }

    private static func stageCopy(from source: URL, fallbackExt: String) throws -> VaultPickedMediaFile {
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultUploadStage", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let originalName = source.lastPathComponent
        let ext = source.pathExtension.isEmpty ? fallbackExt : source.pathExtension
        let cleanName = originalName.isEmpty
            ? "MEDIA_\(Int(Date().timeIntervalSince1970)).\(ext)"
            : originalName
        let dest = stageDir.appendingPathComponent("\(UUID().uuidString.prefix(8))_\(cleanName)")
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: source, to: dest)
        return VaultPickedMediaFile(url: dest, filename: cleanName)
    }
}

private actor VaultThumbnailConcurrencyGate {
    private let limit: Int
    private var active: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int = 4) {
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

/// Async concurrency-limited (max 4 in-flight) + ImageIO downsampled thumbnail cache.
/// Uses structured cancellation and a generation counter so locking a Crypt mount
/// immediately prevents in-flight thumbnails from repopulating the cache.
final class VaultThumbnailCache: @unchecked Sendable {
    static let shared = VaultThumbnailCache()

    private let cache = NSCache<NSString, UIImage>()
    private let gate = VaultThumbnailConcurrencyGate(limit: 4)
    private let session: URLSession
    private let genLock = NSLock()
    private var generation: UInt64 = 0

    private init() {
        cache.countLimit = 140
        cache.totalCostLimit = 48 * 1024 * 1024
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 25
        cfg.urlCache = nil
        self.session = URLSession(configuration: cfg)
    }

    private func currentGeneration() -> UInt64 {
        genLock.lock()
        defer { genLock.unlock() }
        return generation
    }

    func cachedImage(for key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func clear() {
        genLock.lock()
        generation &+= 1
        genLock.unlock()
        cache.removeAllObjects()
    }

    func loadThumbnail(url: URL, cacheKey: String, maxPixelSize: CGFloat = 240) async -> UIImage? {
        if let hit = cache.object(forKey: cacheKey as NSString) {
            return hit
        }
        let startGen = currentGeneration()
        await gate.acquire()
        defer { Task { await gate.release() } }

        guard !Task.isCancelled, currentGeneration() == startGen else { return nil }
        if let hit = cache.object(forKey: cacheKey as NSString) {
            return hit
        }

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpMethod = "GET"

        do {
            let (data, resp) = try await session.data(for: req)
            guard !Task.isCancelled, currentGeneration() == startGen else { return nil }
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            let img = await Task.detached(priority: .utility) {
                Self.downsample(data: data, maxPixelSize: maxPixelSize)
            }.value
            guard let img, !Task.isCancelled, currentGeneration() == startGen else {
                return nil
            }
            let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
            cache.setObject(img, forKey: cacheKey as NSString, cost: max(1, cost))
            return img
        } catch {
            return nil
        }
    }

    private static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let cfData = data as CFData
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(cfData, sourceOpts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize)
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImg)
    }
}

private struct VaultDownsampledThumbnailView: View {
    let url: URL
    let cacheKey: String
    let size: CGFloat
    let fallbackIcon: String
    let fallbackColor: Color

    @State private var image: UIImage? = nil
    @State private var isLoading: Bool = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .transition(.opacity)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(fallbackColor.opacity(isLoading ? 0.12 : 0.16))
                        .frame(width: size, height: size)
                    Image(systemName: fallbackIcon)
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(fallbackColor.opacity(isLoading ? 0.45 : 1.0))
                    if isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(fallbackColor)
                    }
                }
            }
        }
        .animation(.easeInOut(duration: 0.18), value: image != nil)
        .task(id: cacheKey) {
            if let hit = VaultThumbnailCache.shared.cachedImage(for: cacheKey) {
                image = hit
                isLoading = false
                return
            }
            image = nil
            isLoading = true
            let loaded = await VaultThumbnailCache.shared.loadThumbnail(
                url: url,
                cacheKey: cacheKey,
                maxPixelSize: max(160, size * 3)
            )
            if !Task.isCancelled {
                image = loaded
                isLoading = false
            }
        }
    }
}

/// Animated indeterminate shimmer bar shown at the top of the directory browser while loading.
private struct VaultIndeterminateProgressBar: View {
    let tint: Color
    @State private var sweep = false

    var body: some View {
        GeometryReader { geo in
            let barWidth = max(48, geo.size.width * 0.36)
            ZStack(alignment: .leading) {
                tint.opacity(0.14)
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.25), tint, tint.opacity(0.25)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: barWidth)
                    .offset(x: sweep ? geo.size.width : -barWidth)
            }
            .clipped()
        }
        .frame(height: 2.5)
        .onAppear {
            withAnimation(.linear(duration: 1.15).repeatForever(autoreverses: false)) {
                sweep = true
            }
        }
    }
}

/// Prominent live loading status strip below the breadcrumb bar (covers initial load, folder switch, and pull-to-refresh).
private struct VaultDirectoryLoadingBanner: View {
    let phaseText: String
    let folderLabel: String
    let tint: Color
    let startedAt: Date?
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VaultIndeterminateProgressBar(tint: tint)

            HStack(spacing: 9) {
                ProgressView()
                    .controlSize(.small)
                    .tint(tint)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(phaseText.isEmpty ? "正在加载目录…" : phaseText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(folderLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(tint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(tint.opacity(0.13), in: Capsule())
                            .lineLimit(1)
                    }

                    if let start = startedAt {
                        TimelineView(.periodic(from: start, by: 1.0)) { context in
                            let elapsed = max(0, Int(context.date.timeIntervalSince(start)))
                            if elapsed >= 2 {
                                Text(elapsed >= 8
                                     ? "已等待 \(elapsed)s · 远程存储或 Tailscale 节点响应较慢…"
                                     : "已用 \(elapsed)s")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }

                Spacer(minLength: 4)

                Button("取消") {
                    onCancel()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(AppTheme.cardElevated, in: Capsule())
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(AppTheme.card.opacity(0.96))

            Divider()
        }
    }
}

/// Shimmer placeholder skeleton matching either list rows or 3-column grid cells.
private struct VaultBrowserSkeletonContent: View {
    let isGridMode: Bool
    let gridColumns: [GridItem]
    @State private var pulse = false

    private var fillColor: Color {
        Color.primary.opacity(pulse ? 0.12 : 0.05)
    }

    var body: some View {
        Group {
            if isGridMode {
                LazyVGrid(columns: gridColumns, spacing: 10) {
                    ForEach(0..<9, id: \.self) { _ in
                        VStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(fillColor)
                                .frame(width: 68, height: 68)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(fillColor)
                                .frame(width: 64, height: 10)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(fillColor)
                                .frame(width: 40, height: 8)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(8)
                        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
            } else {
                ForEach(0..<7, id: \.self) { idx in
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(fillColor)
                            .frame(width: 42, height: 42)

                        VStack(alignment: .leading, spacing: 7) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(fillColor)
                                .frame(width: idx.isMultiple(of: 2) ? 175 : 132, height: 12)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(fillColor)
                                .frame(width: idx.isMultiple(of: 2) ? 84 : 108, height: 9)
                        }

                        Spacer()

                        Circle()
                            .fill(fillColor)
                            .frame(width: 24, height: 24)
                    }
                    .pveCard(padding: 11, cornerRadius: 15)
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

/// Compact completion summary displayed at the bottom of a loaded directory.
private struct VaultDirectorySummaryFooter: View {
    let entries: [VaultFileEntry]
    let totalCount: Int
    let isFiltered: Bool
    let lastLoadedAt: Date?

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        let dirCount = entries.filter(\.isDir).count
        let fileCount = entries.count - dirCount
        let totalBytes = entries.reduce(Int64(0)) { $0 + ($1.isDir ? 0 : $1.size) }

        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.green)

            Text(summaryText(dirCount: dirCount, fileCount: fileCount, totalBytes: totalBytes))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    private func summaryText(dirCount: Int, fileCount: Int, totalBytes: Int64) -> String {
        var parts: [String] = []
        if isFiltered {
            parts.append("筛选显示 \(entries.count) / \(totalCount) 项")
        } else {
            parts.append("已加载完成")
            if dirCount > 0 { parts.append("\(dirCount) 个文件夹") }
            if fileCount > 0 { parts.append("\(fileCount) 个文件") }
            if dirCount == 0 && fileCount == 0 { parts.append("0 项") }
        }
        if totalBytes > 0 {
            parts.append(Formatters.bytes(totalBytes))
        }
        if let updated = lastLoadedAt {
            parts.append("\(Self.timeFormatter.string(from: updated)) 更新")
        }
        return parts.joined(separator: " · ")
    }
}

struct VaultBrowserView: View {
    @ObservedObject private var store = VaultPilotStore.shared
    @ObservedObject private var appLock = AppLockManager.shared
    @ObservedObject private var workspaceManager = WorkspaceManager.shared

    @State private var searchText = ""
    @State private var lastAutoPromptKey = ""
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var renamingEntry: VaultFileEntry? = nil
    @State private var renameText = ""
    @State private var deletingEntry: VaultFileEntry? = nil

    @State private var showFileImporter = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false

    // Preview sheet targets
    @State private var playingVideo: (mount: VaultMountItem, entry: VaultFileEntry)? = nil
    @State private var playingAudio: (mount: VaultMountItem, entry: VaultFileEntry)? = nil
    @State private var viewingImages: (mount: VaultMountItem, entries: [VaultFileEntry], initialPath: String)? = nil
    @State private var editingText: (mount: VaultMountItem, entry: VaultFileEntry)? = nil
    @State private var quickLookURL: URL? = nil
    @State private var isPreparingQuickLook = false

    @State private var toastMsg: String? = nil

    private let gridColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    private var filteredEntries: [VaultFileEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = q.isEmpty ? store.entries : store.entries.filter { $0.name.lowercased().contains(q) }
        return base.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            switch store.sortBy {
            case .name:
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .size:
                if a.size != b.size { return a.size > b.size }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .date:
                let da = a.modTime ?? .distantPast
                let db = b.modTime ?? .distantPast
                if da != db { return da > db }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
    }

    private var breadcrumbSegments: [(label: String, path: String)] {
        var result: [(String, String)] = [("根目录", "/")]
        let trimmed = store.currentPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return result }
        var running = ""
        for part in trimmed.split(separator: "/") {
            running += "/\(part)"
            result.append((String(part), running))
        }
        return result
    }

    private var browserTaskID: String {
        "\(workspaceManager.activeWorkspace == .vaultPilot)-\(store.selectedTab == .browser)-\(store.activeMount?.id ?? "")-\(store.cryptLockEpoch)-\(appLock.isLocked)"
    }

    var body: some View {
        NavigationStack {
            browserContentWithAlerts
                .sheet(isPresented: $showPhotoPicker) {
                    photoPickerSheetContent
                }
                .onChange(of: selectedPhotoItems) { newItems in
                    guard !newItems.isEmpty else { return }
                    let picked = newItems
                    selectedPhotoItems = []
                    showPhotoPicker = false
                    Task { await handlePickedPhotos(picked) }
                }
                .fullScreenCover(isPresented: Binding(get: { playingVideo != nil }, set: { if !$0 { playingVideo = nil } })) {
                    if let target = playingVideo {
                        VaultVideoPlayerSheet(mount: target.mount, entry: target.entry)
                    }
                }
                .fullScreenCover(isPresented: Binding(get: { viewingImages != nil }, set: { if !$0 { viewingImages = nil } })) {
                    if let target = viewingImages {
                        VaultImageGallerySheet(
                            mount: target.mount,
                            images: target.entries,
                            initialPath: target.initialPath
                        )
                    }
                }
                .sheet(isPresented: Binding(get: { playingAudio != nil }, set: { if !$0 { playingAudio = nil } })) {
                    if let target = playingAudio {
                        VaultAudioPlayerSheet(mount: target.mount, entry: target.entry)
                    }
                }
                .sheet(isPresented: Binding(get: { editingText != nil }, set: { if !$0 { editingText = nil } })) {
                    if let target = editingText {
                        VaultTextEditorSheet(mount: target.mount, entry: target.entry)
                    }
                }
                .sheet(isPresented: Binding(get: { quickLookURL != nil }, set: { if !$0 {
                    if let old = quickLookURL {
                        try? FileManager.default.removeItem(at: old)
                    }
                    quickLookURL = nil
                } })) {
                    if let u = quickLookURL {
                        QuickLookPreviewSheet(url: u).ignoresSafeArea()
                    }
                }
        }
    }

    private var browserContentWithAlerts: some View {
        browserCanvas
            .navigationTitle(store.activeMount?.name ?? "文件浏览")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索当前目录")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar {
                if let mount = store.activeMount, !store.isMountLocked(mount) {
                    ToolbarItem(placement: .topBarTrailing) {
                        browserToolbarMenu(mount: mount)
                    }
                }
            }
            .task(id: browserTaskID) {
                await handleBrowserTaskActivation()
            }
            .onChange(of: store.cryptLockEpoch) { _ in
                dismissLockedCryptPreviews()
            }
            .alert("新建文件夹", isPresented: $showNewFolderAlert) {
                TextField("文件夹名称", text: $newFolderName)
                Button("取消", role: .cancel) {}
                Button("创建") {
                    Task {
                        do {
                            try await store.createFolder(named: newFolderName)
                            showToast("已创建文件夹「\(newFolderName)」")
                        } catch {
                            showToast("创建失败：\(error.localizedDescription)")
                        }
                    }
                }
            }
            .alert("重命名", isPresented: Binding(get: { renamingEntry != nil }, set: { if !$0 { renamingEntry = nil } })) {
                TextField("新名称", text: $renameText)
                Button("取消", role: .cancel) { renamingEntry = nil }
                Button("确定") {
                    if let target = renamingEntry {
                        Task {
                            do {
                                try await store.renameEntry(target, to: renameText)
                                showToast("已重命名为「\(renameText)」")
                            } catch {
                                showToast("重命名失败：\(error.localizedDescription)")
                            }
                        }
                    }
                    renamingEntry = nil
                }
            }
            .confirmationDialog(
                "确认删除「\(deletingEntry?.name ?? "")」？",
                isPresented: Binding(get: { deletingEntry != nil }, set: { if !$0 { deletingEntry = nil } }),
                titleVisibility: .visible
            ) {
                Button("永久删除", role: .destructive) {
                    if let target = deletingEntry {
                        Task {
                            do {
                                try await store.deleteEntry(target)
                                showToast("已删除「\(target.name)」")
                            } catch {
                                showToast("删除失败：\(error.localizedDescription)")
                            }
                        }
                    }
                    deletingEntry = nil
                }
                Button("取消", role: .cancel) { deletingEntry = nil }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                handleImportedFiles(result)
            }
    }

    private var browserCanvas: some View {
        ZStack {
            AppTheme.canvas.ignoresSafeArea()

            if let mount = store.activeMount {
                mountBrowserBody(mount: mount)
            } else {
                emptyMountPlaceholder
            }

            if isPreparingQuickLook {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在解密并准备文档预览…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
                .pveCard()
            }

            if let msg = toastMsg {
                VStack {
                    Spacer()
                    Text(msg)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.black.opacity(0.82)))
                        .padding(.bottom, 16)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func mountBrowserBody(mount: VaultMountItem) -> some View {
        let accentTint: Color = mount.isCrypt ? Color.purple : mount.protocolType.accentColor
        let currentFolderLabel = breadcrumbSegments.last?.label ?? "根目录"
        let isDirectoryLoading = store.isLoadingEntries || (store.isAwaitingCurrentDirectory && store.browserError == nil)

        VStack(spacing: 0) {
            mountAndBreadcrumbHeader(mount)

            if !store.isMountLocked(mount) && isDirectoryLoading {
                VaultDirectoryLoadingBanner(
                    phaseText: store.loadingPhaseText.isEmpty
                        ? (mount.isCrypt ? "正在读取并解密目录…" : "正在读取远程目录…")
                        : store.loadingPhaseText,
                    folderLabel: currentFolderLabel,
                    tint: accentTint,
                    startedAt: store.loadingStartedAt,
                    onCancel: { store.cancelDirectoryLoad() }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            if store.isMountLocked(mount) {
                lockedCryptView(mount)
            } else if let err = store.browserError, store.entries.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title)
                        .foregroundStyle(.orange)
                    Text("加载目录失败")
                        .font(.headline)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        if store.currentPath != "/" {
                            Button("返回上一级") {
                                Task { await store.navigateUp() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Button("重试") {
                            Task { await store.loadCurrentDirectory() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(24)
                .pveCard()
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if let err = store.browserError, !store.entries.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text("刷新失败：\(err)")
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                Spacer()
                                Button("重试") {
                                    Task { await store.loadCurrentDirectory() }
                                }
                                .font(.caption.weight(.semibold))
                            }
                            .padding(10)
                            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if store.currentPath != "/" {
                            Button {
                                Task { await store.navigateUp() }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "arrow.uturn.up")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 34, height: 34)
                                        .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    Text("返回上一级目录")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                }
                                .pveCard(padding: 10, cornerRadius: 14)
                            }
                            .buttonStyle(.plain)
                        }

                        if isDirectoryLoading && store.entries.isEmpty {
                            VaultBrowserSkeletonContent(
                                isGridMode: store.isGridMode,
                                gridColumns: gridColumns
                            )
                        } else if filteredEntries.isEmpty {
                            VStack(spacing: 10) {
                                Image(systemName: "folder")
                                    .font(.system(size: 34))
                                    .foregroundStyle(.secondary)
                                Text(searchText.isEmpty ? "当前目录为空" : "没有匹配「\(searchText)」的文件")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 44)
                            .pveCard()
                        } else if store.isGridMode {
                            LazyVGrid(columns: gridColumns, spacing: 10) {
                                ForEach(filteredEntries) { entry in
                                    gridCell(entry: entry, mount: mount)
                                }
                            }
                            .opacity(store.isLoadingEntries ? 0.65 : 1.0)
                            .animation(.easeInOut(duration: 0.18), value: store.isLoadingEntries)
                        } else {
                            ForEach(filteredEntries) { entry in
                                listRow(entry: entry, mount: mount)
                            }
                            .opacity(store.isLoadingEntries ? 0.65 : 1.0)
                            .animation(.easeInOut(duration: 0.18), value: store.isLoadingEntries)
                        }

                        if !isDirectoryLoading && store.browserError == nil {
                            VaultDirectorySummaryFooter(
                                entries: filteredEntries,
                                totalCount: store.entries.count,
                                isFiltered: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                lastLoadedAt: store.lastLoadedAt
                            )
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                }
                .refreshable {
                    await store.loadCurrentDirectory()
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isDirectoryLoading)
    }

    private var emptyMountPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "externaldrive.badge.plus")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("请先在「存储源」中添加并选择网盘")
                .font(.headline)
            Button("前往存储源") {
                store.selectedTab = .sources
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(24)
        .pveCard()
        .padding(20)
    }

    private func browserToolbarMenu(mount: VaultMountItem) -> some View {
        Menu {
            Button {
                showFileImporter = true
            } label: {
                Label("上传文件（从「文件」App）", systemImage: "doc.badge.plus")
            }
            Button {
                showPhotoPicker = true
            } label: {
                Label("上传照片 / 视频（从相册）", systemImage: "photo.badge.plus")
            }
            Button {
                newFolderName = ""
                showNewFolderAlert = true
            } label: {
                Label("新建文件夹", systemImage: "folder.badge.plus")
            }

            Divider()

            Button {
                store.isGridMode.toggle()
            } label: {
                Label(store.isGridMode ? "切换为列表视图" : "切换为网格视图",
                      systemImage: store.isGridMode ? "list.bullet" : "square.grid.2x2")
            }

            Button {
                store.showThumbnails.toggle()
            } label: {
                Label(store.showThumbnails ? "关闭图片缩略图（省流量）" : "开启图片缩略图",
                      systemImage: store.showThumbnails ? "photo.fill" : "photo")
            }

            Button {
                store.enableVideoPiP.toggle()
                showToast(store.enableVideoPiP ? "已开启视频小窗播放（画中画）" : "已关闭视频小窗播放（画中画）")
            } label: {
                Label(store.enableVideoPiP ? "关闭视频小窗播放（画中画）" : "开启视频小窗播放（画中画）",
                      systemImage: store.enableVideoPiP ? "pip.fill" : "pip")
            }

            Menu("排序方式") {
                ForEach(VaultBrowserSort.allCases) { s in
                    Button {
                        store.sortBy = s
                    } label: {
                        HStack {
                            Text(s.label)
                            if store.sortBy == s { Image(systemName: "checkmark") }
                        }
                    }
                }
            }

            Divider()

            Button {
                Task { await store.loadCurrentDirectory() }
            } label: {
                Label("刷新当前目录", systemImage: "arrow.clockwise")
            }

            if mount.isCrypt && store.requireBiometricForCrypt {
                Button(role: .destructive) {
                    store.lockAllCryptMounts()
                    showToast("已锁定解密目录")
                } label: {
                    Label("立即锁定解密目录", systemImage: "lock.fill")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle.fill")
                .font(.title3)
        }
    }

    private var photoPickerSheetContent: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 46))
                    .foregroundStyle(Color.accentColor)
                Text("从系统相册选择照片或视频上传")
                    .font(.headline)
                Text(store.activeMount?.isCrypt == true
                     ? "所选媒体将通过 Rclone Crypt 实时流式加密后上传到当前目录。"
                     : "所选媒体将直接上传到当前远程目录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)

                PhotosPicker(
                    selection: $selectedPhotoItems,
                    maxSelectionCount: 10,
                    matching: .any(of: [.images, .videos])
                ) {
                    Label("打开系统相册", systemImage: "photo.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("上传相册媒体")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { showPhotoPicker = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func handleBrowserTaskActivation() async {
        guard workspaceManager.activeWorkspace == .vaultPilot,
              store.selectedTab == .browser,
              let mount = store.activeMount else { return }
        if store.isMountLocked(mount) {
            guard !appLock.isLocked else { return }
            let promptKey = "\(mount.id)-\(store.cryptLockEpoch)"
            guard lastAutoPromptKey != promptKey else { return }
            lastAutoPromptKey = promptKey
            if await store.authenticateCryptMount(mount) {
                await store.loadCurrentDirectory()
            }
        } else if store.isAwaitingCurrentDirectory && !store.isLoadingEntries && store.browserError == nil {
            await store.loadCurrentDirectory()
        }
    }

    private func dismissLockedCryptPreviews() {
        if let target = playingVideo, store.isMountLocked(target.mount) {
            playingVideo = nil
        }
        if let target = viewingImages, store.isMountLocked(target.mount) {
            viewingImages = nil
        }
        if let target = playingAudio, store.isMountLocked(target.mount) {
            playingAudio = nil
        }
        if let target = editingText, store.isMountLocked(target.mount) {
            editingText = nil
        }
        if let qURL = quickLookURL, store.activeMount?.isCrypt == true {
            try? FileManager.default.removeItem(at: qURL)
            quickLookURL = nil
        }
    }

    // MARK: - Locked Crypt Overlay

    private func lockedCryptView(_ mount: VaultMountItem) -> some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.purple.opacity(0.16))
                    .frame(width: 74, height: 74)
                Image(systemName: appLock.biometryIconName)
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(Color.purple)
            }

            VStack(spacing: 6) {
                Text("解密目录「\(mount.name)」已锁定")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("访问 Rclone Crypt 解密目录需要通过 iOS \(appLock.biometryDisplayName) 验证，退出后台后会自动重新锁定。")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .multilineTextAlignment(.center)
            }

            if let err = store.cryptAuthError, !err.isEmpty {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(Color.orange)
                    .multilineTextAlignment(.center)
            }

            Button {
                Task {
                    if await store.authenticateCryptMount(mount) {
                        await store.loadCurrentDirectory()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if store.isAuthenticatingCrypt {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: appLock.biometryIconName)
                    }
                    Text(store.isAuthenticatingCrypt ? "正在验证…" : "使用 \(appLock.biometryDisplayName) 解锁")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(.purple)
            .disabled(store.isAuthenticatingCrypt)
        }
        .padding(24)
        .pveCard(padding: 20, cornerRadius: 22)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Header & Breadcrumbs

    private func mountAndBreadcrumbHeader(_ mount: VaultMountItem) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(store.allMounts) { m in
                        Button {
                            Task { await store.openMount(m) }
                        } label: {
                            HStack {
                                Text(m.isCrypt ? "🔒 \(m.name)" : "\(m.name) (\(m.protocolType.shortLabel))")
                                if m.id == mount.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: mount.isCrypt ? "lock.shield.fill" : mount.protocolType.systemImage)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(mount.isCrypt ? Color.purple : mount.protocolType.accentColor)
                        Text(mount.isCrypt ? "Crypt 实时解密" : mount.protocolType.shortLabel)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(mount.isCrypt ? Color.purple : mount.protocolType.accentColor)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background((mount.isCrypt ? Color.purple : mount.protocolType.accentColor).opacity(0.14), in: Capsule())
                }

                if store.isMountLocked(mount) {
                    Text("已锁定 · 需验证身份")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    Spacer()
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(Array(breadcrumbSegments.enumerated()), id: \.offset) { idx, seg in
                                if idx > 0 {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Button {
                                    Task { await store.navigateInto(seg.path) }
                                } label: {
                                    Text(seg.label)
                                        .font(.caption.weight(idx == breadcrumbSegments.count - 1 ? .bold : .medium))
                                        .foregroundStyle(idx == breadcrumbSegments.count - 1 ? Color.primary : Color.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                if !store.isMountLocked(mount) {
                    if store.isLoadingEntries || (store.isAwaitingCurrentDirectory && store.browserError == nil) {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("加载中")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(AppTheme.cardElevated, in: Capsule())
                    } else if store.browserError == nil {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text(searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                 ? "\(store.entries.count) 项"
                                 : "\(filteredEntries.count)/\(store.entries.count)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(AppTheme.cardElevated, in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(AppTheme.card)

            Divider()
        }
    }

    // MARK: - List Row & Grid Cell

    private func listRow(entry: VaultFileEntry, mount: VaultMountItem) -> some View {
        HStack(spacing: 12) {
            Button {
                handleTap(entry: entry, mount: mount)
            } label: {
                HStack(spacing: 12) {
                    thumbnailOrIcon(entry: entry, mount: mount, size: 42)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)

                        HStack(spacing: 6) {
                            if entry.isDir {
                                Text("文件夹")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(Formatters.bytes(entry.size))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            if entry.encrypted || mount.isCrypt {
                                Text("CRYPT")
                                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(.purple)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.purple.opacity(0.14), in: Capsule())
                            }
                            if entry.kind == .video && entry.needsLiveRemux {
                                Text("FFmpeg流")
                                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(.orange)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.14), in: Capsule())
                            }
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            entryActionMenu(entry: entry, mount: mount)
        }
        .pveCard(padding: 11, cornerRadius: 15)
        .contextMenu {
            entryContextButtons(entry: entry, mount: mount)
        }
    }

    private func gridCell(entry: VaultFileEntry, mount: VaultMountItem) -> some View {
        Button {
            handleTap(entry: entry, mount: mount)
        } label: {
            VStack(spacing: 6) {
                thumbnailOrIcon(entry: entry, mount: mount, size: 68)
                Text(entry.name)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if !entry.isDir {
                    Text(Formatters.bytes(entry.size))
                        .font(.system(size: 9.5).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(8)
            .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            entryContextButtons(entry: entry, mount: mount)
        }
    }

    @ViewBuilder
    private func thumbnailOrIcon(entry: VaultFileEntry, mount: VaultMountItem, size: CGFloat) -> some View {
        if store.showThumbnails,
           entry.kind == .image,
           entry.size < 25 * 1024 * 1024,
           let url = store.streamURL(mountId: mount.id, remotePath: entry.path) {
            VaultDownsampledThumbnailView(
                url: url,
                cacheKey: "\(mount.id)::\(entry.path)::\(entry.size)",
                size: size,
                fallbackIcon: entry.iconName,
                fallbackColor: entry.iconColor
            )
        } else {
            defaultIconBadge(entry: entry, size: size)
        }
    }

    private func defaultIconBadge(entry: VaultFileEntry, size: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(entry.iconColor.opacity(0.16))
                .frame(width: size, height: size)
            Image(systemName: entry.iconName)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(entry.iconColor)
        }
    }

    private func entryActionMenu(entry: VaultFileEntry, mount: VaultMountItem) -> some View {
        Menu {
            entryContextButtons(entry: entry, mount: mount)
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .background(AppTheme.cardElevated, in: Circle())
        }
    }

    @ViewBuilder
    private func entryContextButtons(entry: VaultFileEntry, mount: VaultMountItem) -> some View {
        if !entry.isDir {
            Button {
                handleTap(entry: entry, mount: mount)
            } label: {
                Label("在线预览 / 播放", systemImage: "eye")
            }
            Button {
                store.startDownload(mount: mount, entry: entry)
                showToast("已加入下载队列（可在「传输与续播」查看）")
            } label: {
                Label("下载到本地", systemImage: "arrow.down.circle")
            }
            if let url = store.streamURL(mountId: mount.id, remotePath: entry.path) {
                Button {
                    Task {
                        await store.syncMountsToGo()
                        BackgroundKeepAliveManager.shared.activateExternalStreamKeepAlive()
                        UIPasteboard.general.string = url.absoluteString
                        showToast("已复制本地解密直链（后台串流保活已开启）")
                    }
                } label: {
                    Label("复制本地流地址", systemImage: "link")
                }
            }
        }
        Button {
            renameText = entry.name
            renamingEntry = entry
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Divider()
        Button(role: .destructive) {
            deletingEntry = entry
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    // MARK: - Dispatch & Upload Handlers

    private func handleTap(entry: VaultFileEntry, mount: VaultMountItem) {
        switch entry.kind {
        case .folder:
            Task { await store.navigateInto(entry.path) }
        case .image:
            let images = filteredEntries.filter { $0.kind == .image }
            viewingImages = (mount, images.isEmpty ? [entry] : images, entry.path)
        case .video:
            playingVideo = (mount, entry)
        case .audio:
            playingAudio = (mount, entry)
        case .text:
            editingText = (mount, entry)
        case .document:
            Task { await openQuickLook(mount: mount, entry: entry) }
        case .other:
            store.startDownload(mount: mount, entry: entry)
            showToast("已开始下载「\(entry.name)」")
        }
    }

    private func openQuickLook(mount: VaultMountItem, entry: VaultFileEntry) async {
        isPreparingQuickLook = true
        defer { isPreparingQuickLook = false }
        do {
            let local = try await store.downloadToTempCache(mountId: mount.id, entry: entry)
            quickLookURL = local
        } catch {
            showToast("文档准备失败：\(error.localizedDescription)")
        }
    }

    private func handleImportedFiles(_ result: Result<[URL], Error>) {
        guard let mount = store.activeMount else { return }
        let targetDir = store.currentPath
        switch result {
        case .failure(let err):
            showToast("选择文件失败：\(err.localizedDescription)")
        case .success(let urls):
            Task {
                let stagedFiles: [(url: URL, name: String)] = await Task.detached(priority: .userInitiated) {
                    let stageDir = FileManager.default.temporaryDirectory.appendingPathComponent("VaultUploadStage", isDirectory: true)
                    try? FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
                    var results: [(URL, String)] = []
                    for srcURL in urls {
                        let secured = srcURL.startAccessingSecurityScopedResource()
                        defer { if secured { srcURL.stopAccessingSecurityScopedResource() } }
                        var isDir: ObjCBool = false
                        if FileManager.default.fileExists(atPath: srcURL.path, isDirectory: &isDir), isDir.boolValue {
                            continue
                        }
                        let staged = stageDir.appendingPathComponent("\(UUID().uuidString.prefix(8))_\(srcURL.lastPathComponent)")
                        do {
                            try FileManager.default.copyItem(at: srcURL, to: staged)
                            results.append((staged, srcURL.lastPathComponent))
                        } catch {
                            continue
                        }
                    }
                    return results
                }.value

                for file in stagedFiles {
                    store.startUpload(localFileURL: file.url, filename: file.name, toMount: mount, remoteDir: targetDir)
                }
                if !stagedFiles.isEmpty {
                    showToast(mount.isCrypt ? "已开始流式加密上传 \(stagedFiles.count) 个文件" : "已开始上传 \(stagedFiles.count) 个文件")
                } else {
                    showToast("未能读取所选文件（暂不支持直接上传文件夹）")
                }
            }
        }
    }

    private func handlePickedPhotos(_ items: [PhotosPickerItem]) async {
        guard let mount = store.activeMount else { return }
        // Snapshot destination directory before async photo export loop so navigating away doesn't upload to wrong folder.
        let targetDir = store.currentPath
        var started = 0
        var failed = 0
        for item in items {
            do {
                if let picked = try await item.loadTransferable(type: VaultPickedMediaFile.self) {
                    store.startUpload(
                        localFileURL: picked.url,
                        filename: picked.filename,
                        toMount: mount,
                        remoteDir: targetDir
                    )
                    started += 1
                }
            } catch {
                failed += 1
            }
        }
        if started > 0 {
            let suffix = failed > 0 ? "（\(failed) 项导出失败）" : ""
            showToast((mount.isCrypt ? "已开始加密上传 \(started) 个媒体文件" : "已开始上传 \(started) 个媒体文件") + suffix)
        } else if failed > 0 {
            showToast("相册媒体导出失败（\(failed) 项）")
        }
    }

    private func showToast(_ msg: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toastMsg = msg }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            if toastMsg == msg {
                withAnimation(.easeOut(duration: 0.2)) { toastMsg = nil }
            }
        }
    }
}
