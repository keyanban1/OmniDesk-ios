import Foundation

/// Full-featured offline in-memory Proxmox VE cluster simulator for Demo Mode & App Store Review.
final class DemoClusterStore: @unchecked Sendable {
    static let shared = DemoClusterStore()

    private let lock = NSLock()
    private var nodes: [PveNode] = []
    private var guests: [PveGuest] = []
    private var storages: [PveStorage] = []
    private var storageContents: [String: [PveStorageContentItem]] = [:] // key: "\(node)/\(storage)"
    private var configs: [Int: [String: Any]] = [:]
    private var snapshots: [Int: [PveSnapshot]] = [:]
    private var tasks: [PveTask] = []
    private var taskLogs: [String: [String]] = [:]

    private init() {
        reset()
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }

        let now = Int(Date().timeIntervalSince1970)
        let gb: Int64 = 1024 * 1024 * 1024

        nodes = [
            PveNode(
                node: "pve-alpha",
                status: "online",
                cpu: 0.27,
                maxCpu: 16,
                mem: 28 * gb,
                maxMem: 64 * gb,
                disk: 24 * gb,
                maxDisk: 100 * gb,
                uptime: 42 * 86400 + 6 * 3600
            ),
            PveNode(
                node: "pve-beta",
                status: "online",
                cpu: 0.19,
                maxCpu: 16,
                mem: 18 * gb,
                maxMem: 64 * gb,
                disk: 19 * gb,
                maxDisk: 100 * gb,
                uptime: 19 * 86400 + 14 * 3600
            )
        ]

        guests = [
            PveGuest(vmid: 100, name: "openwrt-gateway", node: "pve-alpha", type: .qemu, status: "running", cpu: 0.06, cpus: 2, mem: 512 * 1024 * 1024, maxMem: 2 * gb, disk: 0, maxDisk: 8 * gb, uptime: 42 * 86400, netIn: 940 * gb, netOut: 880 * gb),
            PveGuest(vmid: 101, name: "ubuntu-docker-prod", node: "pve-alpha", type: .qemu, status: "running", cpu: 0.24, cpus: 8, mem: 14 * gb, maxMem: 24 * gb, disk: 0, maxDisk: 128 * gb, uptime: 15 * 86400, netIn: 210 * gb, netOut: 160 * gb),
            PveGuest(vmid: 102, name: "jellyfin-media", node: "pve-alpha", type: .lxc, status: "running", cpu: 0.14, cpus: 4, mem: 3 * gb, maxMem: 8 * gb, disk: 18 * gb, maxDisk: 50 * gb, uptime: 12 * 86400, netIn: 65 * gb, netOut: 410 * gb),
            PveGuest(vmid: 105, name: "windows-11-dev", node: "pve-beta", type: .qemu, status: "stopped", cpu: 0.0, cpus: 8, mem: 0, maxMem: 16 * gb, disk: 0, maxDisk: 128 * gb, uptime: 0, netIn: 0, netOut: 0),
            PveGuest(vmid: 108, name: "postgres-db", node: "pve-beta", type: .lxc, status: "running", cpu: 0.11, cpus: 4, mem: 5 * gb, maxMem: 16 * gb, disk: 13 * gb, maxDisk: 40 * gb, uptime: 19 * 86400, netIn: 45 * gb, netOut: 38 * gb),
            PveGuest(vmid: 110, name: "truenas-lab", node: "pve-beta", type: .qemu, status: "running", cpu: 0.16, cpus: 4, mem: 10 * gb, maxMem: 16 * gb, disk: 0, maxDisk: 64 * gb, uptime: 19 * 86400, netIn: 310 * gb, netOut: 520 * gb)
        ]

