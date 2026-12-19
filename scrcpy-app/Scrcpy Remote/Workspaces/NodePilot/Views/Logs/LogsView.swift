import SwiftUI
import UIKit

struct SettingsHubView: View {
    @EnvironmentObject var appState: AppState
    @AppStorage("app_appearance") private var appearanceRaw: String = AppAppearance.system.rawValue

    @State private var showAddServer = false
    @State private var editingServer: ServerProfile?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 14) {
                    // Tailscale Entry Card
                    NavigationLink {
                        UnifiedTailscaleView()
                    } label: {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill((appState.tsStatus.isRunning ? Color.green : Color.purple).opacity(0.16))
                                    .frame(width: 44, height: 44)
                                Image(systemName: "network.badge.shield.half.filled")
                                    .font(.title3)
                                    .foregroundStyle(appState.tsStatus.isRunning ? .green : .purple)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("Tailscale 内置节点")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(appState.tsStatus.isRunning ? "已连接" : appState.tsStatus.backendState)
                                        .font(.caption2.bold())
                                        .foregroundStyle(appState.tsStatus.isRunning ? .green : .secondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background((appState.tsStatus.isRunning ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                                }
                                Text(
                                    appState.tsStatus.isRunning
                                    ? (appState.tsStatus.selfIps.first ?? appState.tsStatus.selfHostname)
                                    : "配置 Auth Key / 网页登录 / Headscale / 设备列表"
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .pveCard()
                    }
                    .buttonStyle(.plain)

                    // Servers Card
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Proxmox 服务器")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                showAddServer = true
                            } label: {
                                Label("添加", systemImage: "plus")
                                    .font(.caption.weight(.bold))
                            }
                        }

                        if appState.servers.isEmpty {
                            Button {
                                showAddServer = true
                            } label: {
                                Label("添加第一个 Proxmox 服务器", systemImage: "plus.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            ForEach(Array(appState.servers.enumerated()), id: \.element.id) { idx, srv in
                                let isActive = srv.id == appState.activeServer?.id
                                if idx > 0 { Divider() }
                                HStack(spacing: 10) {
                                    Button {
                                        editingServer = srv
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: isActive ? "checkmark.circle.fill" : "server.rack")
                                                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 6) {
                                                    Text(srv.name)
                                                        .font(.subheadline.weight(isActive ? .bold : .medium))
                                                        .foregroundStyle(.primary)
                                                    if isActive {
                                                        Text("当前")
                                                            .font(.caption2.bold())
                                                            .foregroundStyle(Color.accentColor)
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 1)
                                                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                                                    }
                                                }
                                                Text(endpointSummary(srv))
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if !isActive {
                                        Button("切换") {
                                            Task { await appState.selectServer(id: srv.id) }
                                        }
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(AppTheme.cardElevated, in: Capsule())
                                    }

                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                    .pveCard()

                    // Appearance Card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("界面外观")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                        Picker("外观", selection: $appearanceRaw) {
                            ForEach(AppAppearance.allCases) { mode in
                                Text(mode.label).tag(mode.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .pveCard()

                    // Demo Mode Card
                    Button {
                        if appState.isDemoMode {
                            Task { await appState.exitDemoMode() }
                        } else {
                            appState.enterDemoMode()
                        }
                    } label: {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(Color.blue.opacity(0.16))
                                    .frame(width: 44, height: 44)
                                Image(systemName: "sparkles")
                                    .font(.title3)
                                    .foregroundStyle(.blue)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(appState.isDemoMode ? "退出演示模式" : "体验演示集群 (Demo Mode)")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    if appState.isDemoMode {
                                        Text("运行中")
                                            .font(.caption2.bold())
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color.orange.opacity(0.15), in: Capsule())
                                    }
                                }
                                Text("无需真实服务器即可完整体验监控、创建/编辑 VM、快照与备份")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .pveCard()
                    }
                    .buttonStyle(.plain)

                    // About Card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("关于 NodePilot")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                        infoRow("版本", "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"))")
                        Divider()
                        infoRow("内核架构", "OmniDesk 统一 SwiftUI + Go tsnet")
                        Divider()
                        infoRow("本地代理", appState.bridgeReady ? "127.0.0.1:\(appState.bridge.port)" : "未启动")
                        Divider()
                        NavigationLink {
                            OpenSourceLicensesView()
                        } label: {
                            HStack {
                                Text("开源许可 (Open Source Licenses)")
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .pveCard()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("设置")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .sheet(isPresented: $showAddServer) {
                ServerEditView(existing: nil)
                    .environmentObject(appState)
            }
            .sheet(item: $editingServer) { srv in
                ServerEditView(existing: srv)
                    .environmentObject(appState)
            }
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline.monospacedDigit())
        }
    }

    private func endpointSummary(_ srv: ServerProfile) -> String {
        var tags: [String] = []
        if !srv.lanUrl.isEmpty { tags.append("内网") }
        if !srv.tailscaleUrl.isEmpty { tags.append("Tailscale") }
        if !srv.publicUrl.isEmpty { tags.append("公网") }
        tags.append(srv.authMode == .token ? "Token" : "密码")
        return tags.joined(separator: " · ")
    }
}

// MARK: - Compatibility Forwarding Wrapper (Unified into Host/UnifiedLogsView.swift)

struct LogsCenterView: View {
    var body: some View {
        UnifiedLogsView()
    }
}
