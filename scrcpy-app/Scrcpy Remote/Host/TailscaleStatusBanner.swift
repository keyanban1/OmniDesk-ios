//
//  TailscaleStatusBanner.swift
//  OmniDesk
//
//  Unified NodePilot-styled status banner shown on workspace root pages while
//  the shared Tailscale node is connecting or awaiting Safari web login.
//

import SwiftUI

struct TailscaleStatusBanner: View {
    @ObservedObject private var tailscale = UnifiedTailscaleStore.shared
    var subtitle: String = "正在恢复加密隧道，节点上线后将自动刷新"
    var onOpenTailscaleSettings: (() -> Void)? = nil

    var body: some View {
        if tailscale.isConnecting {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.purple.opacity(0.16))
                        .frame(width: 34, height: 34)
                    ProgressView()
                        .controlSize(.small)
                        .tint(.purple)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Tailscale 正在连接中…")
                        .font(.caption.bold())
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                Text(tailscale.status.backendState)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.purple)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.purple.opacity(0.14), in: Capsule())
            }
            .pveCard(padding: 12, cornerRadius: 16)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.purple.opacity(0.32), lineWidth: 1)
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
        } else if tailscale.needsLogin {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.orange.opacity(0.16))
                        .frame(width: 34, height: 34)
                    Image(systemName: "safari.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Tailscale 需要网页授权登录")
                        .font(.caption.bold())
                        .foregroundStyle(.primary)
                    Text("完成一次授权即可在所有工作区共享节点")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Button("前往授权") {
                    if let onOpenTailscaleSettings {
                        onOpenTailscaleSettings()
                    } else {
                        WorkspaceManager.shared.openUnifiedTailscale()
                    }
                }
                .font(.caption.bold())
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.mini)
            }
            .pveCard(padding: 12, cornerRadius: 16)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.orange.opacity(0.35), lineWidth: 1)
            )
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}
