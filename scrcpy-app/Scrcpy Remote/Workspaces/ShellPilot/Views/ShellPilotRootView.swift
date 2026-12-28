//
//  ShellPilotRootView.swift
//  OmniDesk
//
//  4-Tab root shell for the ShellPilot (Termius-style SSH) workspace.
//

import SwiftUI

struct ShellPilotRootView: View {
    @EnvironmentObject var shellStore: ShellPilotStore

    var body: some View {
        TabView(selection: $shellStore.selectedTab) {
            ShellHostsView()
                .tabItem { Label("主机", systemImage: "server.rack") }
                .tag(ShellPilotTab.hosts)

            ShellMultiTerminalView()
                .tabItem { Label("终端", systemImage: "terminal.fill") }
                .badge(shellStore.terminalTabs.count)
                .tag(ShellPilotTab.terminals)

            ShellSFTPView()
                .tabItem { Label("SFTP", systemImage: "folder.fill") }
                .tag(ShellPilotTab.sftp)

            ShellToolboxView()
                .tabItem { Label("工具箱", systemImage: "wrench.and.screwdriver.fill") }
                .tag(ShellPilotTab.toolbox)
        }
        .tint(.mint)
        .sheet(item: $shellStore.pendingAuthRequest) { req in
            ShellQuickAuthSheet(request: req)
                .environmentObject(shellStore)
        }
        .alert(
            "提示",
            isPresented: Binding(
                get: { shellStore.errorMessage != nil },
                set: { if !$0 { shellStore.errorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(shellStore.errorMessage ?? "")
        }
        .task {
            await shellStore.bootstrapIfNeeded()
        }
    }
}

// MARK: - Quick Credential Prompt Sheet for Linked / Unconfigured Hosts

private struct ShellQuickAuthSheet: View {
    @EnvironmentObject var store: ShellPilotStore
    @Environment(\.dismiss) private var dismiss

    let request: ShellPendingAuthRequest

    @State private var username: String = "root"
    @State private var portText: String = "22"
    @State private var authMode: ShellAuthMode = .password
    @State private var password: String = ""
    @State private var selectedKeyId: String = ""

    private var canConnect: Bool {
        let userOK = !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard userOK else { return false }
        switch authMode {
        case .password:
            return !password.isEmpty
        case .keychainKey:
            return !selectedKeyId.isEmpty
        case .inlineKey:
            return false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        ShellOSBadgeView(
                            vendorId: request.host.osVendorId,
                            isConnected: false,
                            size: 40
                        )
                        VStack(alignment: .leading, spacing: 3) {
                            Text(request.host.displayName)
                                .font(.headline)
                            Text(request.host.primaryAddress.isEmpty ? "未配置地址" : request.host.primaryAddress)
                                .font(.caption.monospaced())
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    if let reason = request.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                } header: {
                    Text("目标主机")
                }

                Section("登录凭据") {
                    HStack {
                        Text("用户名")
                            .foregroundStyle(Color.secondary)
                        TextField("root", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                            .font(.subheadline.monospaced())
                    }

                    HStack {
                        Text("SSH 端口")
                            .foregroundStyle(Color.secondary)
                        TextField("22", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.subheadline.monospaced())
                    }

                    if !store.keys.isEmpty {
                        Picker("认证方式", selection: $authMode) {
                            Text("密码登录").tag(ShellAuthMode.password)
                            Text("SSH 密钥库").tag(ShellAuthMode.keychainKey)
                        }
                    }

                    if authMode == .password {
                        SecureField("请输入 SSH 登录密码", text: $password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        Picker("选择密钥", selection: $selectedKeyId) {
                            ForEach(store.keys) { key in
                                Text(key.name).tag(key.id)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        submit()
                    } label: {
                        HStack {
                            Spacer()
                            Label("保存凭据并立即连接", systemImage: "terminal.fill")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                    }
                    .disabled(!canConnect)
                } footer: {
                    Text("密码将安全保存在系统钥匙串（Keychain）中，下次联动或点击主机可直接免输连接。")
                }
            }
            .navigationTitle("SSH 身份验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") {
                        store.pendingAuthRequest = nil
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("连接") {
                        submit()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canConnect)
                }
            }
            .onAppear {
                username = request.host.username.isEmpty ? "root" : request.host.username
                portText = "\(request.host.port > 0 ? request.host.port : 22)"
                if request.host.authMode == .keychainKey, !store.keys.isEmpty {
                    authMode = .keychainKey
                    selectedKeyId = request.host.keyId ?? store.keys.first?.id ?? ""
                } else {
                    authMode = .password
                    selectedKeyId = store.keys.first?.id ?? ""
                }
                password = store.loadHostSecrets(for: request.host.id).password
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func submit() {
        let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22
        store.submitQuickAuth(
            request: request,
            username: username,
            port: port,
            authMode: authMode,
            password: password,
            keyId: authMode == .keychainKey ? selectedKeyId : nil
        )
        dismiss()
    }
}
