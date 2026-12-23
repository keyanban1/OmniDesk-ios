//
//  UnifiedLogsView.swift
//  OmniDesk
//
//  Unified host-level logging coordinator & Log Management Center.
//  Consolidates LinkDesk process stdout/stderr capture (AppLogManager),
//  Host/NodePilot/ProxyWeb structured Swift logs (AppLogger), and
//  shared Go kernel logs (tsnet / PVE / ProxyWeb relay) into a single
//  toggle, viewer, file manager, and sanitized diagnostics exporter.
//

import SwiftUI
import UIKit

// MARK: - Unified Console Entry

struct ConsoleLogLine: Identifiable, Hashable {
    let id: Int
    let lineNumber: Int
    let level: LogLevel
    let tag: String
    let text: String
}

// MARK: - Unified Log Store

@MainActor
final class OmniDeskLogStore: ObservableObject {
    static let shared = OmniDeskLogStore()

    private enum Keys {
        static let unifiedEnabled = "omnidesk.logging.enabled"
        static let legacyAppLoggerEnabled = "app_logging_enabled_v1"
        static let legacyLinkDeskEnabled = "settings.logging.enabled"
    }

    @Published var isLoggingEnabled: Bool
    @Published var structuredEntries: [UnifiedLogEntry] = []
    @Published var consoleLines: [ConsoleLogLine] = []
    @Published var logFiles: [LogFileInfo] = []
    @Published var goSnapshot: GoLogSnapshot?
    @Published var swiftLogBytes: Int64 = 0
    @Published var consoleLogBytes: Int64 = 0
    @Published var goLogBytes: Int64 = 0
    @Published var isRefreshing: Bool = false
    @Published var lastRefreshedAt: Date?

    var totalLogBytes: Int64 {
        swiftLogBytes + consoleLogBytes + goLogBytes
    }

    var totalStructuredCount: Int {
        structuredEntries.count
    }

    var formattedTotalSize: String {
        ByteCountFormatter.string(fromByteCount: totalLogBytes, countStyle: .file)
    }

    private init() {
        let ud = UserDefaults.standard
        let resolvedEnabled: Bool
        if let savedUnified = ud.object(forKey: Keys.unifiedEnabled) as? Bool {
            resolvedEnabled = savedUnified
        } else if let savedLegacyNodePilot = ud.object(forKey: Keys.legacyAppLoggerEnabled) as? Bool {
            resolvedEnabled = savedLegacyNodePilot
        } else if let savedLegacyLinkDesk = ud.object(forKey: Keys.legacyLinkDeskEnabled) as? Bool {
            resolvedEnabled = savedLegacyLinkDesk
        } else {
            // Default ON so full app runtime diagnostics are captured from launch.
            resolvedEnabled = true
        }
        self.isLoggingEnabled = resolvedEnabled
        ud.set(resolvedEnabled, forKey: Keys.unifiedEnabled)
        ud.set(resolvedEnabled, forKey: Keys.legacyAppLoggerEnabled)
        ud.set(resolvedEnabled, forKey: Keys.legacyLinkDeskEnabled)
    }

    /// Call once on app launch to align all three capture pipelines.
    func syncOnLaunch() {
        applyLocalLoggingState(isLoggingEnabled)
        Task {
            await syncGoLoggingConfig()
        }
    }

    /// Call when app returns to foreground to ensure stdout/stderr capture & Go log toggle stay active.
    func syncOnForeground() {
        if isLoggingEnabled {
            AppLogger.shared.isEnabled = true
            AppLogManager.shared.isLoggingEnabled = true
            AppLogManager.shared.startLogging()
        }
        Task {
            await syncGoLoggingConfig()
        }
    }

