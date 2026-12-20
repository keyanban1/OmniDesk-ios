//
//  ShellToolboxView.swift
//  OmniDesk
//
//  ShellPilot Toolbox (Tab 4): Centralized SSH Keychain (ED25519 generator + PEM import),
//  Grouped Snippets, Local Port Forwarding (-L), Terminal Extra Keys, and TOFU Known Hosts.
//

import SwiftUI
import UIKit

struct ShellToolboxView: View {
    @EnvironmentObject var store: ShellPilotStore

    var body: some View {
        NavigationStack {
            List {
                Section("核心工具") {
                    NavigationLink {
                        ShellKeysView()
                            .environmentObject(store)
                    } label: {
                        toolboxRow(
                            icon: "key.fill",
                            color: .mint,
                            title: "SSH 钥匙串",
                            subtitle: "本机生成 ED25519 密钥 / 导入私钥供多主机复用",
                            badge: "\(store.keys.count)"
                        )
                    }

                    NavigationLink {
                        ShellSnippetsView()
                            .environmentObject(store)
                    } label: {
                        toolboxRow(
                            icon: "text.badge.star",
                            color: .blue,
                            title: "快捷命令片段 (Snippets)",
                            subtitle: "分组管理常用命令，一键发送到当前终端",
                            badge: "\(store.snippets.count)"
                        )
                    }

                    NavigationLink {
                        ShellPortForwardsView()
                            .environmentObject(store)
                    } label: {
                        toolboxRow(
                            icon: "arrow.left.arrow.right.circle.fill",
                            color: .orange,
                            title: "本地端口转发 (-L)",
                            subtitle: "将远程内网服务映射至本机 127.0.0.1 端口",
                            badge: store.runningForwardCount > 0 ? "\(store.runningForwardCount) 运行中" : "\(store.forwardRules.count)"
                        )
                    }
                }
                .listRowBackground(AppTheme.card)

                Section("终端与安全") {
                    NavigationLink {
                        SSHExtraKeysSettingsView()
                    } label: {
                        toolboxRow(
                            icon: "keyboard.badge.ellipsis",
                            color: .teal,
                            title: "终端扩展按键栏",
                            subtitle: "自定义 ESC / CTRL / 方向键与快捷组合键顺序",
                            badge: "\(SSHExtraKeyStore.shared.keys.count)"
                        )
                    }

                    NavigationLink {
                        ShellKnownHostsView()
                    } label: {
                        toolboxRow(
                            icon: "checkmark.shield.fill",
                            color: .green,
                            title: "已信任主机指纹 (Known Hosts)",
                            subtitle: "管理 SSH TOFU 首次信任记录",
                            badge: "\(SSHKeyStore.shared.allKnownHosts().count)"
                        )
                    }
                }
                .listRowBackground(AppTheme.card)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("工具箱")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    WorkspaceSwitcherButton()
                }
            }
        }
    }

    private func toolboxRow(icon: String, color: Color, title: String, subtitle: String, badge: String) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(color.opacity(0.16))
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(color)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Text(badge)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(color.opacity(0.14)))
                .foregroundStyle(color)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - 1. Centralized SSH Keychain View

struct ShellKeysView: View {
    @EnvironmentObject var store: ShellPilotStore
    @State private var showGenerateSheet: Bool = false
    @State private var showImportSheet: Bool = false
    @State private var copiedHint: String? = nil

    var body: some View {
        List {
            if let copiedHint {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.mint)
                        Text(copiedHint)
                            .font(.caption)
                    }
                }
                .listRowBackground(Color.mint.opacity(0.14))
            }

            if store.keys.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "key.fill")
                            .font(.title)
                            .foregroundStyle(Color.mint)
                        Text("钥匙串暂无密钥")
                            .font(.subheadline.weight(.semibold))
                        Text("可在本机离线生成 ED25519 密钥并复制公钥到服务器 ~/.ssh/authorized_keys，或导入已有私钥。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }
                .listRowBackground(AppTheme.card)
            } else {
                Section("已保存密钥 (\(store.keys.count))") {
                    ForEach(store.keys) { key in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(key.name)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(key.algorithm)
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.mint.opacity(0.16)))
                                    .foregroundStyle(Color.mint)
                                if key.hasPassphrase {
                                    Image(systemName: "lock.fill")
                                        .font(.caption2)
                                        .foregroundStyle(Color.orange)
                                }
                            }

                            if !key.fingerprint.isEmpty {
                                Text(key.fingerprint)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(1)
                            }

                            if !key.publicKey.isEmpty {
                                Button {
                                    UIPasteboard.general.string = key.publicKey
                                    showCopied("已复制公钥：\(key.name)")
                                } label: {
                                    Label("复制 OpenSSH 公钥", systemImage: "doc.on.doc")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(Color.mint)
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 2)
                            }
                        }
                        .padding(.vertical, 4)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.deleteKey(key.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                .listRowBackground(AppTheme.card)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("SSH 钥匙串")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        showGenerateSheet = true
                    } label: {
                        Label("生成 ED25519 密钥对", systemImage: "wand.and.stars")
                    }
                    Button {
                        showImportSheet = true
                    } label: {
                        Label("导入已有 PEM 私钥", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Image(systemName: "plus")
                        .fontWeight(.semibold)
                }
            }
        }
        .sheet(isPresented: $showGenerateSheet) {
            ShellGenerateKeySheet()
                .environmentObject(store)
        }
        .sheet(isPresented: $showImportSheet) {
            ShellImportKeySheet()
                .environmentObject(store)
        }
    }

    private func showCopied(_ msg: String) {
        copiedHint = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if copiedHint == msg { copiedHint = nil }
        }
    }
}

