import SwiftUI

struct StorageContentView: View {
    @EnvironmentObject var appState: AppState
    let storage: PveStorage

    @State private var items: [PveStorageContentItem] = []
    @State private var loading = true
    @State private var selectedCategory = "all"
    @State private var searchText = ""
    @State private var pendingDelete: PveStorageContentItem?
    @State private var deleting = false
    @State private var alertMessage: String?

    private var availableCategories: [(String, String)] {
        var result: [(String, String)] = [("all", "全部")]
        let order: [(String, String)] = [
            ("backup", "备份"),
            ("iso", "ISO 镜像"),
            ("vztmpl", "CT 模板"),
            ("images", "VM 磁盘"),
            ("rootdir", "CT 卷"),
            ("snippets", "片段")
        ]
        let present = Set(storage.contentTags).union(Set(items.map(\.content)))
        for (key, label) in order where present.contains(key) {
            result.append((key, label))
        }
        return result
    }

    private var filteredItems: [PveStorageContentItem] {
        items.filter { item in
            if selectedCategory != "all" && item.content != selectedCategory {
                return false
            }
            if !searchText.isEmpty {
                let q = searchText.lowercased()
                let matchVmid = item.vmid.map { "\($0)".contains(q) } ?? false
                return item.displayName.lowercased().contains(q)
                    || item.volid.lowercased().contains(q)
                    || item.notes.lowercased().contains(q)
                    || matchVmid
            }
            return true
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                // Pool capacity summary card
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("\(storage.storage) · \(storage.node)")
                            .font(.headline)
                        Spacer()
                        Text(storage.shared ? "\(storage.type) · 共享" : storage.type)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(AppTheme.cardElevated, in: Capsule())
                    }
                    CapsuleMetricBar(
                        label: "已用 \(Formatters.percent(storage.usageRatio))",
                        valueText: "\(Formatters.bytes(storage.used)) / \(Formatters.bytes(storage.total))",
                        ratio: storage.usageRatio,
                        tint: .purple
                    )
                }
                .pveCard()
                .padding(.horizontal, 16)

                // Category filter chips
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(availableCategories, id: \.0) { key, label in
                            let count = key == "all" ? items.count : items.filter { $0.content == key }.count
                            let active = selectedCategory == key
                            Button {
                                selectedCategory = key
                            } label: {
                                Text("\(label) (\(count))")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(active ? .white : .secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(active ? Color.accentColor : AppTheme.card, in: Capsule())
                                    .overlay(
                                        Capsule().stroke(active ? Color.clear : AppTheme.border, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                }

                if loading {
                    ProgressView("正在读取存储内容…")
                        .padding(.vertical, 40)
                } else if filteredItems.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "folder")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("该分类下暂无内容")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 44)
                    .pveCard()
                    .padding(.horizontal, 16)
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredItems) { item in
                            contentCard(item)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .searchable(text: $searchText, prompt: "搜索文件名、VMID 或备注")
        .navigationTitle(storage.storage)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await loadContent() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task { await loadContent() }
        .refreshable { await loadContent() }
        .alert(
            "确认永久删除 \(pendingDelete?.displayName ?? "")？",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
        ) {
            if let item = pendingDelete {
                Button("永久删除", role: .destructive) {
                    Task { await executeDelete(item) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            if let item = pendingDelete {
                Text(
                    (item.content == "images" || item.content == "rootdir")
                    ? "警告：此卷属于 VM/CT 磁盘（\(item.volid)），若仍被实例挂载可能会导致删除失败或数据丢失！"
                    : "将从存储池 \(storage.storage) 中永久删除 \(item.volid)。"
                )
            }
        }
        .alert("提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func contentCard(_ item: PveStorageContentItem) -> some View {
        let (icon, tint) = iconAndColor(for: item.content)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(tint.opacity(0.16))
                        .frame(width: 34, height: 34)
                    Image(systemName: icon)
                        .font(.subheadline)
                        .foregroundStyle(tint)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayName)
                        .font(.caption.bold().monospaced())
                        .lineLimit(2)
                        .textSelection(.enabled)
                    HStack(spacing: 6) {
                        Text(item.contentLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(tint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(tint.opacity(0.15), in: Capsule())
                        if let vmid = item.vmid {
                            Text("VM \(vmid)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(AppTheme.cardElevated, in: Capsule())
                        }
                        if !item.format.isEmpty {
                            Text(item.format)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
            }

            HStack {
                Text(Formatters.bytes(item.size))
                    .font(.caption.monospacedDigit().weight(.semibold))
                if item.ctime > 0 {
                    Text("· \(Formatters.timestamp(item.ctime))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if item.isProtected {
                    Label("受保护", systemImage: "lock.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                } else {
                    Button(role: .destructive) {
                        pendingDelete = item
                    } label: {
                        Label("删除", systemImage: "trash")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.mini)
                    .disabled(deleting)
                }
            }

            if !item.notes.isEmpty {
                Text(item.notes)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .pveCard(padding: 13, cornerRadius: 16)
    }

    private func iconAndColor(for content: String) -> (String, Color) {
        switch content {
        case "backup": return ("archivebox.fill", .teal)
        case "iso": return ("opticaldisc", .blue)
        case "vztmpl": return ("shippingbox.fill", .indigo)
        case "images": return ("internaldrive.fill", .purple)
        case "rootdir": return ("externaldrive.fill", .orange)
        default: return ("doc.fill", .secondary)
        }
    }

    private func loadContent() async {
        loading = true
        do {
            items = try await appState.pveAPI.fetchStorageContent(node: storage.node, storage: storage.storage)
        } catch {
            if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                alertMessage = "加载存储内容失败：\(error.localizedDescription)"
            }
        }
        loading = false
    }

    private func executeDelete(_ item: PveStorageContentItem) async {
        deleting = true
        defer { deleting = false }
        do {
            _ = try await appState.pveAPI.deleteStorageVolume(node: storage.node, storage: storage.storage, volid: item.volid)
            await loadContent()
            alertMessage = "已删除 \(item.displayName)。"
        } catch {
            alertMessage = "删除失败：\(error.localizedDescription)"
        }
    }
}
