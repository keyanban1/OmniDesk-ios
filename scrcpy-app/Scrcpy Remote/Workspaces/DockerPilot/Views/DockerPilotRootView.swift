//
//  DockerPilotRootView.swift
//  OmniDesk
//
//  4-Tab root shell and shared UI components for the DockerPilot workspace.
//

import SwiftUI

struct DockerPilotRootView: View {
    @EnvironmentObject var dockerStore: DockerPilotStore
    @State private var selectedTab: Int = 0
    @State private var showAddHostSheet: Bool = false

    var body: some View {
        TabView(selection: $selectedTab) {
            DockerDashboardView(selectedTab: $selectedTab, showAddHostSheet: $showAddHostSheet)
                .tabItem { Label("总览", systemImage: "gauge.with.dots.needle.33percent") }
                .tag(0)

            DockerContainersView(showAddHostSheet: $showAddHostSheet)
                .tabItem { Label("容器", systemImage: "shippingbox.fill") }
                .tag(1)

            DockerResourcesView(showAddHostSheet: $showAddHostSheet)
                .tabItem { Label("资源", systemImage: "square.stack.3d.up.fill") }
                .tag(2)

            DockerHostsView(showAddHostSheet: $showAddHostSheet)
                .tabItem { Label("宿主机", systemImage: "server.rack") }
                .tag(3)
        }
        .tint(.cyan)
        .sheet(isPresented: $showAddHostSheet) {
            DockerHostEditView(existing: nil)
                .environmentObject(dockerStore)
        }
        .sheet(isPresented: $dockerStore.showOperationLogsSheet) {
            DockerOperationLogsSheet()
                .environmentObject(dockerStore)
        }
        .task {
            await dockerStore.bootstrapIfNeeded()
        }
    }
}

// MARK: - Shared DockerPilot UI Components

struct DockerHostPickerButton: View {
    @EnvironmentObject var store: DockerPilotStore
    var onAddHost: () -> Void

    var body: some View {
        Menu {
            if !store.hosts.isEmpty {
                Section("切换 Docker 宿主机") {
                    ForEach(store.hosts) { host in
                        Button {
                            Task { await store.selectHost(id: host.id) }
                        } label: {
                            HStack {
                                Text(host.name)
                                if host.id == store.activeHost?.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
            }
            Button {
                onAddHost()
            } label: {
                Label("添加 Docker 宿主机", systemImage: "plus.circle")
            }
            Divider()
            Button {
                store.openOperationLogs()
            } label: {
                Label(
                    store.operationLogs.isEmpty ? "Docker 日志中心" : "Docker 日志中心 (\(store.operationLogs.count))",
                    systemImage: "doc.plaintext"
                )
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(store.status.connected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(store.activeHost?.name ?? "未配置主机")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(AppTheme.cardElevated, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(AppTheme.border, lineWidth: 1)
            )
        }
    }
}

struct DockerEmptyHostCard: View {
    var onAddHost: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.cyan.opacity(0.16))
                    .frame(width: 60, height: 60)
                Image(systemName: "shippingbox.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(Color.cyan)
            }
            Text("欢迎使用 DockerPilot")
                .font(.headline)
                .foregroundStyle(Color.primary)
            Text("添加内网或 Tailscale 中的 Linux Docker 宿主机，支持 SSH 隧道直连 docker.sock（免开 2375 端口）与 Docker Remote API。")
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
            Button {
                onAddHost()
            } label: {
                Label("添加第一台 Docker 宿主机", systemImage: "plus.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(.cyan)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .pveCard()
    }
}

struct DockerContainerStateBadge: View {
    let state: String
    let health: String

    private var dotColor: Color {
        if health == "unhealthy" || state == "dead" { return .red }
        switch state {
        case "running": return .green
        case "paused": return .orange
        case "restarting": return .yellow
        default: return .secondary
        }
    }

    private var labelText: String {
        if health == "unhealthy" { return "异常" }
        if health == "healthy" { return "健康" }
        switch state {
        case "running": return "运行中"
        case "paused": return "已暂停"
        case "restarting": return "重启中"
        case "exited": return "已停止"
        case "created": return "已创建"
        case "dead": return "异常退出"
        default: return state
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(labelText)
                .font(.caption2.bold())
                .foregroundStyle(dotColor)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(dotColor.opacity(0.14), in: Capsule())
    }
}
