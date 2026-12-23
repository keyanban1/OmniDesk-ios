//
//  DockerOperationLogView.swift
//  OmniDesk
//
//  Shared operation-log banner and full dark-console sheet for DockerPilot actions
//  (image pull, container start/stop/restart/remove, Compose up/down/pull_up, daemon control).
//

import SwiftUI
import UIKit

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
                    Label("日志", systemImage: "terminal")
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

    @State private var copiedToast: Bool = false

    private var selectedEntry: DockerOperationLogEntry? {
        if let selId = store.selectedOperationLogId,
           let match = store.operationLogs.first(where: { $0.id == selId }) {
            return match
        }
        return store.operationLogs.first
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if store.operationLogs.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "terminal")
                            .font(.system(size: 36))
                            .foregroundStyle(Color.secondary)
                        Text("暂无 Docker 操作日志")
                            .font(.subheadline.bold())
                        Text("执行镜像拉取、容器启停/重启、Compose 编排或服务控制后，详细输出会自动记录在这里。")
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
                            ForEach(store.operationLogs) { item in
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
                                    copiedToast = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                        copiedToast = false
                                    }
                                } label: {
                                    Label(copiedToast ? "已复制" : "复制", systemImage: copiedToast ? "checkmark" : "doc.on.doc")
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
                                        Text(entry.output.isEmpty ? (entry.isRunning ? "等待输出…" : "（无额外终端输出）") : entry.output)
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
                    }
                }
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("Docker 操作日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !store.operationLogs.isEmpty {
                        Button("清空", role: .destructive) {
                            store.clearOperationLogs()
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
}
