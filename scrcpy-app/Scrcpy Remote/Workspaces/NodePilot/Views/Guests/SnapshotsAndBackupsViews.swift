import SwiftUI

// MARK: - Snapshots Tab View

struct GuestSnapshotsSectionView: View {
    @EnvironmentObject var appState: AppState
    let guest: PveGuest

    @State private var snapshots: [PveSnapshot] = []
    @State private var loading = true
    @State private var busy = false
    @State private var showCreateSheet = false
    @State private var snapName = ""
    @State private var snapDesc = ""
    @State private var includeRam = false

    @State private var pendingRollback: PveSnapshot?
    @State private var pendingDelete: PveSnapshot?
    @State private var runningTask: (node: String, upid: String, title: String)?
    @State private var alertMessage: String?

    private var realSnapshots: [PveSnapshot] {
        snapshots.filter { !$0.isCurrent }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("快照列表 (\(realSnapshots.count))")
                            .font(.headline)
                        Text("随时保存当前磁盘\(guest.type == .qemu ? "或内存" : "")状态，一键回滚")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        snapName = defaultSnapName()
                        snapDesc = ""
                        includeRam = false
                        showCreateSheet = true
                    } label: {
                        Label("新建快照", systemImage: "camera.fill")
                            .font(.caption.weight(.bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .pveCard()

                if loading {
                    ProgressView("正在加载快照…")
                        .padding(.vertical, 32)
                } else if realSnapshots.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "camera.metering.none")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("当前暂无快照")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                    .pveCard()
                } else {
                    ForEach(realSnapshots) { snap in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundStyle(.blue)
                                Text(snap.name)
                                    .font(.subheadline.bold().monospaced())
                                if snap.hasVmState {
                                    Text("含内存")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.purple)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.purple.opacity(0.16), in: Capsule())
                                }
                                Spacer()
                                Text(Formatters.timestamp(snap.snaptime))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            if !snap.description.isEmpty {
                                Text(snap.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            HStack(spacing: 10) {
                                Button {
                                    pendingRollback = snap
                                } label: {
                                    Label("回滚到此快照", systemImage: "arrow.uturn.backward")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .tint(.orange)
                                .controlSize(.small)
                                .disabled(busy)

                                Spacer()

                                Button(role: .destructive) {
                                    pendingDelete = snap
                                } label: {
                                    Label("删除", systemImage: "trash")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .tint(.red)
                                .controlSize(.small)
                                .disabled(busy)
                            }
                        }
                        .pveCard(padding: 14, cornerRadius: 16)
                    }
                }
            }
            .padding(16)
        }
        .refreshable { await loadSnapshots() }
        .task { await loadSnapshots() }
        .sheet(isPresented: $showCreateSheet) {
            NavigationStack {
                Form {
                    Section("快照信息") {
                        TextField("快照名称（字母开头，如 snap_1211）", text: $snapName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("备注描述（可选）", text: $snapDesc)
                        if guest.type == .qemu {
                            Toggle("包含内存状态 (Include RAM)", isOn: $includeRam)
                        }
                    }
                    Section {
                        Button("立即创建快照") {
                            Task { await executeCreate() }
                        }
                        .bold()
                        .disabled(busy || snapName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                .navigationTitle("新建快照")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("取消") { showCreateSheet = false }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .alert(
            "确认回滚到快照「\(pendingRollback?.name ?? "")」？",
            isPresented: Binding(get: { pendingRollback != nil }, set: { if !$0 { pendingRollback = nil } })
        ) {
            if let snap = pendingRollback {
                Button("确认回滚", role: .destructive) {
                    Task { await executeRollback(snap) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("回滚后当前未保存状态将丢失。")
        }
        .alert(
            "确认删除快照「\(pendingDelete?.name ?? "")」？",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            if let snap = pendingDelete {
                Button("确认删除", role: .destructive) {
                    Task { await executeDelete(snap) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后将无法恢复该快照。")
        }
        .sheet(
            isPresented: Binding(get: { runningTask != nil }, set: { if !$0 { runningTask = nil } }),
            onDismiss: { Task { await loadSnapshots() } }
        ) {
            if let t = runningTask {
                NavigationStack {
                    TaskLogView(node: t.node, upid: t.upid, title: t.title)
                        .environmentObject(appState)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") {
                                    runningTask = nil
                                }
                            }
                        }
                }
            }
        }
        .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func defaultSnapName() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmm"
        return "snap_\(df.string(from: Date()))"
    }

    private func loadSnapshots() async {
        loading = true
        do {
            snapshots = try await appState.pveAPI.fetchSnapshots(node: guest.node, type: guest.type, vmid: guest.vmid)
        } catch {
            if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                alertMessage = "加载快照失败：\(error.localizedDescription)"
            }
        }
        loading = false
    }

    private func executeCreate() async {
        let name = snapName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        busy = true
        defer { busy = false }
        do {
            let upid = try await appState.pveAPI.createSnapshot(
                node: guest.node,
                type: guest.type,
                vmid: guest.vmid,
                snapname: name,
                description: snapDesc.trimmingCharacters(in: .whitespacesAndNewlines),
                includeRam: includeRam
            )
            showCreateSheet = false
            if !upid.isEmpty {
                runningTask = (guest.node, upid, "创建快照 · \(name)")
            } else {
                await loadSnapshots()
            }
        } catch {
            alertMessage = "创建快照失败：\(error.localizedDescription)"
        }
    }

    private func executeRollback(_ snap: PveSnapshot) async {
        busy = true
        defer { busy = false }
        do {
            let upid = try await appState.pveAPI.rollbackSnapshot(node: guest.node, type: guest.type, vmid: guest.vmid, snapname: snap.name)
            if !upid.isEmpty {
                runningTask = (guest.node, upid, "回滚快照 · \(snap.name)")
            } else {
                await loadSnapshots()
            }
        } catch {
            alertMessage = "回滚失败：\(error.localizedDescription)"
        }
    }

    private func executeDelete(_ snap: PveSnapshot) async {
        busy = true
        defer { busy = false }
        do {
            let upid = try await appState.pveAPI.deleteSnapshot(node: guest.node, type: guest.type, vmid: guest.vmid, snapname: snap.name)
            if !upid.isEmpty {
                runningTask = (guest.node, upid, "删除快照 · \(snap.name)")
            } else {
                await loadSnapshots()
            }
        } catch {
            alertMessage = "删除快照失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Backups (VZDump) Tab View

struct GuestBackupsSectionView: View {
    @EnvironmentObject var appState: AppState
    let guest: PveGuest

    @State private var backups: [PveBackupItem] = []
    @State private var loading = true
    @State private var busy = false
    @State private var showCreateSheet = false

    @State private var selectedStorage = ""
    @State private var backupMode = "snapshot"
    @State private var compressMode = "zstd"
    @State private var backupNotes = ""
    @State private var protectBackup = false

    @State private var pendingDelete: PveBackupItem?
    @State private var runningTask: (node: String, upid: String, title: String)?
    @State private var alertMessage: String?

    private var backupStoragesForNode: [PveStorage] {
        (appState.snapshot?.storages ?? []).filter {
            $0.node == guest.node && $0.active && $0.content.contains("backup")
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("备份档案 (\(backups.count))")
                            .font(.headline)
                        Text("使用 VZDump 对 VMID \(guest.vmid) 执行全量备份")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        if selectedStorage.isEmpty, let first = backupStoragesForNode.first {
                            selectedStorage = first.storage
                        }
                        showCreateSheet = true
                    } label: {
                        Label("立即备份", systemImage: "externaldrive.badge.plus")
                            .font(.caption.weight(.bold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(backupStoragesForNode.isEmpty)
                }
                .pveCard()

                if loading {
                    ProgressView("正在扫描备份存储…")
                        .padding(.vertical, 32)
                } else if backups.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "archivebox")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(backupStoragesForNode.isEmpty ? "当前节点没有启用备份内容 (backup) 的存储池" : "当前暂无该实例的备份文件")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                    .pveCard()
                } else {
                    ForEach(backups) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Image(systemName: item.isProtected ? "lock.shield.fill" : "archivebox.fill")
                                    .foregroundStyle(item.isProtected ? .orange : .teal)
                                Text(item.fileName)
                                    .font(.caption.bold().monospaced())
                                    .lineLimit(2)
                                Spacer()
                            }

                            HStack(spacing: 10) {
                                Text(item.storage)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(AppTheme.cardElevated, in: Capsule())
                                Text(Formatters.bytes(item.size))
                                if !item.format.isEmpty {
                                    Text(item.format)
                                }
                                Spacer()
                                Text(Formatters.timestamp(item.ctime))
                            }
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)

                            if !item.notes.isEmpty {
                                Text(item.notes)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            HStack {
                                if item.isProtected {
                                    Label("受保护", systemImage: "lock.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.orange)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    pendingDelete = item
                                } label: {
                                    Label("删除备份", systemImage: "trash")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .tint(.red)
                                .controlSize(.small)
                                .disabled(busy || item.isProtected)
                            }
                        }
                        .pveCard(padding: 14, cornerRadius: 16)
                    }
                }
            }
            .padding(16)
        }
        .refreshable { await loadBackups() }
        .task { await loadBackups() }
        .sheet(isPresented: $showCreateSheet) {
            NavigationStack {
                Form {
                    Section("备份参数 (VZDump)") {
                        Picker("目标存储池", selection: $selectedStorage) {
                            ForEach(backupStoragesForNode) { st in
                                Text("\(st.storage)（可用 \(Formatters.bytes(max(0, st.total - st.used)))）")
                                    .tag(st.storage)
                            }
                        }

                        Picker("备份模式", selection: $backupMode) {
                            Text("快照 Snapshot（在线无中断·推荐）").tag("snapshot")
                            Text("挂起 Suspend").tag("suspend")
                            Text("停止 Stop（一致性最高）").tag("stop")
                        }

                        Picker("压缩算法", selection: $compressMode) {
                            Text("ZSTD（高速高压缩·推荐）").tag("zstd")
                            Text("LZO（极速）").tag("lzo")
                            Text("GZIP（兼容）").tag("gzip")
                            Text("不压缩").tag("0")
                        }

                        TextField("备份备注（可选）", text: $backupNotes)
                        Toggle("受保护（防止自动清理）", isOn: $protectBackup)
                    }

                    Section {
                        Button("开始备份") {
                            Task { await executeBackup() }
                        }
                        .bold()
                        .disabled(busy || selectedStorage.isEmpty)
                    }
                }
                .navigationTitle("新建备份 · \(guest.vmid)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("取消") { showCreateSheet = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .alert(
            "确认删除备份文件？",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            if let item = pendingDelete {
                Button("永久删除", role: .destructive) {
                    Task { await executeDeleteBackup(item) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            if let item = pendingDelete {
                Text("将永久删除 \(item.fileName)，无法恢复。")
            }
        }
        .sheet(
            isPresented: Binding(get: { runningTask != nil }, set: { if !$0 { runningTask = nil } }),
            onDismiss: { Task { await loadBackups() } }
        ) {
            if let t = runningTask {
                NavigationStack {
                    TaskLogView(node: t.node, upid: t.upid, title: t.title)
                        .environmentObject(appState)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") {
                                    runningTask = nil
                                }
                            }
                        }
                }
            }
        }
        .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func loadBackups() async {
        loading = true
        let storages = appState.snapshot?.storages ?? []
        backups = await appState.pveAPI.fetchGuestBackups(node: guest.node, vmid: guest.vmid, storages: storages)
        loading = false
    }

    private func executeBackup() async {
        busy = true
        defer { busy = false }
        do {
            let upid = try await appState.pveAPI.createBackup(
                node: guest.node,
                vmid: guest.vmid,
                storage: selectedStorage,
                mode: backupMode,
                compress: compressMode,
                notes: backupNotes.trimmingCharacters(in: .whitespacesAndNewlines),
                isProtected: protectBackup
            )
            showCreateSheet = false
            if !upid.isEmpty {
                runningTask = (guest.node, upid, "备份 \(guest.vmid) · \(selectedStorage)")
            } else {
                await loadBackups()
            }
        } catch {
            alertMessage = "启动备份失败：\(error.localizedDescription)"
        }
    }

    private func executeDeleteBackup(_ item: PveBackupItem) async {
        busy = true
        defer { busy = false }
        do {
            let upid = try await appState.pveAPI.deleteBackup(node: guest.node, storage: item.storage, volid: item.volid)
            if !upid.isEmpty {
                runningTask = (guest.node, upid, "删除备份 · \(item.fileName)")
            } else {
                await loadBackups()
            }
        } catch {
            alertMessage = "删除备份失败：\(error.localizedDescription)"
        }
    }
}
