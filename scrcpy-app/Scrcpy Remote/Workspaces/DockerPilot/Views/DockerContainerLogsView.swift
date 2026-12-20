//
//  DockerContainerLogsView.swift
//  OmniDesk
//
//  Real-time WebSocket streaming container logs (`docker logs -f`) with
//  batched updates, reliable bottom auto-scroll, hidden tab bar,
//  pause/follow, stdout/stderr badges, tail selector, search, copy, and share.
//

import SwiftUI
import UIKit

@MainActor
final class DockerLogStreamModel: ObservableObject {
    @Published var lines: [DockerLogLine] = []
    @Published var revision: UInt64 = 0
    @Published var isStreaming: Bool = false
    @Published var isPaused: Bool = false
    @Published var streamError: String? = nil

    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var pendingBuffer: [DockerLogLine] = []
    private let maxLines = 1500

    func start(containerId: String, tail: Int, timestamps: Bool) {
        stop()
        lines = []
        pendingBuffer = []
        revision &+= 1
        streamError = nil

        guard let url = BridgeClient.shared.buildDockerLogsWSURL(
            containerId: containerId,
            tail: tail,
            timestamps: timestamps
        ) else {
            streamError = "本地网络桥接未就绪"
            return
        }

        let task = URLSession.shared.webSocketTask(with: url)
        wsTask = task
        isStreaming = true
        task.resume()

        // Periodic batch flush (every 60ms) prevents 200+ back-to-back SwiftUI re-layouts
        // during the initial tail burst so ScrollViewReader reliably scrolls to the newest line.
        flushTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000)
                if Task.isCancelled { break }
                self?.flushPending()
            }
        }

        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self else { return }
                    let rawData: Data?
                    switch message {
                    case .string(let s): rawData = s.data(using: .utf8)
                    case .data(let d): rawData = d
                    @unknown default: rawData = nil
                    }
                    if let data = rawData,
                       let decoded = try? JSONDecoder().decode(DockerLogLine.self, from: data) {
                        if !self.isPaused {
                            self.pendingBuffer.append(decoded)
                        }
                    }
                } catch {
                    guard let self else { return }
                    self.flushPending()
                    if !Task.isCancelled {
                        self.isStreaming = false
                        if self.lines.isEmpty {
                            self.streamError = "日志流已断开：\(error.localizedDescription)"
                        }
                    }
                    return
                }
            }
        }
    }

    func stop() {
        receiveTask?.cancel()
        receiveTask = nil
        flushTask?.cancel()
        flushTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        pendingBuffer.removeAll()
        isStreaming = false
    }

    func clear() {
        pendingBuffer.removeAll()
        lines.removeAll()
        revision &+= 1
    }

    private func flushPending() {
        guard !pendingBuffer.isEmpty else { return }
        let batch = pendingBuffer
        pendingBuffer.removeAll(keepingCapacity: true)

        lines.append(contentsOf: batch)
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
        revision &+= 1
    }
}

struct DockerContainerLogsView: View {
    let container: DockerContainerSummary
    var isModal: Bool = false

    @Environment(\.dismiss) private var dismiss
    @StateObject private var stream = DockerLogStreamModel()

    @State private var tailCount: Int = 200
    @State private var showTimestamps: Bool = true
    @State private var searchText: String = ""
    @State private var streamFilter: String = "ALL"
    @State private var autoScroll: Bool = true
    @State private var hasCompletedInitialScroll: Bool = false
    @State private var copiedToast: Bool = false
    @State private var shareFileItem: ShareableLogURL? = nil

    private let bottomAnchorID = "DOCKER_LOG_BOTTOM_ANCHOR"

    private struct ShareableLogURL: Identifiable {
        let id = UUID()
        let url: URL
    }

