import SwiftUI
import UIKit

// MARK: - noVNC Graphics Console

struct NoVncConsoleView: View {
    @EnvironmentObject var appState: AppState
    let title: String
    let node: String
    let guestType: PveGuestType
    let vmid: Int

    @StateObject private var bridgeHolder = WebViewBridgeHolder()
    @State private var consoleURL: URL?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var scaleViewport = true
    @State private var viewOnly = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if appState.isDemoMode {
                VStack(spacing: 14) {
                    Image(systemName: "display")
                        .font(.system(size: 52))
                        .foregroundStyle(.blue)
                    Text("\(title) · 演示模式远程桌面")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("真实连接 Proxmox VE 后，此处将通过本地加密隧道加载离线 noVNC 交互桌面。")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.72))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
            } else if isLoading {
                ProgressView("正在申请 VNC 隧道票据…")
                    .tint(.white)
                    .foregroundStyle(.white)
            } else if let err = errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Button("重试连接") {
                        Task { await loadVnc() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            } else if let url = consoleURL {
                ConsoleWebView(url: url, coordinatorRef: bridgeHolder)
                    .ignoresSafeArea(edges: .bottom)
            }
        }
        .navigationTitle("\(title) · noVNC")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    bridgeHolder.eval("window.pveNoVNC?.focusKeyboard()")
                } label: {
                    Image(systemName: "keyboard")
                }

                Menu {
                    Button {
                        bridgeHolder.eval("window.pveNoVNC?.sendCtrlAltDel()")
                    } label: {
                        Label("发送 Ctrl+Alt+Del", systemImage: "restart")
                    }

                    Button {
                        scaleViewport.toggle()
                        bridgeHolder.eval("window.pveNoVNC?.setScaling(\(scaleViewport ? "true" : "false"))")
                    } label: {
                        Label(scaleViewport ? "切换为 1:1 原始比例" : "切换为自适应缩放", systemImage: "aspectratio")
                    }

                    Button {
                        viewOnly.toggle()
                        bridgeHolder.eval("window.pveNoVNC?.setViewOnly(\(viewOnly ? "true" : "false"))")
                    } label: {
                        Label(viewOnly ? "恢复键鼠操控" : "切换只读观察", systemImage: viewOnly ? "hand.tap" : "eye")
                    }

                    Divider()

                    Button {
                        Task { await loadVnc() }
                    } label: {
                        Label("重新连接", systemImage: "arrow.clockwise")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .task { await loadVnc() }
    }

    private func loadVnc() async {
        if appState.isDemoMode {
            isLoading = false
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            let ticket = try await appState.pveAPI.createVncProxy(node: node, type: guestType, vmid: vmid)
            let path = "/api2/json/nodes/\(node)/\(guestType.rawValue)/\(vmid)/vncwebsocket"
            guard let url = appState.bridge.buildNoVncURL(targetPath: path, vncPort: ticket.port, vncTicket: ticket.ticket) else {
                errorMessage = "无法构造本地 noVNC URL"
                isLoading = false
                return
            }
            AppLogger.shared.info("novnc", "Opening noVNC for \(node)/\(guestType.rawValue)/\(vmid) port=\(ticket.port)")
            consoleURL = url
            isLoading = false
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
            AppLogger.shared.error("novnc", "createVncProxy failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - xterm.js Shell Console

struct XtermConsoleView: View {
    @EnvironmentObject var appState: AppState
    let title: String
    let node: String
    let guestType: PveGuestType?
    let vmid: Int?

    @StateObject private var bridgeHolder = WebViewBridgeHolder()
    @State private var consoleURL: URL?
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var fontSize: Int = 13

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color(red: 0.05, green: 0.07, blue: 0.09)
                if appState.isDemoMode {
                    ScrollView {
                        Text("""
Linux \(node) 6.8.12-5-pve #1 SMP PREEMPT_DYNAMIC x86_64
NodePilot Interactive Demo Terminal (\(title))

root@\(node):~# uptime
 19:08:42 up 42 days,  6:14,  1 user,  load average: 0.48, 0.52, 0.44
root@\(node):~# pveversion
pve-manager/8.3.2/3e76eec21c4a14a7 (running kernel: 6.8.12-5-pve)
root@\(node):~# _
""")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Color(red: 0.53, green: 0.94, blue: 0.67))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
                } else if isLoading {
                    ProgressView("正在建立 Proxmox Shell 隧道…")
                        .tint(.white)
                        .foregroundStyle(.white)
                } else if let err = errorMessage {
                    VStack(spacing: 12) {
                        Text(err)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                        Button("重试") {
                            Task { await loadTerm() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                } else if let url = consoleURL {
                    ConsoleWebView(url: url, coordinatorRef: bridgeHolder)
                }
            }

            // Native iOS mobile shortcut bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    keyPill("ESC", seq: "\\x1b")
                    keyPill("TAB", seq: "\\t")
                    keyPill("Ctrl+C", seq: "\\x03")
                    keyPill("Ctrl+D", seq: "\\x04")
                    keyPill("Ctrl+L", seq: "\\x0c")
                    keyPill("↑", seq: "\\x1b[A")
                    keyPill("↓", seq: "\\x1b[B")
                    keyPill("←", seq: "\\x1b[D")
                    keyPill("→", seq: "\\x1b[C")
                    Button("粘贴") {
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            let escaped = jsEscape(text)
                            bridgeHolder.eval("window.pveTerm?.sendRaw(\(escaped))")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .background(Color(red: 0.09, green: 0.11, blue: 0.14))
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    fontSize = max(9, fontSize - 1)
                    bridgeHolder.eval("window.pveTerm?.setFontSize(\(fontSize))")
                } label: {
                    Image(systemName: "textformat.size.smaller")
                }
                Button {
                    fontSize = min(22, fontSize + 1)
                    bridgeHolder.eval("window.pveTerm?.setFontSize(\(fontSize))")
                } label: {
                    Image(systemName: "textformat.size.larger")
                }
                Button {
                    Task { await loadTerm() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
            }
        }
        .task { await loadTerm() }
    }

    private func keyPill(_ label: String, seq: String) -> some View {
        Button(label) {
            bridgeHolder.eval("window.pveTerm?.sendRaw('\(seq)')")
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
    }

    private func jsEscape(_ raw: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [raw]),
           let arr = String(data: data, encoding: .utf8),
           arr.count >= 2 {
            return String(arr.dropFirst().dropLast())
        }
        return "\"\""
    }

    private func loadTerm() async {
        if appState.isDemoMode {
            isLoading = false
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            let ticket = try await appState.pveAPI.createTermProxy(node: node, type: guestType, vmid: vmid)
            let path: String
            if let guestType, let vmid {
                path = "/api2/json/nodes/\(node)/\(guestType.rawValue)/\(vmid)/vncwebsocket"
            } else {
                path = "/api2/json/nodes/\(node)/vncwebsocket"
            }
            guard let url = appState.bridge.buildXtermURL(
                targetPath: path,
                termPort: ticket.port,
                termTicket: ticket.ticket,
                user: ticket.user
            ) else {
                errorMessage = "无法构造本地终端 URL"
                isLoading = false
                return
            }
            AppLogger.shared.info("xterm", "Opening xterm for \(path) port=\(ticket.port)")
            consoleURL = url
            isLoading = false
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
            AppLogger.shared.error("xterm", "createTermProxy failed: \(error.localizedDescription)")
        }
    }
}
