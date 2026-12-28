import SwiftUI

struct StorageTasksView: View {
    @EnvironmentObject var appState: AppState
    @State private var segment = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 12) {
                    Picker("视图", selection: $segment) {
                        Text("存储池").tag(0)
                        Text("任务日志").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)

                    if segment == 0 {
                        storageCards
                    } else {
                        taskCards
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("存储 & 任务")
            .workspaceSwitcherToolbar(placement: .topBarLeading, compact: true)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 8) {
                        RoutePillButton()
                        Button {
                            Task { await appState.refreshCluster() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
            }
            .refreshable { await appState.refreshCluster() }
        }
    }

    private var storageCards: some View {
        let storages = appState.snapshot?.storages ?? []
        return Group {
            if storages.isEmpty {
                Text("暂无存储池数据")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 40)
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(storages) { st in
                        NavigationLink {
                            StorageContentView(storage: st)
                        } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Circle()
                                        .fill(st.active ? Color.green : Color.secondary)
                                        .frame(width: 8, height: 8)
                                    Text(st.storage)
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(st.shared ? "\(st.type) · 共享 · \(st.node)" : "\(st.type) · \(st.node)")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(AppTheme.cardElevated, in: Capsule())
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                CapsuleMetricBar(
                                    label: "已用 \(Formatters.percent(st.usageRatio))",
                                    valueText: "\(Formatters.bytes(st.used)) / \(Formatters.bytes(st.total))",
                                    ratio: st.usageRatio,
                                    tint: .purple
                                )
                                if !st.content.isEmpty {
                                    Text("内容类型：\(st.content)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .pveCard()
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private var taskCards: some View {
        let tasks = appState.snapshot?.tasks ?? []
        return Group {
            if tasks.isEmpty {
                Text("暂无近期任务")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 40)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(tasks) { task in
                        NavigationLink {
                            TaskLogView(node: task.node, upid: task.upid, title: "\(task.type) · \(task.node)")
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: task.isRunning ? "arrow.triangle.2.circlepath.circle.fill" : (task.isSuccess ? "checkmark.circle.fill" : "xmark.circle.fill"))
                                    .font(.title3)
                                    .foregroundStyle(task.isRunning ? .blue : (task.isSuccess ? .green : .red))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(task.targetId.isEmpty ? task.type : "\(task.type) (\(task.targetId))")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text("\(task.node) · \(task.user) · \(Formatters.timestamp(task.startTime))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(task.isRunning ? "运行中" : task.status)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(task.isRunning ? .blue : (task.isSuccess ? .green : .red))
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .pveCard(padding: 13, cornerRadius: 16)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

// MARK: - Live Streaming UPID Task Log View

struct TaskLogView: View {
    @EnvironmentObject var appState: AppState
    let node: String
    let upid: String
    let title: String

    @State private var lines: [String] = []
    @State private var status = "running"
    @State private var exitStatus = ""
    @State private var errorMsg: String?

    var body: some View {
        VStack(spacing: 0) {
            if let err = errorMsg {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.red.opacity(0.12))
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if lines.isEmpty && status == "running" {
                            ProgressView("正在拉取任务日志…")
                                .tint(.white)
                                .foregroundStyle(.white)
                                .padding()
                        } else if lines.isEmpty {
                            Text("无日志输出")
                                .foregroundStyle(.gray)
                                .padding()
                        } else {
                            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(Color(red: 0.9, green: 0.93, blue: 0.95))
                                    .textSelection(.enabled)
                                    .id(idx)
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(red: 0.05, green: 0.07, blue: 0.09))
                .onChange(of: lines.count) { count in
                    if count > 0 {
                        proxy.scrollTo(count - 1, anchor: .bottom)
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Text(status == "running" ? "运行中" : (exitStatus.isEmpty ? status : exitStatus))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(status == "running" ? .blue : (exitStatus == "OK" ? .green : .red))
            }
        }
        .task {
            await pollLoop()
        }
    }

    private func pollLoop() async {
        while !Task.isCancelled {
            do {
                async let stTask = appState.pveAPI.fetchTaskStatus(node: node, upid: upid)
                async let logTask = appState.pveAPI.fetchTaskLog(node: node, upid: upid, start: lines.count, limit: 200)
                let st = try await stTask
                let newLines = try await logTask
                status = st["status"] as? String ?? "unknown"
                exitStatus = st["exitstatus"] as? String ?? ""
                if !newLines.isEmpty {
                    lines.append(contentsOf: newLines)
                }
                errorMsg = nil
                if status != "running" {
                    await appState.refreshCluster(silent: true)
                    break
                }
            } catch {
                errorMsg = error.localizedDescription
                break
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }
}