    private var filteredLines: [DockerLogLine] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return stream.lines.filter { line in
            if streamFilter != "ALL" && line.stream != streamFilter { return false }
            if !q.isEmpty {
                return line.text.lowercased().contains(q)
            }
            return true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            controlBar
            Divider()

            if let err = stream.streamError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    Button("重连") { restartStream() }
                        .font(.caption.bold())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.1))
            }

            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            if filteredLines.isEmpty {
                                Text(stream.isStreaming ? "等待容器输出日志…" : "暂无匹配的日志行")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(Color.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 48)
                            } else {
                                ForEach(filteredLines) { line in
                                    HStack(alignment: .top, spacing: 6) {
                                        Text(line.stream == "stderr" ? "ERR" : "OUT")
                                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(line.stream == "stderr" ? Color.red : Color.cyan)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(
                                                (line.stream == "stderr" ? Color.red : Color.cyan).opacity(0.16),
                                                in: RoundedRectangle(cornerRadius: 4)
                                            )
                                        Text(line.text)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(
                                                line.stream == "stderr"
                                                ? Color(red: 1.0, green: 0.72, blue: 0.72)
                                                : Color(red: 0.90, green: 0.93, blue: 0.96)
                                            )
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .id(line.id)
                                }
                            }

                            Color.clear
                                .frame(height: 1)
                                .id(bottomAnchorID)
                        }
                        .padding(12)
                    }
                    .background(Color(red: 0.055, green: 0.067, blue: 0.090))
                    .onChange(of: stream.revision) { _ in
                        guard autoScroll, !filteredLines.isEmpty else { return }
                        scrollToBottom(proxy: proxy, animated: hasCompletedInitialScroll)
                        if !hasCompletedInitialScroll {
                            hasCompletedInitialScroll = true
                            // Second settle pass after LazyVStack finishes measuring newly inserted lines.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                                if autoScroll {
                                    scrollToBottom(proxy: proxy, animated: false)
                                }
                            }
                        }
                    }
                    .onChange(of: autoScroll) { enabled in
                        if enabled && !filteredLines.isEmpty {
                            scrollToBottom(proxy: proxy, animated: true)
                        }
                    }
                    .onChange(of: streamFilter) { _ in
                        if autoScroll && !filteredLines.isEmpty {
                            scrollToBottom(proxy: proxy, animated: false)
                        }
                    }

                    if !filteredLines.isEmpty {
                        Button {
                            autoScroll = true
                            scrollToBottom(proxy: proxy, animated: true)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.down.to.line")
                                Text("最新")
                            }
                            .font(.caption2.bold())
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.cyan.opacity(0.88), in: Capsule())
                            .shadow(color: Color.black.opacity(0.35), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .padding(.trailing, 14)
                        .padding(.bottom, 14)
                    }
                }
            }
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("\(container.name) · 日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .searchable(text: $searchText, prompt: "过滤日志关键词")
        .toolbar {
            if isModal {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    let joined = filteredLines.map(\.text).joined(separator: "\n")
                    UIPasteboard.general.string = joined
                    copiedToast = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedToast = false }
                } label: {
                    Image(systemName: copiedToast ? "checkmark" : "doc.on.doc")
                }

                Button {
                    if let url = buildExportURL() {
                        shareFileItem = ShareableLogURL(url: url)
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
            }
        }
        .sheet(item: $shareFileItem) { item in
            ShareSheet(activityItems: [item.url])
        }
        .onAppear {
            restartStream()
        }
        .onDisappear {
            stream.stop()
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        let targetId = bottomAnchorID
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo(targetId, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(targetId, anchor: .bottom)
            }
        }
    }

    private var controlBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(stream.isStreaming ? (stream.isPaused ? Color.orange : Color.green) : Color.secondary)
                        .frame(width: 7, height: 7)
                    Text(stream.isStreaming ? (stream.isPaused ? "已暂停" : "实时流") : "已断开")
                        .font(.caption2.bold())
                        .foregroundStyle(Color.secondary)
                }

                Spacer()

                Picker("行数", selection: $tailCount) {
                    Text("100行").tag(100)
                    Text("200行").tag(200)
                    Text("500行").tag(500)
                    Text("1000行").tag(1000)
                }
                .pickerStyle(.menu)
                .onChange(of: tailCount) { _ in restartStream() }

                Button {
                    showTimestamps.toggle()
                    restartStream()
                } label: {
                    Text(showTimestamps ? "含时间" : "无时间")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(showTimestamps ? Color.cyan : Color.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(AppTheme.cardElevated, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    stream.isPaused.toggle()
                } label: {
                    Image(systemName: stream.isPaused ? "play.fill" : "pause.fill")
                        .font(.caption)
                        .foregroundStyle(Color.primary)
                        .padding(6)
                        .background(AppTheme.cardElevated, in: Circle())
                }
                .buttonStyle(.plain)

                Button {
                    stream.clear()
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .padding(6)
                        .background(AppTheme.cardElevated, in: Circle())
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 6) {
                streamFilterChip("全部", value: "ALL")
                streamFilterChip("stdout", value: "stdout")
                streamFilterChip("stderr", value: "stderr")
                Spacer()
                Toggle("自动滚底", isOn: $autoScroll)
                    .labelsHidden()
                    .scaleEffect(0.75)
                Text("滚底")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(AppTheme.card)
    }

    private func streamFilterChip(_ title: String, value: String) -> some View {
        let active = streamFilter == value
        return Button {
            streamFilter = value
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(active ? Color.white : Color.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(active ? Color.cyan : AppTheme.cardElevated, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func restartStream() {
        hasCompletedInitialScroll = false
        stream.start(containerId: container.id, tail: tailCount, timestamps: showTimestamps)
    }

    private func buildExportURL() -> URL? {
        let text = filteredLines.map { "[\($0.stream)] \($0.text)" }.joined(separator: "\n")
        let safeName = container.name.replacingOccurrences(of: "/", with: "_")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("docker-\(safeName)-logs.log")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
