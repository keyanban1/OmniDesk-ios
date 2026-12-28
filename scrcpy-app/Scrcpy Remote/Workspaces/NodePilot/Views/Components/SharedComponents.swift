import Charts
import SwiftUI
import UIKit
import WebKit

// MARK: - Scroll-Friendly Horizontal Chart Scrub Overlay

/// Uses UIKit gesture delegation so vertical drags ALWAYS fall through to the enclosing
/// ScrollView (preventing scroll lockups on trend charts), while horizontal swipes scrub
/// data points and taps toggle point inspection.
private struct ChartHorizontalScrubOverlay: UIViewRepresentable {
    let onTap: (CGPoint) -> Void
    let onScrubChanged: (CGPoint) -> Void
    let onScrubEnded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap, onScrubChanged: onScrubChanged, onScrubEnded: onScrubEnded)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.cancelsTouchesInView = false
        view.addGestureRecognizer(pan)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)

        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onScrubChanged = onScrubChanged
        context.coordinator.onScrubEnded = onScrubEnded
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: (CGPoint) -> Void
        var onScrubChanged: (CGPoint) -> Void
        var onScrubEnded: () -> Void

        init(
            onTap: @escaping (CGPoint) -> Void,
            onScrubChanged: @escaping (CGPoint) -> Void,
            onScrubEnded: @escaping () -> Void
        ) {
            self.onTap = onTap
            self.onScrubChanged = onScrubChanged
            self.onScrubEnded = onScrubEnded
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let view = pan.view else {
                return true
            }
            let velocity = pan.velocity(in: view)
            // Only claim clearly horizontal scrubs; let all vertical/diagonal scrolls pass to ScrollView.
            return abs(velocity.x) > abs(velocity.y) * 1.35
        }

        @objc func handlePan(_ gr: UIPanGestureRecognizer) {
            guard let view = gr.view else { return }
            switch gr.state {
            case .began, .changed:
                onScrubChanged(gr.location(in: view))
            case .ended, .cancelled, .failed:
                onScrubEnded()
            default:
                break
            }
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard let view = gr.view else { return }
            onTap(gr.location(in: view))
        }
    }
}

// MARK: - Metric Progress Row

struct MetricProgressView: View {
    let label: String
    let valueText: String
    let ratio: Double
    var tint: Color? = nil

    private var resolvedColor: Color {
        if let tint { return tint }
        if ratio > 0.85 { return .red }
        if ratio > 0.65 { return .orange }
        return .accentColor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            ProgressView(value: min(1, max(0, ratio)))
                .tint(resolvedColor)
        }
    }
}

// MARK: - Route Status Pill & Sheet

struct RoutePillButton: View {
    @EnvironmentObject var appState: AppState
    @State private var showSheet = false

    private var routeColor: Color {
        switch appState.routeState.activeRoute {
        case "lan": return .green
        case "tailscale": return .purple
        case "public": return .blue
        default: return .secondary
        }
    }

    private var routeIcon: String {
        switch appState.routeState.activeRoute {
        case "lan": return "wifi"
        case "tailscale": return "network.badge.shield.half.filled"
        case "public": return "globe"
        default: return "icloud.slash"
        }
    }

    var body: some View {
        if appState.activeServer != nil {
            Button {
                showSheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: routeIcon)
                        .font(.caption2.weight(.semibold))
                    Text(pillTitle)
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(routeColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(routeColor.opacity(0.14), in: Capsule())
            }
            .sheet(isPresented: $showSheet) {
                RouteSelectionSheet()
                    .environmentObject(appState)
                    .presentationDetents([.medium, .large])
            }
        }
    }

    private var pillTitle: String {
        let base = appState.routeState.activeRouteLabel
        let ms = appState.routeState.latencyMs > 0 ? " \(appState.routeState.latencyMs)ms" : ""
        return "\(base)\(ms)"
    }
}

