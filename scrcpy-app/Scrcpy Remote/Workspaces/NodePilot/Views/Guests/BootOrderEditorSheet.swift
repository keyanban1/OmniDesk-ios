import SwiftUI

struct BootOrderItem: Identifiable, Equatable {
    var id: String { key }
    let key: String
    let description: String
    let iconName: String
    var enabled: Bool
}

struct BootOrderEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let devices: [HardwareDeviceItem]
    let currentBootConfig: String
    let onSave: (String) async -> Void

    @State private var items: [BootOrderItem] = []
    @State private var saving = false

    private var computedOrderString: String {
        let enabledKeys = items.filter(\.enabled).map(\.key)
        return enabledKeys.isEmpty ? "" : "order=\(enabledKeys.joined(separator: ";"))"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("按住右侧 ≡ 拖动调整启动优先级，开关控制是否参与引导")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text("生效配置:")
                            .font(.caption2.bold())
                            .foregroundStyle(.secondary)
                        Text(computedOrderString.isEmpty ? "（未启用任何引导设备）" : computedOrderString)
                            .font(.caption2.monospaced())
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(AppTheme.card)

                List {
                    Section("可引导设备 (\(items.count))") {
                        if items.isEmpty {
                            Text("当前虚拟机没有可引导的磁盘、光驱或网卡设备")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach($items) { $item in
                                HStack(spacing: 10) {
                                    Toggle("", isOn: $item.enabled)
                                        .labelsHidden()
                                    Image(systemName: item.iconName)
                                        .foregroundStyle(item.enabled ? Color.accentColor : Color.secondary)
                                        .frame(width: 22)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.key)
                                            .font(.subheadline.bold().monospaced())
                                            .foregroundStyle(item.enabled ? .primary : .secondary)
                                        Text(item.description)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .onMove { source, destination in
                                items.move(fromOffsets: source, toOffset: destination)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .environment(\.editMode, .constant(.active))
            }
            .navigationTitle("编辑引导顺序")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task {
                            saving = true
                            await onSave(computedOrderString)
                            saving = false
                            dismiss()
                        }
                    } label: {
                        if saving { ProgressView() } else { Text("保存").bold() }
                    }
                    .disabled(saving || items.filter(\.enabled).isEmpty)
                }
            }
            .onAppear { buildInitialItems() }
        }
    }

    private func buildInitialItems() {
        let bootable = devices.filter { dev in
            if dev.category == .unusedDisk { return false }
            if dev.key.hasPrefix("efidisk") || dev.key.hasPrefix("tpmstate") { return false }
            return dev.category == .disk || dev.category == .network
        }

        // Parse existing "order=scsi0;ide2;net0"
        var existingOrder: [String] = []
        if let range = currentBootConfig.range(of: "order=") {
            let after = currentBootConfig[range.upperBound...]
            let listPart = after.split(separator: ",").first ?? after
            existingOrder = listPart.split(separator: ";").map(String.init).filter { !$0.isEmpty }
        }

        var result: [BootOrderItem] = []
        var seen = Set<String>()

        // 1. Add currently enabled devices in their saved priority order.
        for key in existingOrder {
            if let dev = bootable.first(where: { $0.key == key }) {
                result.append(BootOrderItem(key: dev.key, description: dev.value, iconName: dev.iconName, enabled: true))
                seen.insert(key)
            }
        }

        // 2. Append remaining bootable devices as disabled (or enabled if no order was set yet).
        let defaultEnable = existingOrder.isEmpty
        for dev in bootable where !seen.contains(dev.key) {
            result.append(BootOrderItem(key: dev.key, description: dev.value, iconName: dev.iconName, enabled: defaultEnable))
        }

        items = result
    }
}
