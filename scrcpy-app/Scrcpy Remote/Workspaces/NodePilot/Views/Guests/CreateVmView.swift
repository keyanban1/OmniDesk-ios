import SwiftUI

struct CreateVmView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var onCreated: ((String, String, String) -> Void)?

    // 1. General
    @State private var selectedNode = ""
    @State private var vmidText = "100"
    @State private var name = ""
    @State private var selectedPool = ""
    @State private var tags = ""
    @State private var descriptionText = ""
    @State private var onBoot = false
    @State private var startAfterCreate = false

    // 2. OS
    @State private var mediaMode = "iso" // iso | cdrom | none
    @State private var selectedIso = ""
    @State private var osType = "l26"
    @State private var addVirtioDriverDrive = false
    @State private var selectedVirtioIso = ""

    // 3. System
    @State private var vga = "std"
    @State private var machine = "i440fx"
    @State private var bios = "seabios"
    @State private var addEfiDisk = true
    @State private var efiStorage = ""
    @State private var preEnrolledKeys = true
    @State private var addTpm = false
    @State private var tpmStorage = ""
    @State private var scsiHw = "virtio-scsi-single"
    @State private var qemuAgent = true

    // 4. Disk
    @State private var addDisk = true
    @State private var diskBus = "scsi0"
    @State private var diskStorage = ""
    @State private var diskSizeText = "32"
    @State private var diskCache = "none"
    @State private var diskSsd = false
    @State private var diskDiscard = true
    @State private var diskIoThread = true
    @State private var diskBackup = true

    // 5. CPU
    @State private var sockets = 1
    @State private var cores = 2
    @State private var cpuType = "x86-64-v2-AES"
    @State private var numa = false

    // 6. Memory
    @State private var memoryText = "2048"
    @State private var balloonEnabled = true
    @State private var minMemoryText = "2048"

    // 7. Network
    @State private var networkEnabled = true
    @State private var selectedBridge = "vmbr0"
    @State private var vlanTag = ""
    @State private var netModel = "virtio"
    @State private var firewall = true
    @State private var macAddress = ""
    @State private var netQueues = 0

    // Dynamic metadata
    @State private var availableIsos: [String] = []
    @State private var availableBridges: [String] = ["vmbr0"]
    @State private var availablePools: [String] = []
    @State private var loadingMeta = false
    @State private var submitting = false
    @State private var errorMessage: String?

    private let osTypes: [(String, String)] = [
        ("l26", "Linux 6.x - 2.6 (l26)"),
        ("win11", "Windows 11 / 2022 / 2025"),
        ("win10", "Windows 10 / 2016 / 2019"),
        ("win8", "Windows 8 / 2012"),
        ("win7", "Windows 7 / 2008r2"),
        ("solaris", "Solaris Kernel"),
        ("other", "其他系统 (other)")
    ]

    private let vgaOptions: [(String, String)] = [
        ("std", "默认 (Standard VGA)"),
        ("virtio", "VirtIO-GPU (virtio)"),
        ("qxl", "SPICE (qxl)"),
        ("vmware", "VMware 兼容 (vmware)"),
        ("serial0", "串口终端 (serial0)"),
        ("none", "无显卡 (none)")
    ]

    private let scsiHwOptions: [(String, String)] = [
        ("virtio-scsi-single", "VirtIO SCSI single（推荐）"),
        ("virtio-scsi-pci", "VirtIO SCSI"),
        ("lsi", "LSI 53C895A"),
        ("megasas", "MegaRAID SAS 8708EM2")
    ]

    private let diskBusOptions: [(String, String)] = [
        ("scsi0", "SCSI (scsi0 · 推荐)"),
        ("virtio0", "VirtIO Block (virtio0)"),
        ("sata0", "SATA (sata0)"),
        ("ide0", "IDE (ide0)")
    ]

    private let cacheOptions: [(String, String)] = [
        ("none", "默认 (无缓存)"),
        ("writeback", "Write back"),
        ("writethrough", "Write through"),
        ("directsync", "Direct sync"),
        ("unsafe", "Unsafe (仅测试)")
    ]

    private let cpuTypeOptions: [(String, String)] = [
        ("x86-64-v2-AES", "x86-64-v2-AES（默认）"),
        ("host", "host（直通宿主机 CPU）"),
        ("x86-64-v3", "x86-64-v3"),
        ("kvm64", "kvm64"),
        ("qemu64", "qemu64")
    ]

    private let netModelOptions: [(String, String)] = [
        ("virtio", "VirtIO (半虚拟化·推荐)"),
        ("e1000", "Intel E1000"),
        ("rtl8139", "Realtek RTL8139"),
        ("vmxnet3", "VMware vmxnet3")
    ]

    private let memoryPresets: [Int] = [1024, 2048, 4096, 8192, 16384, 32768]
    private let diskPresets: [Int] = [16, 32, 64, 128, 256, 512]

    private var onlineNodes: [PveNode] {
        (appState.snapshot?.nodes ?? []).filter(\.isOnline)
    }

    private var diskStoragesForNode: [PveStorage] {
        (appState.snapshot?.storages ?? []).filter {
            $0.node == selectedNode && $0.active && $0.content.contains("images")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                // 1. General
                Section("1. 常规 (General)") {
                    if onlineNodes.isEmpty {
                        Text("暂无在线节点，请先刷新集群状态")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("目标节点", selection: $selectedNode) {
                            ForEach(onlineNodes) { node in
                                Text(node.node).tag(node.node)
                            }
                        }
                        .onChange(of: selectedNode) { _ in
                            Task { await loadNodeResources() }
                        }
                    }

                    HStack {
                        Text("VMID")
                        Spacer()
                        TextField("100", text: $vmidText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 110)
                    }

                    TextField("虚拟机名称（如 ubuntu-2404）", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    if !availablePools.isEmpty {
                        Picker("资源池 (Pool)", selection: $selectedPool) {
                            Text("不加入资源池").tag("")
                            ForEach(availablePools, id: \.self) { pool in
                                Text(pool).tag(pool)
                            }
                        }
                    }

                    TextField("标签 Tags（可选，分号分隔如 linux;prod）", text: $tags)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("备注说明（可选）", text: $descriptionText)

                    Toggle("宿主机开机时自启动 (Start at boot)", isOn: $onBoot)
                }

                // 2. OS
                Section("2. 操作系统 (OS)") {
                    Picker("安装介质", selection: $mediaMode) {
                        Text("使用 ISO 镜像").tag("iso")
                        Text("物理光驱").tag("cdrom")
                        Text("不使用介质").tag("none")
                    }
                    .pickerStyle(.segmented)

                    if mediaMode == "iso" {
                        Picker("ISO 镜像", selection: $selectedIso) {
                            Text("暂不选择 ISO").tag("")
                            ForEach(availableIsos, id: \.self) { iso in
                                Text(shortIsoName(iso)).tag(iso)
                            }
                        }
                    }

                    Picker("客户机系统类型", selection: $osType) {
                        ForEach(osTypes, id: \.0) { code, label in
                            Text(label).tag(code)
                        }
                    }
                    .onChange(of: osType) { newOS in
                        if newOS.hasPrefix("win") {
                            addVirtioDriverDrive = true
                            autoPickVirtioIsoIfEmpty()
                        } else {
                            addVirtioDriverDrive = false
                        }
                        if newOS == "win11" {
                            machine = "q35"
                            bios = "ovmf"
                            addEfiDisk = true
                            preEnrolledKeys = true
                            addTpm = true
                        }
                    }

                    if osType.hasPrefix("win") {
                        Toggle("为 VirtIO 驱动程序添加额外驱动器", isOn: $addVirtioDriverDrive)
                            .onChange(of: addVirtioDriverDrive) { enabled in
                                if enabled { autoPickVirtioIsoIfEmpty() }
                            }
                        if addVirtioDriverDrive {
                            Picker("VirtIO 驱动镜像 (ide0)", selection: $selectedVirtioIso) {
                                Text("暂不挂载镜像（空光驱）").tag("")
                                ForEach(availableIsos, id: \.self) { iso in
                                    Text(shortIsoName(iso)).tag(iso)
                                }
                            }
                        }
                    }

                    if loadingMeta {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("正在加载节点 ISO / 网桥 / 资源池…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // 3. System
                Section {
                    Picker("显卡 (Display)", selection: $vga) {
                        ForEach(vgaOptions, id: \.0) { code, label in
                            Text(label).tag(code)
                        }
                    }

                    Picker("机型 (Machine)", selection: $machine) {
                        Text("默认 (i440fx)").tag("i440fx")
                        Text("q35（PCIe / Win11 推荐）").tag("q35")
                    }

                    Picker("BIOS 固件", selection: $bios) {
                        Text("SeaBIOS（默认）").tag("seabios")
                        Text("OVMF (UEFI)").tag("ovmf")
                    }

                    if bios == "ovmf" {
                        Toggle("添加 EFI 磁盘 (efidisk0)", isOn: $addEfiDisk)
                        if addEfiDisk {
                            storagePickerRow(title: "EFI 存储池", selection: $efiStorage)
                            Toggle("预注册安全启动密钥 (Secure Boot)", isOn: $preEnrolledKeys)
                        }
                    }

                    Toggle("添加 TPM 2.0 (tpmstate0)", isOn: $addTpm)
                    if addTpm {
                        storagePickerRow(title: "TPM 存储池", selection: $tpmStorage)
                    }

                    Picker("SCSI 控制器", selection: $scsiHw) {
                        ForEach(scsiHwOptions, id: \.0) { code, label in
                            Text(label).tag(code)
                        }
                    }

                    Toggle("启用 QEMU Guest Agent", isOn: $qemuAgent)
                } header: {
                    Text("3. 系统 (System)")
                } footer: {
                    Text("选择 Windows 11 系统类型时会自动帮你启用 q35、OVMF (UEFI)、Secure Boot 与 TPM 2.0。")
                }

                // 4. Disks
                Section("4. 磁盘 (Disks)") {
                    Toggle("创建系统磁盘", isOn: $addDisk)
                    if addDisk {
                        Picker("总线 / 设备", selection: $diskBus) {
                            ForEach(diskBusOptions, id: \.0) { code, label in
                                Text(label).tag(code)
                            }
                        }

                        storagePickerRow(title: "磁盘存储池", selection: $diskStorage)

                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("磁盘大小 (GiB)")
                                Spacer()
                                TextField("32", text: $diskSizeText)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 80)
                                Text("GB").foregroundStyle(.secondary)
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(diskPresets, id: \.self) { gb in
                                        Button("\(gb)G") {
                                            diskSizeText = "\(gb)"
                                        }
                                        .buttonStyle(.bordered)
                                        .tint(diskSizeText == "\(gb)" ? .accentColor : .secondary)
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)

                        Picker("缓存模式 (Cache)", selection: $diskCache) {
                            ForEach(cacheOptions, id: \.0) { code, label in
                                Text(label).tag(code)
                            }
                        }

                        Toggle("丢弃 / TRIM (Discard)", isOn: $diskDiscard)
                        if diskBus != "virtio0" {
                            Toggle("SSD 仿真 (SSD emulation)", isOn: $diskSsd)
                        }
                        if diskBus == "scsi0" || diskBus == "virtio0" {
                            Toggle("IO 线程 (IO thread)", isOn: $diskIoThread)
                        }
                        Toggle("包含在备份中 (Backup)", isOn: $diskBackup)
                    }
                }

                // 5. CPU
                Section("5. CPU") {
                    Stepper("插槽数 (Sockets)：\(sockets)", value: $sockets, in: 1...4)
                    Stepper("每插槽核心数 (Cores)：\(cores)", value: $cores, in: 1...64)
                    LabeledContent("总 vCPU 数量", value: "\(sockets * cores) 核")

                    Picker("CPU 类别", selection: $cpuType) {
                        ForEach(cpuTypeOptions, id: \.0) { code, label in
                            Text(label).tag(code)
                        }
                    }

                    Toggle("启用 NUMA", isOn: $numa)
                }

                // 6. Memory
                Section("6. 内存 (Memory)") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("内存大小 (MiB)")
                            Spacer()
                            TextField("2048", text: $memoryText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 90)
                            Text("MB").foregroundStyle(.secondary)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(memoryPresets, id: \.self) { mb in
                                    Button("\(mb / 1024)G") {
                                        memoryText = "\(mb)"
                                        minMemoryText = "\(mb)"
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(memoryText == "\(mb)" ? .accentColor : .secondary)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)

                    Toggle("启用 Ballooning 内存气球设备", isOn: $balloonEnabled)
                    if balloonEnabled {
                        HStack {
                            Text("最小内存 (MiB)")
                            Spacer()
                            TextField("2048", text: $minMemoryText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 90)
                            Text("MB").foregroundStyle(.secondary)
                        }
                    }
                }

                // 7. Network
                Section("7. 网络 (Network)") {
                    Toggle("启用网络设备 (net0)", isOn: $networkEnabled)
                    if networkEnabled {
                        Picker("网桥 (Bridge)", selection: $selectedBridge) {
                            ForEach(availableBridges, id: \.self) { br in
                                Text(br).tag(br)
                            }
                        }

                        Picker("网卡模型", selection: $netModel) {
                            ForEach(netModelOptions, id: \.0) { code, label in
                                Text(label).tag(code)
                            }
                        }

                        HStack {
                            Text("VLAN 标签（可选）")
                            Spacer()
                            TextField("1~4094", text: $vlanTag)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 100)
                        }

                        TextField("自定义 MAC 地址（留空自动生成）", text: $macAddress)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()

                        if netModel == "virtio" {
                            Stepper("多队列 (Multiqueue)：\(netQueues == 0 ? "默认" : "\(netQueues)")", value: $netQueues, in: 0...16)
                        }

                        Toggle("启用防火墙 (Firewall)", isOn: $firewall)
                    }
                }

                // 8. Confirm
                Section("8. 确认与启动") {
                    LabeledContent("规格摘要", value: "\(sockets * cores) vCPU · \(memoryText)MB · \(addDisk ? "\(diskSizeText)GB" : "无盘")")
                    LabeledContent("固件与机型", value: "\(bios.uppercased()) / \(machine)\(addTpm ? " + TPM2" : "")")
                    Toggle("创建完成后自动开机", isOn: $startAfterCreate)
                }

                if let err = errorMessage {
                    Section {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("新建虚拟机 (VM)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await submit() }
                    } label: {
                        if submitting {
                            ProgressView()
                        } else {
                            Text("创建").bold()
                        }
                    }
                    .disabled(submitting || selectedNode.isEmpty)
                }
            }
            .task { await initializeDefaults() }
        }
    }

    @ViewBuilder
    private func storagePickerRow(title: String, selection: Binding<String>) -> some View {
        if diskStoragesForNode.isEmpty {
            TextField("\(title)（如 local-lvm）", text: selection)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } else {
            Picker(title, selection: selection) {
                ForEach(diskStoragesForNode) { st in
                    Text("\(st.storage)（可用 \(Formatters.bytes(max(0, st.total - st.used)))）")
                        .tag(st.storage)
                }
            }
        }
    }

    private func initializeDefaults() async {
        if selectedNode.isEmpty, let first = onlineNodes.first {
            selectedNode = first.node
        }
        async let nextIdTask = try? appState.pveAPI.fetchNextVmid()
        async let poolsTask = appState.pveAPI.fetchPools()
        if let nextId = await nextIdTask, nextId >= 100 {
            vmidText = "\(nextId)"
        }
        availablePools = await poolsTask
        await loadNodeResources()
    }

    private func loadNodeResources() async {
        guard !selectedNode.isEmpty else { return }
        loadingMeta = true
        if let firstDisk = diskStoragesForNode.first {
            if !diskStoragesForNode.contains(where: { $0.storage == diskStorage }) {
                diskStorage = firstDisk.storage
            }
            if efiStorage.isEmpty || !diskStoragesForNode.contains(where: { $0.storage == efiStorage }) {
                efiStorage = firstDisk.storage
            }
            if tpmStorage.isEmpty || !diskStoragesForNode.contains(where: { $0.storage == tpmStorage }) {
                tpmStorage = firstDisk.storage
            }
        }
        let storages = appState.snapshot?.storages ?? []
        async let isosTask = appState.pveAPI.fetchNodeIsos(node: selectedNode, storages: storages)
        async let bridgesTask = appState.pveAPI.fetchNodeBridges(node: selectedNode)
        availableIsos = await isosTask
        availableBridges = await bridgesTask
        if osType.hasPrefix("win") && addVirtioDriverDrive {
            autoPickVirtioIsoIfEmpty()
        }
        if !availableBridges.contains(selectedBridge), let firstBr = availableBridges.first {
            selectedBridge = firstBr
        }
        loadingMeta = false
    }

    private func submit() async {
        guard let vmid = Int(vmidText.trimmingCharacters(in: .whitespaces)), vmid >= 100 else {
            errorMessage = "请输入有效的 VMID（>= 100）"
            return
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "请输入虚拟机名称（仅限字母、数字与连字符）"
            return
        }
        let memMB = Int(memoryText.trimmingCharacters(in: .whitespaces)) ?? 2048
        let minMemMB = Int(minMemoryText.trimmingCharacters(in: .whitespaces)) ?? memMB
        let diskGB = Int(diskSizeText.trimmingCharacters(in: .whitespaces)) ?? 32
        let storage = diskStorage.trimmingCharacters(in: .whitespacesAndNewlines)
        if addDisk && storage.isEmpty {
            errorMessage = "请选择系统盘存储池（或关闭「创建系统磁盘」）"
            return
        }

        let cfg = PveAPIClient.CreateVmConfig(
            node: selectedNode,
            vmid: vmid,
            name: trimmedName,
            pool: selectedPool,
            tags: tags.trimmingCharacters(in: .whitespacesAndNewlines),
            description: descriptionText.trimmingCharacters(in: .whitespacesAndNewlines),
            onBoot: onBoot,
            startAfterCreate: startAfterCreate,
            mediaMode: mediaMode,
            isoVolid: selectedIso,
            osType: osType,
            addVirtioDriverDrive: addVirtioDriverDrive,
            virtioIsoVolid: selectedVirtioIso,
            vga: vga,
            machine: machine,
            bios: bios,
            addEfiDisk: addEfiDisk,
            efiStorage: efiStorage,
            preEnrolledKeys: preEnrolledKeys,
            addTpm: addTpm,
            tpmStorage: tpmStorage,
            scsiHw: scsiHw,
            qemuAgent: qemuAgent,
            addDisk: addDisk,
            diskBus: diskBus,
            diskStorage: storage,
            diskSizeGB: diskGB,
            diskCache: diskCache,
            diskSsd: diskSsd,
            diskDiscard: diskDiscard,
            diskIoThread: diskIoThread,
            diskBackup: diskBackup,
            sockets: sockets,
            cores: cores,
            cpuType: cpuType,
            numa: numa,
            memoryMB: memMB,
            balloonEnabled: balloonEnabled,
            minMemoryMB: minMemMB,
            networkEnabled: networkEnabled,
            bridge: selectedBridge,
            vlanTag: vlanTag,
            netModel: netModel,
            firewall: firewall,
            macAddress: macAddress,
            netQueues: netQueues
        )

        submitting = true
        errorMessage = nil
        do {
            let upid = try await appState.pveAPI.createQemuVm(cfg)
            await appState.refreshCluster()
            let node = selectedNode
            dismiss()
            if !upid.isEmpty {
                onCreated?(node, upid, "创建 VM \(vmid) · \(trimmedName)")
            }
        } catch {
            errorMessage = "创建失败：\(error.localizedDescription)"
        }
        submitting = false
    }

    private func shortIsoName(_ volid: String) -> String {
        volid.components(separatedBy: "/").last ?? volid
    }

    private func autoPickVirtioIsoIfEmpty() {
        guard selectedVirtioIso.isEmpty else { return }
        if let match = availableIsos.first(where: { $0.localizedCaseInsensitiveContains("virtio") }) {
            selectedVirtioIso = match
        }
    }
}
