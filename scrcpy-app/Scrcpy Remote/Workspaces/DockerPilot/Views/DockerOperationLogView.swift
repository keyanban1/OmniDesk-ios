//
//  DockerOperationLogView.swift
//  OmniDesk
//
//  Dedicated in-memory DockerPilot Log Center: records all Docker operations and
//  live console outputs (image pull, container actions, Compose streaming, daemon control)
//  independently of the manual Global Log Center, and clears automatically when the app closes.
//

import SwiftUI
import UIKit

struct DockerLogsToolbarButton: View {
    @EnvironmentObject var store: DockerPilotStore

    private var hasRunningTask: Bool {
        store.operationLogs.contains(where: \.isRunning)
    }

    var body: some View {
        Button {
            store.openOperationLogs()
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "doc.plaintext")
                if hasRunningTask {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                        .offset(x: 3, y: -3)
                } else if !store.operationLogs.isEmpty {
                    Circle()
                        .fill(Color.cyan)
                        .frame(width: 6, height: 6)
                        .offset(x: 3, y: -2)
                }
            }
        }
        .accessibilityLabel("Docker 日志中心")
    }
}

struct DockerOperationNoticeBanner: View {
    @EnvironmentObject var store: DockerPilotStore
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.green)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.primary)
                .lineLimit(2)
            Spacer(minLength: 6)
            if let latest = store.operationLogs.first {
                Button {
                    store.openOperationLogs(entry: latest)
                } label: {
                    Label("日志中心", systemImage: "doc.plaintext")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.cyan.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct DockerOperationLogsSheet: View {
    @EnvironmentObject var store: DockerPilotStore
    @Environment(\.dismiss) private var dismiss

    @State private var searchText: String = ""
    @State private var copiedToast: String? = nil

    private var filteredLogs: [DockerOperationLogEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return store.operationLogs }
        return store.operationLogs.filter {
            $0.title.lowercased().contains(q) || $0.output.lowercased().contains(q)
        }
    }

    private var selectedEntry: DockerOperationLogEntry? {
        if let selId = store.selectedOperationLogId,
           let match = filteredLogs.first(where: { $0.id == selId }) {
            return match
        }
        return filteredLogs.first
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Session lifecycle notice bar
                HStack(spacing: 6) {
                    Image(systemName: "memorychip")
                        .font(.caption2)
                        .foregroundStyle(Color.cyan)
                    Text("仅本次运行内存记录全部 Docker 操作与控制台输出 · 关闭应用后自动清空")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(AppTheme.cardElevated)

                if let toast = copiedToast {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.green)
                        Text(toast)
                            .font(.caption2.weight(.medium))
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.12))
                }

                if store.operationLogs.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "doc.plaintext")
                            .font(.system(size: 38))
                            .foregroundStyle(Color.secondary)
                        Text("暂无 Docker 操作与控制台记录")
                            .font(.subheadline.bold())
                        Text("执行镜像拉取、容器启动/停止/重启、Compose 编排或服务控制后，完整控制台输出会实时记录在此处，退出软件后自动清空。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Horizontal strip of recent operations
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(filteredLogs) { item in
                                let isSelected = item.id == selectedEntry?.id
                                Button {
                                    store.selectedOperationLogId = item.id
                                } label: {
                                    HStack(spacing: 5) {
                                        if item.isRunning {
                                            ProgressView().controlSize(.mini)
                                        } else {
                                            Image(systemName: item.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                                .font(.caption2)
                                                .foregroundStyle(item.success ? Color.green : Color.red)
                                        }
                                        Text(item.title)
                                            .font(.caption2.weight(.semibold))
                                            .lineLimit(1)
                                        Text(item.formattedTime)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(Color.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        Capsule().fill(isSelected ? Color.cyan.opacity(0.22) : AppTheme.cardElevated)
                                    )
                                    .overlay(
                                        Capsule().stroke(isSelected ? Color.cyan : AppTheme.border, lineWidth: 1)
                                    )
                                    .foregroundStyle(Color.primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                    }
                    .background(AppTheme.card)

                    Divider()

                    if let entry = selectedEntry {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                if entry.isRunning {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: entry.success ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                        .foregroundStyle(entry.success ? Color.green : Color.red)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title)
                                        .font(.subheadline.bold())
                                        .foregroundStyle(Color.primary)
                                    Text("\(entry.isRunning ? "实时输出中…" : (entry.success ? "执行成功" : "执行失败")) · \(entry.formattedTime)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(entry.isRunning ? Color.cyan : Color.secondary)
                                }
                                Spacer()
                                Button {
                                    UIPasteboard.general.string = entry.output
                                    showCopied("已复制当前操作日志")
                                } label: {
                                    Label("复制", systemImage: "doc.on.doc")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 12)

                            ScrollViewReader { proxy in
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(entry.output.isEmpty ? (entry.isRunning ? "正在等待控制台输出…" : "（无额外终端输出）") : entry.output)
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .foregroundStyle(Color(red: 0.88, green: 0.93, blue: 0.96))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .textSelection(.enabled)
                                            .padding(14)
                                        Color.clear
                                            .frame(height: 1)
                                            .id("op-log-bottom")
                                    }
                                }
                                .onChange(of: entry.output) { _ in
                                    if entry.isRunning {
                                        withAnimation(.easeOut(duration: 0.15)) {
                                            proxy.scrollTo("op-log-bottom", anchor: .bottom)
                                        }
                                    }
                                }
                            }
                            .background(Color(red: 0.06, green: 0.08, blue: 0.11), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
                            )
                            .padding(.horizontal, 14)
                            .padding(.bottom, 16)
                        }
                    } else {
                        Text("没有匹配「\(searchText)」的操作日志")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("Docker 日志中心")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "搜索操作名或控制台输出")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !store.operationLogs.isEmpty {
                        Menu {
                            Button {
                                let merged = store.operationLogs.map { item in
                                    "=== [\(item.formattedTime)] \(item.title) (\(item.isRunning ? "RUNNING" : (item.success ? "OK" : "FAILED"))) ===\n\(item.output)"
                                }.joined(separator: "\n\n")
                                UIPasteboard.general.string = merged
                                showCopied("已复制全部 \(store.operationLogs.count) 条日志")
                            } label: {
                                Label("复制全部日志", systemImage: "doc.on.doc")
                            }
                            Divider()
                            Button(role: .destructive) {
                                store.clearOperationLogs()
                            } label: {
                                Label("清空当前记录", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func showCopied(_ text: String) {
        copiedToast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            if copiedToast == text {
                copiedToast = nil
            }
        }
    }
}