    /// Update the single unified logging toggle across Swift AppLogger, stdout/stderr AppLogManager, and Go applog.
    func setLoggingEnabled(_ enabled: Bool) {
        isLoggingEnabled = enabled
        let ud = UserDefaults.standard
        ud.set(enabled, forKey: Keys.unifiedEnabled)
        ud.set(enabled, forKey: Keys.legacyAppLoggerEnabled)
        ud.set(enabled, forKey: Keys.legacyLinkDeskEnabled)

        applyLocalLoggingState(enabled)

        if enabled {
            AppLogger.shared.info("host", "Unified logging enabled across iOS, Go kernel, and console streams")
        }

        Task {
            await syncGoLoggingConfig()
            await refresh()
        }
    }

    func syncGoLoggingConfig() async {
        let target = isLoggingEnabled
        try? await BridgeClient.shared.setGoLoggingEnabled(target)
    }

    private func applyLocalLoggingState(_ enabled: Bool) {
        AppLogger.shared.isEnabled = enabled
        AppLogManager.shared.toggleLogging(enabled)
    }

    /// Refresh structured logs (iOS + Go), sanitized process console tail, and historical log file inventory.
    func refresh() async {
        isRefreshing = true
        defer {
            isRefreshing = false
            lastRefreshedAt = Date()
        }

        let goSnap = try? await BridgeClient.shared.fetchGoLogs(limit: 800)
        let mergedStructured = AppLogger.shared.mergeEntries(goEntries: goSnap?.entries ?? [])
        let swiftBytes = AppLogger.shared.swiftFileBytes()

        let consoleResult: ([LogFileInfo], [ConsoleLogLine], Int64) = await Task.detached(priority: .userInitiated) {
            let files = AppLogManager.shared.getLogFilesList()
            let totalConsoleBytes = files.reduce(Int64(0)) { $0 + $1.fileSize }
            let rawLines = AppLogManager.shared.readRecentLines(lineCount: 600)
            let parsed = OmniDeskLogStore.parseConsoleLines(rawLines)
            return (files, parsed, totalConsoleBytes)
        }.value

        self.goSnapshot = goSnap
        self.structuredEntries = mergedStructured
        self.swiftLogBytes = swiftBytes
        self.goLogBytes = goSnap?.fileBytes ?? 0
        self.logFiles = consoleResult.0
        self.consoleLines = consoleResult.1
        self.consoleLogBytes = consoleResult.2
        AppLogManager.shared.refreshStatistics()
    }

    /// Refresh only lightweight footprint stats (for GlobalSettingsView summary row).
    func refreshFootprint() async {
        let goSnap = try? await BridgeClient.shared.fetchGoLogs(limit: 1)
        let swiftBytes = AppLogger.shared.swiftFileBytes()
        let files: [LogFileInfo] = await Task.detached(priority: .utility) {
            AppLogManager.shared.getLogFilesList()
        }.value
        self.goSnapshot = goSnap
        self.swiftLogBytes = swiftBytes
        self.goLogBytes = goSnap?.fileBytes ?? 0
        self.logFiles = files
        self.consoleLogBytes = files.reduce(Int64(0)) { $0 + $1.fileSize }
    }

    /// Clear all logs across Swift AppLogger, Go kernel, and AppLogManager console files.
    func clearAllLogs() async {
        AppLogger.shared.clearSwiftLogs()
        try? await BridgeClient.shared.clearGoLogs()
        await Task.detached(priority: .userInitiated) {
            _ = AppLogManager.shared.clearAllLogs()
        }.value
        await refresh()
    }

    /// Clear historical console log files while keeping today's active log file.
    func clearOldConsoleFiles() async {
        await Task.detached(priority: .userInitiated) {
            _ = AppLogManager.shared.clearOldLogs()
        }.value
        await refresh()
    }

    /// Delete a specific historical console log file.
    func deleteConsoleFile(_ file: LogFileInfo) async {
        let path = file.filePath
        await Task.detached(priority: .userInitiated) {
            _ = AppLogManager.shared.deleteLogFile(path)
        }.value
        await refresh()
    }