private struct ShellGenerateKeySheet: View {
    @EnvironmentObject var store: ShellPilotStore
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = "OmniDesk-ED25519"
    @State private var comment: String = "omnidesk@ios"
    @State private var passphrase: String = ""
    @State private var isGenerating: Bool = false
    @State private var errorText: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section("密钥参数") {
                    TextField("密钥名称", text: $name)
                    TextField("公钥注释 (comment)", text: $comment)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("私钥口令（Passphrase，可选）", text: $passphrase)
                }

                if let errorText {
                    Section {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(Color.red)
                    }
                }
            }
            .navigationTitle("生成 ED25519 密钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await generate() }
                    } label: {
                        if isGenerating {
                            ProgressView()
                        } else {
                            Text("生成").fontWeight(.semibold)
                        }
                    }
                    .disabled(isGenerating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func generate() async {
        isGenerating = true
        errorText = nil
        defer { isGenerating = false }
        do {
            let item = try await store.generateED25519Key(
                name: name,
                comment: comment,
                passphrase: passphrase
            )
            UIPasteboard.general.string = item.publicKey
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}

private struct ShellImportKeySheet: View {
    @EnvironmentObject var store: ShellPilotStore
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var privateKeyPEM: String = ""
    @State private var publicKey: String = ""
    @State private var passphrase: String = ""

    private var canSave: Bool {
        !privateKeyPEM.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("密钥名称（如：生产堡垒机私钥）", text: $name)
                    SecureField("私钥口令（Passphrase，无则留空）", text: $passphrase)
                }

                Section("PEM 私钥内容") {
                    TextEditor(text: $privateKeyPEM)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 140)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("OpenSSH 公钥（可选）") {
                    TextField("ssh-ed25519 AAAA...", text: $publicKey)
                        .font(.system(.caption, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle("导入 PEM 私钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        store.importKey(
                            name: name,
                            privateKeyPEM: privateKeyPEM,
                            publicKey: publicKey,
                            passphrase: passphrase
                        )
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
        }
    }
}

// MARK: - 2. Grouped Snippets View

struct ShellSnippetsView: View {
    @EnvironmentObject var store: ShellPilotStore
    @State private var showAddSheet: Bool = false
    @State private var editingSnippet: ShellSnippet? = nil

    private var grouped: [(group: String, items: [ShellSnippet])] {
        let dict = Dictionary(grouping: store.snippets) { $0.normalizedGroup }
        return dict.keys.sorted().map { ($0, dict[$0] ?? []) }
    }

    var body: some View {
        List {
            ForEach(grouped, id: \.group) { section in
                Section(section.group) {
                    ForEach(section.items) { snippet in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(snippet.title)
                                    .font(.subheadline.weight(.semibold))
                                Text(snippet.command)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            Button {
                                store.runSnippetInActiveTerminal(snippet)
                            } label: {
                                Image(systemName: "play.fill")
                                    .font(.caption)
                                    .foregroundStyle(Color.black)
                                    .frame(width: 28, height: 28)
                                    .background(Circle().fill(Color.mint))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editingSnippet = snippet
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.deleteSnippet(snippet.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                .listRowBackground(AppTheme.card)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("快捷命令片段")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                        .fontWeight(.semibold)
                }
            }
        }
        .sheet(isPresented: $showAddSheet) {
            ShellSnippetEditSheet(existing: nil)
                .environmentObject(store)
        }
        .sheet(item: $editingSnippet) { item in
            ShellSnippetEditSheet(existing: item)
                .environmentObject(store)
        }
    }
}

private struct ShellSnippetEditSheet: View {
    @EnvironmentObject var store: ShellPilotStore
    @Environment(\.dismiss) private var dismiss

    let existing: ShellSnippet?

    @State private var group: String = "常用命令"
    @State private var title: String = ""
    @State private var command: String = ""
    @State private var sendEnter: Bool = true
    @State private var note: String = ""

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("片段详情") {
                    TextField("分组（如：系统监控 / Docker）", text: $group)
                    TextField("标题", text: $title)
                    TextEditor(text: $command)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 80)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("发送后自动回车执行", isOn: $sendEnter)
                    TextField("备注（可选）", text: $note)
                }
            }
            .navigationTitle(existing == nil ? "新增命令片段" : "编辑命令片段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let item = ShellSnippet(
                            id: existing?.id ?? UUID().uuidString,
                            group: group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "常用命令" : group.trimmingCharacters(in: .whitespacesAndNewlines),
                            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                            command: command,
                            sendEnter: sendEnter,
                            note: note
                        )
                        store.saveSnippet(item)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .onAppear {
                if let existing {
                    group = existing.group
                    title = existing.title
                    command = existing.command
                    sendEnter = existing.sendEnter
                    note = existing.note
                }
            }
        }
    }
}

// MARK: - 3. Local Port Forwarding (-L) View

struct ShellPortForwardsView: View {
    @EnvironmentObject var store: ShellPilotStore
    @State private var showAddSheet: Bool = false
    @State private var editingRule: ShellPortForwardProfile? = nil
    @State private var busyRuleIds: Set<String> = []
    @State private var errorMsg: String? = nil

    var body: some View {
        List {
            if let errorMsg {
                Section {
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundStyle(Color.red)
                }
                .listRowBackground(Color.red.opacity(0.12))
            }

            if store.forwardRules.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "arrow.left.arrow.right.circle")
                            .font(.title)
                            .foregroundStyle(Color.orange)
                        Text("暂无本地端口转发规则")
                            .font(.subheadline.weight(.semibold))
                        Text("将远程内网数据库、Web 面板等端口通过 SSH 加密隧道映射到本机 127.0.0.1 端口。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }
                .listRowBackground(AppTheme.card)
            } else {
                Section("转发规则 (-L)") {
                    ForEach(store.forwardRules) { rule in
                        let live = store.activeForwards[rule.id]
                        let isRunning = live?.running == true
                        let isBusy = busyRuleIds.contains(rule.id)
                        let hostName = store.hosts.first(where: { $0.id == rule.hostId })?.displayName ?? "未知主机"

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(isRunning ? Color.green : Color.secondary.opacity(0.4))
                                            .frame(width: 8, height: 8)
                                        Text(rule.displayName)
                                            .font(.subheadline.weight(.semibold))
                                    }
                                    Text("经由 \(hostName)")
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                }
                                Spacer()
                                if isBusy {
                                    ProgressView()
                                } else {
                                    Toggle("", isOn: Binding(
                                        get: { isRunning },
                                        set: { shouldRun in
                                            Task { await toggleRule(rule, start: shouldRun) }
                                        }
                                    ))
                                    .labelsHidden()
                                    .tint(.mint)
                                }
                            }

                            let listenText = live?.listenAddr ?? "127.0.0.1:\(rule.localPort == 0 ? "自动" : "\(rule.localPort)")"
                            HStack(spacing: 6) {
                                Text("\(listenText) → \(rule.remoteHost):\(rule.remotePort)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(isRunning ? Color.mint : Color.secondary)
                                Spacer()
                                if let addr = live?.listenAddr, isRunning {
                                    Button {
                                        UIPasteboard.general.string = addr
                                        store.showNotice("已复制本地地址 \(addr)")
                                    } label: {
                                        Image(systemName: "doc.on.doc")
                                            .font(.caption)
                                            .foregroundStyle(Color.mint)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            if let live, isRunning {
                                HStack(spacing: 12) {
                                    Text("连接: \(live.activeConns)/\(live.totalConns)")
                                    Text("↑ \(ByteCountFormatter.string(fromByteCount: live.bytesUp, countStyle: .binary))")
                                    Text("↓ \(ByteCountFormatter.string(fromByteCount: live.bytesDown, countStyle: .binary))")
                                }
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editingRule = rule
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.deleteForwardRule(rule.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                .listRowBackground(AppTheme.card)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("本地端口转发")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Task { await store.refreshForwards() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }

                Button {
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus")
                        .fontWeight(.semibold)
                }
                .disabled(store.hosts.isEmpty)
            }
        }
        .task {
            await store.refreshForwards()
        }
        .sheet(isPresented: $showAddSheet) {
            ShellPortForwardEditSheet(existing: nil)
                .environmentObject(store)
        }
        .sheet(item: $editingRule) { rule in
            ShellPortForwardEditSheet(existing: rule)
                .environmentObject(store)
        }
    }

    private func toggleRule(_ rule: ShellPortForwardProfile, start: Bool) async {
        busyRuleIds.insert(rule.id)
        errorMsg = nil
        defer { busyRuleIds.remove(rule.id) }
        if start {
            do {
                _ = try await store.startForward(rule)
            } catch {
                errorMsg = error.localizedDescription
            }
        } else {
            await store.stopForward(id: rule.id)
        }
    }
}

private struct ShellPortForwardEditSheet: View {
    @EnvironmentObject var store: ShellPilotStore
    @Environment(\.dismiss) private var dismiss

    let existing: ShellPortForwardProfile?

    @State private var name: String = ""
    @State private var hostId: String = ""
    @State private var localPortText: String = "0"
    @State private var remoteHost: String = "127.0.0.1"
    @State private var remotePortText: String = "8080"

    private var canSave: Bool {
        let rPort = Int(remotePortText) ?? 0
        return !hostId.isEmpty && !remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && rPort > 0 && rPort <= 65535
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("转发配置 (-L)") {
                    TextField("名称（如：MySQL 内网库）", text: $name)
                    Picker("SSH 隧道主机", selection: $hostId) {
                        ForEach(store.hosts) { host in
                            Text(host.displayName).tag(host.id)
                        }
                    }
                    HStack {
                        Text("本地端口 (0=自动)")
                        Spacer()
                        TextField("0", text: $localPortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    TextField("远程目标主机（如 127.0.0.1）", text: $remoteHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    HStack {
                        Text("远程目标端口")
                        Spacer()
                        TextField("8080", text: $remotePortText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                }
            }
            .navigationTitle(existing == nil ? "新增端口转发" : "编辑端口转发")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let rule = ShellPortForwardProfile(
                            id: existing?.id ?? UUID().uuidString,
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            hostId: hostId,
                            localPort: max(0, min(65535, Int(localPortText) ?? 0)),
                            remoteHost: remoteHost.trimmingCharacters(in: .whitespacesAndNewlines),
                            remotePort: max(1, min(65535, Int(remotePortText) ?? 8080))
                        )
                        store.saveForwardRule(rule)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .onAppear {
                if let existing {
                    name = existing.name
                    hostId = existing.hostId
                    localPortText = "\(existing.localPort)"
                    remoteHost = existing.remoteHost
                    remotePortText = "\(existing.remotePort)"
                } else {
                    hostId = store.hosts.first?.id ?? ""
                }
            }
        }
    }
}

// MARK: - 4. TOFU Known Hosts Viewer

struct ShellKnownHostsView: View {
    @State private var entries: [SSHKnownHostEntry] = []
    @State private var showClearAlert: Bool = false

    var body: some View {
        List {
            if entries.isEmpty {
                Section {
                    Text("暂无已信任的主机指纹记录。首次连接 SSH 主机后将自动记录 SHA256 指纹。")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                }
                .listRowBackground(AppTheme.card)
            } else {
                Section("已信任指纹 (\(entries.count))") {
                    ForEach(entries, id: \.hostKey) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.hostKey)
                                    .font(.subheadline.weight(.semibold).monospaced())
                                Spacer()
                                Text(item.keyType)
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                            }
                            Text(item.fingerprint)
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.mint)
                                .lineLimit(2)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 4)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                SSHKeyStore.shared.removeKnownHost(hostKey: item.hostKey)
                                reload()
                            } label: {
                                Label("移除", systemImage: "trash")
                            }
                        }
                    }
                }
                .listRowBackground(AppTheme.card)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("Known Hosts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !entries.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空") {
                        showClearAlert = true
                    }
                    .foregroundStyle(Color.red)
                }
            }
        }
        .onAppear(perform: reload)
        .alert("清空所有已信任指纹", isPresented: $showClearAlert) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                SSHKeyStore.shared.clearAllKnownHosts()
                reload()
            }
        } message: {
            Text("清空后，下次连接各 SSH 主机时将重新执行首次信任 (TOFU) 校验。")
        }
    }

    private func reload() {
        entries = SSHKeyStore.shared.allKnownHosts()
    }
}
