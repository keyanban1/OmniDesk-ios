import SwiftUI

struct ServerEditView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    let existing: ServerProfile?

    @State private var name = ""
    @State private var lanUrl = ""
    @State private var tailscaleUrl = ""
    @State private var publicUrl = ""
    @State private var routeMode: RouteMode = .auto
    @State private var authMode: PveAuthMode = .token
    @State private var username = "root"
    @State private var realm = "pam"
    @State private var tokenId = ""
    @State private var tokenSecret = ""
    @State private var password = ""
    @State private var allowInsecureTls = true
    @State private var showPeerPicker = false
    @State private var showDeleteConfirm = false
    @State private var validationError: String?
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("服务器名称（如 HomeLab PVE）", text: $name)
                }

                Section {
                    TextField("内网地址 (https://192.168.1.100:8006)", text: $lanUrl)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack {
                        TextField("Tailscale 地址 (https://100.x.y.z:8006)", text: $tailscaleUrl)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !appState.tsStatus.peers.isEmpty {
                            Button {
                                showPeerPicker = true
                            } label: {
                                Image(systemName: "list.bullet.rectangle.portrait")
                            }
                        }
                    }

                    TextField("公网远程地址 (https://pve.example.com:8006)", text: $publicUrl)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Picker("默认连接策略", selection: $routeMode) {
                        ForEach(RouteMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                } header: {
                    Text("多路径访问地址（至少填一项）")
                } footer: {
                    Text("若已连接内置 Tailscale，可点击 Tailscale 地址栏右侧图标直接从设备列表选择。")
                }

                Section("Proxmox 认证") {
                    Picker("认证方式", selection: $authMode) {
                        ForEach(PveAuthMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        TextField("用户名 (root)", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Divider()
                        TextField("域 (pam/pve)", text: $realm)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .frame(width: 90)
                    }

                    if authMode == .token {
                        TextField("Token ID（如 mobile 或 root@pam!mobile）", text: $tokenId)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Token Secret (UUID)", text: $tokenSecret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("登录密码（开启 TOTP 时将弹窗验证）", text: $password)
                    }
                }

                Section("安全设置") {
                    Toggle("信任自签名 HTTPS 证书", isOn: $allowInsecureTls)
                }

                if let err = validationError {
                    Section {
                        Text(err)
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }

                if existing != nil {
                    Section {
                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            HStack {
                                Spacer()
                                Label("删除此服务器", systemImage: "trash")
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                        }
                        .disabled(saving)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加服务器" : "编辑服务器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        Task { await save() }
                    }
                    .bold()
                    .disabled(saving)
                }
            }
            .onAppear { populateIfEditing() }
            .alert("确认删除服务器「\(existing?.name ?? "")」？", isPresented: $showDeleteConfirm) {
                Button("确认删除", role: .destructive) {
                    if let srv = existing {
                        appState.deleteServer(id: srv.id)
                        dismiss()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将同时从系统钥匙串中移除该服务器的认证密钥，此操作不可撤销。")
            }
            .sheet(isPresented: $showPeerPicker) {
                NavigationStack {
                    List(appState.tsStatus.peers) { peer in
                        Button {
                            tailscaleUrl = peer.suggestedPveUrl
                            showPeerPicker = false
                        } label: {
                            HStack {
                                Circle()
                                    .fill(peer.online ? Color.green : Color.secondary)
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading) {
                                    Text(peer.hostName).foregroundStyle(.primary)
                                    Text(peer.suggestedPveUrl).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .navigationTitle("选择 Tailnet 设备")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("关闭") { showPeerPicker = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    private func populateIfEditing() {
        guard let e = existing else { return }
        name = e.name
        lanUrl = e.lanUrl
        tailscaleUrl = e.tailscaleUrl
        publicUrl = e.publicUrl
        routeMode = e.routeMode
        authMode = e.authMode
        username = e.username
        realm = e.realm
        tokenId = e.tokenId
        allowInsecureTls = e.allowInsecureTls
        let secret = appState.loadSecret(for: e.id)
        tokenSecret = secret.tokenSecret
        password = secret.password
    }

    private func save() async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            validationError = "请输入服务器名称"
            return
        }
        let profile = ServerProfile(
            id: existing?.id ?? "pve_\(Int(Date().timeIntervalSince1970 * 1000))",
            name: trimmedName,
            lanUrl: lanUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            tailscaleUrl: tailscaleUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            publicUrl: publicUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            routeMode: routeMode,
            authMode: authMode,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            realm: realm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "pam" : realm.trimmingCharacters(in: .whitespacesAndNewlines),
            tokenId: tokenId.trimmingCharacters(in: .whitespacesAndNewlines),
            allowInsecureTls: allowInsecureTls,
            expectedFingerprint: existing?.expectedFingerprint ?? ""
        )
        guard profile.hasAnyEndpoint else {
            validationError = "请至少填写内网、Tailscale 或公网地址之一"
            return
        }
        if authMode == .token && (profile.tokenId.isEmpty || tokenSecret.trimmingCharacters(in: .whitespaces).isEmpty) {
            validationError = "请填写完整的 Token ID 和 Token Secret"
            return
        }
        if authMode == .password && password.isEmpty {
            validationError = "请输入登录密码"
            return
        }

        saving = true
        validationError = nil
        let secret = ServerSecret(
            tokenSecret: tokenSecret.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password
        )
        await appState.saveServer(profile, secret: secret)
        saving = false
        dismiss()
    }
}
