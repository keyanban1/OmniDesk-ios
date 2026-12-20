//
//  ShellSFTPView.swift
//  OmniDesk
//
//  SFTP Remote File Manager (Tab 3): browse directories, upload/download with iOS Files,
//  create folder, rename, delete, and inline text file preview & edit.
//

import SwiftUI
import UniformTypeIdentifiers

struct ShellSFTPView: View {
    @EnvironmentObject var store: ShellPilotStore
    @ObservedObject private var tailscale = UnifiedTailscaleStore.shared

    @State private var loadedHostId: String = ""
    @State private var currentPath: String = "."
    @State private var entries: [ShellSFTPFileEntry] = []
    @State private var isLoading: Bool = false
    @State private var isTransferring: Bool = false
    @State private var transferStatus: String? = nil
    @State private var errorText: String? = nil

    @State private var showUploadImporter: Bool = false
    @State private var showMkdirAlert: Bool = false
    @State private var newDirName: String = ""

    @State private var renamingEntry: ShellSFTPFileEntry? = nil
    @State private var renameNewName: String = ""
    @State private var deletingEntry: ShellSFTPFileEntry? = nil

    @State private var editingFile: SFTPTextEditSession? = nil
    @State private var shareFileURL: URL? = nil
    @State private var showShareSheet: Bool = false

    private var selectedHost: ShellHostProfile? {
        if let match = store.hosts.first(where: { $0.id == store.selectedSFTPHostId }) {
            return match
        }
        return store.hosts.first
    }

