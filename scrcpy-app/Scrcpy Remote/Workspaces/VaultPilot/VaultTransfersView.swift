//
//  VaultTransfersView.swift
//  OmniDesk
//
//  Tab 3 of VaultPilot: live upload/download transfer queue, offline files
//  (Documents/VaultDownloads exposed in iOS Files app + Save to Photos),
//  and recent video playback resume history.
//

import SwiftUI

struct VaultTransfersView: View {
    @ObservedObject private var store = VaultPilotStore.shared

    @State private var segment: Int = 0 // 0 = 传输与离线文件, 1 = 最近播放续播
    @State private var showClearConfirm = false
    @State private var previewURL: URL? = nil
    @State private var shareURL: URL? = nil
    @State private var savingPhotoID: String? = nil
    @State private var alertTitle = ""
    @State private var alertMsg = ""
    @State private var showAlert = false
    @State private var resumeTarget: (mount: VaultMountItem, entry: VaultFileEntry)? = nil

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $segment) {
                    Text("传输队列 (\(store.transfers.count))").tag(0)
                    Text("最近播放 (\(store.playbackHistory.count))").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(AppTheme.canvas)

                ScrollView {
                    LazyVStack(spacing: 12) {
                        if segment == 0 {
                            transfersContent
                        } else {
                            playbackHistoryContent
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 28)
                }
                .background(AppTheme.canvas.ignoresSafeArea())
            }
            .navigationTitle("传输与续播")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if segment == 0 && !store.transfers.isEmpty {
                        Button("清理") { showClearConfirm = true }
                    } else if segment == 1 && !store.playbackHistory.isEmpty {
                        Button("清空", role: .destructive) { store.clearPlaybackHistory() }
                    }
                }
            }
            .confirmationDialog("清理传输记录", isPresented: $showClearConfirm) {
                Button("仅清空历史记录（保留本地文件）") {
                    store.clearFinishedTransfers(deleteFiles: false)
                }
                Button("清空记录并删除本地下载文件", role: .destructive) {
                    store.clearFinishedTransfers(deleteFiles: true)
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(isPresented: Binding(get: { previewURL != nil }, set: { if !$0 { previewURL = nil } })) {
                if let u = previewURL {
                    QuickLookPreviewSheet(url: u).ignoresSafeArea()
                }
            }
            .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
                if let u = shareURL {
                    FileShareActivitySheet(items: [u])
                }
            }
            .fullScreenCover(isPresented: Binding(get: { resumeTarget != nil }, set: { if !$0 { resumeTarget = nil } })) {
                if let target = resumeTarget {
                    VaultVideoPlayerSheet(mount: target.mount, entry: target.entry)
                }
            }
            .alert(alertTitle, isPresented: $showAlert) {
                Button("确定", role: .cancel) {}
            } message: {
                Text(alertMsg)
            }
            .onChange(of: store.cryptLockEpoch) { _ in
                if let target = resumeTarget, store.isMountLocked(target.mount) {
                    resumeTarget = nil
                }
                previewURL = nil
                shareURL = nil
            }
        }
    }

    private func isTransferCrypt(_ item: VaultTransferItem) -> Bool {
        item.isCrypt || store.crypts.contains(where: { $0.id == item.mountId })
    }

    private func authorizeOfflineItemIfNeeded(_ item: VaultTransferItem, actionLabel: String) async -> Bool {
        guard isTransferCrypt(item) else { return true }
        return await store.authenticateForCryptAction(
            cryptId: item.mountId,
            reason: "验证身份以\(actionLabel)加密盘离线文件「\(item.filename)」"
        )
    }

    @ViewBuilder
    private var transfersContent: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("离线文件已与 iOS「文件」App 互通")
                    .font(.caption.bold())
                Text("保存路径：我的 iPhone → OmniDesk → VaultDownloads")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .pveCard(padding: 12, cornerRadius: 16)

        if store.transfers.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "arrow.up.arrow.down.circle")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text("暂无上传或下载任务")
                    .font(.headline)
                Text("在文件浏览页下载或上传文件（含 Rclone Crypt 实时加解密）时会在此展示实时进度。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
            .padding(.horizontal, 16)
            .pveCard()
        } else {
            ForEach(store.transfers) { item in
                transferCard(item)
            }
        }
    }

    private func transferCard(_ item: VaultTransferItem) -> some View {
        let localURL = item.direction == .download ? store.localFileURL(for: item) : nil

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(transferColor(item).opacity(0.16))
                        .frame(width: 38, height: 38)
                    Image(systemName: item.direction == .download ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                        .foregroundStyle(transferColor(item))
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.filename)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if item.state == .running {
                        let speed = item.speedBytesPerSec > 0 ? " · \(Formatters.bytes(item.speedBytesPerSec))/s" : ""
                        let sz = item.totalBytes > 0
                            ? "\(Formatters.bytes(item.receivedBytes)) / \(Formatters.bytes(item.totalBytes))\(speed)"
                            : (item.direction == .upload ? "正在流式加密上传…" : "已下载 \(Formatters.bytes(item.receivedBytes))\(speed)")
                        Text("\(item.mountName) · \(sz)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if item.state == .completed {
                        Text("\(item.mountName) · \(Formatters.bytes(item.totalBytes)) · \(item.direction == .download ? "下载完成" : "上传完成")")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.green)
                    } else {
                        Text(item.errorMessage ?? "已中断")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                }

                Spacer()

                if item.state == .running {
                    Button("取消", role: .destructive) {
                        store.cancelTransfer(id: item.id)
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else {
                    Button(role: .destructive) {
                        store.deleteTransfer(id: item.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            .background(AppTheme.cardElevated, in: Circle())
                    }
                }
            }

            if item.state == .running {
                if item.totalBytes > 0 {
                    ProgressView(value: item.progress).tint(.accentColor)
                } else {
                    ProgressView()
                }
            } else if item.state == .completed, let localURL {
                HStack(spacing: 8) {
                    Button {
                        Task {
                            if await authorizeOfflineItemIfNeeded(item, actionLabel: "预览") {
                                previewURL = localURL
                            }
                        }
                    } label: {
                        Label("预览", systemImage: "eye")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if item.canSaveToPhotos {
                        Button {
                            Task {
                                if await authorizeOfflineItemIfNeeded(item, actionLabel: "保存") {
                                    saveToPhotos(item: item, url: localURL)
                                }
                            }
                        } label: {
                            if savingPhotoID == item.id {
                                ProgressView().controlSize(.mini).frame(maxWidth: .infinity)
                            } else {
                                Label("存相册", systemImage: "photo.on.rectangle.angled")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(.teal)
                        .controlSize(.small)
                        .disabled(savingPhotoID == item.id)
                    }

                    Button {
                        Task {
                            if await authorizeOfflineItemIfNeeded(item, actionLabel: "分享") {
                                shareURL = localURL
                            }
                        }
                    } label: {
                        Label("分享", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .pveCard(padding: 14, cornerRadius: 18)
    }

    @ViewBuilder
    private var playbackHistoryContent: some View {
        if store.playbackHistory.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "play.circle")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text("暂无播放记录")
                    .font(.headline)
                Text("在线观看视频（含 Rclone Crypt 解密视频）时会自动记住播放进度，下次一键续播。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
            .padding(.horizontal, 16)
            .pveCard()
        } else {
            ForEach(store.playbackHistory) { rec in
                let isRedacted = rec.encrypted && store.isCryptIdLocked(rec.mountId)
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill((rec.encrypted ? Color.purple : Color.orange).opacity(0.16))
                            .frame(width: 42, height: 42)
                        Image(systemName: isRedacted ? "lock.fill" : (rec.encrypted ? "lock.rectangle.on.rectangle.fill" : "play.rectangle.fill"))
                            .foregroundStyle(rec.encrypted ? Color.purple : Color.orange)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(isRedacted ? "🔒 加密视频（验证身份后查看）" : rec.filename)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            Text(rec.mountName)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("·")
                                .foregroundStyle(.secondary)
                            Text("已看到 \(formatSec(rec.positionSeconds))" + (rec.durationSeconds > 0 ? " / \(formatSec(rec.durationSeconds))" : ""))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.teal)
                        }
                        if rec.durationSeconds > 1 {
                            ProgressView(value: rec.progressRatio)
                                .tint(rec.encrypted ? .purple : .orange)
                        }
                    }

                    Spacer()

                    Button {
                        if let mount = store.allMounts.first(where: { $0.id == rec.mountId }) {
                            let entry = VaultFileEntry(
                                name: rec.filename,
                                path: rec.remotePath,
                                isDir: false,
                                encrypted: rec.encrypted
                            )
                            Task {
                                if store.isMountLocked(mount) {
                                    let unlocked = await store.authenticateCryptMount(mount)
                                    guard unlocked else { return }
                                }
                                await store.syncMountsToGo()
                                resumeTarget = (mount, entry)
                            }
                        } else {
                            alertTitle = "存储源不存在"
                            alertMsg = "该视频对应的挂载点已被删除。"
                            showAlert = true
                        }
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.accentColor, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
                .pveCard(padding: 13, cornerRadius: 16)
                .contextMenu {
                    Button(role: .destructive) {
                        store.deletePlaybackRecord(id: rec.id)
                    } label: {
                        Label("删除播放记录", systemImage: "trash")
                    }
                }
            }
        }
    }

    private func transferColor(_ item: VaultTransferItem) -> Color {
        switch item.state {
        case .running: return item.direction == .download ? .blue : .indigo
        case .completed: return .green
        case .failed: return .red
        case .cancelled: return .orange
        }
    }

    private func saveToPhotos(item: VaultTransferItem, url: URL) {
        savingPhotoID = item.id
        Task {
            defer { savingPhotoID = nil }
            do {
                try await store.saveMediaToPhotos(url: url, isVideo: item.isVideoFile)
                alertTitle = "已保存到相册"
                alertMsg = "「\(item.filename)」已添加到系统「照片」App。"
                showAlert = true
            } catch {
                alertTitle = "保存失败"
                alertMsg = error.localizedDescription
                showAlert = true
            }
        }
    }

    private func formatSec(_ s: Double) -> String {
        let total = max(0, Int(s.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}
