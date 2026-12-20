//
//  ShellMultiTerminalView.swift
//  OmniDesk
//
//  Multi-tab concurrent interactive SSH terminal (Tab 2) backed by SwiftTerm + Go WebSocket PTY.
//  Preserves terminal screen buffer and session state when switching tabs.
//

import SwiftTerm
import SwiftUI
import UIKit

struct ShellMultiTerminalView: View {
    @EnvironmentObject var store: ShellPilotStore
    @ObservedObject private var extraKeyStore = SSHExtraKeyStore.shared

    @State private var showSnippetsSheet: Bool = false
    @State private var toastText: String? = nil

    var body: some View {
        NavigationStack {
            Group {
                if store.terminalTabs.isEmpty {
                    emptyTerminalsView
                } else if let activeTab = store.activeTerminalTab {
                    ShellActiveTerminalWorkspace(
                        tab: activeTab,
                        extraKeyStore: extraKeyStore,
                        showSnippetsSheet: $showSnippetsSheet,
                        toastText: $toastText
                    )
                }
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .toolbar(store.terminalTabs.isEmpty ? .visible : .hidden, for: .navigationBar)
            .navigationTitle("SSH 终端")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if store.terminalTabs.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        WorkspaceSwitcherButton()
                    }
                }
            }
            .sheet(isPresented: $showSnippetsSheet) {
                ShellTerminalSnippetsDrawer { snippet in
                    if let tab = store.activeTerminalTab {
                        let payload = snippet.sendEnter ? (snippet.command + "\n") : snippet.command
                        tab.sendText(payload)
                        showToast("已发送：\(snippet.title)")
                    }
                }
                .environmentObject(store)
            }
        }
    }

    private var emptyTerminalsView: some View {
        ScrollView {
            VStack(spacing: 16) {
                TailscaleStatusBanner()

                VStack(spacing: 12) {
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(Color.mint)
                    Text("暂无活跃终端会话")
                        .font(.headline)
                    Text("可同时打开多个 SSH 标签页并随时切换，后台标签页保持连接不中断。")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .pveCard(padding: 22, cornerRadius: 20)

                if !store.hosts.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("快速连接主机")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                            .padding(.horizontal, 4)

                        ForEach(store.hosts.prefix(8)) { host in
                            Button {
                                store.openTerminal(for: host, forceNewTab: true)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "play.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color.mint)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(host.displayName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Color.primary)
                                        Text(host.endpointSubtitle)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(Color.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                }
                                .pveCard(padding: 12, cornerRadius: 16)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(16)
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastText = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if toastText == text {
                    toastText = nil
                }
            }
        }
    }
}

// MARK: - Active Terminal Tab Container

private struct ShellActiveTerminalWorkspace: View {
    @EnvironmentObject var store: ShellPilotStore
    @ObservedObject var tab: ShellTerminalTab
    @ObservedObject var extraKeyStore: SSHExtraKeyStore

    @Binding var showSnippetsSheet: Bool
    @Binding var toastText: String?

    var body: some View {
        let theme = tab.activeTheme
        VStack(spacing: 0) {
            // Top multi-tab strip
            topTabBar(theme: theme)

            // Main terminal canvas + status overlays
            ZStack {
                theme.backgroundColor

                ShellTerminalRepresentable(tab: tab)
                    .id(tab.id)

                if case .connecting = tab.state {
                    statusOverlayCard(
                        icon: "bolt.horizontal.circle.fill",
                        tint: .mint,
                        title: "正在连接 \(tab.title)",
                        subtitle: "正在通过内置 Go SSH 引擎协商通道与 PTY…",
                        showSpinner: true,
                        primaryTitle: nil,
                        primaryAction: nil
                    )
                } else if case .disconnected(let reason) = tab.state {
                    statusOverlayCard(
                        icon: "wifi.slash",
                        tint: .orange,
                        title: "终端连接已断开",
                        subtitle: reason,
                        showSpinner: false,
                        primaryTitle: "重新连接",
                        primaryAction: { tab.reconnect() }
                    )
                } else if case .hostKeyMismatch(let info) = tab.state {
                    hostKeyMismatchOverlay(info: info)
                }

                if let toastText {
                    VStack {
                        Text(toastText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(Color.black.opacity(0.78)))
                            .padding(.top, 12)
                        Spacer()
                    }
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Mobile Extra Keys Toolbar
            extraKeysBar(theme: theme)
        }
        .background(theme.backgroundColor.ignoresSafeArea())
    }

    private func topTabBar(theme: SSHTerminalTheme) -> some View {
        HStack(spacing: 8) {
            WorkspaceSwitcherButton()
                .scaleEffect(0.88)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.terminalTabs) { item in
                        ShellTerminalTabPill(
                            tab: item,
                            isSelected: item.id == store.activeTerminalTabId,
                            theme: theme,
                            onSelect: {
                                store.activeTerminalTabId = item.id
                            },
                            onClose: {
                                store.closeTerminalTab(item.id)
                            }
                        )
                    }
                }
                .padding(.vertical, 4)
            }

            // New tab menu
            Menu {
                if store.hosts.isEmpty {
                    Text("请先在「主机」页添加主机")
                } else {
                    Section("在新标签页打开") {
                        ForEach(store.hosts) { host in
                            Button {
                                store.openTerminal(for: host, forceNewTab: true)
                            } label: {
                                Label(host.displayName, systemImage: "terminal")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(theme.foregroundColor)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(theme.foregroundColor.opacity(0.14)))
            }

            // Active tab actions menu
            Menu {
                Section("\(tab.title) · \(tab.state.shortLabel)") {
                    Button {
                        tab.reconnect()
                    } label: {
                        Label("重新连接", systemImage: "arrow.clockwise")
                    }

                    Button {
                        showSnippetsSheet = true
                    } label: {
                        Label("快捷命令片段", systemImage: "text.badge.star")
                    }

                    if let host = store.hosts.first(where: { $0.id == tab.hostId }) {
                        Button {
                            store.openSFTP(for: host)
                        } label: {
                            Label("打开此主机的 SFTP", systemImage: "folder.fill")
                        }
                    }
                }

                Section("字号 (\(Int(tab.fontSize)) pt)") {
                    Button {
                        tab.adjustFontSize(delta: 1)
                    } label: {
                        Label("放大字体", systemImage: "plus.magnifyingglass")
                    }
                    Button {
                        tab.adjustFontSize(delta: -1)
                    } label: {
                        Label("缩小字体", systemImage: "minus.magnifyingglass")
                    }
                }

                Section("终端配色") {
                    ForEach(SSHTerminalTheme.all) { candidate in
                        Button {
                            tab.setTheme(candidate.id)
                        } label: {
                            HStack {
                                Text(candidate.name)
                                if candidate.id == tab.activeThemeId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }

                Divider()

                Button(role: .destructive) {
                    store.closeTerminalTab(tab.id)
                } label: {
                    Label("关闭当前标签页", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17))
                    .foregroundStyle(theme.foregroundColor)
                    .frame(width: 28, height: 28)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(theme.backgroundColor.opacity(0.96))
        .overlay(
            Rectangle()
                .fill(theme.foregroundColor.opacity(0.14))
                .frame(height: 0.5),
            alignment: .bottom
        )
    }

    private func extraKeysBar(theme: SSHTerminalTheme) -> some View {
        HStack(spacing: 0) {
            Button {
                showSnippetsSheet = true
            } label: {
                Image(systemName: "text.badge.star")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.mint)
                    .frame(width: 38, height: 34)
            }

            Divider()
                .frame(height: 22)
                .background(theme.foregroundColor.opacity(0.18))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(extraKeyStore.keys) { key in
                        extraKeyButtonView(for: key, theme: theme)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }

            Divider()
                .frame(height: 22)
                .background(theme.foregroundColor.opacity(0.18))

            Button {
                toggleKeyboard()
            } label: {
                Image(systemName: "keyboard.chevron.compact.down")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.85))
                    .frame(width: 38, height: 34)
            }
        }
        .background(theme.backgroundColor.opacity(0.96))
        .overlay(
            Rectangle()
                .fill(theme.foregroundColor.opacity(0.14))
                .frame(height: 0.5),
            alignment: .top
        )
    }

    @ViewBuilder
    private func extraKeyButtonView(for key: SSHExtraKeyItem, theme: SSHTerminalTheme) -> some View {
        switch key.kind {
        case .ctrlModifier:
            extraKeyButton(
                tab.ctrlLocked ? "\(key.label)*" : key.label,
                highlighted: tab.ctrlActive || tab.ctrlLocked,
                theme: theme
            ) {
                tab.toggleCtrlModifier()
            }
        case .altModifier:
            extraKeyButton(key.label, highlighted: tab.altActive, theme: theme) {
                tab.toggleAltModifier()
            }
        case .paste:
            extraKeyButton(key.label, highlighted: false, theme: theme) {
                if let text = UIPasteboard.general.string, !text.isEmpty {
                    tab.sendText(text)
                    showLocalToast("已粘贴")
                }
            }
        case .rawBytes(let bytes):
            extraKeyButton(key.label, highlighted: false, theme: theme) {
                tab.sendBytes(bytes)
            }
        case .text(let str):
            extraKeyButton(key.label, highlighted: false, theme: theme) {
                tab.sendText(str)
            }
        }
    }

    private func extraKeyButton(
        _ label: String,
        highlighted: Bool,
        theme: SSHTerminalTheme,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(label)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(highlighted ? Color.black : theme.foregroundColor)
                .padding(.horizontal, 10)
                .frame(minWidth: 34, minHeight: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(highlighted ? Color.mint : theme.foregroundColor.opacity(0.12))
                )
        }
    }

    private func statusOverlayCard(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String,
        showSpinner: Bool,
        primaryTitle: String?,
        primaryAction: (() -> Void)?
    ) -> some View {
        VStack(spacing: 12) {
            if showSpinner {
                ProgressView()
                    .tint(tint)
                    .scaleEffect(1.1)
            } else {
                Image(systemName: icon)
                    .font(.system(size: 32))
                    .foregroundStyle(tint)
            }
            Text(title)
                .font(.headline)
                .foregroundStyle(Color.primary)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)

            if let primaryTitle, let primaryAction {
                Button(action: primaryAction) {
                    Text(primaryTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.mint))
                }
                .padding(.top, 4)
            }
        }
        .padding(22)
        .frame(maxWidth: 320)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(AppTheme.cardElevated.opacity(0.95))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(tint.opacity(0.35), lineWidth: 1)
                )
        )
        .shadow(radius: 12)
        .padding(20)
    }

    private func hostKeyMismatchOverlay(info: ShellHostKeyMismatchInfo) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.title2)
                    .foregroundStyle(Color.orange)
                Text("主机密钥指纹发生变更")
                    .font(.headline)
                    .foregroundStyle(Color.primary)
            }

            Text("目标主机 \(info.hostAddress) 的 SSH 公钥指纹与上次记录不一致（常见于重装系统或更换容器，也可能存在中间人风险）。")
                .font(.caption)
                .foregroundStyle(Color.secondary)

            VStack(alignment: .leading, spacing: 6) {
                Text("原指纹")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Text(info.expectedFingerprint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color.primary)
                    .textSelection(.enabled)

                Text("新指纹 (\(info.keyType))")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.orange)
                    .padding(.top, 4)
                Text(info.actualFingerprint)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color.orange)
                    .textSelection(.enabled)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(AppTheme.canvas)
            )

            HStack(spacing: 10) {
                Button {
                    store.closeTerminalTab(tab.id)
                } label: {
                    Text("取消连接")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.secondary.opacity(0.2)))
                        .foregroundStyle(Color.primary)
                }

                Button {
                    tab.reconnect(trustChangedHostKey: true)
                } label: {
                    Text("信任并重连")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.orange))
                        .foregroundStyle(Color.black)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: 340)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(AppTheme.cardElevated.opacity(0.97))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color.orange.opacity(0.5), lineWidth: 1)
                )
        )
        .shadow(radius: 14)
        .padding(20)
    }

    private func toggleKeyboard() {
        let tv = tab.ensureTerminalView()
        if tv.isFirstResponder {
            _ = tv.resignFirstResponder()
        } else {
            _ = tv.becomeFirstResponder()
        }
    }

    private func showLocalToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastText = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if toastText == text {
                    toastText = nil
                }
            }
        }
    }
}