    /// Build a single complete, sanitized diagnostic report covering all workspaces, Go kernel, and console streams.
    func buildFullDiagnosticsText() async -> String {
        let ts = UnifiedTailscaleStore.shared.status
        let proxyStore = ProxyWebStore.shared
        let dockerStore = DockerPilotStore.shared
        let shellStore = ShellPilotStore.shared
        let wsManager = WorkspaceManager.shared

        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        let bundleId = Bundle.main.bundleIdentifier ?? "fun.isong.omnidesk"
        let mountedNames = wsManager.mountedWorkspaces.map(\.rawValue).sorted().joined(separator: ", ")

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let goSnap = try? await BridgeClient.shared.fetchGoLogs(limit: 1000)
        let merged = AppLogger.shared.mergeEntries(goEntries: goSnap?.entries ?? [])

        let rawConsoleTail: [String] = await Task.detached(priority: .userInitiated) {
            AppLogManager.shared.readRecentLines(lineCount: 1000)
                .map { AppLogger.sanitize($0) }
        }.value

        var sections: [String] = [
            "================ OmniDesk Full Diagnostics ================",
            "ExportedAt: \(iso.string(from: Date()))",
            "App: OmniDesk \(appVersion) (\(buildNumber)) [\(bundleId)]",
            "Device: \(UIDevice.current.model) · iOS \(UIDevice.current.systemVersion)",
            "LoggingEnabled: \(isLoggingEnabled)",
            "ActiveWorkspace: \(wsManager.activeWorkspace.rawValue) (mounted: \(mountedNames))",
            "BridgePort: 127.0.0.1:\(BridgeClient.shared.port)",
            "Tailscale: started=\(ts.started) state=\(ts.backendState) ips=\(ts.selfIps.joined(separator: ",")) tailnet=\(ts.tailnetName) peers=\(ts.peers.count)",
            "ProxyWeb: profile=\(proxyStore.activeProfile.name) (\(proxyStore.activeProfile.protocolType.rawValue)/\(proxyStore.activeProfile.transportMode.rawValue)) relayListening=\(proxyStore.relayState.listening) localPort=\(proxyStore.relayState.localPort)",
            "DockerPilot: host=\(dockerStore.activeHost?.name ?? "None") connected=\(dockerStore.status.connected) route=\(dockerStore.status.activeRoute) containers=\(dockerStore.containers.count)",
            "ShellPilot: hosts=\(shellStore.hosts.count) activeTabs=\(shellStore.terminalTabs.count) connectedTabs=\(shellStore.connectedTerminalCount) runningForwards=\(shellStore.runningForwardCount)",
            "LogFootprint: total=\(formattedTotalSize) (iOS=\(ByteCountFormatter.string(fromByteCount: swiftLogBytes, countStyle: .file)), Go=\(ByteCountFormatter.string(fromByteCount: goLogBytes, countStyle: .file)), ConsoleFiles=\(logFiles.count) / \(ByteCountFormatter.string(fromByteCount: consoleLogBytes, countStyle: .file)))",
            "===========================================================",
            "",
            "--- [1/2] Structured Logs (iOS + Go Kernel: \(merged.count) entries) ---"
        ]

        if merged.isEmpty {
            sections.append("(no structured entries)")
        } else {
            sections.append(contentsOf: merged.map(\.formattedLine))
        }

        sections.append("")
        sections.append("--- [2/2] Process Console Stream (LinkDesk / C / ObjC / Swift stdout+stderr: \(rawConsoleTail.count) lines) ---")
        if rawConsoleTail.isEmpty {
            sections.append("(no console lines captured)")
        } else {
            sections.append(contentsOf: rawConsoleTail)
        }

        return sections.joined(separator: "\n")
    }

    func prepareExportFile() async -> URL? {
        let text = await buildFullDiagnosticsText()
        return try? AppLogger.shared.writeExportFile(text: text, prefix: "OmniDesk-logs")
    }

    // MARK: - Console Line Parsing (nonisolated)