private struct RouteSelectionSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let profile = appState.activeServer {
                    Section("切换连接链路") {
                        routeRow(
                            mode: .auto,
                            title: "自动优先（推荐）",
                            subtitle: "内网直连 → Tailscale → 公网远程 自动探测",
                            icon: "sparkles",
                            enabled: true
                        )
                        routeRow(
                            mode: .lan,
                            title: "内网直连 (LAN)",
                            subtitle: probeSubtitle(profile.lanUrl, appState.routeState.probes["lan"]),
                            icon: "wifi",
                            enabled: !profile.lanUrl.isEmpty
                        )
                        routeRow(
                            mode: .tailscale,
                            title: "Tailscale 内置节点 (tsnet)",
                            subtitle: probeSubtitle(
                                profile.tailscaleUrl.isEmpty ? "\(profile.lanUrl) (经子网路由)" : profile.tailscaleUrl,
                                appState.routeState.probes["tailscale"]
                            ),
                            icon: "network.badge.shield.half.filled",
                            enabled: !profile.tailscaleUrl.isEmpty || !profile.lanUrl.isEmpty
                        )
                        routeRow(
                            mode: .public,
                            title: "公网远程 (Public)",
                            subtitle: probeSubtitle(profile.publicUrl, appState.routeState.probes["public"]),
                            icon: "globe",
                            enabled: !profile.publicUrl.isEmpty
                        )
                    }

