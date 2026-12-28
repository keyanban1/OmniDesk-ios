//
//  ShellHostsView.swift
//  OmniDesk
//
//  Hosts catalog (Tab 1) with groups, pinned favorites, tags, search,
//  dual LAN/Tailscale routing, Jump Host indicator, and TCP latency probe.
//

import SwiftUI

struct ShellHostsView: View {
    @EnvironmentObject var store: ShellPilotStore
    @State private var searchText: String = ""
    @State private var collapsedGroups: Set<String> = []
    @State private var showAddSheet: Bool = false
    @State private var editingHost: ShellHostProfile? = nil
    @State private var deletingHost: ShellHostProfile? = nil

    private var filteredHosts: [ShellHostProfile] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.hosts }
        return store.hosts.filter { h in
            h.displayName.lowercased().contains(q)
                || h.lanHost.lowercased().contains(q)
                || h.tailscaleHost.lowercased().contains(q)
                || h.username.lowercased().contains(q)
                || h.normalizedGroupName.lowercased().contains(q)
                || h.tags.contains(where: { $0.lowercased().contains(q) })
        }
    }

    private var pinnedHosts: [ShellHostProfile] {
        filteredHosts.filter { $0.isPinned }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private var groupedHosts: [(group: String, items: [ShellHostProfile])] {
        let nonPinned = filteredHosts.filter { !$0.isPinned }
        let dict = Dictionary(grouping: nonPinned) { $0.normalizedGroupName }
        return dict.keys.sorted().map { key in
            let items = (dict[key] ?? []).sorted {
                $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
            return (group: key, items: items)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    TailscaleStatusBanner()

                    if let notice = store.actionNotice {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color.mint)
                            Text(notice)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.primary)
                            Spacer()
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.mint.opacity(0.14))
                        )
                    }

                    searchBar

                    if store.hosts.isEmpty {
                        emptyHostsState
                    } else if filteredHosts.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.title2)
                                .foregroundStyle(Color.secondary)
                            Text("未找到匹配的 SSH 主机")
                                .font(.subheadline)
                                .foregroundStyle(Color.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else {
                        if !pinnedHosts.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Image(systemName: "pin.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.mint)
                                    Text("置顶常用 (\(pinnedHosts.count))")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.secondary)
                                }
                                .padding(.horizontal, 4)

                                ForEach(pinnedHosts) { host in
                                    hostRowCard(host)
                                }
                            }
                        }

                        ForEach(groupedHosts, id: \.group) { section in
                            let isCollapsed = collapsedGroups.contains(section.group)
                            VStack(alignment: .leading, spacing: 8) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        if isCollapsed {
                                            collapsedGroups.remove(section.group)
                                        } else {
                                            collapsedGroups.insert(section.group)
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(Color.secondary)
                                        Text("\(section.group) (\(section.items.count))")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.secondary)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 4)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if !isCollapsed {
                                    ForEach(section.items) { host in
                                        hostRowCard(host)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("SSH 主机")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    WorkspaceSwitcherButton()
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !store.hosts.isEmpty {
                        Button {
                            Task {
                                let allHosts = store.hosts
                                await withTaskGroup(of: Void.self) { group in
                                    for host in allHosts {
                                        group.addTask {
                                            let res = await store.probeHost(host)
                                            if res.reachable && host.osVendorId.isEmpty {
                                                await store.detectHostOS(host)
                                            }
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "antenna.radiowaves.left.and.right")
                        }
                        .accessibilityLabel("探测全部主机延迟与系统图标")
                    }

                    Button {
                        showAddSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.semibold)
                    }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                ShellHostEditView(existing: nil)
                    .environmentObject(store)
            }
            .sheet(item: $editingHost) { host in
                ShellHostEditView(existing: host)
                    .environmentObject(store)
            }
            .alert(
                "删除主机",
                isPresented: Binding(
                    get: { deletingHost != nil },
                    set: { if !$0 { deletingHost = nil } }
                ),
                presenting: deletingHost
            ) { target in
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) {
                    store.deleteHost(target.id)
                }
            } message: { target in
                Text("确定删除主机「\(target.displayName)」及其保存的认证凭据吗？")
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Color.secondary)
            TextField("搜索主机名、IP、分组或标签…", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Color.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(AppTheme.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(AppTheme.border, lineWidth: 1)
                )
        )
    }

    private var emptyHostsState: some View {
        VStack(spacing: 14) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 42))
                .foregroundStyle(Color.mint)
            Text("尚未添加 SSH 主机")
                .font(.headline)
            Text("支持局域网 + Tailscale 双地址自动选路、ED25519 密钥、跳板机、多标签终端、SFTP 文件管理与端口转发。")
                .font(.footnote)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
            Button {
                showAddSheet = true
            } label: {
                Label("添加第一台主机", systemImage: "plus.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.mint))
                    .foregroundStyle(Color.black)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .pveCard(padding: 24, cornerRadius: 20)
    }

    private func hostRowCard(_ host: ShellHostProfile) -> some View {
        let probe = store.probeResults[host.id]
        let isProbing = store.probingHostIds.contains(host.id)
        let activeTabCount = store.terminalTabs.filter { $0.hostId == host.id && $0.state.isConnected }.count
        let jumpHostName: String? = {
            guard let jid = host.jumpHostId, !jid.isEmpty else { return nil }
            return store.hosts.first(where: { $0.id == jid })?.displayName
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                ShellOSBadgeView(
                    vendorId: host.osVendorId,
                    isConnected: activeTabCount > 0,
                    size: 42
                )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(host.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)

                        if activeTabCount > 0 {
                            Text("\(activeTabCount) 会话")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.green.opacity(0.18)))
                                .foregroundStyle(Color.green)
                        }
                    }

                    Text(host.endpointSubtitle)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                // Latency / probe badge
                if isProbing {
                    ProgressView()
                        .scaleEffect(0.75)
                } else if let probe {
                    Text(probe.reachable ? "\(probe.latencyMs) ms" : "不可达")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill((probe.reachable ? Color.green : Color.red).opacity(0.16))
                        )
                        .foregroundStyle(probe.reachable ? Color.green : Color.red)
                }

                Button {
                    store.openSFTP(for: host)
                } label: {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.mint)
                        .frame(width: 32, height: 32)
                        .background(Circle().fill(Color.mint.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("打开 SFTP")
            }

            // Metadata pills row
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if !host.osDisplayName.isEmpty {
                        pillTag(host.osDisplayName, color: ShellOSVendorCatalog.brandColor(for: host.osVendorId))
                    }
                    pillTag(host.routeMode.displayName, color: host.routeMode == .tailscale ? .blue : .mint)
                    pillTag(host.authMode.displayName, color: .secondary)

                    if let jumpHostName {
                        pillTag("跳板: \(jumpHostName)", color: .orange)
                    }
                    ForEach(host.tags, id: \.self) { tag in
                        pillTag("#\(tag)", color: .teal)
                    }
                }
            }
        }
        .pveCard(padding: 14, cornerRadius: 16)
        .contentShape(Rectangle())
        .onTapGesture {
            store.openTerminal(for: host, forceNewTab: false)
        }
        .contextMenu {
            Button {
                store.openTerminal(for: host, forceNewTab: false)
            } label: {
                Label("连接终端", systemImage: "terminal.fill")
            }

            Button {
                store.openTerminal(for: host, forceNewTab: true)
            } label: {
                Label("在新标签页打开终端", systemImage: "plus.rectangle.on.rectangle")
            }

            Button {
                store.openSFTP(for: host)
            } label: {
                Label("打开 SFTP 文件浏览", systemImage: "folder.fill")
            }

            Button {
                Task {
                    let res = await store.probeHost(host)
                    if res.reachable {
                        await store.detectHostOS(host)
                    }
                }
            } label: {
                Label("测速并识别系统图标", systemImage: "antenna.radiowaves.left.and.right")
            }

            Divider()

            Button {
                store.togglePin(for: host.id)
            } label: {
                Label(host.isPinned ? "取消置顶" : "置顶常用", systemImage: host.isPinned ? "pin.slash" : "pin")
            }

            Button {
                editingHost = host
            } label: {
                Label("编辑主机", systemImage: "pencil")
            }

            Button {
                store.duplicateHost(host)
            } label: {
                Label("复制主机", systemImage: "doc.on.doc")
            }

            Divider()

            Button(role: .destructive) {
                deletingHost = host
            } label: {
                Label("删除主机", systemImage: "trash")
            }
        }
    }

    private func pillTag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.14)))
            .foregroundStyle(color)
    }
}