    nonisolated private static func parseConsoleLines(_ rawLines: [String]) -> [ConsoleLogLine] {
        var result: [ConsoleLogLine] = []
        result.reserveCapacity(rawLines.count)

        for (idx, raw) in rawLines.enumerated() {
            let clean = AppLogger.sanitize(raw)
            let level = inferLevel(from: clean)
            let tag = inferTag(from: clean)
            result.append(
                ConsoleLogLine(
                    id: idx,
                    lineNumber: idx + 1,
                    level: level,
                    tag: tag,
                    text: clean
                )
            )
        }
        return result
    }

    nonisolated private static func inferLevel(from line: String) -> LogLevel {
        let lower = line.lowercased()
        if line.contains("❌")
            || lower.contains("[error]")
            || lower.contains("error:")
            || lower.contains("failed")
            || lower.contains("fatal")
            || lower.contains("panic") {
            return .error
        }
        if line.contains("⚠️")
            || lower.contains("[warn]")
            || lower.contains("warning")
            || lower.contains("warn:") {
            return .warn
        }
        if lower.contains("[debug]") || lower.contains("debug:") {
            return .debug
        }
        return .info
    }

    nonisolated private static func inferTag(from line: String) -> String {
        if let open = line.firstIndex(of: "["),
           let close = line[open...].firstIndex(of: "]"),
           close > line.index(after: open) {
            let candidate = String(line[line.index(after: open)..<close])
                .trimmingCharacters(in: .whitespaces)
            if !candidate.isEmpty && candidate.count <= 24 {
                return candidate
            }
        }
        if line.hasPrefix("===") { return "Session" }
        return "stdout"
    }
}

// MARK: - Unified Logs Management View

struct UnifiedLogsView: View {
    var showsCloseButton: Bool = false

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = OmniDeskLogStore.shared
    @ObservedObject private var dockerStore = DockerPilotStore.shared

    private enum LogTab: String, CaseIterable, Identifiable {
        case structured = "structured"
        case dockerOps = "dockerOps"
        case console = "console"
        case files = "files"

        var id: String { rawValue }
        var title: String {
            switch self {
            case .structured: return "结构化"
            case .dockerOps: return "Docker 操作"
            case .console: return "控制台"
            case .files: return "日志文件"
            }
        }
    }

    @State private var selectedTab: LogTab = .structured
    @State private var sourceFilter: String = "ALL"
    @State private var levelFilter: String = "ALL"
    @State private var searchText: String = ""
    @State private var exportURL: URL?
    @State private var showClearAllConfirm: Bool = false
    @State private var showClearOldFilesConfirm: Bool = false
    @State private var statusBanner: String?

    private var filteredStructured: [UnifiedLogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Array(
            store.structuredEntries.filter { entry in
                if sourceFilter != "ALL" && entry.source != sourceFilter { return false }
                if levelFilter == "WARN+" && !(entry.level == .warn || entry.level == .error) { return false }
                if levelFilter == "ERROR" && entry.level != .error { return false }
                if !query.isEmpty {
                    return entry.message.lowercased().contains(query)
                        || entry.category.lowercased().contains(query)
                        || entry.source.lowercased().contains(query)
                }
                return true
            }.reversed()
        )
    }