// MARK: - Tab Pill

private struct ShellTerminalTabPill: View {
    @ObservedObject var tab: ShellTerminalTab
    let isSelected: Bool
    let theme: SSHTerminalTheme
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tab.state.statusColor)
                .frame(width: 7, height: 7)

            Text(tab.title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? theme.foregroundColor : theme.foregroundColor.opacity(0.65))
                .lineLimit(1)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(theme.foregroundColor.opacity(0.6))
                    .frame(width: 16, height: 16)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule().fill(
                isSelected
                    ? Color.mint.opacity(0.24)
                    : theme.foregroundColor.opacity(0.08)
            )
        )
        .overlay(
            Capsule().stroke(
                isSelected ? Color.mint.opacity(0.65) : Color.clear,
                lineWidth: 1
            )
        )
        .contentShape(Capsule())
        .onTapGesture(perform: onSelect)
    }
}

// MARK: - SwiftTerm Container Representable (Preserves Tab TerminalView)

private struct ShellTerminalRepresentable: UIViewRepresentable {
    @ObservedObject var tab: ShellTerminalTab

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab)
    }

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        container.backgroundColor = tab.activeTheme.backgroundUIColor
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        container.addGestureRecognizer(pinch)
        attachTerminal(into: container)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.tab = tab
        uiView.backgroundColor = tab.activeTheme.backgroundUIColor
        attachTerminal(into: uiView)
        tab.applyThemeAndFont()
    }

    private func attachTerminal(into container: UIView) {
        let tv = tab.ensureTerminalView()
        if tv.superview !== container {
            tv.removeFromSuperview()
            tv.frame = container.bounds
            tv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(tv)
        }
    }

    final class Coordinator: NSObject {
        weak var tab: ShellTerminalTab?
        private var startFontSize: Double = 14.0

        init(tab: ShellTerminalTab) {
            self.tab = tab
        }

        @objc func handlePinch(_ gr: UIPinchGestureRecognizer) {
            guard let tab else { return }
            switch gr.state {
            case .began:
                startFontSize = tab.fontSize
            case .changed:
                let scaled = max(10.0, min(26.0, (startFontSize * Double(gr.scale)).rounded()))
                if scaled != tab.fontSize {
                    Task { @MainActor in
                        tab.fontSize = scaled
                        tab.applyThemeAndFont()
                    }
                }
            default:
                break
            }
        }
    }
}

// MARK: - Snippets Quick Drawer

private struct ShellTerminalSnippetsDrawer: View {
    @EnvironmentObject var store: ShellPilotStore
    @Environment(\.dismiss) private var dismiss
    let onRun: (ShellSnippet) -> Void

    private var grouped: [(group: String, items: [ShellSnippet])] {
        let dict = Dictionary(grouping: store.snippets) { $0.normalizedGroup }
        return dict.keys.sorted().map { ($0, dict[$0] ?? []) }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(grouped, id: \.group) { section in
                    Section(section.group) {
                        ForEach(section.items) { snippet in
                            Button {
                                onRun(snippet)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(snippet.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Color.primary)
                                        Spacer()
                                        Image(systemName: "paperplane.fill")
                                            .font(.caption)
                                            .foregroundStyle(Color.mint)
                                    }
                                    Text(snippet.command)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(2)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }
            .navigationTitle("快捷命令片段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
