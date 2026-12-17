import SwiftUI
import UIKit

struct SettingsHubView: View {
    @EnvironmentObject var appState: AppState
    @AppStorage("app_appearance") private var appearanceRaw: String = AppAppearance.system.rawValue

    @State private var showAddServer = false
    @State private var editingServer: ServerProfile?
    @State private var totalLogBytes: Int64 = 0
    @State private var totalLogCount: Int = 0
    @State private var loggingEnabled: Bool = AppLogger.shared.isEnabled

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 14) {
                    // Tailscale Entry Card
                    NavigationLink {
                        UnifiedTailscaleView()
                    } label: {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill((appState.tsStatus.isRunning ? Color.green : Color.purple).opacity(0.16))
                                    .frame(width: 44, height: 44)
                                Image(systemName: "network.badge.shield.half.filled")
                                    .font(.title3)
                                    .foregroundStyle(appState.tsStatus.isRunning ? .green : .purple)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("Tailscale 内置节点")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(appState.tsStatus.isRunning ? "已连接" : appState.tsStatus.backendState)
                                        .font(.caption2.bold())
                                        .foregroundStyle(appState.tsStatus.isRunning ? .green : .secondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background((appState.tsStatus.isRunning ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                                }
                                Text(
                                    appState.tsStatus.isRunning
                                    ? (appState.tsStatus.selfIps.first ?? appState.tsStatus.selfHostname)
                                    : "配置 Auth Key / 网页登录 / Headscale / 设备列表"
                                )
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .pveCard()
                    }
                    .buttonStyle(.plain)

                    // Servers Card
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Proxmox 服务器")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                showAddServer = true
                            } label: {
                                Label("添加", systemImage: "plus")
                                    .font(.caption.weight(.bold))
                            }
                        }

                        if appState.servers.isEmpty {
                            Button {
                                showAddServer = true
                            } label: {
                                Label("添加第一个 Proxmox 服务器", systemImage: "plus.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            ForEach(Array(appState.servers.enumerated()), id: \.element.id) { idx, srv in
                                let isActive = srv.id == appState.activeServer?.id
                                if idx > 0 { Divider() }
                                HStack(spacing: 10) {
                                    Button {
                                        editingServer = srv
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: isActive ? "checkmark.circle.fill" : "server.rack")
                                                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 6) {
                                                    Text(srv.name)
                                                        .font(.subheadline.weight(isActive ? .bold : .medium))
                                                        .foregroundStyle(.primary)
                                                    if isActive {
                                                        Text("当前")
                                                            .font(.caption2.bold())
                                                            .foregroundStyle(Color.accentColor)
                                                            .padding(.horizontal, 6)
                                                            .padding(.vertical, 1)
                                                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                                                    }
                                                }
                                                Text(endpointSummary(srv))
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)

                                    if !isActive {
                                        Button("切换") {
                                            Task { await appState.selectServer(id: srv.id) }
                                        }
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(AppTheme.cardElevated, in: Capsule())
                                    }

                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                    .pveCard()

                    // Diagnostic Log Center Card
                    NavigationLink {
                        LogsCenterView()
                    } label: {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(Color.orange.opacity(0.16))
                                    .frame(width: 44, height: 44)
                                Image(systemName: "doc.text.magnifyingglass")
                                    .font(.title3)
                                    .foregroundStyle(.orange)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text("诊断日志收集与清理")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(loggingEnabled ? "收集中" : "已关闭")
                                        .font(.caption2.bold())
                                        .foregroundStyle(loggingEnabled ? .green : .secondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background((loggingEnabled ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                                }
                                Text("已收集 \(totalLogCount) 条 · 占用 \(Formatters.bytes(totalLogBytes)) · 一键分享/清空")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .pveCard()
                    }
                    .buttonStyle(.plain)

                    // Appearance Card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("界面外观")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                        Picker("外观", selection: $appearanceRaw) {
                            ForEach(AppAppearance.allCases) { mode in
                                Text(mode.label).tag(mode.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                    .pveCard()

                    // Demo Mode Card
                    Button {
                        if appState.isDemoMode {
                            Task { await appState.exitDemoMode() }
                        } else {
                            appState.enterDemoMode()
                        }
                    } label: {
                        HStack(spacing: 14) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(Color.blue.opacity(0.16))
                                    .frame(width: 44, height: 44)
                                Image(systemName: "sparkles")
                                    .font(.title3)
                                    .foregroundStyle(.blue)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(appState.isDemoMode ? "退出演示模式" : "体验演示集群 (Demo Mode)")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    if appState.isDemoMode {
                                        Text("运行中")
                                            .font(.caption2.bold())
                                            .foregroundStyle(.orange)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(Color.orange.opacity(0.15), in: Capsule())
                                    }
                                }
                                Text("无需真实服务器即可完整体验监控、创建/编辑 VM、快照与备份")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .pveCard()
                    }
                    .buttonStyle(.plain)

                    // About Card
                    VStack(alignment: .leading, spacing: 10) {
                        Text("关于 NodePilot")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                        infoRow("版本", "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"))")
                        Divider()
                        infoRow("内核架构", "OmniDesk 统一 SwiftUI + Go tsnet")
                        Divider()
                        infoRow("本地代理", appState.bridgeReady ? "127.0.0.1:\(appState.bridge.port)" : "未启动")
                        Divider()
                        NavigationLink {
                            OpenSourceLicensesView()
                        } label: {
                            HStack {
                                Text("开源许可 (Open Source Licenses)")
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .pveCard()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("设置")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .sheet(isPresented: $showAddServer) {
                ServerEditView(existing: nil)
                    .environmentObject(appState)
            }
            .sheet(item: $editingServer) { srv in
                ServerEditView(existing: srv)
                    .environmentObject(appState)
            }
            .task { await refreshLogFootprint() }
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.subheadline.monospacedDigit())
        }
    }

    private func endpointSummary(_ srv: ServerProfile) -> String {
        var tags: [String] = []
        if !srv.lanUrl.isEmpty { tags.append("内网") }
        if !srv.tailscaleUrl.isEmpty { tags.append("Tailscale") }
        if !srv.publicUrl.isEmpty { tags.append("公网") }
        tags.append(srv.authMode == .token ? "Token" : "密码")
        return tags.joined(separator: " · ")
    }

    private func refreshLogFootprint() async {
        loggingEnabled = AppLogger.shared.isEnabled
        let swiftEntries = AppLogger.shared.swiftEntries()
        let swiftBytes = AppLogger.shared.swiftFileBytes()
        let goSnap = try? await appState.bridge.fetchGoLogs(limit: 1)
        totalLogBytes = swiftBytes + (goSnap?.fileBytes ?? 0)
        totalLogCount = swiftEntries.count + (goSnap?.total ?? 0)
    }
}

// MARK: - Diagnostic Logs Center (Collect, Inspect, Share, Copy, Clear)

struct LogsCenterView: View {
    @EnvironmentObject var appState: AppState

    @State private var goSnapshot: GoLogSnapshot?
    @State private var entries: [UnifiedLogEntry] = []
    @State private var loggingEnabled: Bool = AppLogger.shared.isEnabled
    @State private var sourceFilter = "ALL"
    @State private var levelFilter = "ALL"
    @State private var searchText = ""
    @State private var exportURL: URL?
    @State private var showClearConfirm = false
    @State private var statusBanner: String?

    private var filteredEntries: [UnifiedLogEntry] {
        Array(
            entries.filter { e in
                if sourceFilter != "ALL" && e.source != sourceFilter { return false }
                if levelFilter == "WARN+" && !(e.level == .warn || e.level == .error) { return false }
                if levelFilter == "ERROR" && e.level != .error { return false }
                if !searchText.isEmpty {
                    let q = searchText.lowercased()
                    return e.message.lowercased().contains(q)
                        || e.category.lowercased().contains(q)
                }
                return true
            }.reversed()
        )
    }

    private var totalDiskBytes: Int64 {
        AppLogger.shared.swiftFileBytes() + (goSnapshot?.fileBytes ?? 0)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                // Header & Action Card
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: $loggingEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("开启诊断日志收集")
                                .font(.headline)
                            Text(
                                loggingEnabled
                                ? "已收集 \(entries.count) 条 · 占用 \(Formatters.bytes(totalDiskBytes))（自动脱敏密钥）"
                                : "已关闭日志收集，不再记录新的 iOS 与 Go 内核日志"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: loggingEnabled) { enabled in
                        AppLogger.shared.isEnabled = enabled
                        Task {
                            try? await appState.bridge.setGoLoggingEnabled(enabled)
                        }
                    }

                    HStack(spacing: 8) {
                        if let url = exportURL {
                            ShareLink(item: url) {
                                Label("分享 .log 文件", systemImage: "square.and.arrow.up")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Button {
                                prepareExport()
                            } label: {
                                Label("生成分享文件", systemImage: "square.and.arrow.up")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                        }

                        Button {
                            copyAllLogs()
                        } label: {
                            Label("复制", systemImage: "doc.on.doc")
                                .font(.subheadline.weight(.semibold))
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.bordered)

                        Button(role: .destructive) {
                            showClearConfirm = true
                        } label: {
                            Image(systemName: "trash")
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(.bordered)
                    }

                    Picker("来源", selection: $sourceFilter) {
                        Text("全部来源").tag("ALL")
                        Text("Go 内核").tag("Go")
                        Text("iOS 端").tag("iOS")
                    }
                    .pickerStyle(.segmented)

                    Picker("级别", selection: $levelFilter) {
                        Text("全部级别").tag("ALL")
                        Text("警告+错误").tag("WARN+")
                        Text("仅错误").tag("ERROR")
                    }
                    .pickerStyle(.segmented)
                }
                .pveCard()

                // Dark Monospace Log Console
                VStack(alignment: .leading, spacing: 8) {
                    Text("日志明细（最新在前 · 显示 \(filteredEntries.count) 条）")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)

                    if filteredEntries.isEmpty {
                        Text("暂无匹配的日志记录")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 120)
                            .pveCard()
                    } else {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(filteredEntries) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(item.level.rawValue)
                                            .font(.caption2.bold())
                                            .foregroundStyle(colorFor(item.level))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(colorFor(item.level).opacity(0.18), in: RoundedRectangle(cornerRadius: 5))
                                        Text("\(item.source)/\(item.category)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(Color.white.opacity(0.65))
                                        Spacer()
                                        Text(shortTime(item.timestamp))
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(Color.white.opacity(0.5))
                                    }
                                    Text(item.message)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(Color(red: 0.90, green: 0.93, blue: 0.96))
                                        .textSelection(.enabled)
                                }
                                Divider().overlay(Color.white.opacity(0.08))
                            }
                        }
                        .padding(14)
                        .background(Color(red: 0.055, green: 0.067, blue: 0.090), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .stroke(Color.white.opacity(0.08), lineWidth: 1)
                        )
                    }
                }
            }
            .padding(16)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .searchable(text: $searchText, prompt: "搜索日志关键词或模块名")
        .navigationTitle("诊断日志中心")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await reloadLogs() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task { await reloadLogs() }
        .refreshable { await reloadLogs() }
        .alert("确认清理全部日志？", isPresented: $showClearConfirm) {
            Button("清空 iOS 与 Go 内核日志", role: .destructive) {
                Task { await clearAllLogs() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空内存与磁盘上的所有历史日志（约 \(Formatters.bytes(totalDiskBytes))）。")
        }
        .alert("提示", isPresented: Binding(get: { statusBanner != nil }, set: { if !$0 { statusBanner = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(statusBanner ?? "")
        }
    }

    private func reloadLogs() async {
        goSnapshot = try? await appState.bridge.fetchGoLogs(limit: 800)
        entries = AppLogger.shared.mergeEntries(goEntries: goSnapshot?.entries ?? [])
        prepareExport(silent: true)
    }

    private func prepareExport(silent: Bool = false) {
        let text = AppLogger.shared.buildDiagnosticsText(
            goSnapshot: goSnapshot,
            routeState: appState.routeState,
            tsStatus: appState.tsStatus,
            activeServer: appState.activeServer
        )
        do {
            exportURL = try AppLogger.shared.writeExportFile(text: text)
        } catch {
            if !silent {
                statusBanner = "生成日志文件失败: \(error.localizedDescription)"
            }
        }
    }

    private func copyAllLogs() {
        let text = AppLogger.shared.buildDiagnosticsText(
            goSnapshot: goSnapshot,
            routeState: appState.routeState,
            tsStatus: appState.tsStatus,
            activeServer: appState.activeServer
        )
        UIPasteboard.general.string = text
        statusBanner = "已复制完整诊断日志（\(entries.count) 条），可直接粘贴发送。"
    }

    private func clearAllLogs() async {
        AppLogger.shared.clearSwiftLogs()
        try? await appState.bridge.clearGoLogs()
        exportURL = nil
        await reloadLogs()
    }

    private func colorFor(_ level: LogLevel) -> Color {
        switch level {
        case .error: return .red
        case .warn: return .orange
        case .info: return .blue
        case .debug: return .gray
        }
    }

    private func shortTime(_ iso: String) -> String {
        if let tIdx = iso.firstIndex(of: "T") {
            let afterT = iso[iso.index(after: tIdx)...]
            return String(afterT.prefix(8))
        }
        return iso
    }
}