// MARK: - Host Editor Sheet

struct ShellHostEditView: View {
    @EnvironmentObject var store: ShellPilotStore
    @Environment(\.dismiss) private var dismiss

    let existing: ShellHostProfile?

    @State private var name: String = ""
    @State private var groupName: String = "默认分组"
    @State private var tagsText: String = ""
    @State private var isPinned: Bool = false

    @State private var routeMode: ShellRouteMode = .auto
    @State private var lanHost: String = ""
    @State private var tailscaleHost: String = ""
    @State private var portText: String = "22"
    @State private var username: String = "root"

    @State private var authMode: ShellAuthMode = .password
    @State private var selectedKeyId: String = ""
    @State private var password: String = ""
    @State private var inlinePrivateKey: String = ""
    @State private var inlinePassphrase: String = ""

    @State private var jumpHostId: String = ""
    @State private var themeId: String = "dark"
    @State private var fontSize: Double = 14.0
    @State private var startupCommand: String = ""
    @State private var osVendorId: String = ""
    @State private var osDisplayName: String = ""

    @State private var isProbing: Bool = false
    @State private var probeResult: ShellProbeResult? = nil

    private var availableJumpHosts: [ShellHostProfile] {
        let currentId = existing?.id ?? ""
        return store.hosts.filter { $0.id != currentId }
    }

