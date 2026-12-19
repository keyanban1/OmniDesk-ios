//
//  DockerExecTerminalView.swift
//  OmniDesk
//
//  Native interactive container terminal (`docker exec -it`) powered by SwiftTerm
//  and Go WebSocket PTY hijack (`/_bridge/docker/ws/exec`).
//

import SwiftUI
import UIKit
import SwiftTerm

@MainActor
final class DockerExecSessionController: ObservableObject {
    @Published var isConnected: Bool = false
    @Published var statusText: String = "正在连接容器终端…"
    @Published var ctrlArmed: Bool = false

    weak var terminalView: TerminalView?
    private var wsTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var lastCols: Int = 80
    private var lastRows: Int = 24

    func connect(containerId: String, cmd: String) {
        disconnect()
        statusText = "正在启动 \(cmd)…"

        if let tv = terminalView {
            let term = tv.getTerminal()
            if term.cols > 0 { lastCols = term.cols }
            if term.rows > 0 { lastRows = term.rows }
        }

        guard let url = BridgeClient.shared.buildDockerExecWSURL(
            containerId: containerId,
            cmd: cmd,
            cols: lastCols,
            rows: lastRows
        ) else {
            statusText = "本地网络桥接未启动"
            return
        }

        let task = URLSession.shared.webSocketTask(with: url)
        wsTask = task
        isConnected = true
        statusText = "已连接 · \(cmd)"
        task.resume()

        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let msg = try await task.receive()
                    guard let self else { return }
                    let bytes: [UInt8]
                    switch msg {
                    case .data(let d):
                        bytes = [UInt8](d)
                    case .string(let s):
                        bytes = Array(s.utf8)
                    @unknown default:
                        bytes = []
                    }
                    if !bytes.isEmpty {
                        self.terminalView?.feed(byteArray: bytes[...])
                    }
                } catch {
                    guard let self else { return }
                    if !Task.isCancelled {
                        self.isConnected = false
                        self.statusText = "终端会话已结束"
                        let notice = Array("\r\n\u{001B}[33m[DockerPilot] 会话已关闭\u{001B}[0m\r\n".utf8)
                        self.terminalView?.feed(byteArray: notice[...])
                    }
                    return
                }
            }
        }
    }

    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        isConnected = false
    }

    func sendInput(_ data: Data) {
        guard let wsTask, !data.isEmpty else { return }
        var outgoing = data
        if ctrlArmed, data.count == 1 {
            ctrlArmed = false
            let ch = data[0]
            if ch >= 0x61 && ch <= 0x7A {
                outgoing = Data([ch - 0x60])
            } else if ch >= 0x41 && ch <= 0x5A {
                outgoing = Data([ch - 0x40])
            }
        }
        wsTask.send(.data(outgoing)) { _ in }
    }

    func sendRawString(_ str: String) {
        guard let data = str.data(using: .utf8) else { return }
        wsTask?.send(.data(data)) { _ in }
    }

    func sendResize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        lastCols = cols
        lastRows = rows
        guard let wsTask, isConnected else { return }
        let json = "{\"type\":\"resize\",\"cols\":\(cols),\"rows\":\(rows)}"
        wsTask.send(.string(json)) { _ in }
    }
}

private struct DockerSwiftTermRepresentable: UIViewRepresentable {
    @ObservedObject var controller: DockerExecSessionController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> TerminalView {
        let tv = TerminalView(frame: .zero)
        tv.terminalDelegate = context.coordinator
        tv.nativeBackgroundColor = UIColor(red: 0.055, green: 0.067, blue: 0.090, alpha: 1.0)
        tv.nativeForegroundColor = UIColor(red: 0.91, green: 0.94, blue: 0.97, alpha: 1.0)
        tv.font = UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
        tv.caretColor = UIColor.systemCyan
        tv.keyboardAppearance = .dark
        controller.terminalView = tv
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            _ = tv.becomeFirstResponder()
        }
        return tv
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {
        controller.terminalView = uiView
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        let controller: DockerExecSessionController

        init(controller: DockerExecSessionController) {
            self.controller = controller
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            Task { @MainActor in
                controller.sendResize(cols: newCols, rows: newRows)
            }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let payload = Data(data)
            Task { @MainActor in
                controller.sendInput(payload)
            }
        }

        func bell(source: TerminalView) {
            let gen = UIImpactFeedbackGenerator(style: .light)
            gen.impactOccurred()
        }

        func clipboardCopy(source: TerminalView, content: Data) {
            if let text = String(data: content, encoding: .utf8) {
                UIPasteboard.general.string = text
            }
        }
    }
}

struct DockerExecTerminalView: View {
    let container: DockerContainerSummary

    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = DockerExecSessionController()
    @State private var selectedShell: String = "/bin/sh"

    private let shells = ["/bin/sh", "/bin/bash", "/bin/ash"]

    var body: some View {
        VStack(spacing: 0) {
            // Status & Shell Picker strip
            HStack(spacing: 8) {
                Circle()
                    .fill(controller.isConnected ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(controller.statusText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(Color.white.opacity(0.8))
                    .lineLimit(1)
                Spacer()
                Menu {
                    ForEach(shells, id: \.self) { sh in
                        Button {
                            selectedShell = sh
                            controller.connect(containerId: container.id, cmd: sh)
                        } label: {
                            HStack {
                                Text(sh)
                                if selectedShell == sh {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text(selectedShell)
                        .font(.caption2.bold().monospaced())
                        .foregroundStyle(Color.cyan)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Color.white.opacity(0.1), in: Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color(red: 0.08, green: 0.095, blue: 0.125))

            DockerSwiftTermRepresentable(controller: controller)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 0.055, green: 0.067, blue: 0.090))

            extraKeysBar
        }
        .navigationTitle("\(container.name) · Exec")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("关闭") {
                    controller.disconnect()
                    dismiss()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    controller.connect(containerId: container.id, cmd: selectedShell)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .onAppear {
            controller.connect(containerId: container.id, cmd: selectedShell)
        }
        .onDisappear {
            controller.disconnect()
        }
    }

    private var extraKeysBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                extraKey("ESC") { controller.sendRawString("\u{001B}") }
                extraKey("TAB") { controller.sendRawString("\t") }
                Button {
                    controller.ctrlArmed.toggle()
                } label: {
                    Text("CTRL")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(controller.ctrlArmed ? Color.black : Color.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(controller.ctrlArmed ? Color.cyan : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                extraKey("C-c") { controller.sendInput(Data([0x03])) }
                extraKey("C-d") { controller.sendInput(Data([0x04])) }
                extraKey("↑") { controller.sendRawString("\u{001B}[A") }
                extraKey("↓") { controller.sendRawString("\u{001B}[B") }
                extraKey("←") { controller.sendRawString("\u{001B}[D") }
                extraKey("→") { controller.sendRawString("\u{001B}[C") }
                extraKey("粘贴") {
                    if let s = UIPasteboard.general.string, !s.isEmpty {
                        controller.sendRawString(s)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .background(Color(red: 0.08, green: 0.095, blue: 0.125))
    }

    private func extraKey(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
    }
}