        storages = [
            PveStorage(storage: "local", node: "pve-alpha", type: "dir", content: "iso,backup,vztmpl", used: 24 * gb, total: 100 * gb, active: true, shared: false),
            PveStorage(storage: "nvme-zfs", node: "pve-alpha", type: "zfspool", content: "images,rootdir", used: 640 * gb, total: 2000 * gb, active: true, shared: false),
            PveStorage(storage: "local-lvm", node: "pve-beta", type: "lvmthin", content: "images,rootdir", used: 320 * gb, total: 1000 * gb, active: true, shared: false),
            PveStorage(storage: "nas-backup", node: "pve-alpha", type: "nfs", content: "backup,iso", used: 1200 * gb, total: 4000 * gb, active: true, shared: true),
            PveStorage(storage: "nas-backup", node: "pve-beta", type: "nfs", content: "backup,iso", used: 1200 * gb, total: 4000 * gb, active: true, shared: true)
        ]

        storageContents = [
            "pve-alpha/local": [
                PveStorageContentItem(volid: "local:iso/ubuntu-24.04.1-live-server-amd64.iso", storage: "local", content: "iso", size: Int64(2.6 * Double(gb)), format: "iso", vmid: nil, ctime: now - 86400 * 14, notes: "Ubuntu 24.04 LTS Server", isProtected: false),
                PveStorageContentItem(volid: "local:iso/virtio-win-0.1.266.iso", storage: "local", content: "iso", size: 708 * 1024 * 1024, format: "iso", vmid: nil, ctime: now - 86400 * 10, notes: "Windows VirtIO Drivers", isProtected: false),
                PveStorageContentItem(volid: "local:iso/Win11_24H2_x64.iso", storage: "local", content: "iso", size: Int64(5.4 * Double(gb)), format: "iso", vmid: nil, ctime: now - 86400 * 8, notes: "Windows 11 24H2", isProtected: false),
                PveStorageContentItem(volid: "local:vztmpl/debian-12-standard_12.7-1_amd64.tar.zst", storage: "local", content: "vztmpl", size: 126 * 1024 * 1024, format: "tzst", vmid: nil, ctime: now - 86400 * 20, notes: "Debian 12 CT Template", isProtected: false),
                PveStorageContentItem(volid: "local:backup/vzdump-qemu-100-2026_12_10-03_00_01.vma.zst", storage: "local", content: "backup", size: 920 * 1024 * 1024, format: "vma.zst", vmid: 100, ctime: now - 86400, notes: "每日定时备份", isProtected: true)
            ],
            "pve-alpha/nvme-zfs": [
                PveStorageContentItem(volid: "nvme-zfs:vm-100-disk-0", storage: "nvme-zfs", content: "images", size: 8 * gb, format: "raw", vmid: 100, ctime: now - 86400 * 40, notes: "", isProtected: false),
                PveStorageContentItem(volid: "nvme-zfs:vm-101-disk-0", storage: "nvme-zfs", content: "images", size: 128 * gb, format: "raw", vmid: 101, ctime: now - 86400 * 30, notes: "", isProtected: false),
                PveStorageContentItem(volid: "nvme-zfs:subvol-102-disk-0", storage: "nvme-zfs", content: "rootdir", size: 50 * gb, format: "subvol", vmid: 102, ctime: now - 86400 * 25, notes: "", isProtected: false)
            ],
            "pve-beta/local-lvm": [
                PveStorageContentItem(volid: "local-lvm:vm-105-disk-0", storage: "local-lvm", content: "images", size: 128 * gb, format: "raw", vmid: 105, ctime: now - 86400 * 20, notes: "", isProtected: false),
                PveStorageContentItem(volid: "local-lvm:subvol-108-disk-0", storage: "local-lvm", content: "rootdir", size: 40 * gb, format: "subvol", vmid: 108, ctime: now - 86400 * 18, notes: "", isProtected: false),
                PveStorageContentItem(volid: "local-lvm:vm-110-disk-0", storage: "local-lvm", content: "images", size: 64 * gb, format: "raw", vmid: 110, ctime: now - 86400 * 18, notes: "", isProtected: false)
            ],
            "pve-alpha/nas-backup": [
                PveStorageContentItem(volid: "nas-backup:backup/vzdump-qemu-101-2026_12_11-02_00_00.vma.zst", storage: "nas-backup", content: "backup", size: Int64(18.2 * Double(gb)), format: "vma.zst", vmid: 101, ctime: now - 43200, notes: "生产 Docker 每日快照备份", isProtected: false),
                PveStorageContentItem(volid: "nas-backup:backup/vzdump-lxc-102-2026_12_10-02_30_00.tar.zst", storage: "nas-backup", content: "backup", size: Int64(4.8 * Double(gb)), format: "tar.zst", vmid: 102, ctime: now - 86400, notes: "Jellyfin 媒体服务备份", isProtected: false)
            ],
            "pve-beta/nas-backup": [
                PveStorageContentItem(volid: "nas-backup:backup/vzdump-qemu-105-2026_12_09-04_00_00.vma.zst", storage: "nas-backup", content: "backup", size: Int64(24.5 * Double(gb)), format: "vma.zst", vmid: 105, ctime: now - 86400 * 2, notes: "Win11 初始纯净镜像备份", isProtected: true)
            ]
        ]

