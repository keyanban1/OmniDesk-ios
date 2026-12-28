import SwiftUI

struct GuestsView: View {
    @EnvironmentObject var appState: AppState
    @State private var searchText = ""
    @State private var typeFilter = "all"
    @State private var onlyRunning = false
    @State private var showCreateVm = false
    @State private var createdTask: (node: String, upid: String, title: String)?

    private var filteredGuests: [PveGuest] {
        let all = appState.snapshot?.guests ?? []
        return all.filter { g in
            if typeFilter == "qemu" && g.type != .qemu { return false }
            if typeFilter == "lxc" && g.type != .lxc { return false }
            if onlyRunning && !g.isRunning { return false }
            if !searchText.isEmpty {
                let q = searchText.lowercased()
                return g.name.lowercased().contains(q)
                    || "\(g.vmid)".contains(q)
                    || g.node.lowercased().contains(q)
            }
            return true
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    // Horizontal filter chips
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            filterChip("全部", selected: typeFilter == "all") { typeFilter = "all" }
                            filterChip("QEMU VM", selected: typeFilter == "qemu") { typeFilter = "qemu" }
                            filterChip("LXC 容器", selected: typeFilter == "lxc") { typeFilter = "lxc" }
                            filterChip("仅运行中", selected: onlyRunning) { onlyRunning.toggle() }
                        }
                        .padding(.horizontal, 16)
                    }