    private var filteredConsole: [ConsoleLogLine] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Array(
            store.consoleLines.filter { line in
                if levelFilter == "WARN+" && !(line.level == .warn || line.level == .error) { return false }
                if levelFilter == "ERROR" && line.level != .error { return false }
                if !query.isEmpty {
                    return line.text.lowercased().contains(query)
                        || line.tag.lowercased().contains(query)
                }
                return true
            }.reversed()
        )
    }

    private var filteredDockerOps: [DockerOperationLogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty { return dockerStore.operationLogs }
        return dockerStore.operationLogs.filter { entry in
            entry.title.lowercased().contains(query) || entry.output.lowercased().contains(query)
        }
    }

    private var filteredFiles: [LogFileInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty { return store.logFiles }
        return store.logFiles.filter { $0.fileName.lowercased().contains(query) }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                masterControlCard

                if let banner = statusBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.green)
                        Text(banner)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.primary)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                // View mode selector
                Picker("视图模式", selection: $selectedTab) {
                    ForEach(LogTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                switch selectedTab {
                case .structured:
                    structuredFilterCard
                    structuredListSection
                case .dockerOps:
                    dockerOpsSection
                case .console:
                    consoleFilterCard
                    consoleListSection
                case .files:
                    filesManagementSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle("日志管理中心")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索模块、标签或错误关键字")
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await refreshAll() }
                } label: {
                    if store.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .accessibilityLabel("刷新日志")
            }
        }
        .refreshable {
            await refreshAll()
        }
        .task {
            await refreshAll()
        }
        .confirmationDialog(
            "清空 OmniDesk 全部运行日志？",
            isPresented: $showClearAllConfirm,
            titleVisibility: .visible
        ) {
            Button("清空全部日志", role: .destructive) {
                Task {
                    await store.clearAllLogs()
                    exportURL = await store.prepareExportFile()
                    flashBanner("已清空 iOS 模块、Go 内核及所有控制台日志文件")
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将永久删除 Swift 结构化日志、Go 内核轮转日志以及 Library/Logs 下的所有历史日志文件。")
        }
        .confirmationDialog(
            "清理历史旧日志文件？",
            isPresented: $showClearOldFilesConfirm,
            titleVisibility: .visible
        ) {
            Button("清理旧文件（保留今日）", role: .destructive) {
                Task {
                    await store.clearOldConsoleFiles()
                    exportURL = await store.prepareExportFile()
                    flashBanner("已清理历史旧日志文件")
                }
            }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: - Docker Operations Log Section

    private var dockerOpsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Docker 操作与镜像拉取日志 (\(filteredDockerOps.count))", systemImage: "shippingbox.fill")
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.cyan)
                Spacer()
                if !dockerStore.operationLogs.isEmpty {
                    Button("清空", role: .destructive) {
                        dockerStore.clearOperationLogs()
                        flashBanner("已清空 Docker 操作日志")
                    }
                    .font(.caption.weight(.semibold))
                }
            }
            .pveCard()

            if filteredDockerOps.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "terminal")
                        .font(.system(size: 32))
                        .foregroundStyle(Color.secondary)
                    Text("暂无 Docker 操作记录")
                        .font(.subheadline.bold())
                    Text("在 DockerPilot 中拉取镜像、启停/重启容器或执行 Compose 编排后，实时输出日志会同步归档在此处。")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .pveCard()
            } else {
                ForEach(filteredDockerOps) { entry in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            if entry.isRunning {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: entry.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(entry.success ? Color.green : Color.red)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                Text("\(entry.isRunning ? "实时输出中…" : (entry.success ? "执行成功" : "执行失败")) · \(entry.formattedTime)")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(entry.isRunning ? Color.cyan : Color.secondary)
                            }
                            Spacer()
                            Button {
                                UIPasteboard.general.string = entry.output
                                flashBanner("已复制操作日志")
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.cyan)
                                    .padding(7)
                                    .background(Color.cyan.opacity(0.14), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }

                        ScrollView {
                            Text(entry.output.isEmpty ? (entry.isRunning ? "等待输出…" : "（无终端输出）") : entry.output)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color(red: 0.88, green: 0.93, blue: 0.96))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(10)
                        }
                        .frame(maxHeight: 220)
                        .background(Color(red: 0.06, green: 0.08, blue: 0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .pveCard()
                }
            }
        }
    }

    // MARK: - Master Control Card

    private var masterControlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(
                isOn: Binding(
                    get: { store.isLoggingEnabled },
                    set: { newValue in
                        store.setLoggingEnabled(newValue)
                        flashBanner(newValue ? "已开启全局日志收集" : "已暂停全局日志收集")
                    }
                )
            ) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("全局日志收集")
                            .font(.subheadline.bold())
                        Text(store.isLoggingEnabled ? "收集中" : "已关闭")
                            .font(.caption2.bold())
                            .foregroundStyle(store.isLoggingEnabled ? Color.green : Color.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((store.isLoggingEnabled ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                    }
                    Text(
                        store.isLoggingEnabled
                        ? "统一采集 LinkDesk、NodePilot、ProxyWeb、DockerPilot、Tailscale 与 Go 内核运行日志"
                        : "已暂停写入全部模块与控制台日志文件"
                    )
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                }
            }

            Divider()

            // Breakdown strip
            HStack(spacing: 8) {
                metricBox(
                    title: "iOS 模块",
                    value: ByteCountFormatter.string(fromByteCount: store.swiftLogBytes, countStyle: .file),
                    sub: "\(store.structuredEntries.filter { $0.source == "iOS" }.count) 条",
                    tint: .blue
                )
                metricBox(
                    title: "Go 内核",
                    value: ByteCountFormatter.string(fromByteCount: store.goLogBytes, countStyle: .file),
                    sub: "\(store.goSnapshot?.total ?? 0) 条",
                    tint: .purple
                )
                metricBox(
                    title: "控制台文件",
                    value: ByteCountFormatter.string(fromByteCount: store.consoleLogBytes, countStyle: .file),
                    sub: "\(store.logFiles.count) 个文件",
                    tint: .orange
                )
            }

            HStack {
                Text("总占用 \(store.formattedTotalSize) · 导出前自动脱敏 Token / 密钥 / 代理密码")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
                Spacer()
            }

            // Action bar
            HStack(spacing: 8) {
                if let url = exportURL {
                    ShareLink(item: url) {
                        Label("导出完整日志", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button {
                        Task {
                            exportURL = await store.prepareExportFile()
                            if exportURL != nil {
                                flashBanner("已生成完整诊断包，点击导出按钮分享")
                            }
                        }
                    } label: {
                        Label("生成导出包", systemImage: "doc.badge.arrow.up")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                Button {
                    Task {
                        let text = await store.buildFullDiagnosticsText()
                        UIPasteboard.general.string = text
                        flashBanner("已复制完整脱敏诊断日志到剪贴板")
                    }
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button(role: .destructive) {
                    showClearAllConfirm = true
                } label: {
                    Label("清空", systemImage: "trash")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .pveCard()
    }

    private func metricBox(title: String, value: String, sub: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
            Text(value)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(Color.primary)
                .lineLimit(1)
            Text(sub)
                .font(.system(size: 10))
                .foregroundStyle(Color.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(AppTheme.cardElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Structured Logs Tab (iOS + Go)

    private var structuredFilterCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip("全部来源", active: sourceFilter == "ALL") { sourceFilter = "ALL" }
                    filterChip("Go 内核", active: sourceFilter == "Go") { sourceFilter = "Go" }
                    filterChip("iOS 模块", active: sourceFilter == "iOS") { sourceFilter = "iOS" }
                    Divider().frame(height: 16)
                    filterChip("全部级别", active: levelFilter == "ALL") { levelFilter = "ALL" }
                    filterChip("警告+错误", active: levelFilter == "WARN+") { levelFilter = "WARN+" }
                    filterChip("仅错误", active: levelFilter == "ERROR") { levelFilter = "ERROR" }
                }
            }
            Text("当前显示 \(filteredStructured.count) / \(store.structuredEntries.count) 条结构化事件（按最新排序）")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
        .pveCard()
    }

    @ViewBuilder
    private var structuredListSection: some View {
        if filteredStructured.isEmpty {
            emptyStateCard(
                icon: "doc.text.magnifyingglass",
                title: "暂无匹配的结构化日志",
                subtitle: store.isLoggingEnabled ? "应用在连接 Tailscale、管理 PVE 或使用代理浏览时会自动记录关键事件。" : "当前全局日志收集已关闭，开启上方开关即可开始收集。"
            )
        } else {
            VStack(spacing: 0) {
                ForEach(Array(filteredStructured.prefix(400).enumerated()), id: \.element.id) { idx, entry in
                    if idx > 0 { Divider() }
                    structuredLogRow(entry)
                }
            }
            .pveCard()
        }
    }

    private func structuredLogRow(_ entry: UnifiedLogEntry) -> some View {
        let lvlColor = levelColor(entry.level)
        let srcColor: Color = entry.source == "Go" ? .purple : .blue
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(entry.level.rawValue)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(lvlColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(lvlColor.opacity(0.15), in: Capsule())

                Text("\(entry.source)/\(entry.category)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(srcColor)

                Spacer()

                Text(shortTimestamp(entry.timestamp))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.secondary)
            }
            Text(entry.message)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Color.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 7)
    }

    // MARK: - Console Stream Tab (Process stdout / stderr)

    private var consoleFilterCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip("全部级别", active: levelFilter == "ALL") { levelFilter = "ALL" }
                    filterChip("警告+错误", active: levelFilter == "WARN+") { levelFilter = "WARN+" }
                    filterChip("仅错误", active: levelFilter == "ERROR") { levelFilter = "ERROR" }
                }
            }
            Text("捕获 LinkDesk（ADB / Scrcpy / VNC / RDP / SSH / Web）及 C/ObjC/Swift 全进程标准输出，最近 \(filteredConsole.count) 行（最新置顶）")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
        .pveCard()
    }

    @ViewBuilder
    private var consoleListSection: some View {
        if filteredConsole.isEmpty {
            emptyStateCard(
                icon: "terminal",
                title: "暂无控制台输出记录",
                subtitle: store.isLoggingEnabled
                    ? "当应用执行连接、推流、SSH/VNC/RDP 会话或底层组件输出日志时，将实时显示在这里。"
                    : "请先开启上方的「全局日志收集」开关以捕获进程控制台输出。"
            )
        } else {
            VStack(spacing: 0) {
                ForEach(Array(filteredConsole.prefix(400).enumerated()), id: \.element.id) { idx, line in
                    if idx > 0 { Divider() }
                    consoleLogRow(line)
                }
            }
            .pveCard()
        }
    }

    private func consoleLogRow(_ line: ConsoleLogLine) -> some View {
        let lvlColor = levelColor(line.level)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(line.level.rawValue)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(lvlColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(lvlColor.opacity(0.15), in: Capsule())

                Text(line.tag)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)

                Spacer()

                Text("#\(line.lineNumber)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.secondary)
            }
            Text(line.text)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(Color.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 7)
    }

    // MARK: - Log Files Management Tab

    private var filesManagementSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Storage breakdown + quick cleanup
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("控制台日志文件（Library/Logs）")
                        .font(.subheadline.bold())
                    Spacer()
                    if store.logFiles.count > 1 {
                        Button("清理旧文件") {
                            showClearOldFilesConfirm = true
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.orange)
                    }
                }

                if filteredFiles.isEmpty {
                    Text("当前目录下没有控制台日志文件")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .padding(.vertical, 8)
                } else {
                    ForEach(Array(filteredFiles.enumerated()), id: \.element.id) { idx, file in
                        if idx > 0 { Divider() }
                        HStack(spacing: 10) {
                            NavigationLink {
                                UnifiedLogFileDetailView(logFile: file)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: file.isCurrentLog ? "doc.text.fill" : "doc.text")
                                        .font(.body)
                                        .foregroundStyle(file.isCurrentLog ? Color.green : Color.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(file.fileName)
                                                .font(.caption.weight(.semibold).monospaced())
                                                .foregroundStyle(Color.primary)
                                                .lineLimit(1)
                                            if file.isCurrentLog {
                                                Text("当前")
                                                    .font(.system(size: 9, weight: .bold))
                                                    .foregroundStyle(Color.green)
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.green.opacity(0.15), in: Capsule())
                                            }
                                        }
                                        HStack(spacing: 8) {
                                            Text(file.formattedDate)
                                            Text("·")
                                            Text(file.formattedFileSize)
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button(role: .destructive) {
                                Task {
                                    await store.deleteConsoleFile(file)
                                    flashBanner("已删除 \(file.fileName)")
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(Color.red)
                                    .padding(6)
                                    .background(Color.red.opacity(0.1), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .pveCard()

            // Internal structured log files info card
            VStack(alignment: .leading, spacing: 8) {
                Text("结构化轮转日志（自动限容）")
                    .font(.subheadline.bold())
                HStack {
                    Label("iOS 结构化日志 (app_ios.log)", systemImage: "iphone")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: store.swiftLogBytes, countStyle: .file))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.primary)
                }
                Divider()
                HStack {
                    Label("Go 内核日志 (tsnet / PVE / ProxyWeb)", systemImage: "cpu")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: store.goLogBytes, countStyle: .file))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.primary)
                }
            }
            .pveCard()
        }
    }

    // MARK: - Helpers

    private func filterChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? Color.white : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(active ? Color.accentColor : AppTheme.cardElevated, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func emptyStateCard(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundStyle(Color.secondary)
            Text(title)
                .font(.subheadline.bold())
                .foregroundStyle(Color.primary)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 16)
        .pveCard()
    }

    private func levelColor(_ level: LogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info:  return .blue
        case .warn:  return .orange
        case .error: return .red
        }
    }

    private func shortTimestamp(_ iso: String) -> String {
        if let tIdx = iso.firstIndex(of: "T") {
            let afterT = iso[iso.index(after: tIdx)...]
            return String(afterT.prefix(12))
        }
        return iso
    }

    private func refreshAll() async {
        await store.refresh()
        exportURL = await store.prepareExportFile()
    }

    private func flashBanner(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            statusBanner = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
            if statusBanner == message {
                withAnimation(.easeInOut(duration: 0.2)) {
                    statusBanner = nil
                }
            }
        }
    }
}

