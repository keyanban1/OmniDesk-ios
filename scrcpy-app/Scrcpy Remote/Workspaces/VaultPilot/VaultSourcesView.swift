//
//  VaultSourcesView.swift
//  OmniDesk
//
//  Tab 1 of VaultPilot: manage WebDAV / SFTP / SMB / FTP / S3 remote storage sources,
//  overlay Rclone Crypt encrypted views, import rclone.conf, and reuse ShellPilot SSH hosts.
//

import SwiftUI

struct VaultSourcesView: View {
    @ObservedObject private var store = VaultPilotStore.shared
    @ObservedObject private var tailscale = UnifiedTailscaleStore.shared
    @ObservedObject private var appLock = AppLockManager.shared

    @State private var editingSource: VaultSourceProfile? = nil
    @State private var showAddSource = false
    @State private var editingCrypt: VaultCryptProfile? = nil
    @State private var cryptPreselectedSourceId: String? = nil
    @State private var showAddCrypt = false
    @State private var showRcloneImport = false
    @State private var showShellPilotImport = false
    @State private var pendingDeleteCrypt: VaultCryptProfile? = nil
    @State private var pendingDeleteSource: VaultSourceProfile? = nil

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 14) {
                    TailscaleStatusBanner()

                    heroSummaryCard

                    if !store.crypts.isEmpty {
                        cryptOverlaysSection
                    }

                    baseSourcesSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("VaultPilot")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            editingSource = nil
                            showAddSource = true
                        } label: {
                            Label("添加存储源（WebDAV/SFTP/SMB/FTP/S3）", systemImage: "plus.circle")
                        }

                        Button {
                            editingCrypt = nil
                            cryptPreselectedSourceId = store.sources.first?.id
                            showAddCrypt = true
                        } label: {
                            Label("新建 Rclone Crypt 加密视图", systemImage: "lock.shield")
                        }
                        .disabled(store.sources.isEmpty)

                        Divider()

                        Button {
                            showRcloneImport = true
                        } label: {
                            Label("粘贴导入 rclone.conf", systemImage: "doc.text.magnifyingglass")
                        }

                        Button {
                            showShellPilotImport = true
                        } label: {
                            Label("从 ShellPilot 导入 SFTP 主机", systemImage: "terminal")
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                    }
                }
            }
            .sheet(isPresented: $showAddSource) {
                VaultSourceEditorSheet(existing: nil)
            }
            .sheet(item: $editingSource) { src in
                VaultSourceEditorSheet(existing: src)
            }
            .sheet(isPresented: $showAddCrypt) {
                VaultCryptEditorSheet(existing: nil, defaultSourceId: cryptPreselectedSourceId)
            }
            .sheet(item: $editingCrypt) { cr in
                VaultCryptEditorSheet(existing: cr, defaultSourceId: cr.sourceId)
            }
            .sheet(isPresented: $showRcloneImport) {
                VaultRcloneImportSheet()
            }
            .sheet(isPresented: $showShellPilotImport) {
                VaultShellPilotImportSheet()
            }
            .confirmationDialog(
                "确认删除加密视图「\(pendingDeleteCrypt?.name ?? "")」？",
                isPresented: Binding(get: { pendingDeleteCrypt != nil }, set: { if !$0 { pendingDeleteCrypt = nil } }),
                titleVisibility: .visible
            ) {
                Button("删除加密视图及本地密钥", role: .destructive) {
                    if let cr = pendingDeleteCrypt {
                        pendingDeleteCrypt = nil
                        Task {
                            let ok = await store.authenticateForCryptAction(cryptId: cr.id, reason: "验证身份以删除加密视图「\(cr.name)」")
                            if ok {
                                await store.deleteCrypt(id: cr.id)
                            }
                        }
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteCrypt = nil }
            } message: {
                Text("仅删除本地加密配置与密钥，不会删除远端网盘中的加密文件。")
            }
            .confirmationDialog(
                "确认删除存储源「\(pendingDeleteSource?.name ?? "")」？",
                isPresented: Binding(get: { pendingDeleteSource != nil }, set: { if !$0 { pendingDeleteSource = nil } }),
                titleVisibility: .visible
            ) {
                Button("删除存储源", role: .destructive) {
                    if let src = pendingDeleteSource {
                        pendingDeleteSource = nil
                        Task {
                            let hasCrypts = store.crypts.contains(where: { $0.sourceId == src.id })
                            if hasCrypts {
                                let ok = await store.authenticateForCryptAction(reason: "验证身份以删除关联了 Crypt 加密视图的存储源「\(src.name)」")
                                guard ok else { return }
                            }
                            await store.deleteSource(id: src.id)
                        }
                    }
                }
                Button("取消", role: .cancel) { pendingDeleteSource = nil }
            } message: {
                if let src = pendingDeleteSource, store.crypts.contains(where: { $0.sourceId == src.id }) {
                    Text("此存储源关联了 Rclone Crypt 加密视图，删除存储源将同时移除依赖它的加密视图配置与本地密钥。")
                } else {
                    Text("仅删除本地连接配置与凭据，不会删除远端文件。")
                }
            }
        }
    }

    private var heroSummaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.white.opacity(0.22))
                        .frame(width: 46, height: 46)
                    Image(systemName: "externaldrive.fill.badge.icloud")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("云盘与 Rclone 加密媒体中心")
                        .font(.headline.bold())
                        .foregroundStyle(.white)
                    Text("\(store.sources.count) 个存储源 · \(store.crypts.count) 个 Rclone Crypt 加密视图")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.84))
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Button {
                    editingSource = nil
                    showAddSource = true
                } label: {
                    Label("添加存储源", systemImage: "plus")
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.white)
                }

                Button {
                    showRcloneImport = true
                } label: {
                    Label("导入 rclone.conf", systemImage: "doc.badge.plus")
                        .font(.caption.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .foregroundStyle(.white)
                }
            }
        }
        .padding(18)
        .background(AppTheme.heroGradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var cryptOverlaysSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Rclone Crypt 加密视图 (\(store.crypts.count))", systemImage: "lock.shield.fill")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.purple)
                Spacer()
                Menu {
                    Button {
                        let desired = !store.requireBiometricForCrypt
                        Task { _ = await store.setRequireBiometricForCrypt(desired) }
                    } label: {
                        Label(
                            store.requireBiometricForCrypt
                                ? "关闭 \(appLock.biometryDisplayName) 解锁保护"
                                : "开启 \(appLock.biometryDisplayName) 解锁保护",
                            systemImage: appLock.biometryIconName
                        )
                    }
                    if store.requireBiometricForCrypt && !store.unlockedCryptIds.isEmpty {
                        Button(role: .destructive) {
                            store.lockAllCryptMounts()
                        } label: {
                            Label("立即锁定全部加密目录", systemImage: "lock.fill")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: store.requireBiometricForCrypt ? appLock.biometryIconName : "lock.open")
                            .font(.system(size: 11, weight: .semibold))
                        Text(store.requireBiometricForCrypt ? "\(appLock.biometryDisplayName) 保护" : "未开启认证")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(store.requireBiometricForCrypt ? Color.purple : Color.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        (store.requireBiometricForCrypt ? Color.purple.opacity(0.14) : AppTheme.cardElevated),
                        in: Capsule()
                    )
                }
            }
            .padding(.horizontal, 2)

            ForEach(store.crypts) { crypt in
                cryptCard(crypt)
            }
        }
    }

    private func cryptCard(_ crypt: VaultCryptProfile) -> some View {
        let backingSource = store.sources.first(where: { $0.id == crypt.sourceId })
        let testRes = store.testResults[crypt.id]
        let isTesting = store.testingIds.contains(crypt.id)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.purple.opacity(0.16))
                        .frame(width: 40, height: 40)
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.purple)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(crypt.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(crypt.filenameEncryption.rawValue.uppercased())
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.purple)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.purple.opacity(0.14), in: Capsule())
                        if crypt.filenameEncryption == .standard && crypt.filenameEncoding != "base32" {
                            Text(crypt.filenameEncoding.uppercased())
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.indigo)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.indigo.opacity(0.14), in: Capsule())
                        }
                        if !crypt.suffix.isEmpty {
                            Text(crypt.suffix)
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(AppTheme.cardElevated, in: Capsule())
                        }
                    }
                    Text("\(backingSource?.name ?? "未绑定源") · \(crypt.basePath.isEmpty ? "/" : crypt.basePath)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Menu {
                    Button {
                        if let m = store.allMounts.first(where: { $0.id == crypt.id }) {
                            Task { await store.openMount(m) }
                        }
                    } label: {
                        Label("在线浏览与解密播放", systemImage: "folder")
                    }
                    Button {
                        Task {
                            let ok = await store.authenticateForCryptAction(cryptId: crypt.id, reason: "验证身份以测试加密视图「\(crypt.name)」")
                            if ok {
                                _ = await store.testCrypt(crypt)
                            }
                        }
                    } label: {
                        Label("测试解密连通性", systemImage: "bolt.horizontal")
                    }
                    Button {
                        Task {
                            let ok = await store.authenticateForCryptAction(cryptId: crypt.id, reason: "验证身份以编辑加密视图「\(crypt.name)」")
                            if ok {
                                editingCrypt = crypt
                            }
                        }
                    } label: {
                        Label("编辑加密配置", systemImage: "pencil")
                    }
                    Divider()
                    Button(role: .destructive) {
                        pendingDeleteCrypt = crypt
                    } label: {
                        Label("删除加密视图", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(AppTheme.cardElevated, in: Circle())
                }
            }

            if let res = testRes {
                HStack(spacing: 6) {
                    Image(systemName: res.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(res.reachable ? Color.green : Color.red)
                    Text(res.reachable ? res.message : res.error)
                        .font(.caption2)
                        .foregroundStyle(res.reachable ? Color.secondary : Color.red)
                        .lineLimit(2)
                }
            }

            HStack(spacing: 8) {
                let locked = store.isCryptIdLocked(crypt.id)
                Button {
                    if let m = store.allMounts.first(where: { $0.id == crypt.id }) {
                        Task { await store.openMount(m) }
                    }
                } label: {
                    Label(
                        locked ? "验证并打开解密目录" : "打开解密目录",
                        systemImage: locked ? appLock.biometryIconName : "play.rectangle.on.rectangle"
                    )
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.purple)
                .controlSize(.small)
                .disabled(store.isAuthenticatingCrypt)

                Button {
                    Task {
                        let ok = await store.authenticateForCryptAction(cryptId: crypt.id, reason: "验证身份以测试加密视图「\(crypt.name)」")
                        if ok {
                            _ = await store.testCrypt(crypt)
                        }
                    }
                } label: {
                    if isTesting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Label("测试", systemImage: "bolt.horizontal")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isTesting)
            }
        }
        .pveCard(padding: 14, cornerRadius: 18)
    }

    private var baseSourcesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("存储源 (\(store.sources.count))")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 2)

            if store.sources.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.plus")
                        .font(.system(size: 38))
                        .foregroundStyle(.secondary)
                    Text("还没有配置任何存储源")
                        .font(.headline)
                    Text("支持 WebDAV、SFTP、SMB、FTP/FTPS、S3，以及叠加 Rclone Crypt 实时解密播放视频流。均自动支持共享 Tailscale 节点。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        Button("添加存储源") {
                            editingSource = nil
                            showAddSource = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button("导入 rclone.conf") {
                            showRcloneImport = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
                .padding(.horizontal, 16)
                .pveCard()
            } else {
                ForEach(store.sources) { src in
                    sourceCard(src)
                }
            }
        }
    }

    private func sourceCard(_ src: VaultSourceProfile) -> some View {
        let testRes = store.testResults[src.id]
        let isTesting = store.testingIds.contains(src.id)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(src.protocolType.accentColor.opacity(0.16))
                        .frame(width: 40, height: 40)
                    Image(systemName: src.protocolType.systemImage)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(src.protocolType.accentColor)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(src.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(src.protocolType.shortLabel)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(src.protocolType.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(src.protocolType.accentColor.opacity(0.14), in: Capsule())
                        Text(src.transport.shortLabel)
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(AppTheme.cardElevated, in: Capsule())
                    }
                    Text(src.endpointSummary)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                Menu {
                    Button {
                        if let m = store.allMounts.first(where: { $0.id == src.id }) {
                            Task { await store.openMount(m) }
                        }
                    } label: {
                        Label("打开浏览", systemImage: "folder")
                    }
                    Button {
                        editingCrypt = nil
                        cryptPreselectedSourceId = src.id
                        showAddCrypt = true
                    } label: {
                        Label("挂载 Rclone Crypt 加密视图", systemImage: "lock.shield")
                    }
                    Button {
                        Task { _ = await store.testSource(src) }
                    } label: {
                        Label("测试连通性", systemImage: "bolt.horizontal")
                    }
                    Button {
                        editingSource = src
                    } label: {
                        Label("编辑", systemImage: "pencil")
                    }
                    Divider()
                    Button(role: .destructive) {
                        pendingDeleteSource = src
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(AppTheme.cardElevated, in: Circle())
                }
            }

            if let res = testRes {
                HStack(spacing: 6) {
                    Image(systemName: res.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(res.reachable ? Color.green : Color.red)
                    Text(res.reachable ? res.message : res.error)
                        .font(.caption2)
                        .foregroundStyle(res.reachable ? Color.secondary : Color.red)
                        .lineLimit(2)
                }
            }

            HStack(spacing: 8) {
                Button {
                    if let m = store.allMounts.first(where: { $0.id == src.id }) {
                        Task { await store.openMount(m) }
                    }
                } label: {
                    Label("打开文件", systemImage: "folder.fill")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    editingCrypt = nil
                    cryptPreselectedSourceId = src.id
                    showAddCrypt = true
                } label: {
                    Label("Crypt", systemImage: "lock.shield")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(.purple)
                .controlSize(.small)

                Button {
                    Task { _ = await store.testSource(src) }
                } label: {
                    if isTesting {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "bolt.horizontal")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isTesting)
            }
        }
        .pveCard(padding: 14, cornerRadius: 18)
    }
}

// MARK: - Source Editor Sheet

struct VaultSourceEditorSheet: View {
    let existing: VaultSourceProfile?

    @ObservedObject private var store = VaultPilotStore.shared
    @ObservedObject private var tailscale = UnifiedTailscaleStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var protocolType: VaultProtocol = .webdav
    @State private var transport: VaultTransportMode = .auto
    @State private var url: String = ""
    @State private var host: String = ""
    @State private var portText: String = "443"
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var privateKey: String = ""
    @State private var privateKeyPass: String = ""
    @State private var share: String = ""
    @State private var domain: String = ""
    @State private var bucket: String = ""
    @State private var region: String = "us-east-1"
    @State private var accessKey: String = ""
    @State private var secretKey: String = ""
    @State private var forcePathStyle: Bool = false
    @State private var tlsMode: String = "none"
    @State private var basePath: String = ""
    @State private var allowInsecureTLS: Bool = false

    @State private var showPeerPicker = false
    @State private var isTesting = false
    @State private var testResult: VaultTestResult? = nil
    @State private var validationError: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("备注名称（如：家里 NAS / Alist / R2）", text: $name)
                    Picker("协议类型", selection: $protocolType) {
                        ForEach(VaultProtocol.allCases) { p in
                            Text(p.label).tag(p)
                        }
                    }
                    .onChange(of: protocolType) { newP in
                        if existing == nil {
                            portText = "\(newP.defaultPort)"
                        }
                    }
                    Picker("网络出口路由", selection: $transport) {
                        ForEach(VaultTransportMode.allCases) { t in
                            Text(t.label).tag(t)
                        }
                    }
                }

                Section("连接地址与参数") {
                    switch protocolType {
                    case .webdav:
                        TextField("WebDAV URL（如 https://nas.ts.net:5006/dav）", text: $url)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.subheadline.monospaced())
                        Toggle("允许自签名 HTTPS 证书", isOn: $allowInsecureTLS)

                    case .sftp:
                        hostRowWithTailnetPicker
                        TextField("端口（默认 22）", text: $portText)
                            .keyboardType(.numberPad)
                            .font(.subheadline.monospaced())

                    case .smb:
                        hostRowWithTailnetPicker
                        TextField("端口（默认 445）", text: $portText)
                            .keyboardType(.numberPad)
                            .font(.subheadline.monospaced())
                        TextField("共享名称（留空则自动枚举全部共享）", text: $share)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("域 Domain（可选）", text: $domain)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                    case .ftp:
                        hostRowWithTailnetPicker
                        TextField("端口（默认 21 / 隐式 TLS 990）", text: $portText)
                            .keyboardType(.numberPad)
                            .font(.subheadline.monospaced())
                        Picker("加密模式", selection: $tlsMode) {
                            Text("明文 FTP").tag("none")
                            Text("显式 FTPS (STARTTLS)").tag("explicit")
                            Text("隐式 FTPS (TLS)").tag("implicit")
                        }
                        if tlsMode != "none" {
                            Toggle("允许自签名 TLS 证书", isOn: $allowInsecureTLS)
                        }

                    case .s3:
                        TextField("Endpoint URL（如 https://xxx.r2.cloudflarestorage.com）", text: $url)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.subheadline.monospaced())
                        TextField("Bucket 存储桶名称", text: $bucket)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("Region（默认 us-east-1 或 auto）", text: $region)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Toggle("强制 Path-Style（MinIO / 自建推荐开启）", isOn: $forcePathStyle)
                        Toggle("允许自签名 HTTPS 证书", isOn: $allowInsecureTLS)
                    }

                    TextField("根路径前缀（可选，默认 /）", text: $basePath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                }

                Section("认证凭据（安全存入 iOS 钥匙串）") {
                    if protocolType == .s3 {
                        TextField("Access Key ID", text: $accessKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.subheadline.monospaced())
                        SecureField("Secret Access Key", text: $secretKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        TextField("用户名（匿名访问留空）", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("密码", text: $password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if protocolType == .sftp {
                            TextEditor(text: $privateKey)
                                .frame(minHeight: 72)
                                .font(.caption.monospaced())
                                .overlay(alignment: .topLeading) {
                                    if privateKey.isEmpty {
                                        Text("可选：粘贴 SSH 私钥 PEM（优先级高于密码）")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .padding(.top, 8)
                                            .allowsHitTesting(false)
                                    }
                                }
                            if !privateKey.isEmpty {
                                SecureField("私钥口令（如私钥未加密留空）", text: $privateKeyPass)
                            }
                        }
                    }
                }

                Section {
                    Button {
                        Task { await runTest() }
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "bolt.horizontal.fill")
                            }
                            Text(isTesting ? "正在测试连接…" : "测试连接")
                        }
                    }
                    .disabled(isTesting)

                    if let res = testResult {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: res.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(res.reachable ? Color.green : Color.red)
                                Text(res.reachable ? res.message : res.error)
                                    .font(.caption)
                                    .foregroundStyle(res.reachable ? Color.primary : Color.red)
                            }
                            if protocolType == .smb && !res.shares.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 6) {
                                        ForEach(res.shares, id: \.self) { sh in
                                            Button(sh) { share = sh }
                                                .font(.caption2.weight(.semibold))
                                                .buttonStyle(.bordered)
                                                .controlSize(.mini)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if let err = validationError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加存储源" : "编辑存储源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        Task { await save() }
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear { populateIfEditing() }
            .sheet(isPresented: $showPeerPicker) {
                NavigationStack {
                    List(tailscale.status.peers) { peer in
                        Button {
                            if let ip = peer.ips.first, !ip.isEmpty {
                                host = ip
                                if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    name = peer.hostName
                                }
                            }
                            showPeerPicker = false
                        } label: {
                            HStack {
                                Circle()
                                    .fill(peer.online ? Color.green : Color.gray.opacity(0.4))
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(peer.hostName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(peer.ips.joined(separator: " · "))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .navigationTitle("选择 Tailnet 节点")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("取消") { showPeerPicker = false }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var hostRowWithTailnetPicker: some View {
        TextField("主机 IP 或域名（支持 100.x / 局域网 / 公网）", text: $host)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.subheadline.monospaced())
        if !tailscale.status.peers.isEmpty {
            Button {
                showPeerPicker = true
            } label: {
                Label("从 Tailnet 节点选填 IP (\(tailscale.status.peers.count))", systemImage: "network.badge.shield.half.filled")
                    .font(.subheadline)
            }
        }
    }

    private func populateIfEditing() {
        guard let p = existing else { return }
        name = p.name
        protocolType = p.protocolType
        transport = p.transport
        url = p.url
        host = p.host
        portText = p.port > 0 ? "\(p.port)" : "\(p.protocolType.defaultPort)"
        username = p.username
        share = p.share
        domain = p.domain
        bucket = p.bucket
        region = p.region
        accessKey = p.accessKey
        forcePathStyle = p.forcePathStyle
        tlsMode = p.tlsMode
        basePath = p.basePath
        allowInsecureTLS = p.allowInsecureTLS

        let sec = store.loadSourceSecrets(for: p.id)
        password = sec.password
        privateKey = sec.privateKey
        privateKeyPass = sec.privateKeyPass
        secretKey = sec.secretKey
    }

    private func buildDraft() -> (VaultSourceProfile, VaultSourceSecrets)? {
        switch protocolType {
        case .webdav:
            guard !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                validationError = "请输入 WebDAV URL"
                return nil
            }
        case .s3:
            guard !bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                validationError = "请输入 S3 Bucket 名称"
                return nil
            }
        case .sftp, .smb, .ftp:
            guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                validationError = "请输入主机地址"
                return nil
            }
        }
        validationError = nil
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName: String = {
            switch protocolType {
            case .webdav: return URL(string: url)?.host ?? "WebDAV"
            case .s3: return "S3 · \(bucket)"
            default: return "\(protocolType.shortLabel) · \(host)"
            }
        }()
        let profile = VaultSourceProfile(
            id: existing?.id ?? UUID().uuidString,
            name: cleanName.isEmpty ? fallbackName : cleanName,
            protocolType: protocolType,
            transport: transport,
            url: url.trimmingCharacters(in: .whitespacesAndNewlines),
            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
            port: Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? protocolType.defaultPort,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            share: share.trimmingCharacters(in: .whitespacesAndNewlines),
            domain: domain.trimmingCharacters(in: .whitespacesAndNewlines),
            bucket: bucket.trimmingCharacters(in: .whitespacesAndNewlines),
            region: region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "us-east-1" : region.trimmingCharacters(in: .whitespacesAndNewlines),
            accessKey: accessKey.trimmingCharacters(in: .whitespacesAndNewlines),
            forcePathStyle: forcePathStyle,
            tlsMode: tlsMode,
            basePath: basePath.trimmingCharacters(in: .whitespacesAndNewlines),
            allowInsecureTLS: allowInsecureTLS
        )
        let secrets = VaultSourceSecrets(
            password: password,
            privateKey: privateKey,
            privateKeyPass: privateKeyPass,
            secretKey: secretKey
        )
        return (profile, secrets)
    }

    private func runTest() async {
        guard let (draft, sec) = buildDraft() else { return }
        isTesting = true
        testResult = await store.testSource(draft, overrideSecrets: sec)
        isTesting = false
    }

    private func save() async {
        guard let (draft, sec) = buildDraft() else { return }
        await store.saveSource(draft, secrets: sec)
        dismiss()
    }
}

// MARK: - Rclone Crypt Overlay Editor Sheet

struct VaultCryptEditorSheet: View {
    let existing: VaultCryptProfile?
    let defaultSourceId: String?

    @ObservedObject private var store = VaultPilotStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = ""
    @State private var sourceId: String = ""
    @State private var basePath: String = "/"
    @State private var password: String = ""
    @State private var salt: String = ""
    @State private var filenameEncryption: VaultFilenameEncryption = .standard
    @State private var directoryNameEncryption: Bool = true
    @State private var filenameEncoding: String = "base32"
    @State private var suffix: String = ""

    @State private var isTesting = false
    @State private var testResult: VaultTestResult? = nil
    @State private var validationError: String? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section("挂载目标") {
                    TextField("加密视图名称（如：私密电影库）", text: $name)
                    Picker("底层存储源", selection: $sourceId) {
                        ForEach(store.sources) { s in
                            Text("\(s.name) (\(s.protocolType.shortLabel))").tag(s.id)
                        }
                    }
                    TextField("加密根目录路径（如 /crypt 或 /）", text: $basePath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                }

                Section {
                    SecureField("主密码 password（明文或自动存入钥匙串）", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("盐值密码 password2（可选，未设留空）", text: $salt)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Rclone Crypt 密钥")
                } footer: {
                    Text("100% 兼容官方 Rclone Crypt 64KB 分块实时解密规范，看片拖动进度条直接按分块解密，无需下载整部视频。")
                }

                Section {
                    Picker("文件名加密模式", selection: $filenameEncryption) {
                        ForEach(VaultFilenameEncryption.allCases) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    Toggle("加密目录名称 (directory_name_encryption)", isOn: $directoryNameEncryption)
                    if filenameEncryption == .standard {
                        Picker("文件名编码", selection: $filenameEncoding) {
                            Text("Base32（Rclone 默认）").tag("base32")
                            Text("Base64").tag("base64")
                            Text("Base32768（短路径 Unicode）").tag("base32768")
                        }
                    }
                    TextField(
                        filenameEncryption == .off
                            ? "加密后缀名（默认 .bin，填 none 表示无后缀）"
                            : "加密后缀名（可选，如 .bin / .enc / .mp4，留空无后缀）",
                        text: $suffix
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                } header: {
                    Text("文件名与后缀选项")
                } footer: {
                    Text("Base32768 使用 Rclone 官方 SafeEncoding，可大幅缩短加密文件名长度。加密后缀仅作用于文件（不作用于目录）；Off 模式默认使用 .bin，Standard / Obfuscate 模式留空则不加后缀。")
                }

                Section {
                    Button {
                        Task { await runTest() }
                    } label: {
                        HStack {
                            if isTesting {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "lock.open.fill")
                            }
                            Text(isTesting ? "正在验证解密目录…" : "测试解密连通性")
                        }
                    }
                    .disabled(isTesting || sourceId.isEmpty)

                    if let res = testResult {
                        HStack(spacing: 6) {
                            Image(systemName: res.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(res.reachable ? Color.green : Color.red)
                            Text(res.reachable ? res.message : res.error)
                                .font(.caption)
                                .foregroundStyle(res.reachable ? Color.primary : Color.red)
                        }
                    }
                    if let err = validationError {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(existing == nil ? "新建 Crypt 加密视图" : "编辑 Crypt 加密视图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("保存") {
                        Task { await save() }
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                if let c = existing {
                    name = c.name
                    sourceId = c.sourceId
                    basePath = c.basePath
                    filenameEncryption = c.filenameEncryption
                    directoryNameEncryption = c.directoryNameEncryption
                    filenameEncoding = c.filenameEncoding
                    suffix = c.suffix
                    let sec = store.loadCryptSecrets(for: c.id)
                    password = sec.password
                    salt = sec.salt
                } else {
                    sourceId = defaultSourceId ?? store.sources.first?.id ?? ""
                }
            }
        }
    }

    private func buildDraft() -> (VaultCryptProfile, VaultCryptSecrets)? {
        guard !sourceId.isEmpty else {
            validationError = "请选择底层存储源"
            return nil
        }
        guard !password.isEmpty else {
            validationError = "请输入 Rclone Crypt 主密码"
            return nil
        }
        validationError = nil
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let srcName = store.sources.first(where: { $0.id == sourceId })?.name ?? "Crypt"
        let profile = VaultCryptProfile(
            id: existing?.id ?? UUID().uuidString,
            name: cleanName.isEmpty ? "\(srcName) · 加密盘" : cleanName,
            sourceId: sourceId,
            basePath: basePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "/" : basePath.trimmingCharacters(in: .whitespacesAndNewlines),
            filenameEncryption: filenameEncryption,
            directoryNameEncryption: directoryNameEncryption,
            filenameEncoding: filenameEncoding,
            suffix: suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        return (profile, VaultCryptSecrets(password: password, salt: salt))
    }

    private func runTest() async {
        guard let (draft, sec) = buildDraft() else { return }
        isTesting = true
        testResult = await store.testCrypt(draft, overrideSecrets: sec)
        isTesting = false
    }

    private func save() async {
        guard let (draft, sec) = buildDraft() else { return }
        await store.saveCrypt(draft, secrets: sec)
        dismiss()
    }
}

// MARK: - rclone.conf Paste & Import Sheet

struct VaultRcloneImportSheet: View {
    @ObservedObject private var store = VaultPilotStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var rawConfig: String = ""
    @State private var parsed: VaultRcloneParseResult? = nil
    @State private var errorMsg: String? = nil
    @State private var isParsing = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $rawConfig)
                        .frame(minHeight: 160)
                        .font(.caption.monospaced())
                        .overlay(alignment: .topLeading) {
                            if rawConfig.isEmpty {
                                Text("粘贴 rclone.conf 内容（支持 [webdav]、[sftp]、[smb]、[ftp]、[s3] 与 [crypt]，自动解析 rclone 混淆密码）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 8)
                                    .allowsHitTesting(false)
                            }
                        }

                    HStack {
                        Button("从剪贴板粘贴") {
                            if let str = UIPasteboard.general.string {
                                rawConfig = str
                            }
                        }
                        Spacer()
                        Button {
                            Task { await parseConfig() }
                        } label: {
                            if isParsing {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("解析预览", systemImage: "wand.and.stars")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(rawConfig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isParsing)
                    }
                } header: {
                    Text("rclone.conf 配置文本")
                }

                if let err = errorMsg {
                    Section {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }
                }

                if let res = parsed {
                    Section("识别结果（\(res.sources.count) 个存储源 · \(res.crypts.count) 个加密视图）") {
                        ForEach(res.sources) { s in
                            HStack {
                                Image(systemName: "externaldrive.fill")
                                    .foregroundStyle(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.name).font(.subheadline.weight(.semibold))
                                    Text("\(s.protocolType.uppercased()) · \(s.url.isEmpty ? s.host : s.url)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        ForEach(res.crypts) { c in
                            HStack {
                                Image(systemName: "lock.shield.fill")
                                    .foregroundStyle(.purple)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.name).font(.subheadline.weight(.semibold))
                                    let encDetail = c.filenameEncryption == "standard" ? "\(c.filenameEncryption)/\(c.filenameEncoding)" : c.filenameEncryption
                                    let sufDetail = c.suffix.isEmpty ? "" : " · 后缀 \(c.suffix)"
                                    Text("Crypt (\(encDetail)\(sufDetail)) · 路径 \(c.basePath)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        ForEach(res.warnings, id: \.self) { w in
                            Text("⚠️ \(w)")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }

                    Section {
                        Button {
                            Task {
                                _ = await store.importRcloneParsed(res)
                                dismiss()
                            }
                        } label: {
                            Label("确认导入以上配置", systemImage: "checkmark.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(res.sources.isEmpty && res.crypts.isEmpty)
                    }
                }
            }
            .navigationTitle("导入 rclone.conf")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func parseConfig() async {
        isParsing = true
        errorMsg = nil
        defer { isParsing = false }
        do {
            parsed = try await store.parseRcloneConf(rawConfig)
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}

// MARK: - ShellPilot SFTP Host Importer Sheet

struct VaultShellPilotImportSheet: View {
    @ObservedObject private var shellStore = ShellPilotStore.shared
    @ObservedObject private var vaultStore = VaultPilotStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if shellStore.hosts.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "terminal")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary)
                        Text("ShellPilot 中暂无已保存主机")
                            .font(.headline)
                        Text("在 ShellPilot 中添加 SSH 主机后，可在此一键导入为 SFTP 存储源。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(32)
                } else {
                    List(shellStore.hosts) { host in
                        Button {
                            Task {
                                await vaultStore.importFromShellPilotHost(host)
                                dismiss()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "terminal.fill")
                                    .foregroundStyle(.mint)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("\(host.username)@\(host.lanHost.isEmpty ? host.tailscaleHost : host.lanHost):\(host.port)")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
            .navigationTitle("从 ShellPilot 导入 SFTP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
