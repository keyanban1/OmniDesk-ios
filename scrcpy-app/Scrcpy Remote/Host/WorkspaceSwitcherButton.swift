//
//  WorkspaceSwitcherButton.swift
//  OmniDesk
//
//  Reusable top navigation bar switcher capsule that scales seamlessly from
//  2 workspaces to 3, 4, or N workspaces without double tab bars.
//

import SwiftUI

struct WorkspaceSwitcherButton: View {
    @ObservedObject private var manager = WorkspaceManager.shared
    @ObservedObject private var tailscale = UnifiedTailscaleStore.shared
    var compact: Bool = false

    private var tailscaleDotColor: Color {
        if tailscale.isRunning { return .green }
        if tailscale.needsLogin { return .orange }
        if tailscale.isStarted { return .yellow }
        return .secondary.opacity(0.45)
    }

    var body: some View {
        let current = manager.currentDescriptor
        Menu {
            Section("切换工作区") {
                ForEach(manager.workspaces) { ws in
                    Button {
                        manager.switchTo(ws.id)
                    } label: {
                        HStack {
                            Label(ws.name, systemImage: ws.systemImage)
                            if ws.id == manager.activeWorkspace {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Divider()

            Section("共享基础设施") {
                Button {
                    manager.openUnifiedTailscale()
                } label: {
                    let subtitle = tailscale.isRunning
                        ? (tailscale.status.selfIps.first ?? "已连接")
                        : (tailscale.needsLogin ? "需网页登录" : (tailscale.isStarted ? "连接中…" : "未启动"))
                    Label("Tailscale · \(subtitle)", systemImage: "network.badge.shield.half.filled")
                }

                Button {
                    manager.openGlobalSettings()
                } label: {
                    Label("OmniDesk 全局设置", systemImage: "slider.horizontal.3")
                }

                Button {
                    manager.openUnifiedLogs()
                } label: {
                    Label("日志管理中心", systemImage: "doc.text.magnifyingglass")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: current.systemImage)
                    .font(.system(size: compact ? 12 : 13, weight: .semibold))
                    .foregroundStyle(current.accentColor)

                Text(compact ? current.shortName : current.name)
                    .font(.system(size: compact ? 13 : 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Circle()
                    .fill(tailscaleDotColor)
                    .frame(width: 6, height: 6)

                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, compact ? 5.5 : 6.5)
            .background(AppTheme.cardElevated, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(AppTheme.border, lineWidth: 1)
            )
        }
        .accessibilityLabel("切换工作区，当前：\(current.name)")
    }
}

/// Convenience modifier allowing any workspace root view (current or future 3rd/4th)
/// to mount the unified OmniDesk workspace switcher in one line.
struct WorkspaceSwitcherToolbarModifier: ViewModifier {
    var placement: ToolbarItemPlacement = .topBarLeading
    var compact: Bool = true

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: placement) {
                WorkspaceSwitcherButton(compact: compact)
            }
        }
    }
}

extension View {
    func workspaceSwitcherToolbar(
        placement: ToolbarItemPlacement = .topBarLeading,
        compact: Bool = true
    ) -> some View {
        modifier(WorkspaceSwitcherToolbarModifier(placement: placement, compact: compact))
    }
}