        configs = [
            100: [
                "name": "openwrt-gateway", "ostype": "l26", "sockets": 1, "cores": 2, "cpu": "host",
                "memory": 2048, "balloon": 1024, "vga": "std", "bios": "seabios", "machine": "i440fx",
                "scsihw": "virtio-scsi-single", "onboot": 1, "boot": "order=scsi0;net0", "tablet": 1,
                "agent": "enabled=1", "tags": "network;gateway",
                "scsi0": "nvme-zfs:vm-100-disk-0,discard=on,iothread=1,size=8G",
                "net0": "virtio=BC:24:11:AA:10:01,bridge=vmbr0,firewall=1",
                "net1": "virtio=BC:24:11:AA:10:02,bridge=vmbr1"
            ],
            101: [
                "name": "ubuntu-docker-prod", "ostype": "l26", "sockets": 1, "cores": 8, "cpu": "host",
                "memory": 24576, "balloon": 8192, "vga": "virtio", "bios": "ovmf", "machine": "q35",
                "scsihw": "virtio-scsi-single", "onboot": 1, "boot": "order=scsi0;ide2;net0", "tablet": 1,
                "agent": "enabled=1,fstrim_cloned_disks=1", "tags": "linux;docker;prod",
                "efidisk0": "nvme-zfs:vm-101-disk-efi,efitype=4m,size=1M",
                "scsi0": "nvme-zfs:vm-101-disk-0,discard=on,iothread=1,ssd=1,size=128G",
                "ide2": "local:iso/ubuntu-24.04.1-live-server-amd64.iso,media=cdrom",
                "net0": "virtio=BC:24:11:BB:10:10,bridge=vmbr0,firewall=1"
            ],
            105: [
                "name": "windows-11-dev", "ostype": "win11", "sockets": 1, "cores": 8, "cpu": "host",
                "memory": 16384, "balloon": 0, "vga": "std", "bios": "ovmf", "machine": "q35",
                "scsihw": "virtio-scsi-single", "onboot": 0, "boot": "order=scsi0;ide2;ide0", "tablet": 1,
                "localtime": 1, "agent": "enabled=1", "tags": "windows;dev",
                "efidisk0": "local-lvm:vm-105-disk-efi,efitype=4m,pre-enrolled-keys=1,size=4M",
                "tpmstate0": "local-lvm:vm-105-disk-tpm,size=4M,version=v2.0",
                "scsi0": "local-lvm:vm-105-disk-0,discard=on,iothread=1,ssd=1,size=128G",
                "ide2": "local:iso/Win11_24H2_x64.iso,media=cdrom",
                "ide0": "local:iso/virtio-win-0.1.266.iso,media=cdrom",
                "net0": "virtio=BC:24:11:CC:10:50,bridge=vmbr0,firewall=1"
            ],
            110: [
                "name": "truenas-lab", "ostype": "l26", "sockets": 1, "cores": 4, "cpu": "host",
                "memory": 16384, "balloon": 0, "vga": "std", "bios": "ovmf", "machine": "q35",
                "scsihw": "virtio-scsi-single", "onboot": 1, "boot": "order=scsi0", "tablet": 1,
                "scsi0": "local-lvm:vm-110-disk-0,discard=on,size=64G",
                "hostpci0": "0000:03:00.0,pcie=1",
                "net0": "virtio=BC:24:11:DD:11:00,bridge=vmbr0"
            ]
        ]