                    if filteredGuests.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "desktopcomputer.trianglebadge.exclamationmark")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("暂无匹配的虚拟机或容器")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(filteredGuests) { guest in
                                guestCard(guest)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 24)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .searchable(text: $searchText, prompt: "搜索名称、VMID 或节点")
            .navigationTitle("VM & 容器")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 8) {
                        RoutePillButton()
                        Button {
                            showCreateVm = true
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .font(.title3)
                        }
                        .disabled((appState.snapshot?.nodes.filter(\.isOnline).isEmpty ?? true))
                    }
                }
            }
            .sheet(isPresented: $showCreateVm) {
                CreateVmView { node, upid, title in
                    createdTask = (node, upid, title)
                }
                .environmentObject(appState)
            }
            .sheet(
                isPresented: Binding(get: { createdTask != nil }, set: { if !$0 { createdTask = nil } }),
                onDismiss: {
                    Task { await appState.refreshCluster(silent: true) }
                }
            ) {
                if let t = createdTask {
                    NavigationStack {
                        TaskLogView(node: t.node, upid: t.upid, title: t.title)
                            .environmentObject(appState)
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button("完成") { createdTask = nil }
                                }
                            }
                    }
                }
            }
            .onAppear {
                Task { await appState.refreshCluster(silent: true) }
            }
            .refreshable {
                await appState.refreshCluster()
            }
        }
    }

    private func filterChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(selected ? .white : .secondary)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(
                    selected ? Color.accentColor : AppTheme.card,
                    in: Capsule()
                )
                .overlay(
                    Capsule().stroke(selected ? Color.clear : AppTheme.border, lineWidth: 1)
                )
        }
    }

    private func guestCard(_ g: PveGuest) -> some View {
        let accent = statusColor(g)
        return HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 3)
                .fill(accent)
                .frame(width: 4)
                .padding(.vertical, 4)

            VStack(alignment: .leading, spacing: 8) {
                NavigationLink {
                    GuestDetailView(guest: g)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text("\(g.vmid)")
                                .font(.caption.monospacedDigit().weight(.bold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 7))

                            Text(g.name)
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer()

                            Text(g.type.label)
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(g.type == .qemu ? .blue : .teal)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((g.type == .qemu ? Color.blue : Color.teal).opacity(0.15), in: Capsule())

                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        HStack(spacing: 12) {
                            Label(g.node, systemImage: "server.rack")
                            if g.isRunning {
                                Label("CPU \(Formatters.percent(g.cpu))", systemImage: "cpu")
                                Label(Formatters.bytes(g.mem), systemImage: "memorychip")
                            } else {
                                Text(g.status.uppercased())
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                        if g.isRunning, let rate = appState.guestNetRates[g.id] {
                            HStack(spacing: 10) {
                                Label(Formatters.rate(rate.inPerSec), systemImage: "arrow.down")
                                    .foregroundStyle(.blue)
                                Label(Formatters.rate(rate.outPerSec), systemImage: "arrow.up")
                                    .foregroundStyle(.green)
                            }
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .lineLimit(1)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if g.isRunning {
                    HStack(spacing: 8) {
                        if g.type == .qemu {
                            NavigationLink {
                                NoVncConsoleView(title: g.name, node: g.node, guestType: g.type, vmid: g.vmid)
                            } label: {
                                Label("noVNC", systemImage: "display")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                        NavigationLink {
                            XtermConsoleView(title: "\(g.name) (\(g.vmid))", node: g.node, guestType: g.type, vmid: g.vmid)
                        } label: {
                            Label(g.type == .lxc ? "Shell 终端" : "串口终端", systemImage: "terminal.fill")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.teal.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                                .foregroundStyle(.teal)
                        }
                        Spacer()
                    }
                }
            }
        }
        .pveCard(padding: 13, cornerRadius: 18)
    }

    private func statusColor(_ g: PveGuest) -> Color {
        if g.isRunning { return .green }
        if g.isPaused { return .orange }
        return .secondary.opacity(0.45)
    }
}

// MARK: - Guest Detail View

struct GuestDetailView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let guest: PveGuest

    @State private var timeframe = "hour"
    @State private var rrdPoints: [PveRrdPoint] = []
    @State private var isLoadingRrd = true
    @State private var liveNetRate: LiveNetRate?
    @State private var liveNetIn: Int64?
    @State private var liveNetOut: Int64?
    @State private var actionBusy = false
    @State private var confirmAction: (action: String, label: String)?
    @State private var launchedTask: (node: String, upid: String, title: String)?
    @State private var errorAlert: String?
    @State private var guestIP: String? = nil
    @State private var isManualIP: Bool = false
    @State private var isResolvingIP: Bool = false
    @State private var showManualIPAlert: Bool = false
    @State private var manualIPInput: String = ""

    // Safe Delete VM state
    @State private var showDeleteSheet = false
    @State private var deleteConfirmInput = ""
    @State private var deletePurge = true
    @State private var deleteDestroyDisks = true
    @State private var deleting = false

    private var currentGuest: PveGuest {
        appState.snapshot?.guests.first(where: { $0.id == guest.id }) ?? guest
    }

    var body: some View {
        let g = currentGuest
        ScrollView {
            VStack(spacing: 14) {
                // Status + Circular Gauges
                VStack(spacing: 14) {
                    HStack {
                        Label(g.status.uppercased(), systemImage: "circle.fill")
                            .font(.caption.bold())
                            .foregroundStyle(g.isRunning ? .green : (g.isPaused ? .orange : .secondary))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background((g.isRunning ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                        Text("\(g.type.label) · \(g.node)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if let ip = guestIP, !ip.isEmpty {
                            Button {
                                manualIPInput = ip
                                showManualIPAlert = true
                            } label: {
                                HStack(spacing: 4) {
                                    Text(ip)
                                    if isManualIP {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 8.5, weight: .bold))
                                    }
                                }
                                .font(.caption2.weight(.semibold).monospaced())
                                .foregroundStyle(Color.mint)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.mint.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                        if g.uptime > 0 {
                            Text("运行 \(Formatters.uptime(g.uptime))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 10) {
                        RingGaugeCard(title: "CPU", subtitle: "\(g.cpus) vCPU", ratio: g.cpu, tint: .blue)
                        RingGaugeCard(title: "内存", subtitle: "\(Formatters.bytes(g.mem))/\(Formatters.bytes(g.maxMem))", ratio: g.memRatio, tint: .teal)
                        if g.type == .lxc && g.maxDisk > 0 {
                            RingGaugeCard(
                                title: "磁盘占用",
                                subtitle: "\(Formatters.bytes(g.disk))/\(Formatters.bytes(g.maxDisk))",
                                ratio: Double(g.disk) / Double(g.maxDisk),
                                tint: .purple
                            )
                        } else {
                            // QEMU VMs report disk=0 from PVE; show allocated disk quota clearly instead of a misleading 0% ring.
                            VStack(spacing: 8) {
                                ZStack {
                                    Circle()
                                        .fill(Color.purple.opacity(0.15))
                                        .frame(width: 62, height: 62)
                                    Image(systemName: "internaldrive.fill")
                                        .font(.title3)
                                        .foregroundStyle(.purple)
                                }
                                VStack(spacing: 2) {
                                    Text(Formatters.bytes(g.maxDisk))
                                        .font(.caption.weight(.bold).monospacedDigit())
                                        .lineLimit(1)
                                    Text("已分配磁盘")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .pveCard(padding: 12, cornerRadius: 18)
                        }
                    }

                    let effectiveRate: LiveNetRate? = liveNetRate
                        ?? appState.guestNetRates[g.id]
                        ?? (rrdPoints.last.map { LiveNetRate(inPerSec: $0.netIn, outPerSec: $0.netOut) })
                    let displayNetIn = liveNetIn ?? g.netIn
                    let displayNetOut = liveNetOut ?? g.netOut

                    VStack(spacing: 8) {
                        HStack {
                            Label("实时流量", systemImage: "waveform.path.ecg")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if g.isRunning, let r = effectiveRate {
                                HStack(spacing: 12) {
                                    Label(Formatters.rate(r.inPerSec), systemImage: "arrow.down")
                                        .foregroundStyle(.blue)
                                    Label(Formatters.rate(r.outPerSec), systemImage: "arrow.up")
                                        .foregroundStyle(.green)
                                }
                                .font(.caption.monospacedDigit().weight(.bold))
                            } else {
                                Text(g.isRunning ? "测速中…" : "已停止")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                        HStack {
                            Label("累计入 \(Formatters.bytes(displayNetIn))", systemImage: "arrow.down.circle")
                            Spacer()
                            Label("累计出 \(Formatters.bytes(displayNetOut))", systemImage: "arrow.up.circle")
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .pveCard(padding: 12, cornerRadius: 14)
                }

                // Remote Consoles & Hardware Edit
                VStack(alignment: .leading, spacing: 10) {
                    Text("远程控制台与硬件配置")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        if g.type == .qemu {
                            NavigationLink {
                                NoVncConsoleView(title: g.name, node: g.node, guestType: g.type, vmid: g.vmid)
                            } label: {
                                Label("noVNC 桌面", systemImage: "display")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!g.isRunning)
                        }
                        NavigationLink {
                            XtermConsoleView(title: "\(g.name) (\(g.vmid))", node: g.node, guestType: g.type, vmid: g.vmid)
                        } label: {
                            Label(g.type == .lxc ? "PVE Shell" : "串口终端", systemImage: "rectangle.on.rectangle")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!g.isRunning)
                    }

                    Button {
                        Task { await openGuestInShellPilot(g) }
                    } label: {
                        HStack(spacing: 6) {
                            if isResolvingIP {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "terminal.fill")
                            }
                            Text(
                                guestIP.map { "ShellPilot SSH 终端 (\($0))" } ?? "ShellPilot SSH 终端"
                            )
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.mint)
                    .disabled(!g.isRunning || isResolvingIP)

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        NavigationLink {
                            EditVmView(guest: g, initialTab: 0)
                        } label: {
                            Label("硬件管理", systemImage: "cpu.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 11))
                        }
                        NavigationLink {
                            EditVmView(guest: g, initialTab: 1)
                        } label: {
                            Label("选项配置", systemImage: "slider.horizontal.3")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 11))
                        }
                        NavigationLink {
                            EditVmView(guest: g, initialTab: 2)
                        } label: {
                            Label("快照管理", systemImage: "camera.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 11))
                        }
                        NavigationLink {
                            EditVmView(guest: g, initialTab: 3)
                        } label: {
                            Label("备份 (VZDump)", systemImage: "archivebox.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 11))
                        }
                    }
                }
                .pveCard()

                // Power Control Grid
                VStack(alignment: .leading, spacing: 10) {
                    Text("电源控制")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.secondary)

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        powerBtn("开机", icon: "play.fill", tint: .green, disabled: actionBusy || g.isRunning) {
                            Task { await runPower("start", label: "开机") }
                        }
                        powerBtn("优雅关机", icon: "power", tint: .orange, disabled: actionBusy || !g.isRunning) {
                            confirmAction = ("shutdown", "优雅关机")
                        }
                        powerBtn("重启", icon: "arrow.triangle.2.circlepath", tint: .blue, disabled: actionBusy || !g.isRunning) {
                            confirmAction = ("reboot", "重启")
                        }
                        if g.type == .qemu {
                            if g.isPaused {
                                powerBtn("恢复运行", icon: "play.circle", tint: .teal, disabled: actionBusy) {
                                    Task { await runPower("resume", label: "恢复") }
                                }
                            } else {
                                powerBtn("挂起", icon: "pause.circle", tint: .purple, disabled: actionBusy || !g.isRunning) {
                                    confirmAction = ("suspend", "挂起")
                                }
                            }
                        }
                        powerBtn("强制断电", icon: "bolt.slash.fill", tint: .red, disabled: actionBusy || g.isStopped) {
                            confirmAction = ("stop", "强制断电")
                        }
                    }
                }
                .pveCard()

                // RRD Chart
                RrdChartCard(
                    title: "历史监控图表",
                    points: rrdPoints,
                    availableMetrics: [.cpu, .memory, .network, .diskIO],
                    timeframe: $timeframe,
                    isLoading: isLoadingRrd
                ) {
                    Task { await loadRrd() }
                }
                .pveCard()

                // Danger Zone: Delete VM / Container
                VStack(alignment: .leading, spacing: 10) {
                    Text("危险操作")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.red)
                    Text(
                        g.isStopped
                        ? "删除后将永久销毁此\(g.type == .qemu ? "虚拟机" : "容器")配置与所选磁盘，无法恢复。"
                        : "当前实例正在运行，请先执行「关机」或「强制断电」后再删除。"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Button(role: .destructive) {
                        deleteConfirmInput = ""
                        showDeleteSheet = true
                    } label: {
                        Label("删除此\(g.type == .qemu ? "虚拟机 (VM)" : "容器 (LXC)")", systemImage: "trash.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .disabled(!g.isStopped || actionBusy || deleting)
                }
                .pveCard()
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(Color.red.opacity(0.28), lineWidth: 1)
                )
            }
            .padding(16)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("\(g.vmid) · \(g.name)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    EditVmView(guest: g)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
            }
        }
        .task { await loadRrd() }
        .task { await resolveGuestIPIfNeeded() }
        .task { await liveTrafficLoop() }
        .refreshable {
            await appState.refreshCluster()
            await loadRrd()
        }
        .alert(
            "确认对 \(g.name) 执行「\(confirmAction?.label ?? "")」？",
            isPresented: Binding(get: { confirmAction != nil }, set: { if !$0 { confirmAction = nil } })
        ) {
            if let act = confirmAction {
                Button("确认\(act.label)", role: act.action == "stop" ? .destructive : nil) {
                    Task { await runPower(act.action, label: act.label) }
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(
            isPresented: Binding(get: { launchedTask != nil }, set: { if !$0 { launchedTask = nil } }),
            onDismiss: {
                Task { await appState.refreshCluster(silent: true) }
            }
        ) {
            if let t = launchedTask {
                NavigationStack {
                    TaskLogView(node: t.node, upid: t.upid, title: t.title)
                        .environmentObject(appState)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("关闭") { launchedTask = nil }
                            }
                        }
                }
            }
        }
        .sheet(isPresented: $showDeleteSheet) {
            NavigationStack {
                Form {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("永久删除 \(g.type.label) \(g.vmid) · \(g.name)", systemImage: "exclamationmark.triangle.fill")
                                .font(.headline)
                                .foregroundStyle(.red)
                            Text("此操作不可撤销。请输入 VMID「\(g.vmid)」以解锁删除按钮。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }

                    Section("删除选项") {
                        Toggle("清除关联任务/备份配置 (purge)", isOn: $deletePurge)
                        Toggle("销毁未引用磁盘", isOn: $deleteDestroyDisks)
                    }

                    Section("安全确认") {
                        TextField("请输入 \(g.vmid) 确认删除", text: $deleteConfirmInput)
                            .keyboardType(.numberPad)
                    }

                    Section {
                        Button(role: .destructive) {
                            Task { await performDelete(g) }
                        } label: {
                            HStack {
                                Spacer()
                                if deleting {
                                    ProgressView()
                                } else {
                                    Text("确认永久删除 \(g.vmid)")
                                        .bold()
                                }
                                Spacer()
                            }
                        }
                        .disabled(deleting || deleteConfirmInput.trimmingCharacters(in: .whitespaces) != "\(g.vmid)")
                    }
                }
                .navigationTitle("删除确认")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("取消") { showDeleteSheet = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .alert("操作失败", isPresented: Binding(get: { errorAlert != nil }, set: { if !$0 { errorAlert = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(errorAlert ?? "")
        }
        .alert("输入实例 IP 地址", isPresented: $showManualIPAlert) {
            TextField("例如：192.168.129.88 或 100.x.x.x", text: $manualIPInput)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("保存并连接") {
                let cleaned = manualIPInput.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { return }
                saveManualIP(cleaned, for: currentGuest)
                guestIP = cleaned
                isManualIP = true
                connectShellPilot(guest: currentGuest, targetIP: cleaned)
            }
            if isManualIP {
                Button("清除手动 IP", role: .destructive) {
                    clearManualIP(for: currentGuest)
                    isManualIP = false
                    guestIP = nil
                    Task { await resolveGuestIPIfNeeded() }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("未能从 Proxmox 自动读取「\(currentGuest.name)」的 IP（如未安装 qemu-guest-agent）。手动输入一次即可按 VMID 记住并直连 ShellPilot。")
        }
    }

    private func powerBtn(_ title: String, icon: String, tint: Color, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(disabled ? .secondary : tint)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(
                    (disabled ? AppTheme.cardElevated : tint.opacity(0.14)),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
        }
        .disabled(disabled)
    }

    private func manualIPStorageKey(for g: PveGuest) -> String {
        let srvId = appState.activeServer?.id ?? "default"
        return "omnidesk.nodepilot.guest_manual_ip_v1_\(srvId)_\(g.node)_\(g.vmid)"
    }

    private func loadManualIP(for g: PveGuest) -> String? {
        let val = UserDefaults.standard.string(forKey: manualIPStorageKey(for: g))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return val.isEmpty ? nil : val
    }

    private func saveManualIP(_ ip: String, for g: PveGuest) {
        UserDefaults.standard.set(ip.trimmingCharacters(in: .whitespacesAndNewlines), forKey: manualIPStorageKey(for: g))
    }

    private func clearManualIP(for g: PveGuest) {
        UserDefaults.standard.removeObject(forKey: manualIPStorageKey(for: g))
    }

    private func matchedShellHostByName(for g: PveGuest) -> ShellHostProfile? {
        let targetName = g.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetName.isEmpty else { return nil }
        return ShellPilotStore.shared.hosts.first { h in
            h.name.caseInsensitiveCompare(targetName) == .orderedSame && !h.primaryAddress.isEmpty
        }
    }

    private func resolveGuestIPIfNeeded() async {
        guard !appState.isDemoMode else { return }
        if let autoIP = await appState.pveAPI.fetchGuestPrimaryIP(node: guest.node, type: guest.type, vmid: guest.vmid) {
            guestIP = autoIP
            isManualIP = false
            return
        }
        if let saved = loadManualIP(for: currentGuest) {
            guestIP = saved
            isManualIP = true
            return
        }
        if let existing = matchedShellHostByName(for: currentGuest) {
            guestIP = existing.primaryAddress
            isManualIP = false
        }
    }

    private func openGuestInShellPilot(_ g: PveGuest) async {
        guard !appState.isDemoMode else {
            errorAlert = "演示模式下无法通过 ShellPilot 建立真实 SSH 连接。"
            return
        }

        // 1. Check existing auto/manual IP first; if empty, probe PVE once on demand.
        var resolvedIP = guestIP
        if resolvedIP == nil || resolvedIP?.isEmpty == true {
            isResolvingIP = true
            if let autoIP = await appState.pveAPI.fetchGuestPrimaryIP(node: g.node, type: g.type, vmid: g.vmid) {
                resolvedIP = autoIP
                guestIP = autoIP
                isManualIP = false
            } else if let saved = loadManualIP(for: g) {
                resolvedIP = saved
                guestIP = saved
                isManualIP = true
            }
            isResolvingIP = false
        }

        // 2. Fallback: reuse an existing ShellPilot host with the same name as this VM/CT.
        if (resolvedIP == nil || resolvedIP?.isEmpty == true),
           let matched = matchedShellHostByName(for: g) {
            guestIP = matched.primaryAddress
            WorkspaceManager.shared.switchTo(.shellPilot)
            ShellPilotStore.shared.openTerminal(for: matched, forceNewTab: false)
            return
        }

        // 3. Still unknown: prompt user to enter IP once and remember it per VMID.
        guard let targetIP = resolvedIP, !targetIP.isEmpty else {
            manualIPInput = loadManualIP(for: g) ?? ""
            showManualIPAlert = true
            return
        }

        connectShellPilot(guest: g, targetIP: targetIP)
    }

    private func connectShellPilot(guest g: PveGuest, targetIP: String) {
        let cleanIP = targetIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanIP.isEmpty else { return }

        let shellStore = ShellPilotStore.shared
        // If a ShellPilot host with the same name already matches this IP, reuse it directly.
        if let matched = matchedShellHostByName(for: g),
           matched.lanHost == cleanIP || matched.tailscaleHost == cleanIP {
            WorkspaceManager.shared.switchTo(.shellPilot)
            shellStore.openTerminal(for: matched, forceNewTab: false)
            return
        }

        let isTailscaleIP = cleanIP.hasPrefix("100.")
        let serverRoute = appState.activeServer?.routeMode ?? .auto
        let route: ShellRouteMode
        let lanHost: String
        let tsHost: String
        if isTailscaleIP {
            route = .tailscale
            lanHost = ""
            tsHost = cleanIP
        } else if serverRoute == .tailscale {
            route = .tailscale
            lanHost = cleanIP
            tsHost = cleanIP
        } else {
            route = .auto
            lanHost = cleanIP
            tsHost = cleanIP
        }

        let host = shellStore.findOrCreateHost(
            name: g.name.isEmpty ? "\(g.type.label)-\(g.vmid)" : g.name,
            groupName: g.type == .lxc ? "Proxmox 容器" : "Proxmox 虚拟机",
            routeMode: route,
            lanHost: lanHost,
            tailscaleHost: tsHost,
            port: 22,
            username: "root",
            osVendorId: "linux"
        )
        WorkspaceManager.shared.switchTo(.shellPilot)
        shellStore.openTerminal(for: host, forceNewTab: false)
    }

    private func loadRrd() async {
        isLoadingRrd = true
        do {
            rrdPoints = try await appState.pveAPI.fetchGuestRrd(
                node: guest.node,
                type: guest.type,
                vmid: guest.vmid,
                timeframe: timeframe
            )
        } catch {
            AppLogger.shared.error("pve", "Guest RRD failed: \(error.localizedDescription)")
        }
        isLoadingRrd = false
    }

    private func liveTrafficLoop() async {
        var prevIn: Int64?
        var prevOut: Int64?
        var prevTime: Date?
        while !Task.isCancelled {
            let active = WorkspaceManager.shared.activeWorkspace == .nodePilot
                && UIApplication.shared.applicationState == .active
                && currentGuest.isRunning
            if !active {
                if !currentGuest.isRunning {
                    liveNetRate = nil
                    prevIn = nil
                    prevOut = nil
                    prevTime = nil
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            if let st = try? await appState.pveAPI.fetchGuestCurrentStatus(node: guest.node, type: guest.type, vmid: guest.vmid) {
                let now = Date()
                liveNetIn = st.netIn
                liveNetOut = st.netOut
                if st.status != "running" {
                    liveNetRate = nil
                    prevIn = nil
                    prevOut = nil
                    prevTime = nil
                } else if let pIn = prevIn, let pOut = prevOut, let pTime = prevTime {
                    let dt = now.timeIntervalSince(pTime)
                    if dt >= 0.5 && st.netIn >= pIn && st.netOut >= pOut {
                        let rate = LiveNetRate(
                            inPerSec: Double(st.netIn - pIn) / dt,
                            outPerSec: Double(st.netOut - pOut) / dt
                        )
                        liveNetRate = rate
                        appState.guestNetRates[guest.id] = rate
                    }
                    prevIn = st.netIn
                    prevOut = st.netOut
                    prevTime = now
                } else {
                    prevIn = st.netIn
                    prevOut = st.netOut
                    prevTime = now
                }
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func runPower(_ action: String, label: String) async {
        actionBusy = true
        defer { actionBusy = false }
        do {
            let upid = try await appState.pveAPI.guestPowerAction(
                node: guest.node,
                type: guest.type,
                vmid: guest.vmid,
                action: action
            )
            if !upid.isEmpty {
                launchedTask = (guest.node, upid, "\(label) · \(guest.name)")
                Task {
                    await appState.waitForTaskAndRefresh(node: guest.node, upid: upid, timeoutSeconds: 45)
                }
            } else {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await appState.refreshCluster(silent: true)
            }
        } catch {
            errorAlert = error.localizedDescription
        }
    }

    private func performDelete(_ g: PveGuest) async {
        deleting = true
        defer { deleting = false }
        do {
            let upid = try await appState.pveAPI.deleteGuest(
                node: g.node,
                type: g.type,
                vmid: g.vmid,
                purge: deletePurge,
                destroyUnreferencedDisks: deleteDestroyDisks
            )
            showDeleteSheet = false
            await appState.waitForTaskAndRefresh(node: g.node, upid: upid, timeoutSeconds: 15)
            dismiss()
        } catch {
            showDeleteSheet = false
            errorAlert = "删除失败：\(error.localizedDescription)"
        }
    }
}