// MARK: - Individual Historical Log File Viewer

struct UnifiedLogFileDetailView: View {
    let logFile: LogFileInfo

    @State private var content: String = ""
    @State private var isLoading: Bool = true
    @State private var searchText: String = ""
    @State private var exportURL: URL?
    @State private var copiedToast: Bool = false

    private var displayedText: String {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return content }
        let matched = content
            .components(separatedBy: .newlines)
            .filter { $0.lowercased().contains(q) }
        return matched.isEmpty ? "没有匹配 \"\(searchText)\" 的日志行" : matched.joined(separator: "\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在读取并脱敏日志内容…")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if content.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 36))
                        .foregroundStyle(Color.secondary)
                    Text("日志文件为空")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    Text(displayedText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            }
        }
        .background(AppTheme.canvas.ignoresSafeArea())
        .navigationTitle(logFile.fileName)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "在当前日志文件中搜索")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = displayedText
                    copiedToast = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        copiedToast = false
                    }
                } label: {
                    Image(systemName: copiedToast ? "checkmark" : "doc.on.doc")
                }
                .accessibilityLabel("复制日志")

                if let url = exportURL {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
        .task {
            await loadContent()
        }
    }

    private func loadContent() async {
        isLoading = true
        let filePath = logFile.filePath
        let fileName = logFile.fileName
        let loaded: (String, URL?) = await Task.detached(priority: .userInitiated) {
            let raw = AppLogManager.shared.readLogFile(filePath, lineCount: 3000)
            let sanitized = AppLogger.sanitize(raw)
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("sanitized-\(fileName)")
            try? sanitized.write(to: tempURL, atomically: true, encoding: .utf8)
            return (sanitized, tempURL)
        }.value
        self.content = loaded.0
        self.exportURL = loaded.1
        self.isLoading = false
    }
}