        snapshots = [
            101: [
                PveSnapshot(name: "before_docker_upgrade", description: "升级 Docker Engine 27.4 前的稳定快照", snaptime: now - 86400 * 3, parent: "", hasVmState: true),
                PveSnapshot(name: "clean_ubuntu_2404", description: "初始系统安装完成", snaptime: now - 86400 * 14, parent: "", hasVmState: false)
            ],
            105: [
                PveSnapshot(name: "win11_fresh_install", description: "已装好 VirtIO 驱动与常用工具", snaptime: now - 86400 * 5, parent: "", hasVmState: false)
            ]
        ]

        tasks = [
            PveTask(upid: "UPID:pve-alpha:00001001:00000001:DEMO01:vzdump:101:root@pam:", node: "pve-alpha", type: "vzdump", targetId: "101", user: "root@pam", status: "OK", startTime: now - 3600 * 6),
            PveTask(upid: "UPID:pve-alpha:00001002:00000002:DEMO02:qmstart:100:root@pam:", node: "pve-alpha", type: "qmstart", targetId: "100", user: "root@pam", status: "OK", startTime: now - 86400),
            PveTask(upid: "UPID:pve-beta:00001003:00000003:DEMO03:qmsnapshot:105:root@pam:", node: "pve-beta", type: "qmsnapshot", targetId: "105", user: "root@pam", status: "OK", startTime: now - 86400 * 2)
        ]

