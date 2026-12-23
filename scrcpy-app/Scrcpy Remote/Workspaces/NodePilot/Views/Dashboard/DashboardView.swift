import SwiftUI

struct DashboardView: View {
    @EnvironmentObject var appState: AppState
    @Binding var selectedTab: Int
    @State private var showAddServer = false
    @State private var totpCode = ""

    private var showTotpBinding: Binding<Bool> {
        Binding(
            get: { appState.pendingTfaChallenge != nil },
            set: { if !$0 { appState.pendingTfaChallenge = nil } }
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppTheme.canvas.ignoresSafeArea()

                if !appState.bridgeReady && !appState.isDemoMode {
                    bridgeBootView
                } else if appState.activeServer == nil && !appState.isDemoMode {
                    emptyWelcomeView
                } else {
                    clusterScrollContent
                }
            }
            .navigationTitle(appState.isDemoMode ? "Demo Cluster" : (appState.activeServer?.name ?? "NodePilot"))
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 8) {
                        RoutePillButton()
                        Button {
                            Task { await appState.refreshCluster() }
                        } label: {
                            if appState.isRefreshing || appState.isConnecting {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showAddServer) {
                ServerEditView(existing: nil)
                    .environmentObject(appState)
            }
            .alert("Proxmox 二步验证 (TOTP)", isPresented: showTotpBinding) {
                TextField("6 位动态验证码", text: $totpCode)
                    .keyboardType(.numberPad)
                Button("取消", role: .cancel) {
                    appState.pendingTfaChallenge = nil
                    totpCode = ""
                }
                Button("验证") {
                    let code = totpCode
                    totpCode = ""
                    Task { await appState.submitTotp(code: code) }
                }
            } message: {
                Text("请输入 \(appState.pendingTfaUsername ?? "") 的 TOTP 验证码")
            }
        }
    }

