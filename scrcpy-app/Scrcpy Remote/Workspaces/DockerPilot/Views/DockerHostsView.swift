//
//  DockerHostsView.swift
//  OmniDesk
//
//  Tab 4: Multi-host Docker management & Add/Edit form supporting SSH Socket tunnel
//  and Docker Remote API over LAN / Tailscale auto-routing with built-in test probe.
//

import SwiftUI
import UIKit

struct DockerHostsView: View {
    @EnvironmentObject var store: DockerPilotStore
    @Binding var showAddHostSheet: Bool

    @State private var editingHost: DockerHostProfile? = nil
    @State private var deletingHost: DockerHostProfile? = nil

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 14) {
                    if store.hosts.isEmpty {
                        DockerEmptyHostCard { showAddHostSheet = true }
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("已配置 Docker 宿主机 (\(store.hosts.count))")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(Color.secondary)
                                Spacer()
                                Button {
                                    showAddHostSheet = true
                                } label: {
                                    Label("添加", systemImage: "plus")
                                        .font(.caption.weight(.bold))
                                }
                            }

                            ForEach(Array(store.hosts.enumerated()), id: \.element.id) { idx, host in
                                let isActive = host.id == store.activeHost?.id
                                if idx > 0 { Divider() }
                                HStack(spacing: 10) {
                                    Button {
                                        editingHost = host
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: isActive ? "checkmark.circle.fill" : "server.rack")
                                                .foregroundStyle(isActive ? Color.cyan : Color.secondary)
                                            VStack(alignment: .leading, spacing: 3) {
                                                HStack(spacing: 6) {
                                                    Text(host.name)
                                                        .font(.subheadline.weight(isActive ? .bold : .medium))
                                                        .foregroundStyle(Color.primary)
                                                    if isActive {
                                                        Text(store.status.connected ? store.status.routeBadgeLabel : "当前")
                                                            .font(.caption2.bold())
                                                            .foregroundStyle(store.status.connected ? Color.green : Color.cyan)
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 1)
                                                            .background((store.status.connected ? Color.green : Color.cyan).opacity(0.14), in: Capsule())
                                                    }
                                                }
                                                Text("\(host.mode.shortLabel) · \(host.endpointSummary)")
                                                    .font(.caption2)
                                                    .foregroundStyle(Color.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if !isActive {
                                        Button("切换") {
                                            Task { await store.selectHost(id: host.id) }
                                        }
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(AppTheme.cardElevated, in: Capsule())
                                    }

                                    Button(role: .destructive) {
                                        deletingHost = host
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                            .foregroundStyle(Color.red)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.vertical, 4)
                            }
                        }
                        .pveCard()
                    }

                    // Helpful tip card
                    VStack(alignment: .leading, spacing: 6) {
                        Label("连接方式说明", systemImage: "info.circle.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.cyan)
                        Text("• 推荐优先使用「SSH 隧道 (docker.sock)」：直接通过 SSH 访问 /var/run/docker.sock，无需开启不安全的 2375 端口，同时自动复用 OmniDesk 共享 Tailscale 节点。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                        Text("• 若非 root 用户连接，请确保该用户已在宿主机的 docker 用户组中（sudo usermod -aG docker <user>）。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pveCard()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 26)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("宿主机")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    WorkspaceSwitcherButton(compact: true)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showAddHostSheet = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(item: $editingHost) { host in
                DockerHostEditView(existing: host)
                    .environmentObject(store)
            }
            .confirmationDialog(
                "删除宿主机 \(deletingHost?.name ?? "")？",
                isPresented: Binding(
                    get: { deletingHost != nil },
                    set: { if !$0 { deletingHost = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let h = deletingHost {
                    Button("删除", role: .destructive) {
                        Task {
                            await store.deleteHost(h)
                            deletingHost = nil
                        }
                    }
                }
                Button("取消", role: .cancel) { deletingHost = nil }
            }
        }
    }
}

// MARK: - Add / Edit Docker Host Sheet

struct DockerHostEditView: View {
    @EnvironmentObject var store: DockerPilotStore
    @Environment(\.dismiss) private var dismiss

    let existing: DockerHostProfile?

    @State private var name: String = ""
    @State private var mode: DockerConnectionMode = .sshSocket
    @State private var routeMode: DockerRouteMode = .auto
    @State private var lanHost: String = ""
    @State private var tailscaleHost: String = ""
    @State private var portText: String = "22"

    // SSH fields
    @State private var sshUser: String = "root"
    @State private var sshAuthType: DockerSSHAuthType = .password
    @State private var sshPassword: String = ""
    @State private var sshPrivateKey: String = ""
    @State private var sshPassphrase: String = ""
    @State private var socketPath: String = "/var/run/docker.sock"
    @State private var composePathsText: String = ""

    // Remote API fields
    @State private var useTLS: Bool = false
    @State private var allowInsecureTLS: Bool = true
    @State private var authHeaderName: String = "Authorization"
    @State private var authHeaderValue: String = ""

    // Testing state
    @State private var isTesting: Bool = false
    @State private var testResult: DockerTestResult? = nil
    @State private var isSaving: Bool = false

    private var canSubmit: Bool {
        let hasAddr = !lanHost.trimmingCharacters(in: .whitespaces).isEmpty
            || !tailscaleHost.trimmingCharacters(in: .whitespaces).isEmpty
        return !name.trimmingCharacters(in: .whitespaces).isEmpty && hasAddr
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("宿主机名称（如 HomeLab NAS）", text: $name)
                    Picker("连接方式", selection: $mode) {
                        ForEach(DockerConnectionMode.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .onChange(of: mode) { newMode in
                        if newMode == .sshSocket && (portText == "2375" || portText == "2376") {
                            portText = "22"
                        } else if newMode == .remoteAPI && portText == "22" {
                            portText = useTLS ? "2376" : "2375"
                        }
                    }
                    Text(mode.hint)
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }

                Section {
                    Picker("路由策略", selection: $routeMode) {
                        ForEach(DockerRouteMode.allCases) { r in
                            Text(r.label).tag(r)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("内网地址（如 192.168.1.50）", text: $lanHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)

                    TextField("Tailscale 地址（如 100.x.x.x 或域名）", text: $tailscaleHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)

                    HStack {
                        Text("端口")
                        Spacer()
                        TextField("22", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                } header: {
                    Text("网络地址与自动路由")
                } footer: {
                    Text("「自动选路」会优先尝试内网直连，不可达时自动切换至 OmniDesk 共享 Tailscale 节点。")
                }

                if mode == .sshSocket {
                    Section("SSH 认证与 Socket") {
                        TextField("SSH 用户名（如 root / ubuntu）", text: $sshUser)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        Picker("认证方式", selection: $sshAuthType) {
                            ForEach(DockerSSHAuthType.allCases) { a in
                                Text(a.label).tag(a)
                            }
                        }
                        .pickerStyle(.segmented)

                        if sshAuthType == .password {
                            SecureField("SSH 密码", text: $sshPassword)
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("PEM 私钥")
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                    Spacer()
                                    Button("从剪贴板粘贴") {
                                        if let s = UIPasteboard.general.string {
                                            sshPrivateKey = s
                                        }
                                    }
                                    .font(.caption.weight(.semibold))
                                }
                                TextEditor(text: $sshPrivateKey)
                                    .font(.system(size: 11, design: .monospaced))
                                    .frame(minHeight: 90)
                            }
                            SecureField("私钥口令（无口令可留空）", text: $sshPassphrase)
                        }

                        TextField("Docker Socket 路径", text: $socketPath)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Compose 扫描目录（每行一个路径，可选）")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            TextEditor(text: $composePathsText)
                                .font(.system(size: 12, design: .monospaced))
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .frame(minHeight: 62)
                            Text("例如 /opt/docker 或 /srv；会自动发现目录中未启动/已 down 的 docker-compose.yml 服务。")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                    }
                } else {
                    Section("Remote API 设置") {
                        Toggle("使用 HTTPS (TLS)", isOn: $useTLS)
                            .onChange(of: useTLS) { on in
                                if on && portText == "2375" { portText = "2376" }
                                if !on && portText == "2376" { portText = "2375" }
                            }
                        if useTLS {
                            Toggle("允许自签名证书", isOn: $allowInsecureTLS)
                        }
                        TextField("可选鉴权 Header 名称（如 Authorization）", text: $authHeaderName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("可选鉴权值（如 Bearer xxx，无需鉴权留空）", text: $authHeaderValue)
                    }
                }

                Section {
                    Button {
                        Task { await runConnectivityTest() }
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView().controlSize(.small)
                                Text("正在测试连接…")
                            } else {
                                Label("测试连接与探测 Docker 版本", systemImage: "bolt.horizontal.circle.fill")
                            }
                        }
                    }
                    .disabled(!canSubmit || isTesting)

                    if let res = testResult {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Image(systemName: res.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(res.reachable ? Color.green : Color.red)
                                Text(res.reachable ? "连接成功" : "连接失败")
                                    .font(.subheadline.bold())
                                    .foregroundStyle(res.reachable ? Color.green : Color.red)
                                Spacer()
                                if res.latencyMs > 0 {
                                    Text("\(res.latencyMs)ms")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Color.secondary)
                                }
                            }
                            Text(res.message)
                                .font(.caption)
                                .foregroundStyle(res.reachable ? Color.secondary : Color.red)
                            if res.reachable && !res.usedRoute.isEmpty {
                                Text("路由：\(res.usedRoute == "tailscale" ? "Tailscale" : "内网直连") (\(res.target)) · \(res.operatingSystem)")
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加 Docker 宿主机" : "编辑宿主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            isSaving = true
                            let (profile, secrets) = buildDraft()
                            await store.saveHost(profile, secrets: secrets, activate: true)
                            isSaving = false
                            dismiss()
                        }
                    } label: {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("保存").fontWeight(.semibold)
                        }
                    }
                    .disabled(!canSubmit || isSaving)
                }
            }
            .onAppear {
                loadExisting()
            }
        }
    }

    private func loadExisting() {
        guard let h = existing else { return }
        name = h.name
        mode = h.mode
        routeMode = h.routeMode
        lanHost = h.lanHost
        tailscaleHost = h.tailscaleHost
        portText = "\(h.port)"
        sshUser = h.sshUser
        sshAuthType = h.sshAuthType
        socketPath = h.socketPath
        composePathsText = h.composePaths.joined(separator: "\n")
        useTLS = h.useTLS
        allowInsecureTLS = h.allowInsecureTLS
        authHeaderName = h.authHeaderName

        let sec = store.loadSecrets(for: h.id)
        sshPassword = sec.sshPassword
        sshPrivateKey = sec.sshPrivateKey
        sshPassphrase = sec.sshPassphrase
        authHeaderValue = sec.authHeaderValue
    }

    private func buildDraft() -> (DockerHostProfile, DockerHostSecrets) {
        let defaultPort = (mode == .sshSocket) ? 22 : (useTLS ? 2376 : 2375)
        let parsedPort = Int(portText.trimmingCharacters(in: .whitespaces)) ?? defaultPort
        let cleanSocket = socketPath.trimmingCharacters(in: .whitespaces)

        let parsedComposePaths = composePathsText
            .components(separatedBy: CharacterSet(charactersIn: "\n,"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let profile = DockerHostProfile(
            id: existing?.id ?? UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespaces),
            mode: mode,
            routeMode: routeMode,
            lanHost: lanHost.trimmingCharacters(in: .whitespaces),
            tailscaleHost: tailscaleHost.trimmingCharacters(in: .whitespaces),
            port: parsedPort > 0 ? parsedPort : defaultPort,
            sshUser: sshUser.trimmingCharacters(in: .whitespaces),
            sshAuthType: sshAuthType,
            socketPath: cleanSocket.isEmpty ? "/var/run/docker.sock" : cleanSocket,
            useTLS: useTLS,
            allowInsecureTLS: allowInsecureTLS,
            authHeaderName: authHeaderName.trimmingCharacters(in: .whitespaces),
            composePaths: parsedComposePaths
        )
        let secrets = DockerHostSecrets(
            sshPassword: sshPassword,
            sshPrivateKey: sshPrivateKey,
            sshPassphrase: sshPassphrase,
            authHeaderValue: authHeaderValue
        )
        return (profile, secrets)
    }

    private func runConnectivityTest() async {
        isTesting = true
        testResult = nil
        let (profile, secrets) = buildDraft()
        let res = await store.testHost(profile, secrets: secrets)
        testResult = res
        isTesting = false
    }
}