                    if !appState.routeState.certFingerprint.isEmpty {
                        Section("服务器 TLS 证书指纹 (SHA-256)") {
                            Text(appState.routeState.certFingerprint)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("连接链路状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("重新测速") {
                        dismiss()
                        Task { await appState.reprobeRoutes() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func routeRow(mode: RouteMode, title: String, subtitle: String, icon: String, enabled: Bool) -> some View {
        Button {
            dismiss()
            Task { await appState.switchRouteMode(mode) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .frame(width: 22)
                    .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(enabled ? .primary : .secondary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if appState.routeState.mode == mode {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            }
        }
        .disabled(!enabled)
    }

    private func probeSubtitle(_ url: String, _ probe: ProbeResult?) -> String {
        if url.isEmpty { return "未配置地址" }
        guard let probe else { return url }
        if probe.reachable { return "\(url) · 可达 (\(probe.latencyMs)ms)" }
        return "\(url) · 不可达 (\(probe.error ?? "超时"))"
    }
}

// MARK: - Interactive Multi-Metric Swift Charts RRD Card

enum RrdMetricKind: String, CaseIterable, Identifiable {
    case cpu
    case load
    case memory
    case network
    case diskIO

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu: return "CPU 利用率"
        case .load: return "服务器负载"
        case .memory: return "内存使用率"
        case .network: return "网络流量"
        case .diskIO: return "磁盘 IO"
        }
    }
}

struct RrdChartCard: View {
    let title: String
    let points: [PveRrdPoint]
    let availableMetrics: [RrdMetricKind]
    @Binding var timeframe: String
    let isLoading: Bool
    let onReload: () -> Void

    @State private var selectedMetric: RrdMetricKind = .cpu
    @State private var inspectedPoint: PveRrdPoint?

    private let timeframes: [(String, String)] = [
        ("hour", "1时"),
        ("day", "24时"),
        ("week", "7天"),
        ("month", "30天")
    ]

    init(
        title: String,
        points: [PveRrdPoint],
        availableMetrics: [RrdMetricKind] = [.cpu, .memory, .network, .diskIO],
        timeframe: Binding<String>,
        isLoading: Bool,
        onReload: @escaping () -> Void
    ) {
        self.title = title
        self.points = points
        self.availableMetrics = availableMetrics
        self._timeframe = timeframe
        self.isLoading = isLoading
        self.onReload = onReload
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                Picker("时间范围", selection: $timeframe) {
                    ForEach(timeframes, id: \.0) { key, label in
                        Text(label).tag(key)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
                .onChange(of: timeframe) { _ in
                    inspectedPoint = nil
                    onReload()
                }
            }

            // Clickable metric selector pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(availableMetrics) { metric in
                        let active = selectedMetric == metric
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                selectedMetric = metric
                            }
                        } label: {
                            Text(metric.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(active ? .white : .secondary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .background(
                                    active ? Color.accentColor : AppTheme.cardElevated,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            legendRow

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 185)
            } else if points.isEmpty {
                Text("暂无历史监控数据")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 185)
            } else {
                chartBody
                    .chartXAxis {
                        AxisMarks(values: xAxisTickDates) { value in
                            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                            AxisTick()
                            AxisValueLabel {
                                if let date = value.as(Date.self) {
                                    let isMidnightDayMark = timeframe == "day" && isMidnight(date)
                                    Text(xAxisLabel(for: date))
                                        .font(.caption2.monospacedDigit().weight(isMidnightDayMark ? .bold : .regular))
                                        .foregroundStyle(isMidnightDayMark ? Color.primary : Color.secondary)
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                            }
                        }
                    }
                    .chartOverlay { proxy in
                        GeometryReader { geo in
                            ChartHorizontalScrubOverlay(
                                onTap: { loc in
                                    let tapped = pointFor(location: loc, proxy: proxy, geo: geo)
                                    if let tapped, tapped.id == inspectedPoint?.id {
                                        inspectedPoint = nil
                                    } else {
                                        inspectedPoint = tapped
                                    }
                                },
                                onScrubChanged: { loc in
                                    updateInspection(at: loc, proxy: proxy, geo: geo)
                                },
                                onScrubEnded: {
                                    inspectedPoint = nil
                                }
                            )
                        }
                    }
                    .frame(height: 190)
            }
        }
        .padding(.vertical, 4)
        .onAppear {
            if !availableMetrics.contains(selectedMetric), let first = availableMetrics.first {
                selectedMetric = first
            }
        }
    }

    @ViewBuilder
    private var legendRow: some View {
        let activePoint = inspectedPoint ?? points.last
        HStack(spacing: 12) {
            switch selectedMetric {
            case .cpu:
                Label("CPU \(String(format: "%.1f%%", activePoint?.cpuPercent ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.blue)
            case .load:
                Label("负载 \(String(format: "%.2f", activePoint?.loadAvg ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.orange)
            case .memory:
                Label("内存 \(String(format: "%.1f%%", activePoint?.memPercent ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.teal)
            case .network:
                Label("入 \(Formatters.rate(activePoint?.netIn ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.blue)
                Label("出 \(Formatters.rate(activePoint?.netOut ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.green)
            case .diskIO:
                Label("读 \(Formatters.rate(activePoint?.diskRead ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.purple)
                Label("写 \(Formatters.rate(activePoint?.diskWrite ?? 0))", systemImage: "circle.fill")
                    .foregroundStyle(.orange)
            }
            Spacer()
            if let sel = inspectedPoint {
                Text(fullTimestampLabel(for: sel.date))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: Capsule())
            } else if !points.isEmpty {
                Text("点击/长按查数值")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.caption.monospacedDigit().weight(.medium))
    }

    @ChartContentBuilder
    private var selectionRuleMark: some ChartContent {
        if let sel = inspectedPoint {
            RuleMark(x: .value("选中时间", sel.date))
                .foregroundStyle(Color.secondary.opacity(0.65))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
    }

    @ViewBuilder
    private var chartBody: some View {
        switch selectedMetric {
        case .cpu:
            percentChart(color: .blue) { $0.cpuPercent }
        case .memory:
            percentChart(color: .teal) { $0.memPercent }
        case .load:
            let peak = max(1.0, (points.map(\.loadAvg).max() ?? 1.0) * 1.2)
            Chart {
                ForEach(points) { pt in
                    AreaMark(x: .value("时间", pt.date), y: .value("负载", pt.loadAvg))
                        .foregroundStyle(
                            LinearGradient(colors: [Color.orange.opacity(0.28), Color.orange.opacity(0.02)], startPoint: .top, endPoint: .bottom)
                        )
                    LineMark(x: .value("时间", pt.date), y: .value("负载", pt.loadAvg))
                        .foregroundStyle(.orange)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                selectionRuleMark
            }
            .chartYScale(domain: 0...peak)
        case .network:
            let maxRate = max(1024.0, (points.map { max($0.netIn, $0.netOut) }.max() ?? 1024.0) * 1.15)
            Chart {
                ForEach(points) { pt in
                    LineMark(x: .value("时间", pt.date), y: .value("速率", pt.netIn), series: .value("方向", "入站"))
                        .foregroundStyle(.blue)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                    LineMark(x: .value("时间", pt.date), y: .value("速率", pt.netOut), series: .value("方向", "出站"))
                        .foregroundStyle(.green)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                selectionRuleMark
            }
            .chartYScale(domain: 0...maxRate)
            .chartYAxis {
                AxisMarks(position: .leading) { val in
                    AxisGridLine()
                    AxisValueLabel {
                        if let v = val.as(Double.self) {
                            Text(Formatters.rate(v)).font(.caption2)
                        }
                    }
                }
            }
        case .diskIO:
            let maxIO = max(1024.0, (points.map { max($0.diskRead, $0.diskWrite) }.max() ?? 1024.0) * 1.15)
            Chart {
                ForEach(points) { pt in
                    LineMark(x: .value("时间", pt.date), y: .value("速率", pt.diskRead), series: .value("操作", "读取"))
                        .foregroundStyle(.purple)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                    LineMark(x: .value("时间", pt.date), y: .value("速率", pt.diskWrite), series: .value("操作", "写入"))
                        .foregroundStyle(.orange)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                selectionRuleMark
            }
            .chartYScale(domain: 0...maxIO)
            .chartYAxis {
                AxisMarks(position: .leading) { val in
                    AxisGridLine()
                    AxisValueLabel {
                        if let v = val.as(Double.self) {
                            Text(Formatters.rate(v)).font(.caption2)
                        }
                    }
                }
            }
        }
    }

    private func percentChart(color: Color, value: @escaping (PveRrdPoint) -> Double) -> some View {
        Chart {
            ForEach(points) { pt in
                AreaMark(x: .value("时间", pt.date), y: .value("百分比", value(pt)))
                    .foregroundStyle(
                        LinearGradient(colors: [color.opacity(0.28), color.opacity(0.02)], startPoint: .top, endPoint: .bottom)
                    )
                LineMark(x: .value("时间", pt.date), y: .value("百分比", value(pt)))
                    .foregroundStyle(color)
                    .lineStyle(StrokeStyle(lineWidth: 2))
            }
            selectionRuleMark
        }
        .chartYScale(domain: 0...100)
        .chartYAxis {
            AxisMarks(values: [0, 25, 50, 75, 100]) { val in
                AxisGridLine()
                AxisValueLabel {
                    if let intVal = val.as(Int.self) {
                        Text("\(intVal)%").font(.caption2)
                    }
                }
            }
        }
    }

    private var xAxisTickDates: [Date] {
        guard let first = points.first?.date, let last = points.last?.date, last > first else {
            return []
        }
        let cal = Calendar.current
        var ticks: [Date] = []

        switch timeframe {
        case "hour":
            // Clean 15-minute boundaries (:00, :15, :30, :45)
            let startSec = ceil(first.timeIntervalSince1970 / 900.0) * 900.0
            var t = startSec
            while t <= last.timeIntervalSince1970 {
                ticks.append(Date(timeIntervalSince1970: t))
                t += 900.0
            }
        case "day":
            // Clean 6-hour local boundaries (00:00, 06:00, 12:00, 18:00)
            let dayStart = cal.startOfDay(for: first)
            var d = dayStart
            while d <= last {
                if d >= first { ticks.append(d) }
                guard let next = cal.date(byAdding: .hour, value: 6, to: d) else { break }
                d = next
            }
        case "week":
            // Clean 2-day local midnight boundaries
            var d = cal.startOfDay(for: first)
            if d < first, let next = cal.date(byAdding: .day, value: 1, to: d) {
                d = next
            }
            while d <= last {
                ticks.append(d)
                guard let next = cal.date(byAdding: .day, value: 2, to: d) else { break }
                d = next
            }
        default: // "month"
            // Clean 7-day local midnight boundaries
            var d = cal.startOfDay(for: first)
            if d < first, let next = cal.date(byAdding: .day, value: 1, to: d) {
                d = next
            }
            while d <= last {
                ticks.append(d)
                guard let next = cal.date(byAdding: .day, value: 7, to: d) else { break }
                d = next
            }
        }

        if ticks.count >= 2 {
            return ticks
        }
        // Fallback for very short spans (e.g. newly started VM with <15 min history)
        let span = last.timeIntervalSince(first)
        return (0...3).map { i in
            first.addingTimeInterval(span * Double(i) / 3.0)
        }
    }

    private func isMidnight(_ date: Date) -> Bool {
        let cal = Calendar.current
        return cal.component(.hour, from: date) == 0 && cal.component(.minute, from: date) == 0
    }

    private func xAxisLabel(for date: Date) -> String {
        let cal = Calendar.current
        switch timeframe {
        case "hour":
            let h = cal.component(.hour, from: date)
            let m = cal.component(.minute, from: date)
            return String(format: "%02d:%02d", h, m)
        case "day":
            let h = cal.component(.hour, from: date)
            let m = cal.component(.minute, from: date)
            if h == 0 && m == 0 {
                let mon = cal.component(.month, from: date)
                let day = cal.component(.day, from: date)
                return "\(mon)/\(day)"
            }
            return String(format: "%02d:%02d", h, m)
        default: // "week", "month"
            let mon = cal.component(.month, from: date)
            let day = cal.component(.day, from: date)
            return "\(mon)/\(day)"
        }
    }

    private func fullTimestampLabel(for date: Date) -> String {
        let cal = Calendar.current
        let mon = cal.component(.month, from: date)
        let day = cal.component(.day, from: date)
        let h = cal.component(.hour, from: date)
        let m = cal.component(.minute, from: date)
        return String(format: "%d/%d %02d:%02d", mon, day, h, m)
    }

    private func pointFor(location: CGPoint, proxy: ChartProxy, geo: GeometryProxy) -> PveRrdPoint? {
        let origin = geo[proxy.plotAreaFrame].origin
        let relX = location.x - origin.x
        guard let date = proxy.value(atX: relX, as: Date.self) else { return nil }
        return points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
    }

    private func updateInspection(at location: CGPoint, proxy: ChartProxy, geo: GeometryProxy) {
        inspectedPoint = pointFor(location: location, proxy: proxy, geo: geo)
    }
}

// MARK: - WKWebView Bridge for Offline noVNC & xterm.js

struct ConsoleWebView: UIViewRepresentable {
    let url: URL
    let coordinatorRef: WebViewBridgeHolder

    func makeCoordinator() -> Coordinator {
        Coordinator(holder: coordinatorRef)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.userContentController.add(context.coordinator, name: "pveConsole")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.navigationDelegate = context.coordinator

        coordinatorRef.webView = webView
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.url != url {
            uiView.load(URLRequest(url: url))
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.evaluateJavaScript("""
        try {
            if (window.rfb && typeof window.rfb.disconnect === 'function') { window.rfb.disconnect(); }
            if (window.ws && typeof window.ws.close === 'function') { window.ws.close(); }
            if (window.pingTimer) { clearInterval(window.pingTimer); window.pingTimer = null; }
        } catch (e) {}
        """, completionHandler: nil)
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "pveConsole")
        uiView.loadHTMLString("", baseURL: nil)
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let holder: WebViewBridgeHolder
        init(holder: WebViewBridgeHolder) { self.holder = holder }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let source = body["source"] as? String,
                  let msg = body["message"] as? String else { return }
            let lvlStr = (body["level"] as? String ?? "INFO").uppercased()
            let level = LogLevel(rawValue: lvlStr) ?? .info
            AppLogger.shared.log(level, category: source, msg)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            AppLogger.shared.error("webview", "Navigation failed: \(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            AppLogger.shared.error("webview", "Provisional load failed: \(error.localizedDescription)")
        }
    }
}

@MainActor
final class WebViewBridgeHolder: ObservableObject {
    weak var webView: WKWebView?

    func eval(_ js: String) {
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }
}