    private var canSave: Bool {
        let lan = lanHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let ts = tailscaleHost.trimmingCharacters(in: .whitespacesAndNewlines)
        return !lan.isEmpty || !ts.isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("主机备注名（如：PVE 宿主机）", text: $name)
                    TextField("分组名称（如：生产环境 / 家庭内网）", text: $groupName)
                    TextField("标签（逗号分隔，如：ubuntu, arm64）", text: $tagsText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("置顶到常用列表", isOn: $isPinned)
                }

                Section {
                    Picker("路由策略", selection: $routeMode) {
                        ForEach(ShellRouteMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("局域网 / 公网地址（如 192.168.1.10）", text: $lanHost)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)

                    TextField("Tailscale 地址（如 100.x.y.z 或主机名）", text: $tailscaleHost)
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

                    HStack {
                        Text("用户名")
                        Spacer()
                        TextField("root", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("连接与双地址路由")
                } footer: {
                    Text("「自动选路」会先尝试局域网直连，不可达时自动切换至内置 Tailscale 节点。")
                }

                Section("身份认证") {
                    Picker("认证方式", selection: $authMode) {
                        ForEach(ShellAuthMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    switch authMode {
                    case .password:
                        SecureField("SSH 密码", text: $password)
                    case .keychainKey:
                        if store.keys.isEmpty {
                            Text("钥匙串暂无密钥，请先在「工具箱 → SSH 钥匙串」中生成或导入。")
                                .font(.footnote)
                                .foregroundStyle(Color.orange)
                        } else {
                            Picker("选择密钥", selection: $selectedKeyId) {
                                Text("请选择密钥").tag("")
                                ForEach(store.keys) { key in
                                    Text("\(key.name) (\(key.algorithm))").tag(key.id)
                                }
                            }
                        }
                    case .inlineKey:
                        VStack(alignment: .leading, spacing: 6) {
                            Text("PEM 私钥内容")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            TextEditor(text: $inlinePrivateKey)
                                .font(.system(.caption, design: .monospaced))
                                .frame(minHeight: 110)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        SecureField("私钥口令（Passphrase，无则留空）", text: $inlinePassphrase)
                    }
                }

                Section {
                    Picker("跳板机 (ProxyJump)", selection: $jumpHostId) {
                        Text("不使用跳板机（直连）").tag("")
                        ForEach(availableJumpHosts) { candidate in
                            Text("\(candidate.displayName) (\(candidate.primaryAddress))").tag(candidate.id)
                        }
                    }
                } header: {
                    Text("跳板机 / 堡垒机")
                } footer: {
                    Text("支持多级跳板机转发（最多 3 跳），终端、SFTP 和端口转发均可自动穿透。")
                }

                Section("终端偏好与图标") {
                    Picker("系统 / 厂家图标", selection: $osVendorId) {
                        ForEach(ShellOSVendorCatalog.presets) { preset in
                            Text(preset.label).tag(preset.id)
                        }
                    }
                    Picker("配色主题", selection: $themeId) {
                        ForEach(SSHTerminalTheme.all) { theme in
                            Text(theme.name).tag(theme.id)
                        }
                    }
                    Stepper("默认字号：\(Int(fontSize)) pt", value: $fontSize, in: 10...24, step: 1)
                    TextField("登录后自动执行命令（可选）", text: $startupCommand)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("连通性测试") {
                    Button {
                        Task { await runProbe() }
                    } label: {
                        HStack {
                            if isProbing {
                                ProgressView()
                                    .padding(.trailing, 4)
                            } else {
                                Image(systemName: "antenna.radiowaves.left.and.right")
                            }
                            Text(isProbing ? "正在探测…" : "测试地址连通性")
                        }
                    }
                    .disabled(!canSave || isProbing)

                    if let res = probeResult {
                        HStack(spacing: 8) {
                            Image(systemName: res.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(res.reachable ? Color.green : Color.red)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(res.reachable ? "连通成功（\(res.route == "tailscale" ? "Tailscale" : "直连") · \(res.latencyMs) ms）" : "无法连通")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(res.reachable ? Color.green : Color.red)
                                if let err = res.error, !err.isEmpty {
                                    Text(err)
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                } else if !res.address.isEmpty {
                                    Text(res.address)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(Color.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加 SSH 主机" : "编辑主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        saveAndDismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .onAppear {
                loadInitialValues()
            }
        }
    }

    private func loadInitialValues() {
        if let existing {
            name = existing.name
            groupName = existing.groupName
            tagsText = existing.tags.joined(separator: ", ")
            isPinned = existing.isPinned
            routeMode = existing.routeMode
            lanHost = existing.lanHost
            tailscaleHost = existing.tailscaleHost
            portText = "\(existing.port)"
            username = existing.username
            authMode = existing.authMode
            selectedKeyId = existing.keyId ?? store.keys.first?.id ?? ""
            jumpHostId = existing.jumpHostId ?? ""
            themeId = existing.themeId
            fontSize = existing.fontSize
            startupCommand = existing.startupCommand
            osVendorId = existing.osVendorId
            osDisplayName = existing.osDisplayName

            let secrets = store.loadHostSecrets(for: existing.id)
            password = secrets.password
            inlinePrivateKey = secrets.inlinePrivateKey
            inlinePassphrase = secrets.inlinePassphrase
        } else {
            selectedKeyId = store.keys.first?.id ?? ""
        }
    }

    private func buildDraftProfile() -> ShellHostProfile {
        let parsedTags = tagsText
            .split(whereSeparator: { $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let parsedPort = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22

        return ShellHostProfile(
            id: existing?.id ?? UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            groupName: groupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "默认分组" : groupName.trimmingCharacters(in: .whitespacesAndNewlines),
            tags: parsedTags,
            isPinned: isPinned,
            routeMode: routeMode,
            lanHost: lanHost.trimmingCharacters(in: .whitespacesAndNewlines),
            tailscaleHost: tailscaleHost.trimmingCharacters(in: .whitespacesAndNewlines),
            port: parsedPort > 0 && parsedPort <= 65535 ? parsedPort : 22,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "root" : username.trimmingCharacters(in: .whitespacesAndNewlines),
            authMode: authMode,
            keyId: authMode == .keychainKey ? (selectedKeyId.isEmpty ? nil : selectedKeyId) : nil,
            jumpHostId: jumpHostId.isEmpty ? nil : jumpHostId,
            themeId: themeId,
            fontSize: fontSize,
            startupCommand: startupCommand,
            osVendorId: osVendorId,
            osDisplayName: osVendorId == (existing?.osVendorId ?? "")
                ? osDisplayName
                : (ShellOSVendorCatalog.presets.first(where: { $0.id == osVendorId && !$0.id.isEmpty })?.label ?? "")
        )
    }

    private func buildDraftSecrets() -> ShellHostSecrets {
        ShellHostSecrets(
            password: password,
            inlinePrivateKey: inlinePrivateKey,
            inlinePassphrase: inlinePassphrase
        )
    }

    private func runProbe() async {
        isProbing = true
        defer { isProbing = false }
        probeResult = await store.probeHost(buildDraftProfile(), secretsOverride: buildDraftSecrets())
    }

    private func saveAndDismiss() {
        store.saveHost(buildDraftProfile(), secrets: buildDraftSecrets())
        dismiss()
    }
}