    private var parentPath: String? {
        guard currentPath != "/" && currentPath != "." && !currentPath.isEmpty else { return nil }
        let ns = (currentPath as NSString).deletingLastPathComponent
        return ns.isEmpty ? "/" : ns
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if store.hosts.isEmpty {
                    emptyNoHostsView
                } else {
                    headerControls
                    Divider().overlay(AppTheme.border)
                    contentArea
                }
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("SFTP 文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    WorkspaceSwitcherButton()
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if selectedHost != nil {
                        Button {
                            newDirName = ""
                            showMkdirAlert = true
                        } label: {
                            Image(systemName: "folder.badge.plus")
                        }
                        .disabled(isLoading || isTransferring)

                        Button {
                            showUploadImporter = true
                        } label: {
                            Image(systemName: "arrow.up.doc")
                        }
                        .disabled(isLoading || isTransferring)

                        Button {
                            Task { await loadDirectory(path: currentPath) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(isLoading)
                    }
                }
            }
            .onAppear {
                if store.selectedSFTPHostId.isEmpty, let first = store.hosts.first {
                    store.selectedSFTPHostId = first.id
                }
                if let host = selectedHost, (loadedHostId != host.id || (entries.isEmpty && errorText != nil)) {
                    loadedHostId = host.id
                    currentPath = "."
                    entries = []
                    errorText = nil
                    Task { await loadDirectory(path: ".") }
                }
            }
            .onChange(of: store.selectedSFTPHostId) { newId in
                guard !newId.isEmpty, loadedHostId != newId else { return }
                loadedHostId = newId
                currentPath = "."
                entries = []
                errorText = nil
                Task { await loadDirectory(path: ".") }
            }
            .onChange(of: tailscale.status.isRunning) { nowRunning in
                if nowRunning, errorText != nil, selectedHost != nil {
                    Task { await loadDirectory(path: currentPath) }
                }
            }
            .fileImporter(
                isPresented: $showUploadImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                handleUploadSelection(result)
            }
            .alert("新建目录", isPresented: $showMkdirAlert) {
                TextField("目录名称", text: $newDirName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("取消", role: .cancel) {}
                Button("创建") {
                    Task { await createDirectory() }
                }
            } message: {
                Text("将在 \(currentPath) 下创建新目录")
            }
            .alert(
                "重命名",
                isPresented: Binding(
                    get: { renamingEntry != nil },
                    set: { if !$0 { renamingEntry = nil } }
                ),
                presenting: renamingEntry
            ) { target in
                TextField("新名称", text: $renameNewName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("取消", role: .cancel) {}
                Button("确认") {
                    Task { await renameItem(target) }
                }
            } message: { target in
                Text("修改「\(target.name)」的名称")
            }
            .alert(
                "删除远程文件",
                isPresented: Binding(
                    get: { deletingEntry != nil },
                    set: { if !$0 { deletingEntry = nil } }
                ),
                presenting: deletingEntry
            ) { target in
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) {
                    Task { await deleteItem(target) }
                }
            } message: { target in
                Text("确定删除「\(target.name)」吗？\(target.isDir ? "（注意：SFTP 仅支持删除空目录）" : "")")
            }
            .sheet(item: $editingFile) { session in
                if let host = selectedHost {
                    ShellSFTPTextEditorSheet(
                        host: host,
                        path: session.path,
                        fileName: session.fileName,
                        initialContent: session.content
                    ) {
                        Task { await loadDirectory(path: currentPath) }
                    }
                    .environmentObject(store)
                }
            }
            .sheet(isPresented: $showShareSheet) {
                if let url = shareFileURL {
                    ShareSheet(activityItems: [url])
                }
            }
        }
    }

    private var emptyNoHostsView: some View {
        VStack(spacing: 14) {
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 40))
                .foregroundStyle(Color.mint)
            Text("尚未添加 SSH 主机")
                .font(.headline)
            Text("请先在「主机」页面添加至少一台 SSH 主机，再使用 SFTP 浏览和传输文件。")
                .font(.footnote)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headerControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(store.hosts) { host in
                        Button {
                            store.selectedSFTPHostId = host.id
                        } label: {
                            HStack {
                                Text(host.displayName)
                                if host.id == selectedHost?.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "server.rack")
                            .font(.caption)
                            .foregroundStyle(Color.mint)
                        Text(selectedHost?.displayName ?? "选择主机")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(AppTheme.card))
                }

                Spacer()

                if let host = selectedHost {
                    Button {
                        store.openTerminal(for: host, forceNewTab: false)
                    } label: {
                        Label("终端", systemImage: "terminal")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.mint)
                    }
                }
            }

            // Path bar + Up button
            HStack(spacing: 8) {
                Button {
                    if let parent = parentPath {
                        Task { await loadDirectory(path: parent) }
                    }
                } label: {
                    Image(systemName: "arrow.turn.left.up")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(parentPath == nil ? Color.secondary.opacity(0.4) : Color.mint)
                        .frame(width: 28, height: 26)
                        .background(RoundedRectangle(cornerRadius: 6).fill(AppTheme.card))
                }
                .disabled(parentPath == nil || isLoading)

                ScrollView(.horizontal, showsIndicators: false) {
                    Text(currentPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                }

                Button {
                    Task { await loadDirectory(path: "/") }
                } label: {
                    Text("/")
                        .font(.caption.monospaced().weight(.bold))
                        .foregroundStyle(Color.secondary)
                        .frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: 6).fill(AppTheme.card))
                }
            }

            if let transferStatus {
                HStack(spacing: 8) {
                    if isTransferring {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.mint)
                    }
                    Text(transferStatus)
                        .font(.caption)
                        .foregroundStyle(Color.primary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.mint.opacity(0.14)))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(AppTheme.canvas)
    }

    @ViewBuilder
    private var contentArea: some View {
        if isLoading && entries.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在连接 SFTP 并读取目录…")
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorText {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(Color.orange)
                Text("SFTP 访问失败")
                    .font(.headline)
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button("重试") {
                    Task { await loadDirectory(path: currentPath) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.mint)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if entries.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.title)
                    .foregroundStyle(Color.secondary)
                Text("当前目录为空")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(entries) { entry in
                    Button {
                        if entry.isDir {
                            Task { await loadDirectory(path: entry.path) }
                        } else if entry.isLikelyTextFile {
                            Task { await openTextEditor(for: entry) }
                        } else {
                            Task { await downloadEntry(entry) }
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: entry.isDir ? "folder.fill" : (entry.isLikelyTextFile ? "doc.text.fill" : "doc.fill"))
                                .font(.title3)
                                .foregroundStyle(entry.isDir ? Color.mint : (entry.isLikelyTextFile ? Color.blue : Color.secondary))
                                .frame(width: 28)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                HStack(spacing: 8) {
                                    Text(entry.mode)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(Color.secondary)
                                    Text(entry.formattedSize)
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                    if !entry.formattedDate.isEmpty {
                                        Text(entry.formattedDate)
                                            .font(.caption2)
                                            .foregroundStyle(Color.secondary)
                                    }
                                }
                            }
                            Spacer()
                            if entry.isDir {
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .listRowBackground(AppTheme.card)
                    .contextMenu {
                        if !entry.isDir {
                            Button {
                                Task { await downloadEntry(entry) }
                            } label: {
                                Label("下载并分享", systemImage: "arrow.down.circle")
                            }

                            if entry.isLikelyTextFile {
                                Button {
                                    Task { await openTextEditor(for: entry) }
                                } label: {
                                    Label("预览 / 编辑文本", systemImage: "square.and.pencil")
                                }
                            }
                        }

                        Button {
                            renameNewName = entry.name
                            renamingEntry = entry
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }

                        Divider()

                        Button(role: .destructive) {
                            deletingEntry = entry
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .refreshable {
                await loadDirectory(path: currentPath)
            }
        }
    }

    // MARK: - SFTP Actions

    private func loadDirectory(path: String) async {
        guard let host = selectedHost else { return }
        loadedHostId = host.id
        isLoading = true
        errorText = nil
        defer { isLoading = false }
        do {
            let res = try await store.sftpList(host: host, path: path)
            currentPath = res.path
            entries = res.entries
            if host.osVendorId.isEmpty {
                Task { await store.detectHostOS(host) }
            }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func createDirectory() async {
        guard let host = selectedHost else { return }
        let name = newDirName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else { return }
        let target = joinRemotePath(base: currentPath, name: name)
        do {
            try await store.sftpMkdir(host: host, path: target)
            await loadDirectory(path: currentPath)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func renameItem(_ entry: ShellSFTPFileEntry) async {
        guard let host = selectedHost else { return }
        let trimmed = renameNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != entry.name, !trimmed.contains("/") else { return }
        let newPath = joinRemotePath(base: currentPath, name: trimmed)
        do {
            try await store.sftpRename(host: host, oldPath: entry.path, newPath: newPath)
            await loadDirectory(path: currentPath)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func deleteItem(_ entry: ShellSFTPFileEntry) async {
        guard let host = selectedHost else { return }
        do {
            try await store.sftpRemove(host: host, path: entry.path, isDir: entry.isDir)
            await loadDirectory(path: currentPath)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func openTextEditor(for entry: ShellSFTPFileEntry) async {
        guard let host = selectedHost else { return }
        isTransferring = true
        transferStatus = "正在读取 \(entry.name)…"
        defer {
            isTransferring = false
            transferStatus = nil
        }
        do {
            let res = try await store.sftpReadText(host: host, path: entry.path)
            editingFile = SFTPTextEditSession(path: res.path, fileName: entry.name, content: res.content)
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func downloadEntry(_ entry: ShellSFTPFileEntry) async {
        guard let host = selectedHost else { return }
        isTransferring = true
        transferStatus = "正在下载 \(entry.name)…"
        defer { isTransferring = false }
        do {
            let localURL = try await store.sftpDownloadToTemp(
                host: host,
                remotePath: entry.path,
                fileName: entry.name
            )
            transferStatus = "下载完成：\(entry.name)"
            shareFileURL = localURL
            showShareSheet = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                transferStatus = nil
            }
        } catch {
            transferStatus = nil
            errorText = error.localizedDescription
        }
    }

    private func handleUploadSelection(_ result: Result<[URL], Error>) {
        guard let host = selectedHost else { return }
        switch result {
        case .failure(let err):
            errorText = err.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            Task {
                isTransferring = true
                transferStatus = "正在上传 \(url.lastPathComponent)…"
                defer { isTransferring = false }

                let granted = url.startAccessingSecurityScopedResource()
                defer {
                    if granted { url.stopAccessingSecurityScopedResource() }
                }
                do {
                    let data = try Data(contentsOf: url)
                    let remotePath = joinRemotePath(base: currentPath, name: url.lastPathComponent)
                    let res = try await store.sftpUploadFile(
                        host: host,
                        remotePath: remotePath,
                        fileData: data,
                        fileName: url.lastPathComponent
                    )
                    transferStatus = "已上传 \(url.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: res.written, countStyle: .file)))"
                    await loadDirectory(path: currentPath)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                        transferStatus = nil
                    }
                } catch {
                    transferStatus = nil
                    errorText = error.localizedDescription
                }
            }
        }
    }

    private func joinRemotePath(base: String, name: String) -> String {
        if base == "/" { return "/\(name)" }
        if base.hasSuffix("/") { return "\(base)\(name)" }
        return "\(base)/\(name)"
    }
}

private struct SFTPTextEditSession: Identifiable {
    let id = UUID()
    let path: String
    let fileName: String
    let content: String
}

private struct ShellSFTPTextEditorSheet: View {
    @EnvironmentObject var store: ShellPilotStore
    @Environment(\.dismiss) private var dismiss

    let host: ShellHostProfile
    let path: String
    let fileName: String
    @State var text: String
    let onSaved: () -> Void

    @State private var isSaving: Bool = false
    @State private var errorMsg: String? = nil

    init(host: ShellHostProfile, path: String, fileName: String, initialContent: String, onSaved: @escaping () -> Void) {
        self.host = host
        self.path = path
        self.fileName = fileName
        self._text = State(initialValue: initialContent)
        self.onSaved = onSaved
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Text(path)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(AppTheme.card)

                if let errorMsg {
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundStyle(Color.red)
                        .padding(8)
                }

                TextEditor(text: $text)
                    .font(.system(size: 13, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(8)
            }
            .navigationTitle(fileName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await save() }
                    } label: {
                        if isSaving {
                            ProgressView()
                        } else {
                            Text("保存")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isSaving)
                }
            }
        }
    }

    private func save() async {
        isSaving = true
        errorMsg = nil
        defer { isSaving = false }
        do {
            try await store.sftpWriteText(host: host, path: path, content: text)
            onSaved()
            dismiss()
        } catch {
            errorMsg = error.localizedDescription
        }
    }
}