        taskLogs = [
            "UPID:pve-alpha:00001001:00000001:DEMO01:vzdump:101:root@pam:": [
                "INFO: starting new backup job: vzdump 101 --storage nas-backup --mode snapshot --compress zstd",
                "INFO: Starting Backup of VM 101 (qemu)",
                "INFO: creating Proxmox VE snapshot 'vzdump'",
                "INFO: transferred 18.2 GiB in 42 seconds (443.8 MiB/s)",
                "INFO: Finished Backup of VM 101 (00:00:44)",
                "TASK OK"
            ]
        ]
    }

    func snapshot() -> PveClusterSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return PveClusterSnapshot(
            nodes: nodes,
            guests: guests,
            storages: storages,
            tasks: tasks,
            fetchedAt: Date()
        )
    }

    func nodeStatus(_ node: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let n = nodes.first(where: { $0.node == node })
        let defaultUsed: Int64 = 24 * 1024 * 1024 * 1024
        let defaultTotal: Int64 = 100 * 1024 * 1024 * 1024
        let usedDisk: Int64 = n?.disk ?? defaultUsed
        let totalDisk: Int64 = n?.maxDisk ?? defaultTotal
        let cpuInfo: [String: Any] = ["model": "AMD Ryzen 9 7950X 16-Core Processor"]
        let rootfs: [String: Any] = [
            "used": usedDisk,
            "total": totalDisk
        ]
        return [
            "pveversion": "pve-manager/8.3.2/3e76eec21c4a14a7 (Demo Mode)",
            "kversion": "Linux 6.8.12-5-pve #1 SMP PREEMPT_DYNAMIC",
            "cpuinfo": cpuInfo,
            "rootfs": rootfs
        ]
    }

    func rrdSeries(seed: Int, timeframe: String) -> [PveRrdPoint] {
        let now = Int(Date().timeIntervalSince1970)
        let step: Int
        switch timeframe {
        case "day": step = 1800
        case "week": step = 10800
        case "month": step = 43200
        default: step = 90
        }
        let count = 40
        return (0..<count).map { i in
            let t = now - (count - 1 - i) * step
            let phase = Double(i) * 0.35 + Double(seed % 7)
            let cpu = max(4, min(88, 22 + sin(phase) * 14 + cos(phase * 0.5) * 6))
            let load = max(0.15, (cpu / 100.0) * 4.2 + sin(phase * 0.7) * 0.35)
            let mem = max(18, min(86, 48 + sin(phase * 0.25) * 7))
            let netIn = max(12000, (1.2 + sin(phase) * 0.8) * 1024 * 1024)
            let netOut = max(8000, (0.85 + cos(phase * 0.8) * 0.55) * 1024 * 1024)
            let diskRead = max(4096, (2.4 + sin(phase * 1.1) * 1.8) * 1024 * 1024)
            let diskWrite = max(4096, (1.1 + cos(phase * 0.9) * 0.9) * 1024 * 1024)
            return PveRrdPoint(
                time: t,
                cpuPercent: cpu,
                loadAvg: load,
                memPercent: mem,
                netIn: netIn,
                netOut: netOut,
                diskRead: diskRead,
                diskWrite: diskWrite
            )
        }
    }

    func guestPowerAction(node: String, vmid: Int, action: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let idx = guests.firstIndex(where: { $0.vmid == vmid }) {
            let g = guests[idx]
            let newStatus: String
            let newCpu: Double
            let newMem: Int64
            let newUptime: Int
            switch action {
            case "start", "resume", "reboot":
                newStatus = "running"
                newCpu = 0.12
                newMem = g.maxMem / 3
                newUptime = action == "reboot" ? 5 : max(60, g.uptime)
            case "suspend":
                newStatus = "paused"
                newCpu = 0
                newMem = g.mem
                newUptime = g.uptime
            default:
                newStatus = "stopped"
                newCpu = 0
                newMem = 0
                newUptime = 0
            }
            guests[idx] = PveGuest(
                vmid: g.vmid, name: g.name, node: g.node, type: g.type, status: newStatus,
                cpu: newCpu, cpus: g.cpus, mem: newMem, maxMem: g.maxMem,
                disk: g.disk, maxDisk: g.maxDisk, uptime: newUptime,
                netIn: g.netIn, netOut: g.netOut
            )
        }
        return appendDemoTask(node: node, type: "qm\(action)", targetId: "\(vmid)", lines: [
            "DEMO: Executing \(action) on VMID \(vmid) (\(node))...",
            "DEMO: State transitioned successfully.",
            "TASK OK"
        ])
    }

    func nextVmid() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return (guests.map(\.vmid).max() ?? 100) + 1
    }

    func nodeIsos(node: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return storageContents.values.flatMap { $0 }.filter { $0.content == "iso" }.map(\.volid).sorted()
    }

    func createVm(_ cfg: PveAPIClient.CreateVmConfig) -> String {
        lock.lock()
        defer { lock.unlock() }
        let gb: Int64 = 1024 * 1024 * 1024
        let newGuest = PveGuest(
            vmid: cfg.vmid,
            name: cfg.name,
            node: cfg.node,
            type: .qemu,
            status: cfg.startAfterCreate ? "running" : "stopped",
            cpu: cfg.startAfterCreate ? 0.08 : 0,
            cpus: cfg.sockets * cfg.cores,
            mem: cfg.startAfterCreate ? Int64(cfg.memoryMB) * 1024 * 1024 / 2 : 0,
            maxMem: Int64(cfg.memoryMB) * 1024 * 1024,
            disk: 0,
            maxDisk: Int64(cfg.diskSizeGB) * gb,
            uptime: cfg.startAfterCreate ? 3 : 0,
            netIn: 0,
            netOut: 0
        )
        guests.append(newGuest)
        guests.sort { $0.vmid < $1.vmid }

        var dict: [String: Any] = [
            "name": cfg.name, "ostype": cfg.osType, "sockets": cfg.sockets, "cores": cfg.cores,
            "cpu": cfg.cpuType, "memory": cfg.memoryMB, "vga": cfg.vga, "bios": cfg.bios,
            "machine": cfg.machine, "scsihw": cfg.scsiHw, "onboot": cfg.onBoot ? 1 : 0,
            "boot": "order=\(cfg.diskBus);ide2;net0", "tablet": 1, "agent": cfg.qemuAgent ? "enabled=1" : "0"
        ]
        if cfg.addDisk && !cfg.diskStorage.isEmpty {
            dict[cfg.diskBus] = "\(cfg.diskStorage):vm-\(cfg.vmid)-disk-0,size=\(cfg.diskSizeGB)G"
        }
        if cfg.mediaMode == "iso" && !cfg.isoVolid.isEmpty {
            dict["ide2"] = "\(cfg.isoVolid),media=cdrom"
        }
        if cfg.osType.hasPrefix("win") && cfg.addVirtioDriverDrive {
            dict["ide0"] = cfg.virtioIsoVolid.isEmpty ? "none,media=cdrom" : "\(cfg.virtioIsoVolid),media=cdrom"
        }
        if cfg.networkEnabled {
            dict["net0"] = "\(cfg.netModel)=BC:24:11:DE:MO:\(cfg.vmid % 99),bridge=\(cfg.bridge)"
        }
        configs[cfg.vmid] = dict

        return appendDemoTask(node: cfg.node, type: "qmcreate", targetId: "\(cfg.vmid)", lines: [
            "DEMO: Creating VM \(cfg.vmid) (\(cfg.name)) on \(cfg.node)",
            "DEMO: Allocated \(cfg.sockets * cfg.cores) vCPU, \(cfg.memoryMB) MB RAM, \(cfg.diskSizeGB) GB disk",
            "TASK OK"
        ])
    }

    func deleteGuest(node: String, vmid: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        guests.removeAll { $0.vmid == vmid }
        configs.removeValue(forKey: vmid)
        snapshots.removeValue(forKey: vmid)
        return appendDemoTask(node: node, type: "qmdestroy", targetId: "\(vmid)", lines: [
            "DEMO: Destroyed VM \(vmid) and unreferenced disks.",
            "TASK OK"
        ])
    }

    func guestConfig(vmid: Int) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        if let existing = configs[vmid] { return existing }
        let g = guests.first(where: { $0.vmid == vmid })
        let defaultMemBytes: Int64 = 2 * 1024 * 1024 * 1024
        let maxMemBytes: Int64 = g?.maxMem ?? defaultMemBytes
        let memMB = Int(maxMemBytes / (1024 * 1024))
        let hostname = g?.name ?? "ct-\(vmid)"
        let cores = g?.cpus ?? 2
        return [
            "hostname": hostname,
            "cores": cores,
            "memory": memMB,
            "rootfs": "nvme-zfs:subvol-\(vmid)-disk-0,size=40G",
            "net0": "name=eth0,bridge=vmbr0,ip=dhcp"
        ]
    }

    func updateGuestConfig(vmid: Int, params: [String: String]) {
        lock.lock()
        defer { lock.unlock() }
        var current = configs[vmid] ?? [:]
        for (k, v) in params {
            current[k] = v
        }
        configs[vmid] = current
    }

    func deleteHardware(vmid: Int, keys: [String]) {
        lock.lock()
        defer { lock.unlock() }
        var current = configs[vmid] ?? [:]
        for key in keys {
            if let oldVal = current[key] as? String,
               (key.hasPrefix("scsi") || key.hasPrefix("virtio") || key.hasPrefix("sata")) && !oldVal.contains("media=cdrom") {
                current.removeValue(forKey: key)
                let unusedKey = "unused\(current.keys.filter { $0.hasPrefix("unused") }.count)"
                current[unusedKey] = oldVal.split(separator: ",").first.map(String.init) ?? oldVal
            } else {
                current.removeValue(forKey: key)
            }
        }
        configs[vmid] = current
    }

    func resizeDisk(vmid: Int, diskKey: String, addGB: Int) {
        lock.lock()
        defer { lock.unlock() }
        var current = configs[vmid] ?? [:]
        if let val = current[diskKey] as? String {
            current[diskKey] = "\(val) (+\(addGB)G)"
            configs[vmid] = current
        }
    }

    func fetchSnapshots(vmid: Int) -> [PveSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return snapshots[vmid] ?? []
    }

    func createSnapshot(node: String, vmid: Int, name: String, desc: String, ram: Bool) -> String {
        lock.lock()
        defer { lock.unlock() }
        let snap = PveSnapshot(name: name, description: desc, snaptime: Int(Date().timeIntervalSince1970), parent: "", hasVmState: ram)
        snapshots[vmid, default: []].insert(snap, at: 0)
        return appendDemoTask(node: node, type: "qmsnapshot", targetId: "\(vmid)", lines: [
            "DEMO: Creating snapshot '\(name)' for VM \(vmid)...",
            "TASK OK"
        ])
    }

    func rollbackSnapshot(node: String, vmid: Int, name: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        return appendDemoTask(node: node, type: "qmrollback", targetId: "\(vmid)", lines: [
            "DEMO: Rolling back VM \(vmid) to snapshot '\(name)'...",
            "TASK OK"
        ])
    }

    func deleteSnapshot(node: String, vmid: Int, name: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        snapshots[vmid]?.removeAll { $0.name == name }
        return appendDemoTask(node: node, type: "qmdelsnapshot", targetId: "\(vmid)", lines: [
            "DEMO: Deleted snapshot '\(name)' on VM \(vmid).",
            "TASK OK"
        ])
    }

    func fetchStorageContent(node: String, storage: String) -> [PveStorageContentItem] {
        lock.lock()
        defer { lock.unlock() }
        return storageContents["\(node)/\(storage)"] ?? []
    }

    func fetchBackups(node: String, vmid: Int) -> [PveBackupItem] {
        lock.lock()
        defer { lock.unlock() }
        return storageContents.values.flatMap { $0 }
            .filter { $0.content == "backup" && $0.vmid == vmid }
            .map {
                PveBackupItem(
                    volid: $0.volid, storage: $0.storage, size: $0.size, ctime: $0.ctime,
                    format: $0.format, notes: $0.notes, isProtected: $0.isProtected
                )
            }
            .sorted { $0.ctime > $1.ctime }
    }

    func createBackup(node: String, vmid: Int, storage: String, compress: String, notes: String, isProtected: Bool) -> String {
        lock.lock()
        defer { lock.unlock() }
        let now = Int(Date().timeIntervalSince1970)
        let ext = compress == "0" ? "vma" : "vma.\(compress)"
        let volid = "\(storage):backup/vzdump-qemu-\(vmid)-\(now).\(ext)"
        let item = PveStorageContentItem(
            volid: volid, storage: storage, content: "backup",
            size: Int64(4.2 * 1024 * 1024 * 1024), format: ext,
            vmid: vmid, ctime: now, notes: notes.isEmpty ? "NodePilot Demo 备份" : notes,
            isProtected: isProtected
        )
        storageContents["\(node)/\(storage)", default: []].insert(item, at: 0)
        return appendDemoTask(node: node, type: "vzdump", targetId: "\(vmid)", lines: [
            "DEMO: Starting VZDump backup of VM \(vmid) to \(storage) (\(compress))",
            "DEMO: Saved \(volid)",
            "TASK OK"
        ])
    }

    func deleteVolume(node: String, storage: String, volid: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        storageContents["\(node)/\(storage)"]?.removeAll { $0.volid == volid }
        return appendDemoTask(node: node, type: "imgdel", targetId: storage, lines: [
            "DEMO: Removed \(volid) from \(storage).",
            "TASK OK"
        ])
    }

    func taskStatus(upid: String) -> [String: Any] {
        ["status": "stopped", "exitstatus": "OK"]
    }

    func taskLog(upid: String, start: Int) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let lines = taskLogs[upid] ?? ["DEMO: Operation completed.", "TASK OK"]
        guard start < lines.count else { return [] }
        return Array(lines[start...])
    }

    private func appendDemoTask(node: String, type: String, targetId: String, lines: [String]) -> String {
        let now = Int(Date().timeIntervalSince1970)
        let upid = "UPID:\(node):DEMO:\(now):\(type):\(targetId):demo@pve:"
        tasks.insert(PveTask(upid: upid, node: node, type: type, targetId: targetId, user: "demo@pve", status: "OK", startTime: now), at: 0)
        taskLogs[upid] = lines
        return upid
    }
}
