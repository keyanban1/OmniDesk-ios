import Foundation

struct PveAPIError: LocalizedError {
    let statusCode: Int?
    let message: String

    var errorDescription: String? {
        if let code = statusCode {
            return "PVE HTTP \(code): \(message)"
        }
        return message
    }
}

final class PveAPIClient {
    private let bridge: BridgeClient
    private let session: URLSession
    var demoMode: Bool = false

    init(bridge: BridgeClient) {
        self.bridge = bridge
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 40
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Auth

    func createTicket(
        username: String,
        password: String,
        tfaChallenge: String? = nil,
        totpCode: String? = nil
    ) async throws -> PveTicketResult {
        var form: [String: String] = [
            "username": username,
            "password": (tfaChallenge != nil && totpCode != nil) ? "totp:\(totpCode!)" : password
        ]
        if let tfaChallenge, !tfaChallenge.isEmpty {
            form["tfa-challenge"] = tfaChallenge
        }
        let dict = try await postFormDict("/access/ticket", form: form)
        let ticket = dict["ticket"] as? String ?? ""
        let csrf = dict["CSRFPreventionToken"] as? String ?? ""
        let user = dict["username"] as? String ?? username
        let needTfa = (dict["NeedTFA"] as? Int == 1) ||
                      (dict["NeedTFA"] as? Bool == true) ||
                      ticket.hasPrefix("PVE:!tfa!")
        return PveTicketResult(ticket: ticket, csrfToken: csrf, username: user, needTfa: needTfa)
    }

    // MARK: - Cluster & Nodes

    func fetchNodes() async throws -> [PveNode] {
        let arr = try await getArray("/nodes")
        return arr.map { d in
            PveNode(
                node: d["node"] as? String ?? "",
                status: d["status"] as? String ?? "unknown",
                cpu: Self.asDouble(d["cpu"]),
                maxCpu: Self.asInt(d["maxcpu"]),
                mem: Self.asInt64(d["mem"]),
                maxMem: Self.asInt64(d["maxmem"]),
                disk: Self.asInt64(d["disk"]),
                maxDisk: Self.asInt64(d["maxdisk"]),
                uptime: Self.asInt(d["uptime"])
            )
        }
    }

    func fetchNodeStatus(_ node: String) async throws -> [String: Any] {
        if demoMode { return DemoClusterStore.shared.nodeStatus(node) }
        return try await getDict("/nodes/\(node)/status")
    }

    func nodePowerAction(_ node: String, command: String) async throws {
        if demoMode { return }
        AppLogger.shared.warn("pve", "Executing node power action \(command) on \(node)")
        _ = try await postFormRaw("/nodes/\(node)/status", form: ["command": command])
    }

    func fetchNodeRrd(_ node: String, timeframe: String) async throws -> [PveRrdPoint] {
        if demoMode { return DemoClusterStore.shared.rrdSeries(seed: abs(node.hashValue), timeframe: timeframe) }
        let arr = try await getArray("/nodes/\(node)/rrddata?timeframe=\(timeframe)")
        return parseRrd(arr)
    }

    // MARK: - Guests (QEMU & LXC)

    func fetchClusterGuests() async throws -> [PveGuest] {
        let arr = try await getArray("/cluster/resources?type=vm")
        return arr.map { d in
            let vmid = Self.asInt(d["vmid"])
            let rawName = (d["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let typeStr = d["type"] as? String ?? "qemu"
            return PveGuest(
                vmid: vmid,
                name: rawName.isEmpty ? "VM \(vmid)" : rawName,
                node: d["node"] as? String ?? "",
                type: typeStr == "lxc" ? .lxc : .qemu,
                status: d["status"] as? String ?? "stopped",
                cpu: Self.asDouble(d["cpu"]),
                cpus: max(1, Self.asInt(d["maxcpu"] ?? d["cpus"])),
                mem: Self.asInt64(d["mem"]),
                maxMem: Self.asInt64(d["maxmem"]),
                disk: Self.asInt64(d["disk"]),
                maxDisk: Self.asInt64(d["maxdisk"]),
                uptime: Self.asInt(d["uptime"]),
                netIn: Self.asInt64(d["netin"]),
                netOut: Self.asInt64(d["netout"])
            )
        }.sorted { $0.vmid < $1.vmid }
    }

    func fetchGuestRrd(node: String, type: PveGuestType, vmid: Int, timeframe: String) async throws -> [PveRrdPoint] {
        if demoMode { return DemoClusterStore.shared.rrdSeries(seed: vmid, timeframe: timeframe) }
        let arr = try await getArray("/nodes/\(node)/\(type.rawValue)/\(vmid)/rrddata?timeframe=\(timeframe)")
        return parseRrd(arr)
    }

    func fetchGuestCurrentStatus(node: String, type: PveGuestType, vmid: Int) async throws -> PveGuestLiveStatus {
        if demoMode {
            let g = DemoClusterStore.shared.snapshot().guests.first(where: { $0.vmid == vmid })
            let nowSec = Int64(Date().timeIntervalSince1970)
            let baseIn = (g?.netIn ?? 1_000_000_000) + (nowSec % 3600) * 185_000
            let baseOut = (g?.netOut ?? 500_000_000) + (nowSec % 3600) * 92_000
            return PveGuestLiveStatus(
                status: g?.status ?? "running",
                cpu: g?.cpu ?? 0.12,
                mem: g?.mem ?? 0,
                maxMem: g?.maxMem ?? 0,
                netIn: baseIn,
                netOut: baseOut,
                uptime: g?.uptime ?? 0
            )
        }
        let d = try await getDict("/nodes/\(node)/\(type.rawValue)/\(vmid)/status/current")
        return PveGuestLiveStatus(
            status: d["status"] as? String ?? "unknown",
            cpu: Self.asDouble(d["cpu"]),
            mem: Self.asInt64(d["mem"]),
            maxMem: Self.asInt64(d["maxmem"]),
            netIn: Self.asInt64(d["netin"]),
            netOut: Self.asInt64(d["netout"]),
            uptime: Self.asInt(d["uptime"])
        )
    }

    func guestPowerAction(node: String, type: PveGuestType, vmid: Int, action: String) async throws -> String {
        if demoMode { return DemoClusterStore.shared.guestPowerAction(node: node, vmid: vmid, action: action) }
        AppLogger.shared.info("pve", "Guest \(type.rawValue)/\(vmid) on \(node) action=\(action)")
        let raw = try await postFormRaw("/nodes/\(node)/\(type.rawValue)/\(vmid)/status/\(action)", form: [:])
        return raw as? String ?? ""
    }

    // MARK: - Create & Delete VM

    func fetchNextVmid() async throws -> Int {
        if demoMode { return DemoClusterStore.shared.nextVmid() }
        let raw = try await perform(method: "GET", path: "/cluster/nextid", form: nil)
        return Self.asInt(raw)
    }

    func fetchNodeIsos(node: String, storages: [PveStorage]) async -> [String] {
        if demoMode { return DemoClusterStore.shared.nodeIsos(node: node) }
        let isoStorages = storages.filter { $0.node == node && $0.active && $0.content.contains("iso") }
        return await withTaskGroup(of: [String].self) { group in
            for st in isoStorages {
                group.addTask { [self] in
                    guard let arr = try? await getArray("/nodes/\(node)/storage/\(st.storage)/content?content=iso") else {
                        return []
                    }
                    return arr.compactMap { item -> String? in
                        guard let volid = item["volid"] as? String, !volid.isEmpty else { return nil }
                        return volid
                    }
                }
            }
            var results: [String] = []
            for await batch in group {
                results.append(contentsOf: batch)
            }
            return results.sorted()
        }
    }

    func fetchNodeBridges(node: String) async -> [String] {
        if demoMode { return ["vmbr0", "vmbr1"] }
        guard let arr = try? await getArray("/nodes/\(node)/network?type=bridge") else {
            return ["vmbr0"]
        }
        let bridges = arr.compactMap { $0["iface"] as? String }.filter { !$0.isEmpty }.sorted()
        return bridges.isEmpty ? ["vmbr0"] : bridges
    }

    func fetchPools() async -> [String] {
        if demoMode { return ["production", "homelab"] }
        guard let arr = try? await getArray("/pools") else { return [] }
        return arr.compactMap { $0["poolid"] as? String }.filter { !$0.isEmpty }.sorted()
    }

    struct CreateVmConfig {
        var node: String
        var vmid: Int
        var name: String
        var pool: String = ""
        var tags: String = ""
        var description: String = ""
        var onBoot: Bool = false
        var startAfterCreate: Bool = false

        // OS
        var mediaMode: String = "iso" // iso | cdrom | none
        var isoVolid: String = ""
        var osType: String = "l26"
        var addVirtioDriverDrive: Bool = false
        var virtioIsoVolid: String = ""

        // System
        var vga: String = "std"
        var machine: String = "i440fx" // i440fx | q35
        var bios: String = "seabios"   // seabios | ovmf
        var addEfiDisk: Bool = true
        var efiStorage: String = ""
        var preEnrolledKeys: Bool = true
        var addTpm: Bool = false
        var tpmStorage: String = ""
        var scsiHw: String = "virtio-scsi-single"
        var qemuAgent: Bool = true

        // Disk
        var addDisk: Bool = true
        var diskBus: String = "scsi0"  // scsi0 | virtio0 | sata0 | ide0
        var diskStorage: String = ""
        var diskSizeGB: Int = 32
        var diskCache: String = "none" // none | writeback | writethrough | directsync | unsafe
        var diskSsd: Bool = false
        var diskDiscard: Bool = true
        var diskIoThread: Bool = true
        var diskBackup: Bool = true

        // CPU
        var sockets: Int = 1
        var cores: Int = 2
        var cpuType: String = "x86-64-v2-AES"
        var numa: Bool = false

        // Memory
        var memoryMB: Int = 2048
        var balloonEnabled: Bool = true
        var minMemoryMB: Int = 2048

        // Network
        var networkEnabled: Bool = true
        var bridge: String = "vmbr0"
        var vlanTag: String = ""
        var netModel: String = "virtio" // virtio | e1000 | rtl8139 | vmxnet3
        var firewall: Bool = true
        var macAddress: String = ""
        var netQueues: Int = 0
    }

    func createQemuVm(_ cfg: CreateVmConfig) async throws -> String {
        if demoMode { return DemoClusterStore.shared.createVm(cfg) }
        var form: [String: String] = [
            "vmid": "\(cfg.vmid)",
            "name": cfg.name,
            "ostype": cfg.osType,
            "sockets": "\(max(1, cfg.sockets))",
            "cores": "\(max(1, cfg.cores))",
            "cpu": cfg.cpuType,
            "memory": "\(max(256, cfg.memoryMB))",
            "scsihw": cfg.scsiHw,
            "bios": cfg.bios,
            "onboot": cfg.onBoot ? "1" : "0"
        ]

        if !cfg.pool.isEmpty { form["pool"] = cfg.pool }
        if !cfg.tags.isEmpty { form["tags"] = cfg.tags }
        if !cfg.description.isEmpty { form["description"] = cfg.description }
        if cfg.vga != "std" { form["vga"] = cfg.vga }
        if cfg.machine == "q35" { form["machine"] = "q35" }
        if cfg.qemuAgent { form["agent"] = "enabled=1" }
        if cfg.numa { form["numa"] = "1" }
        if cfg.startAfterCreate { form["start"] = "1" }

        // Ballooning
        if !cfg.balloonEnabled {
            form["balloon"] = "0"
        } else if cfg.minMemoryMB > 0 && cfg.minMemoryMB < cfg.memoryMB {
            form["balloon"] = "\(cfg.minMemoryMB)"
        }

        // OS Media
        switch cfg.mediaMode {
        case "iso" where !cfg.isoVolid.isEmpty:
            form["ide2"] = "\(cfg.isoVolid),media=cdrom"
        case "cdrom":
            form["ide2"] = "cdrom,media=cdrom"
        default:
            form["ide2"] = "none,media=cdrom"
        }

        // Additional VirtIO Driver CD/DVD Drive for Windows guests
        if cfg.osType.hasPrefix("win") && cfg.addVirtioDriverDrive {
            let virtioSlot = (cfg.addDisk && cfg.diskBus == "ide0") ? "ide1" : "ide0"
            if !cfg.virtioIsoVolid.isEmpty {
                form[virtioSlot] = "\(cfg.virtioIsoVolid),media=cdrom"
            } else {
                form[virtioSlot] = "none,media=cdrom"
            }
        }

        // UEFI EFI Disk
        if cfg.bios == "ovmf" && cfg.addEfiDisk {
            let st = cfg.efiStorage.isEmpty ? cfg.diskStorage : cfg.efiStorage
            if !st.isEmpty {
                form["efidisk0"] = "\(st):1,efitype=4m,pre-enrolled-keys=\(cfg.preEnrolledKeys ? 1 : 0)"
            }
        }

        // TPM 2.0
        if cfg.addTpm {
            let st = cfg.tpmStorage.isEmpty ? cfg.diskStorage : cfg.tpmStorage
            if !st.isEmpty {
                form["tpmstate0"] = "\(st):1,version=v2.0"
            }
        }

        // Primary Disk
        if cfg.addDisk && !cfg.diskStorage.isEmpty {
            var parts = ["\(cfg.diskStorage):\(max(1, cfg.diskSizeGB))"]
            if cfg.diskCache != "none" { parts.append("cache=\(cfg.diskCache)") }
            if cfg.diskSsd && cfg.diskBus != "virtio0" { parts.append("ssd=1") }
            if cfg.diskDiscard { parts.append("discard=on") }
            if cfg.diskIoThread && (cfg.diskBus == "scsi0" || cfg.diskBus == "virtio0") {
                parts.append("iothread=1")
            }
            if !cfg.diskBackup { parts.append("backup=0") }
            form[cfg.diskBus] = parts.joined(separator: ",")
        }

        // Network
        if cfg.networkEnabled && !cfg.bridge.isEmpty {
            let mac = cfg.macAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            var netParts = [mac.isEmpty ? cfg.netModel : "\(cfg.netModel)=\(mac)"]
            netParts.append("bridge=\(cfg.bridge)")
            if let vlan = Int(cfg.vlanTag.trimmingCharacters(in: .whitespaces)), vlan >= 1 && vlan <= 4094 {
                netParts.append("tag=\(vlan)")
            }
            if cfg.firewall { netParts.append("firewall=1") }
            if cfg.netQueues > 0 && cfg.netModel == "virtio" {
                netParts.append("queues=\(cfg.netQueues)")
            }
            form["net0"] = netParts.joined(separator: ",")
        }

        AppLogger.shared.info("pve", "Creating QEMU VM \(cfg.vmid) (\(cfg.name)) on \(cfg.node) bios=\(cfg.bios) machine=\(cfg.machine) cpu=\(cfg.sockets)x\(cfg.cores) mem=\(cfg.memoryMB)MB")
        let raw = try await postFormRaw("/nodes/\(cfg.node)/qemu", form: form)
        return raw as? String ?? ""
    }

    func deleteGuest(
        node: String,
        type: PveGuestType,
        vmid: Int,
        purge: Bool,
        destroyUnreferencedDisks: Bool
    ) async throws -> String {
        if demoMode { return DemoClusterStore.shared.deleteGuest(node: node, vmid: vmid) }
        let query = "purge=\(purge ? 1 : 0)&destroy-unreferenced-disks=\(destroyUnreferencedDisks ? 1 : 0)"
        AppLogger.shared.warn("pve", "Deleting \(type.rawValue)/\(vmid) on \(node) (\(query))")
        let raw = try await perform(
            method: "DELETE",
            path: "/nodes/\(node)/\(type.rawValue)/\(vmid)?\(query)",
            form: nil
        )
        return raw as? String ?? ""
    }

    // MARK: - Edit VM Config & Hardware Management

    func fetchGuestConfig(node: String, type: PveGuestType, vmid: Int) async throws -> [String: Any] {
        if demoMode { return DemoClusterStore.shared.guestConfig(vmid: vmid) }
        return try await getDict("/nodes/\(node)/\(type.rawValue)/\(vmid)/config")
    }

    /// Resolves the primary non-loopback IPv4 address for an LXC container or QEMU VM.
    /// Tries live interface / guest-agent endpoints first, then falls back to static config (`net0` / `ipconfig0`).
    func fetchGuestPrimaryIP(node: String, type: PveGuestType, vmid: Int) async -> String? {
        if demoMode { return nil }

        func isUsableIPv4(_ ip: String) -> Bool {
            let clean = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty,
                  !clean.hasPrefix("127."),
                  !clean.hasPrefix("169.254."),
                  !clean.hasPrefix("0."),
                  clean != "dhcp",
                  clean != "manual" else { return false }
            let parts = clean.split(separator: ".")
            return parts.count == 4 && parts.allSatisfy { Int($0).map { $0 >= 0 && $0 <= 255 } ?? false }
        }

        func stripCIDR(_ raw: String) -> String {
            raw.split(separator: "/").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        if type == .lxc {
            // 1. Live LXC network interfaces
            if let ifaces = try? await getArray("/nodes/\(node)/lxc/\(vmid)/interfaces") {
                for iface in ifaces {
                    let name = (iface["name"] as? String ?? "").lowercased()
                    if name == "lo" || name.hasPrefix("docker") || name.hasPrefix("veth") || name.hasPrefix("br-") {
                        continue
                    }
                    if let inet = iface["inet"] as? String {
                        let ip = stripCIDR(inet)
                        if isUsableIPv4(ip) { return ip }
                    }
                }
                for iface in ifaces {
                    let name = (iface["name"] as? String ?? "").lowercased()
                    if name == "lo" { continue }
                    if let inet = iface["inet"] as? String {
                        let ip = stripCIDR(inet)
                        if isUsableIPv4(ip) { return ip }
                    }
                }
            }
        } else {
            // 1. QEMU Guest Agent network interfaces
            if let agentResp = try? await getDict("/nodes/\(node)/qemu/\(vmid)/agent/network-get-interfaces"),
               let resultArr = agentResp["result"] as? [[String: Any]] {
                for iface in resultArr {
                    let name = (iface["name"] as? String ?? "").lowercased()
                    if name == "lo" || name.hasPrefix("docker") || name.hasPrefix("veth") || name.hasPrefix("br-") {
                        continue
                    }
                    if let addrs = iface["ip-addresses"] as? [[String: Any]] {
                        for addr in addrs {
                            let ipType = (addr["ip-address-type"] as? String ?? "").lowercased()
                            let ip = stripCIDR(addr["ip-address"] as? String ?? "")
                            if ipType == "ipv4" && isUsableIPv4(ip) {
                                return ip
                            }
                        }
                    }
                }
            }
        }

        // 2. Fallback: parse static IP from LXC `net0`..`net3` or QEMU cloud-init `ipconfig0`..`ipconfig3`
        if let cfg = try? await fetchGuestConfig(node: node, type: type, vmid: vmid) {
            let prefix = type == .lxc ? "net" : "ipconfig"
            for idx in 0..<4 {
                guard let val = cfg["\(prefix)\(idx)"] as? String else { continue }
                for item in val.split(separator: ",") {
                    let kv = item.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 && kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "ip" {
                        let ip = stripCIDR(String(kv[1]))
                        if isUsableIPv4(ip) { return ip }
                    }
                }
            }
        }
        return nil
    }

    func updateGuestConfig(node: String, type: PveGuestType, vmid: Int, params: [String: String]) async throws {
        if demoMode {
            DemoClusterStore.shared.updateGuestConfig(vmid: vmid, params: params)
            return
        }
        AppLogger.shared.info("pve", "Updating \(type.rawValue)/\(vmid) config keys=\(params.keys.sorted().joined(separator: ","))")
        _ = try await perform(
            method: "PUT",
            path: "/nodes/\(node)/\(type.rawValue)/\(vmid)/config",
            form: params
        )
    }

    func deleteGuestHardware(node: String, type: PveGuestType, vmid: Int, keys: [String]) async throws {
        if demoMode {
            DemoClusterStore.shared.deleteHardware(vmid: vmid, keys: keys)
            return
        }
        let joined = keys.joined(separator: ",")
        AppLogger.shared.warn("pve", "Deleting hardware [\(joined)] from \(type.rawValue)/\(vmid) on \(node)")
        _ = try await perform(
            method: "PUT",
            path: "/nodes/\(node)/\(type.rawValue)/\(vmid)/config",
            form: ["delete": joined]
        )
    }

    func resizeGuestDisk(node: String, type: PveGuestType, vmid: Int, diskKey: String, addGB: Int) async throws {
        if demoMode {
            DemoClusterStore.shared.resizeDisk(vmid: vmid, diskKey: diskKey, addGB: addGB)
            return
        }
        AppLogger.shared.info("pve", "Resizing disk \(diskKey) by +\(addGB)G on \(type.rawValue)/\(vmid)")
        _ = try await perform(
            method: "PUT",
            path: "/nodes/\(node)/\(type.rawValue)/\(vmid)/resize",
            form: [
                "disk": diskKey,
                "size": "+\(max(1, addGB))G"
            ]
        )
    }

    // MARK: - Snapshots

    func fetchSnapshots(node: String, type: PveGuestType, vmid: Int) async throws -> [PveSnapshot] {
        if demoMode { return DemoClusterStore.shared.fetchSnapshots(vmid: vmid) }
        let arr = try await getArray("/nodes/\(node)/\(type.rawValue)/\(vmid)/snapshot")
        return arr.map { d in
            PveSnapshot(
                name: d["name"] as? String ?? "",
                description: d["description"] as? String ?? "",
                snaptime: Self.asInt(d["snaptime"]),
                parent: d["parent"] as? String ?? "",
                hasVmState: Self.asInt(d["vmstate"]) == 1
            )
        }.sorted { a, b in
            if a.isCurrent != b.isCurrent { return !a.isCurrent }
            return a.snaptime > b.snaptime
        }
    }

    func createSnapshot(
        node: String,
        type: PveGuestType,
        vmid: Int,
        snapname: String,
        description: String,
        includeRam: Bool
    ) async throws -> String {
        if demoMode {
            return DemoClusterStore.shared.createSnapshot(node: node, vmid: vmid, name: snapname, desc: description, ram: includeRam)
        }
        var form: [String: String] = ["snapname": snapname]
        if !description.isEmpty { form["description"] = description }
        if type == .qemu {
            form["vmstate"] = includeRam ? "1" : "0"
        }
        AppLogger.shared.info("pve", "Creating snapshot \(snapname) for \(type.rawValue)/\(vmid) ram=\(includeRam)")
        let raw = try await postFormRaw("/nodes/\(node)/\(type.rawValue)/\(vmid)/snapshot", form: form)
        return raw as? String ?? ""
    }

    func rollbackSnapshot(node: String, type: PveGuestType, vmid: Int, snapname: String) async throws -> String {
        if demoMode { return DemoClusterStore.shared.rollbackSnapshot(node: node, vmid: vmid, name: snapname) }
        AppLogger.shared.warn("pve", "Rolling back \(type.rawValue)/\(vmid) to snapshot \(snapname)")
        let encoded = snapname.addingPercentEncoding(withAllowedCharacters: Self.formAllowed) ?? snapname
        let raw = try await postFormRaw("/nodes/\(node)/\(type.rawValue)/\(vmid)/snapshot/\(encoded)/rollback", form: [:])
        return raw as? String ?? ""
    }

    func deleteSnapshot(node: String, type: PveGuestType, vmid: Int, snapname: String) async throws -> String {
        if demoMode { return DemoClusterStore.shared.deleteSnapshot(node: node, vmid: vmid, name: snapname) }
        AppLogger.shared.warn("pve", "Deleting snapshot \(snapname) on \(type.rawValue)/\(vmid)")
        let encoded = snapname.addingPercentEncoding(withAllowedCharacters: Self.formAllowed) ?? snapname
        let raw = try await perform(
            method: "DELETE",
            path: "/nodes/\(node)/\(type.rawValue)/\(vmid)/snapshot/\(encoded)",
            form: nil
        )
        return raw as? String ?? ""
    }

    // MARK: - Backups (VZDump)

    func fetchGuestBackups(node: String, vmid: Int, storages: [PveStorage]) async -> [PveBackupItem] {
        if demoMode { return DemoClusterStore.shared.fetchBackups(node: node, vmid: vmid) }
        let backupStorages = storages.filter { $0.node == node && $0.active && $0.content.contains("backup") }
        return await withTaskGroup(of: [PveBackupItem].self) { group in
            for st in backupStorages {
                group.addTask { [self] in
                    guard let arr = try? await getArray("/nodes/\(node)/storage/\(st.storage)/content?content=backup&vmid=\(vmid)") else {
                        return []
                    }
                    return arr.compactMap { d -> PveBackupItem? in
                        let volid = d["volid"] as? String ?? ""
                        guard !volid.isEmpty else { return nil }
                        return PveBackupItem(
                            volid: volid,
                            storage: st.storage,
                            size: Self.asInt64(d["size"]),
                            ctime: Self.asInt(d["ctime"]),
                            format: d["format"] as? String ?? "",
                            notes: d["notes"] as? String ?? "",
                            isProtected: Self.asInt(d["protected"]) == 1
                        )
                    }
                }
            }
            var items: [PveBackupItem] = []
            for await batch in group {
                items.append(contentsOf: batch)
            }
            return items.sorted { $0.ctime > $1.ctime }
        }
    }

    func createBackup(
        node: String,
        vmid: Int,
        storage: String,
        mode: String,
        compress: String,
        notes: String,
        isProtected: Bool
    ) async throws -> String {
        if demoMode {
            return DemoClusterStore.shared.createBackup(node: node, vmid: vmid, storage: storage, compress: compress, notes: notes, isProtected: isProtected)
        }
        var form: [String: String] = [
            "vmid": "\(vmid)",
            "storage": storage,
            "mode": mode,
            "compress": compress,
            "protected": isProtected ? "1" : "0"
        ]
        if !notes.isEmpty {
            form["notes-template"] = notes
        }
        AppLogger.shared.info("pve", "Starting VZDump backup vmid=\(vmid) storage=\(storage) mode=\(mode) compress=\(compress)")
        let raw = try await postFormRaw("/nodes/\(node)/vzdump", form: form)
        return raw as? String ?? ""
    }

    func deleteBackup(node: String, storage: String, volid: String) async throws -> String {
        if demoMode { return DemoClusterStore.shared.deleteVolume(node: node, storage: storage, volid: volid) }
        AppLogger.shared.warn("pve", "Deleting backup \(volid) on \(node)/\(storage)")
        let encodedVol = volid.addingPercentEncoding(withAllowedCharacters: Self.formAllowed) ?? volid
        let raw = try await perform(
            method: "DELETE",
            path: "/nodes/\(node)/storage/\(storage)/content/\(encodedVol)",
            form: nil
        )
        return raw as? String ?? ""
    }

    // MARK: - Consoles (noVNC & xterm.js)

    func createVncProxy(node: String, type: PveGuestType, vmid: Int) async throws -> PveConsoleTicket {
        let d = try await postFormDict("/nodes/\(node)/\(type.rawValue)/\(vmid)/vncproxy", form: ["websocket": "1"])
        return PveConsoleTicket(
            port: Self.asInt(d["port"]),
            ticket: d["ticket"] as? String ?? "",
            user: d["user"] as? String ?? "",
            upid: d["upid"] as? String ?? ""
        )
    }

    func createTermProxy(node: String, type: PveGuestType? = nil, vmid: Int? = nil) async throws -> PveConsoleTicket {
        let path: String
        if let type, let vmid {
            path = "/nodes/\(node)/\(type.rawValue)/\(vmid)/termproxy"
        } else {
            path = "/nodes/\(node)/termproxy"
        }
        let d = try await postFormDict(path, form: [:])
        return PveConsoleTicket(
            port: Self.asInt(d["port"]),
            ticket: d["ticket"] as? String ?? "",
            user: d["user"] as? String ?? "",
            upid: d["upid"] as? String ?? ""
        )
    }

    // MARK: - Storage & Tasks

    func fetchClusterStorages() async throws -> [PveStorage] {
        let arr = try await getArray("/cluster/resources?type=storage")
        return arr.map { d in
            PveStorage(
                storage: d["storage"] as? String ?? "",
                node: d["node"] as? String ?? "",
                type: d["plugintype"] as? String ?? d["type"] as? String ?? "",
                content: d["content"] as? String ?? "",
                used: Self.asInt64(d["disk"] ?? d["used"]),
                total: Self.asInt64(d["maxdisk"] ?? d["total"]),
                active: (d["status"] as? String == "available") || (Self.asInt(d["active"]) == 1),
                shared: Self.asInt(d["shared"]) == 1
            )
        }.sorted { $0.storage < $1.storage }
    }

    func fetchStorageContent(node: String, storage: String) async throws -> [PveStorageContentItem] {
        if demoMode { return DemoClusterStore.shared.fetchStorageContent(node: node, storage: storage) }
        let encodedSt = storage.addingPercentEncoding(withAllowedCharacters: Self.formAllowed) ?? storage
        let arr = try await getArray("/nodes/\(node)/storage/\(encodedSt)/content")
        return arr.compactMap { d in
            let volid = d["volid"] as? String ?? ""
            guard !volid.isEmpty else { return nil }
            let rawVmid = Self.asInt(d["vmid"])
            return PveStorageContentItem(
                volid: volid,
                storage: storage,
                content: d["content"] as? String ?? "",
                size: Self.asInt64(d["size"]),
                format: d["format"] as? String ?? "",
                vmid: rawVmid > 0 ? rawVmid : nil,
                ctime: Self.asInt(d["ctime"]),
                notes: d["notes"] as? String ?? "",
                isProtected: Self.asInt(d["protected"]) == 1
            )
        }.sorted { a, b in
            if a.ctime != b.ctime { return a.ctime > b.ctime }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
    }

    func deleteStorageVolume(node: String, storage: String, volid: String) async throws -> String {
        if demoMode { return DemoClusterStore.shared.deleteVolume(node: node, storage: storage, volid: volid) }
        AppLogger.shared.warn("pve", "Deleting storage volume \(volid) from \(node)/\(storage)")
        let encodedSt = storage.addingPercentEncoding(withAllowedCharacters: Self.formAllowed) ?? storage
        let encodedVol = volid.addingPercentEncoding(withAllowedCharacters: Self.formAllowed) ?? volid
        let raw = try await perform(
            method: "DELETE",
            path: "/nodes/\(node)/storage/\(encodedSt)/content/\(encodedVol)",
            form: nil
        )
        return raw as? String ?? ""
    }

    func fetchClusterTasks(limit: Int = 60) async throws -> [PveTask] {
        let arr = try await getArray("/cluster/tasks")
        let tasks = arr.map { d in
            PveTask(
                upid: d["upid"] as? String ?? "",
                node: d["node"] as? String ?? "",
                type: d["type"] as? String ?? "",
                targetId: "\(d["id"] ?? "")",
                user: d["user"] as? String ?? "",
                status: d["status"] as? String ?? "",
                startTime: Self.asInt(d["starttime"])
            )
        }.sorted { $0.startTime > $1.startTime }
        return Array(tasks.prefix(limit))
    }

    func fetchClusterSnapshot() async throws -> PveClusterSnapshot {
        if demoMode { return DemoClusterStore.shared.snapshot() }
        async let nodesTask = fetchNodes()
        async let guestsTask = fetchClusterGuests()
        async let storagesTask = fetchClusterStorages()
        async let tasksTask = fetchClusterTasks()

        return try await PveClusterSnapshot(
            nodes: nodesTask,
            guests: guestsTask,
            storages: storagesTask,
            tasks: tasksTask,
            fetchedAt: Date()
        )
    }

    func fetchTaskStatus(node: String, upid: String) async throws -> [String: Any] {
        if demoMode { return DemoClusterStore.shared.taskStatus(upid: upid) }
        let encoded = upid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? upid
        return try await getDict("/nodes/\(node)/tasks/\(encoded)/status")
    }

    func fetchTaskLog(node: String, upid: String, start: Int = 0, limit: Int = 200) async throws -> [String] {
        if demoMode { return DemoClusterStore.shared.taskLog(upid: upid, start: start) }
        let encoded = upid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? upid
        let arr = try await getArray("/nodes/\(node)/tasks/\(encoded)/log?start=\(start)&limit=\(limit)")
        return arr.map { $0["t"] as? String ?? "" }
    }

    // MARK: - Low-level HTTP

    private func getArray(_ path: String) async throws -> [[String: Any]] {
        let raw = try await perform(method: "GET", path: path, form: nil)
        return raw as? [[String: Any]] ?? []
    }

    private func getDict(_ path: String) async throws -> [String: Any] {
        let raw = try await perform(method: "GET", path: path, form: nil)
        return raw as? [String: Any] ?? [:]
    }

    private func postFormDict(_ path: String, form: [String: String]) async throws -> [String: Any] {
        let raw = try await perform(method: "POST", path: path, form: form)
        return raw as? [String: Any] ?? [:]
    }

    private func postFormRaw(_ path: String, form: [String: String]) async throws -> Any? {
        try await perform(method: "POST", path: path, form: form)
    }

    private static let formAllowed: CharacterSet = {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }()

    private func perform(method: String, path: String, form: [String: String]?, allowRecoveryRetry: Bool = true) async throws -> Any? {
        guard bridge.isStarted,
              let url = URL(string: "\(bridge.baseURLString)/_bridge/pve/api2/json\(path)") else {
            throw BridgeError.notStarted
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(bridge.currentToken, forHTTPHeaderField: "X-Bridge-Token")
        if let form, !form.isEmpty {
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let encoded = form.map { k, v in
                let ek = k.addingPercentEncoding(withAllowedCharacters: Self.formAllowed) ?? k
                let ev = v.addingPercentEncoding(withAllowedCharacters: Self.formAllowed) ?? v
                return "\(ek)=\(ev)"
            }.joined(separator: "&")
            req.httpBody = encoded.data(using: .utf8)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            if allowRecoveryRetry && bridge.isLocalBridgeDisconnectError(error) {
                AppLogger.shared.warn("pve", "Local bridge disconnected during \(method) \(path); recovering and retrying")
                try bridge.ensureRunning()
                return try await perform(method: method, path: path, form: form, allowRecoveryRetry: false)
            }
            throw error
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        guard (200..<300).contains(status) else {
            var detail = (obj?["error"] as? String)
                ?? (obj?["message"] as? String)
                ?? HTTPURLResponse.localizedString(forStatusCode: status)
            if status == 403 && detail.localizedCaseInsensitiveContains("Permission check failed") {
                detail += "（提示：若使用 API Token，请在 PVE 后台取消勾选该 Token 的「Privilege Separation 权限分离」或为其授予 Administrator 角色）"
            }
            AppLogger.shared.error("pve", "\(method) \(path) -> HTTP \(status): \(detail)")
            throw PveAPIError(statusCode: status, message: detail)
        }
        return obj?["data"]
    }

    private func parseRrd(_ arr: [[String: Any]]) -> [PveRrdPoint] {
        arr.compactMap { d in
            let t = Self.asInt(d["time"])
            guard t > 0 else { return nil }
            let cpu = min(100, max(0, Self.asDouble(d["cpu"]) * 100))
            let loadAvg = max(0, Self.asDouble(d["loadavg"]))
            let memUsed = Self.asDouble(d["memused"] ?? d["mem"])
            let memTotal = Self.asDouble(d["memtotal"] ?? d["maxmem"])
            let memPct = memTotal > 0 ? min(100, max(0, (memUsed / memTotal) * 100)) : 0
            return PveRrdPoint(
                time: t,
                cpuPercent: cpu,
                loadAvg: loadAvg,
                memPercent: memPct,
                netIn: max(0, Self.asDouble(d["netin"])),
                netOut: max(0, Self.asDouble(d["netout"])),
                diskRead: max(0, Self.asDouble(d["diskread"])),
                diskWrite: max(0, Self.asDouble(d["diskwrite"]))
            )
        }
    }

    private static func asDouble(_ val: Any?) -> Double {
        if let n = val as? NSNumber { return n.doubleValue }
        if let s = val as? String { return Double(s) ?? 0 }
        return 0
    }

    private static func asInt(_ val: Any?) -> Int {
        if let n = val as? NSNumber { return n.intValue }
        if let s = val as? String { return Int(s) ?? 0 }
        return 0
    }

    private static func asInt64(_ val: Any?) -> Int64 {
        if let n = val as? NSNumber { return n.int64Value }
        if let s = val as? String { return Int64(s) ?? 0 }
        return 0
    }
}