    private var bridgeBootView: some View {
        VStack(spacing: 14) {
            if let err = appState.bridgeError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text("内置网络内核启动失败")
                    .font(.headline)
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("重试启动") {
                    Task { await appState.bootstrap() }
                }
                .buttonStyle(.borderedProminent)
            } else {
                ProgressView("正在启动内置 Go 网络核心…")
            }
        }
        .padding(24)
    }

    private var emptyWelcomeView: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 84, height: 84)
                Image(systemName: "server.rack")
                    .font(.system(size: 36, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
            Text("欢迎使用 NodePilot")
                .font(.title2.bold())
            Text("内置独立 Tailscale 节点，支持内网直连、Tailscale 隧道与公网远程自动无缝切换。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            VStack(spacing: 10) {
                Button {
                    showAddServer = true
                } label: {
                    Label("添加第一个服务器", systemImage: "plus")
                        .font(.headline)
                        .frame(maxWidth: 260)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    appState.enterDemoMode()
                } label: {
                    Label("体验演示集群 (Demo Mode)", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: 260)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
        .padding()
    }

    private var clusterScrollContent: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if appState.isDemoMode {
                    HStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("当前处于离线演示模式 (Demo Mode)")
                                .font(.caption.bold())
                            Text("所有开关机、创建/删除、快照与备份均在本地模拟执行")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("退出") {
                            Task { await appState.exitDemoMode() }
                        }
                        .font(.caption.bold())
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .pveCard(padding: 12, cornerRadius: 16)
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.orange.opacity(0.35), lineWidth: 1)
                    )
                }

                if appState.waitingForTailscale || appState.isTailscaleConnecting {
                    TailscaleStatusBanner(
                        subtitle: "正在建立加密隧道，NodePilot 将自动探测链路并刷新集群"
                    )
                } else if let err = appState.sessionError {
                    errorBanner(err)
                }

                if let snap = appState.snapshot {
                    heroClusterCard(snap)
                    ringGaugesRow(snap)

                    SectionLabelRow(
                        title: "集群节点 (\(snap.nodes.count))",
                        trailing: "下拉刷新"
                    )

                    ForEach(Array(snap.nodes.enumerated()), id: \.element.id) { idx, node in
                        nodeCard(node, index: idx + 1)
                    }
                } else {
                    VStack(spacing: 14) {
                        if appState.isConnecting || appState.waitingForTailscale {
                            ProgressView()
                            Text(appState.waitingForTailscale ? "正在等待内置 Tailscale 节点上线…" : "正在探测最优链路并连接 Proxmox…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if appState.waitingForTailscale {
                                Text("节点上线后将自动探测并加载集群数据")
                                    .font(.caption)
                                    .foregroundStyle(.purple)
                                Button("立即重试") {
                                    Task { await appState.connectActiveServer(forceProbe: true) }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            } else if appState.tsStatus.started && !appState.tsStatus.isRunning && !appState.tsStatus.needsLogin {
                                Text("正在等待内置 Tailscale 节点上线…")
                                    .font(.caption)
                                    .foregroundStyle(.purple)
                            }
                        } else {
                            Image(systemName: "bolt.horizontal.circle")
                                .font(.system(size: 40))
                                .foregroundStyle(Color.accentColor)
                            Text("点击下方按钮探测链路并拉取集群状态")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Button("立即连接") {
                                Task { await appState.connectActiveServer(forceProbe: true) }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                    .pveCard()
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .refreshable {
            await appState.refreshCluster()
        }
    }

    private func errorBanner(_ err: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("连接异常", systemImage: "exclamationmark.circle.fill")
                .font(.subheadline.bold())
                .foregroundStyle(.red)
            Text(err)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("重新探测") {
                    Task { await appState.connectActiveServer(forceProbe: true) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("查看诊断日志") {
                    WorkspaceManager.shared.openUnifiedLogs()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .pveCard()
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.red.opacity(0.35), lineWidth: 1)
        )
    }

    private func heroClusterCard(_ snap: PveClusterSnapshot) -> some View {
        let onlineNodes = snap.nodes.filter(\.isOnline).count
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("PROXMOX VE CLUSTER")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.7))
                        .tracking(0.8)
                    Text("\(appState.isDemoMode ? "Demo Lab Cluster" : (appState.activeServer?.name ?? "主集群")) · \(snap.nodes.count) 节点")
                        .font(.title3.bold())
                        .foregroundStyle(.white)
                }
                Spacer()
                Text(onlineNodes == snap.nodes.count ? "● 全部在线" : "● \(onlineNodes)/\(snap.nodes.count) 在线")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color(red: 0.53, green: 0.94, blue: 0.67))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.green.opacity(0.22), in: Capsule())
            }

            HStack(spacing: 10) {
                heroStatBox(value: "\(snap.runningVms) / \(snap.totalVms)", label: "QEMU 虚拟机")
                heroStatBox(value: "\(snap.runningContainers) / \(snap.totalContainers)", label: "LXC 容器")
                heroStatBox(value: "\(snap.totalCpus) 核", label: "集群总算力")
            }
        }
        .padding(18)
        .background(AppTheme.heroGradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.22), radius: 14, y: 8)
    }

    private func heroStatBox(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.headline.bold().monospacedDigit())
                .foregroundStyle(.white)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private func ringGaugesRow(_ snap: PveClusterSnapshot) -> some View {
        let memRatio = snap.totalMem > 0 ? Double(snap.usedMem) / Double(snap.totalMem) : 0

        // Deduplicate shared storages across nodes and count only active storages with valid capacity.
        var seenShared = Set<String>()
        var totalDisk: Int64 = 0
        var usedDisk: Int64 = 0
        for st in snap.storages where st.active && st.total > 0 {
            if st.shared {
                if seenShared.contains(st.storage) { continue }
                seenShared.insert(st.storage)
            }
            totalDisk += st.total
            usedDisk += st.used
        }
        if totalDisk == 0 {
            totalDisk = snap.nodes.reduce(Int64(0)) { $0 + $1.maxDisk }
            usedDisk = snap.nodes.reduce(Int64(0)) { $0 + $1.disk }
        }
        let diskRatio = totalDisk > 0 ? Double(usedDisk) / Double(totalDisk) : 0

        return HStack(spacing: 10) {
            RingGaugeCard(
                title: "CPU",
                subtitle: "\(snap.totalCpus) vCPU",
                ratio: snap.avgCpuUsage,
                tint: .blue
            )
            RingGaugeCard(
                title: "内存",
                subtitle: "\(Formatters.bytes(snap.usedMem))",
                ratio: memRatio,
                tint: .teal
            )
            RingGaugeCard(
                title: "存储",
                subtitle: totalDisk > 0 ? "\(Formatters.bytes(usedDisk))/\(Formatters.bytes(totalDisk))" : "--",
                ratio: diskRatio,
                tint: .purple
            )
        }
    }

    private func nodeCard(_ node: PveNode, index: Int) -> some View {
        let badgeColor: Color = index % 2 == 1 ? .blue : .purple
        return NavigationLink {
            NodeDetailView(node: node)
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(badgeColor.opacity(0.16))
                            .frame(width: 36, height: 36)
                        Text("N\(index)")
                            .font(.subheadline.bold())
                            .foregroundStyle(badgeColor)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(node.node)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(node.isOnline ? Color.green : Color.red)
                                .frame(width: 7, height: 7)
                            Text("运行 \(Formatters.uptime(node.uptime)) · \(node.maxCpu) 核")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                CapsuleMetricBar(
                    label: "CPU 负载",
                    valueText: Formatters.percent(node.cpu),
                    ratio: node.cpu,
                    tint: .blue
                )
                CapsuleMetricBar(
                    label: "内存占用",
                    valueText: "\(Formatters.bytes(node.mem)) / \(Formatters.bytes(node.maxMem))",
                    ratio: node.memRatio,
                    tint: .teal
                )
                CapsuleMetricBar(
                    label: "系统盘",
                    valueText: "\(Formatters.bytes(node.disk)) / \(Formatters.bytes(node.maxDisk))",
                    ratio: node.diskRatio,
                    tint: .purple
                )
            }
            .pveCard()
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Node Detail View

struct NodeDetailView: View {
    @EnvironmentObject var appState: AppState
    let node: PveNode

    @State private var timeframe = "hour"
    @State private var rrdPoints: [PveRrdPoint] = []
    @State private var isLoadingRrd = true
    @State private var pveVersion = "--"
    @State private var kernelVersion = "--"
    @State private var cpuModel = "--"
    @State private var rootfsUsed: Int64 = 0
    @State private var rootfsTotal: Int64 = 0
    @State private var pendingPowerCommand: (cmd: String, label: String)?
    @State private var alertMessage: String?

    private var nodeStorageTotals: (used: Int64, total: Int64, ratio: Double) {
        let pools = (appState.snapshot?.storages ?? []).filter {
            $0.node == node.node && $0.active && $0.total > 0
        }
        if !pools.isEmpty {
            let u = pools.reduce(Int64(0)) { $0 + $1.used }
            let t = pools.reduce(Int64(0)) { $0 + $1.total }
            return (u, t, t > 0 ? Double(u) / Double(t) : 0)
        }
        let u = rootfsTotal > 0 ? rootfsUsed : node.disk
        let t = rootfsTotal > 0 ? rootfsTotal : node.maxDisk
        return (u, t, t > 0 ? Double(u) / Double(t) : 0)
    }

    var body: some View {
        let stTotals = nodeStorageTotals
        ScrollView {
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    RingGaugeCard(title: "CPU", subtitle: "\(node.maxCpu) 核", ratio: node.cpu, tint: .blue)
                    RingGaugeCard(title: "内存", subtitle: "\(Formatters.bytes(node.mem))/\(Formatters.bytes(node.maxMem))", ratio: node.memRatio, tint: .teal)
                    RingGaugeCard(title: "存储", subtitle: "\(Formatters.bytes(stTotals.used))/\(Formatters.bytes(stTotals.total))", ratio: stTotals.ratio, tint: .purple)
                }

                if let lastPoint = rrdPoints.last {
                    HStack {
                        Label("节点流量", systemImage: "waveform.path.ecg")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        HStack(spacing: 12) {
                            Label(Formatters.rate(lastPoint.netIn), systemImage: "arrow.down")
                                .foregroundStyle(.blue)
                            Label(Formatters.rate(lastPoint.netOut), systemImage: "arrow.up")
                                .foregroundStyle(.green)
                        }
                        .font(.caption.monospacedDigit().weight(.bold))
                    }
                    .pveCard(padding: 12, cornerRadius: 14)
                }

                RrdChartCard(
                    title: "节点资源趋势",
                    points: rrdPoints,
                    availableMetrics: [.cpu, .load, .memory, .network],
                    timeframe: $timeframe,
                    isLoading: isLoadingRrd
                ) {
                    Task { await loadDetails() }
                }
                .pveCard()

                VStack(spacing: 10) {
                    Button {
                        openNodeInShellPilot()
                    } label: {
                        Label("打开节点 Shell 终端", systemImage: "terminal.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)

                    HStack(spacing: 10) {
                        Button {
                            pendingPowerCommand = ("reboot", "重启")
                        } label: {
                            Label("重启节点", systemImage: "arrow.triangle.2.circlepath")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button(role: .destructive) {
                            pendingPowerCommand = ("shutdown", "关机")
                        } label: {
                            Label("关闭节点", systemImage: "power")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .pveCard()

                VStack(alignment: .leading, spacing: 10) {
                    Text("系统信息")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.secondary)
                    infoRow("运行时间", Formatters.uptime(node.uptime))
                    Divider()
                    infoRow("根文件系统 (/)", "\(Formatters.bytes(rootfsTotal > 0 ? rootfsUsed : node.disk)) / \(Formatters.bytes(rootfsTotal > 0 ? rootfsTotal : node.maxDisk))")
                    Divider()
                    infoRow("CPU 型号", cpuModel)
                    Divider()
                    infoRow("PVE 版本", pveVersion)
                    Divider()
                    infoRow("内核版本", kernelVersion)
                }
                .pveCard()
            }
            .padding(16)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle(node.node)
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadDetails() }
        .refreshable { await loadDetails() }
        .alert(
            "确认\(pendingPowerCommand?.label ?? "")节点 \(node.node)？",
            isPresented: Binding(get: { pendingPowerCommand != nil }, set: { if !$0 { pendingPowerCommand = nil } })
        ) {
            if let action = pendingPowerCommand {
                Button("确认\(action.label)", role: .destructive) {
                    Task { await executePower(action.cmd, label: action.label) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作会影响该宿主机上运行的所有虚拟机与容器。")
        }
        .alert("操作提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func extractHostOnly(from rawURL: String) -> String {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let url = URL(string: trimmed), let host = url.host, !host.isEmpty {
            return host
        }
        if let url = URL(string: "https://\(trimmed)"), let host = url.host, !host.isEmpty {
            return host
        }
        return trimmed
    }

    private func openNodeInShellPilot() {
        guard !appState.isDemoMode else {
            alertMessage = "演示模式下无法通过 ShellPilot 建立真实 SSH 连接。"
            return
        }
        guard let server = appState.activeServer else {
            alertMessage = "未找到当前 Proxmox 服务器配置。"
            return
        }

        let shellStore = ShellPilotStore.shared
        let nodeTitle = node.node.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Prefer an existing ShellPilot host matching this specific cluster node name.
        if !nodeTitle.isEmpty,
           let byName = shellStore.hosts.first(where: { $0.name.caseInsensitiveCompare(nodeTitle) == .orderedSame }) {
            WorkspaceManager.shared.switchTo(.shellPilot)
            let savedSecrets = shellStore.loadHostSecrets(for: byName.id)
            let hasCreds = !savedSecrets.password.isEmpty
                || !savedSecrets.inlinePrivateKey.isEmpty
                || (byName.authMode == .keychainKey && byName.keyId != nil)
            if hasCreds {
                shellStore.openTerminal(for: byName, forceNewTab: false)
            } else {
                shellStore.selectedTab = .hosts
                shellStore.showNotice("已定位 PVE 节点「\(byName.displayName)」，请先配置 SSH 密码或密钥")
            }
            return
        }

        // 2. Otherwise match or create from active server's LAN / Tailscale endpoint.
        let lanHost = extractHostOnly(from: server.lanUrl)
        let tsHost = extractHostOnly(from: server.tailscaleUrl)
        let route: ShellRouteMode
        switch server.routeMode {
        case .lan: route = .lan
        case .tailscale: route = .tailscale
        default: route = .auto
        }

        let existedBefore = shellStore.hosts.contains { h in
            (!lanHost.isEmpty && (h.lanHost == lanHost || h.tailscaleHost == lanHost))
                || (!tsHost.isEmpty && (h.tailscaleHost == tsHost || h.lanHost == tsHost))
        }
        let host = shellStore.findOrCreateHost(
            name: nodeTitle.isEmpty ? server.name : nodeTitle,
            groupName: "Proxmox 节点",
            routeMode: route,
            lanHost: lanHost,
            tailscaleHost: tsHost,
            port: 22,
            username: "root",
            osVendorId: "proxmox"
        )

        WorkspaceManager.shared.switchTo(.shellPilot)
        let savedSecrets = shellStore.loadHostSecrets(for: host.id)
        let hasCreds = !savedSecrets.password.isEmpty
            || !savedSecrets.inlinePrivateKey.isEmpty
            || (host.authMode == .keychainKey && host.keyId != nil)
        if existedBefore || hasCreds {
            shellStore.openTerminal(for: host, forceNewTab: false)
        } else {
            shellStore.selectedTab = .hosts
            shellStore.showNotice("已导入 PVE 节点「\(host.displayName)」，长按编辑填入 SSH 密码或密钥即可连接")
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline)
                .multilineTextAlignment(.trailing)
        }
    }

    private func loadDetails() async {
        isLoadingRrd = true
        do {
            async let rrd = appState.pveAPI.fetchNodeRrd(node.node, timeframe: timeframe)
            async let st = appState.pveAPI.fetchNodeStatus(node.node)
            rrdPoints = try await rrd
            let statusDict = try await st
            pveVersion = statusDict["pveversion"] as? String ?? "--"
            kernelVersion = statusDict["kversion"] as? String ?? "--"
            if let cpu = statusDict["cpuinfo"] as? [String: Any] {
                cpuModel = cpu["model"] as? String ?? "--"
            }
            if let rootfs = statusDict["rootfs"] as? [String: Any] {
                rootfsUsed = (rootfs["used"] as? NSNumber)?.int64Value ?? 0
                rootfsTotal = (rootfs["total"] as? NSNumber)?.int64Value ?? 0
            }
        } catch {
            AppLogger.shared.error("pve", "Load node detail failed: \(error.localizedDescription)")
        }
        isLoadingRrd = false
    }

    private func executePower(_ cmd: String, label: String) async {
        do {
            try await appState.pveAPI.nodePowerAction(node.node, command: cmd)
            alertMessage = "已向节点 \(node.node) 发送\(label)指令。"
        } catch {
            alertMessage = "\(label)失败: \(error.localizedDescription)"
        }
    }
}
