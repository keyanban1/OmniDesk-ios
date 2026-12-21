//
//  UnifiedTailscaleView.swift
//  OmniDesk
//
//  Full-featured unified Tailscale management center shared across LinkDesk,
//  NodePilot, and all future OmniDesk workspaces.
//  Supports: Safari interactive web login, Auth Key, OAuth Client auto-renewal,
//  custom Headscale ControlURL, subnet routes (--accept-routes), and Peer discovery.
//

import SwiftUI
import UIKit

struct UnifiedTailscaleView: View {
    @ObservedObject private var store = UnifiedTailscaleStore.shared
    @Environment(\.openURL) private var openURL
    @State private var authMode: AuthInputMode = .standard
    @State private var showLogoutConfirm = false
    @State private var copiedBanner: String?

    private enum AuthInputMode: String, CaseIterable, Identifiable {
        case standard = "网页 / Auth Key"
        case oauth = "OAuth 自动续期"
        var id: String { rawValue }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                heroCard
                configCard
                peersCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("Tailscale 共享节点")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await store.refreshStatus() }
                } label: {
                    if store.isBusy {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .onAppear {
            if store.authKeyGeneratedViaOAuth && !store.oauthClientID.isEmpty {
                authMode = .oauth
            }
            Task { await store.refreshStatus(silent: true) }
        }
        .alert("确认注销并重置共享 Tailscale 节点？", isPresented: $showLogoutConfirm) {
            Button("确认注销", role: .destructive) {
                Task { await store.logoutNode() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将注销并清除本地 Tailscale 密钥与设备状态，所有工作区下次连接均需重新登录。")
        }
        .alert("提示", isPresented: Binding(get: { copiedBanner != nil }, set: { if !$0 { copiedBanner = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(copiedBanner ?? "")
        }
    }

    // MARK: - Hero Status Card

    private var heroCard: some View {
        let ts = store.status
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("OMNIDESK SHARED TSNET NODE")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.72))
                    .tracking(0.8)
                Spacer()
                Text("● \(ts.backendState)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(ts.isRunning ? Color(red: 0.53, green: 0.94, blue: 0.67) : .white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background((ts.isRunning ? Color.green : Color.white).opacity(0.2), in: Capsule())
            }

            if ts.isRunning {
                Text(ts.selfIps.first ?? "已连接")
                    .font(.title2.bold().monospaced())
                    .foregroundStyle(.white)
                Text("\(ts.selfDnsName.isEmpty ? ts.selfHostname : ts.selfDnsName) · 子网路由: \(ts.acceptRoutes ? "已接收" : "未开启")")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.82))
                if !ts.tailnetName.isEmpty {
                    Text("Tailnet：\(ts.tailnetName)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.82))
                }
                if !ts.homeDerp.isEmpty {
                    Text("主中继 (Home DERP)：\(ts.homeDerp)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.85))
                }
                if !ts.subnetRoutes.isEmpty {
                    Text("已发现内网网段：\(ts.subnetRoutes.joined(separator: ", "))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color(red: 0.53, green: 0.94, blue: 0.67))
                }
            } else {
                Text("全局共享 Tailscale 节点")
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                Text("一次登录，LinkDesk（ADB/VNC/RDP/SSH/Web）、NodePilot（PVE）与未来工作区共同复用同一条 WireGuard 隧道。")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.82))
            }

            if !ts.lastError.isEmpty {
                Text(ts.lastError)
                    .font(.caption)
                    .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.72))
            }

            if !ts.authUrl.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Label("需要完成网页授权登录", systemImage: "safari.fill")
                        .font(.caption.bold())
                        .foregroundStyle(.yellow)
                    HStack(spacing: 8) {
                        Button("打开 Safari 授权") {
                            if let url = URL(string: ts.authUrl) { openURL(url) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button("复制链接") {
                            UIPasteboard.general.string = ts.authUrl
                            copiedBanner = "已复制授权链接"
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
            }

            HStack(spacing: 10) {
                if !ts.started {
                    Button {
                        Task { await store.startNode() }
                    } label: {
                        Label(store.isBusy ? "正在启动…" : "启动共享节点", systemImage: "play.fill")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(store.isBusy)
                } else {
                    Button {
                        Task { await store.stopNode() }
                    } label: {
                        Label("停止节点", systemImage: "stop.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .disabled(store.isBusy)
                }

                Button(role: .destructive) {
                    showLogoutConfirm = true
                } label: {
                    Label("注销", systemImage: "rectangle.portrait.and.arrow.right")
                        .font(.subheadline.weight(.semibold))
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(store.isBusy)
            }
        }
        .padding(18)
        .background(AppTheme.tailscaleGradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // MARK: - Configuration Card

    private var configCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("登录方式与节点配置")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("保存") {
                    store.saveSettings()
                    copiedBanner = "已保存 Tailscale 配置"
                }
                .font(.caption.weight(.bold))
            }

            Picker("登录方式", selection: $authMode) {
                ForEach(AuthInputMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            styledField("本机节点名", text: $store.hostname, placeholder: "omnidesk-ios")

            if authMode == .standard {
                styledSecureField("Auth Key（留空则走 Safari 网页交互登录）", text: $store.authKey, placeholder: "tskey-auth-...")
                styledField("Headscale URL（可选，留空使用官方 Tailscale）", text: $store.controlUrl, placeholder: "https://headscale.example.com")
            } else {
                styledField("OAuth Client ID", text: $store.oauthClientID, placeholder: "k12345CNTRL")
                styledSecureField("OAuth Client Secret", text: $store.oauthClientSecret, placeholder: "tskey-client-...")
                styledField("OAuth Tag（需与 ACL 一致）", text: $store.oauthTag, placeholder: "tag:scrcpy-remote")

                if !store.authKeyExpiresAt.isEmpty {
                    Text("当前 OAuth Key 有效期至：\(store.authKeyExpiresAt)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }

                if let msg = store.oauthStatusMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(msg.contains("失败") || msg.contains("超时") ? .red : .secondary)
                }

                Button {
                    Task { await store.generateAuthKeyViaOAuth(andConnect: true) }
                } label: {
                    HStack {
                        if store.isGeneratingOAuthKey {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(store.isGeneratingOAuthKey ? "正在通过 OAuth 签发…" : "通过 OAuth 生成 Key 并立即上线")
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isGeneratingOAuthKey || store.oauthClientID.isEmpty || store.oauthClientSecret.isEmpty)
            }

            Divider()

            Toggle("接收已发布的内网子网路由 (--accept-routes)", isOn: $store.acceptRoutes)
                .font(.subheadline)
                .onChange(of: store.acceptRoutes) { _ in
                    store.saveSettings()
                    if store.status.started {
                        Task { await store.startNode() }
                    }
                }

            Toggle("启动 OmniDesk 时自动连接共享节点", isOn: $store.autoStart)
                .font(.subheadline)
                .onChange(of: store.autoStart) { _ in
                    store.saveSettings()
                }
        }
        .pveCard()
    }

    // MARK: - Tailnet Peers Card

    private var peersCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tailnet 设备列表 (\(store.status.peers.count))")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("点按复制 · 右侧一键导入")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if store.status.peers.isEmpty {
                Text(store.status.isRunning ? "暂无其他可见设备" : "启动并登录共享节点后，将自动发现 Tailnet 内所有在线设备（可一键导入各工作区）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ForEach(Array(store.status.peers.enumerated()), id: \.element.id) { idx, peer in
                    if idx > 0 { Divider() }
                    HStack(spacing: 10) {
                        Button {
                            if let ip = peer.ips.first, !ip.isEmpty {
                                UIPasteboard.general.string = ip
                                copiedBanner = "已复制 \(peer.hostName) 的 IP：\(ip)"
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(peer.online ? Color.green : Color.gray.opacity(0.4))
                                    .frame(width: 9, height: 9)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(peer.hostName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        if !peer.os.isEmpty {
                                            Text(peer.os)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(AppTheme.cardElevated, in: Capsule())
                                        }
                                    }
                                    Text(peer.ips.joined(separator: " · "))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if let ip = peer.ips.first, !ip.isEmpty {
                            Menu {
                                Button {
                                    UIPasteboard.general.string = ip
                                    copiedBanner = "已复制 \(peer.hostName) 的 IP：\(ip)"
                                } label: {
                                    Label("复制 Tailscale IP", systemImage: "doc.on.doc")
                                }

                                Divider()

                                Button {
                                    importPeerToShellPilot(peer: peer, ip: ip)
                                } label: {
                                    Label("导入到 ShellPilot (SSH)", systemImage: "terminal.fill")
                                }

                                Button {
                                    Task { await importPeerToDockerPilot(peer: peer, ip: ip) }
                                } label: {
                                    Label("导入到 DockerPilot (容器)", systemImage: "shippingbox.fill")
                                }

                                Button {
                                    importPeerToLinkDesk(peer: peer, ip: ip)
                                } label: {
                                    Label("导入到 LinkDesk (远程控制)", systemImage: "display.2")
                                }
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title3)
                                    .foregroundStyle(Color.mint)
                            }
                        }
                    }
                }
            }
        }
        .pveCard()
    }

    // MARK: - Cross-Workspace Peer Import Helpers

    private func normalizedVendorFromPeerOS(_ os: String) -> String {
        let lower = os.lowercased()
        if lower.contains("macos") || lower.contains("darwin") { return "macos" }
        if lower.contains("windows") { return "windows" }
        if lower.contains("freebsd") { return "freebsd" }
        if lower.contains("synology") { return "synology" }
        if lower.contains("ubuntu") { return "ubuntu" }
        if lower.contains("debian") { return "debian" }
        if lower.contains("linux") { return "linux" }
        return ""
    }

    private func importPeerToShellPilot(peer: TsPeer, ip: String) {
        let host = ShellPilotStore.shared.findOrCreateHost(
            name: peer.hostName.isEmpty ? ip : peer.hostName,
            groupName: "Tailnet 设备",
            routeMode: .tailscale,
            lanHost: "",
            tailscaleHost: ip,
            port: 22,
            username: "root",
            osVendorId: normalizedVendorFromPeerOS(peer.os)
        )
        copiedBanner = "已导入「\(host.displayName)」到 ShellPilot"
    }

    private func importPeerToDockerPilot(peer: TsPeer, ip: String) async {
        let profile = DockerHostProfile(
            name: peer.hostName.isEmpty ? ip : peer.hostName,
            mode: .sshSocket,
            routeMode: .tailscale,
            lanHost: "",
            tailscaleHost: ip,
            port: 22,
            sshUser: "root",
            sshAuthType: .password
        )
        await DockerPilotStore.shared.saveHost(profile, secrets: DockerHostSecrets(), activate: false)
        copiedBanner = "已导入「\(profile.name)」到 DockerPilot"
    }

    private func importPeerToLinkDesk(peer: TsPeer, ip: String) {
        let lower = peer.os.lowercased()
        let isWindows = lower.contains("windows")
        let isAndroid = lower.contains("android")
        let schemePrefix = isWindows ? "rdp://" : (isAndroid ? "adb://" : "vnc://")
        let defaultPort = isWindows ? "3389" : (isAndroid ? "5555" : "5900")
        let model = ScrcpySessionModel()
        model.sessionName = peer.hostName.isEmpty ? ip : peer.hostName
        model.host = schemePrefix + ip
        model.port = defaultPort
        model.useTailscale = true
        SessionManager.shared.saveSession(model)
        copiedBanner = "已导入「\(model.sessionName)」到 LinkDesk"
    }

    // MARK: - Field Helpers

    private func styledField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }

    private func styledSecureField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            SecureField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
    }
}
