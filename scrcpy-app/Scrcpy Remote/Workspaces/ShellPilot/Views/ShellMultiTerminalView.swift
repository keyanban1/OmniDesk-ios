//
//  ShellMultiTerminalView.swift
//  OmniDesk
//
//  Multi-tab concurrent interactive SSH terminal (Tab 2) backed by SwiftTerm + Go WebSocket PTY.
//  Preserves terminal screen buffer and session state when switching tabs.
//

import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

struct ShellMultiTerminalView: View {
    @EnvironmentObject var store: ShellPilotStore
    @ObservedObject private var extraKeyStore = SSHExtraKeyStore.shared

    @State private var toastText: String? = nil
    @State private var showCloseAllAlert: Bool = false

    var body: some View {
        NavigationStack {
            sessionsOverviewList
                .background(AppTheme.canvas.ignoresSafeArea())
                .navigationTitle("SSH 终端")
                .navigationBarTitleDisplayMode(.large)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        WorkspaceSwitcherButton()
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if !store.hosts.isEmpty {
                            Menu {
                                Section("新建终端会话") {
                                    ForEach(store.hosts) { host in
                                        Button {
                                            store.openTerminal(for: host, forceNewTab: true)
                                        } label: {
                                            Label(host.displayName, systemImage: "terminal")
                                        }
                                    }
                                }
                            } label: {
                                Image(systemName: "plus")
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                }
                .navigationDestination(isPresented: $store.isTerminalPresented) {
                    if let activeTab = store.activeTerminalTab {
                        ShellActiveTerminalWorkspace(
                            tab: activeTab,
                            extraKeyStore: extraKeyStore,
                            toastText: $toastText
                        )
                        .toolbar(.hidden, for: .tabBar)
                        .toolbar(.hidden, for: .navigationBar)
                    } else {
                        Color.clear.onAppear {
                            store.isTerminalPresented = false
                        }
                    }
                }
                .alert("关闭全部终端会话", isPresented: $showCloseAllAlert) {
                    Button("取消", role: .cancel) {}
                    Button("全部关闭", role: .destructive) {
                        store.closeAllTerminalTabs()
                    }
                } message: {
                    Text("确定断开并关闭当前全部 \(store.terminalTabs.count) 个终端会话吗？")
                }
        }
    }

    private var sessionsOverviewList: some View {
        ScrollView {
            VStack(spacing: 16) {
                TailscaleStatusBanner()

                if store.terminalTabs.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "terminal.fill")
                            .font(.system(size: 38))
                            .foregroundStyle(Color.mint)
                        Text("暂无运行中的终端会话")
                            .font(.headline)
                        Text("可同时保持多个 SSH 后台会话不断连；进入终端后点左上角「‹ 列表」可随时返回此处。")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .pveCard(padding: 22, cornerRadius: 20)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("活跃终端会话 (\(store.terminalTabs.count))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                            Spacer()
                            Button {
                                if store.terminalTabs.count > 1 {
                                    showCloseAllAlert = true
                                } else if let only = store.terminalTabs.first {
                                    store.closeTerminalTab(only.id)
                                }
                            } label: {
                                Text("关闭全部")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color.red)
                            }
                        }
                        .padding(.horizontal, 4)

                        ForEach(store.terminalTabs) { tab in
                            ShellTerminalSessionCard(
                                tab: tab,
                                host: store.hosts.first(where: { $0.id == tab.hostId }),
                                isCurrent: tab.id == store.activeTerminalTabId,
                                onOpen: {
                                    store.presentTerminalTab(tab.id)
                                },
                                onReconnect: {
                                    tab.reconnect()
                                    store.presentTerminalTab(tab.id)
                                },
                                onClose: {
                                    store.closeTerminalTab(tab.id)
                                }
                            )
                        }
                    }
                }

                if !store.hosts.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("快速连接主机")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                            .padding(.horizontal, 4)

                        ForEach(store.hosts) { host in
                            Button {
                                store.openTerminal(for: host, forceNewTab: false)
                            } label: {
                                HStack(spacing: 12) {
                                    ShellOSBadgeView(
                                        vendorId: host.osVendorId,
                                        isConnected: store.terminalTabs.contains(where: { $0.hostId == host.id && $0.state.isConnected }),
                                        size: 38
                                    )
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(host.displayName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Color.primary)
                                            .lineLimit(1)
                                        Text(host.endpointSubtitle)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(Color.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "play.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.mint)
                                        .frame(width: 28, height: 28)
                                        .background(Circle().fill(Color.mint.opacity(0.14)))
                                }
                                .pveCard(padding: 12, cornerRadius: 16)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button {
                                    store.openTerminal(for: host, forceNewTab: false)
                                } label: {
                                    Label("连接终端", systemImage: "terminal.fill")
                                }
                                Button {
                                    store.openTerminal(for: host, forceNewTab: true)
                                } label: {
                                    Label("在新会话中打开", systemImage: "plus.rectangle.on.rectangle")
                                }
                                Button {
                                    store.openSFTP(for: host)
                                } label: {
                                    Label("打开 SFTP 文件", systemImage: "folder.fill")
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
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

// MARK: - Active Session Overview Card

private struct ShellTerminalSessionCard: View {
    @ObservedObject var tab: ShellTerminalTab
    let host: ShellHostProfile?
    let isCurrent: Bool
    let onOpen: () -> Void
    let onReconnect: () -> Void
    let onClose: () -> Void

    private var subtitleText: String {
        let title = tab.terminalTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        if case .connected(_, let addr) = tab.state, !addr.isEmpty {
            return addr
        }
        return host?.endpointSubtitle ?? ""
    }

    var body: some View {
        HStack(spacing: 12) {
            ShellOSBadgeView(
                vendorId: host?.osVendorId ?? "",
                isConnected: tab.state.isConnected,
                size: 40
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(tab.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)

                    Text(tab.state.shortLabel)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(tab.state.statusColor.opacity(0.18)))
                        .foregroundStyle(tab.state.statusColor)
                }

                if !subtitleText.isEmpty {
                    Text(subtitleText)
                        .font(.caption.monospaced())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if case .disconnected = tab.state {
                Button(action: onReconnect) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.mint)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Color.mint.opacity(0.15)))
                }
                .buttonStyle(.plain)
            }

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.secondary.opacity(0.14)))
            }
            .buttonStyle(.plain)
        }
        .pveCard(padding: 13, cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(isCurrent ? Color.mint.opacity(0.45) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
    }
}

// MARK: - Active Terminal Tab Container

private struct ShellActiveTerminalWorkspace: View {
    @EnvironmentObject var store: ShellPilotStore
    @ObservedObject var tab: ShellTerminalTab
    @ObservedObject var extraKeyStore: SSHExtraKeyStore

    @Binding var toastText: String?
    @State private var isToolboxPanelVisible: Bool = false
    @State private var selectedToolboxTab: ShellTerminalPanelTab = .keypad
    @State private var showTranscriptSearch: Bool = false
    @State private var exportLogURL: URL? = nil
    @State private var showExportSheet: Bool = false

    var body: some View {
        let theme = tab.activeTheme
        VStack(spacing: 0) {
            // Top multi-tab strip
            topTabBar(theme: theme)

            // Main terminal canvas + status overlays
            ZStack {
                theme.backgroundColor

                ShellTerminalRepresentable(tab: tab) {
                    tab.sendBytes([0x09])
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showLocalToast("Tab 补全")
                }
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
                    let matchedHost = store.hosts.first(where: { $0.id == tab.hostId })
                    statusOverlayCard(
                        icon: "wifi.slash",
                        tint: .orange,
                        title: "终端连接已断开",
                        subtitle: reason,
                        showSpinner: false,
                        primaryTitle: "重新连接",
                        primaryAction: { tab.reconnect() },
                        secondaryTitle: matchedHost != nil ? "修改账号密码" : nil,
                        secondaryAction: matchedHost.map { host in
                            {
                                store.promptCredentials(
                                    for: host,
                                    destination: .terminal(forceNewTab: false),
                                    reason: "请核对或更新该主机的 SSH 登录凭据"
                                )
                            }
                        }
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

            // Inline 4-Tab Multi-Function Panel (replaces keyboard area while keeping terminal visible)
            if isToolboxPanelVisible {
                ShellTerminalToolboxPanel(
                    tab: tab,
                    selectedTab: $selectedToolboxTab,
                    onToast: { msg in showLocalToast(msg) },
                    onSwitchToKeyboard: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isToolboxPanelVisible = false
                        }
                        tab.ensureTerminalView().showSystemKeyboard()
                    }
                )
                .environmentObject(store)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(theme.backgroundColor.ignoresSafeArea())
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            if isToolboxPanelVisible {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isToolboxPanelVisible = false
                }
            }
        }
        .sheet(isPresented: $showTranscriptSearch) {
            ShellTerminalSearchSheet(tab: tab) { copiedMsg in
                showLocalToast(copiedMsg)
            }
        }
        .sheet(isPresented: $showExportSheet) {
            if let url = exportLogURL {
                ShareSheet(activityItems: [url])
            }
        }
    }

    private func topTabBar(theme: SSHTerminalTheme) -> some View {
        HStack(spacing: 10) {
            // Back to Terminal Sessions Overview List (keeps sessions alive in background)
            Button {
                store.dismissTerminalToList()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .bold))
                    Text("列表")
                        .font(.subheadline.weight(.semibold))
                    if store.terminalTabs.count > 1 {
                        Text("\(store.terminalTabs.count)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.mint.opacity(0.24)))
                            .foregroundStyle(Color.mint)
                    }
                }
                .foregroundStyle(theme.foregroundColor)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(theme.foregroundColor.opacity(0.10))
                )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            // Center Session Switcher Menu
            Menu {
                Section("切换活跃终端 (\(store.terminalTabs.count))") {
                    ForEach(store.terminalTabs) { item in
                        Button {
                            store.activeTerminalTabId = item.id
                        } label: {
                            HStack {
                                Text("\(item.title) · \(item.state.shortLabel)")
                                if item.id == tab.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }

                Divider()

                Button {
                    store.dismissTerminalToList()
                } label: {
                    Label("查看全部终端列表", systemImage: "rectangle.stack")
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(tab.state.statusColor)
                        .frame(width: 8, height: 8)
                    Text(tab.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(theme.foregroundColor)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(theme.foregroundColor.opacity(0.65))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(theme.foregroundColor.opacity(0.10))
                )
            }

            Spacer(minLength: 4)

            // New session menu
            Menu {
                if store.hosts.isEmpty {
                    Text("请先在「主机」页添加主机")
                } else {
                    Section("新建终端会话") {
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
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(theme.foregroundColor)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(theme.foregroundColor.opacity(0.12)))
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
                        openToolboxPanel(to: .snippets)
                    } label: {
                        Label("快捷命令片段", systemImage: "text.badge.star")
                    }

                    Button {
                        tab.resignKeyboard()
                        showTranscriptSearch = true
                    } label: {
                        Label("搜索终端输出", systemImage: "magnifyingglass")
                    }

                    Button {
                        if let url = tab.exportTranscriptFile() {
                            exportLogURL = url
                            showExportSheet = true
                        } else {
                            showLocalToast("暂无可导出的输出")
                        }
                    } label: {
                        Label("导出终端日志 (.log)", systemImage: "square.and.arrow.up")
                    }

                    Button {
                        UIPasteboard.general.string = tab.currentTranscript
                        showLocalToast("已复制全部终端输出")
                    } label: {
                        Label("复制全部输出", systemImage: "doc.on.doc")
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

                Divider()

                Button(role: .destructive) {
                    store.closeTerminalTab(tab.id)
                } label: {
                    Label("关闭当前会话", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 18))
                    .foregroundStyle(theme.foregroundColor)
                    .frame(width: 30, height: 30)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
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
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                toggleToolboxPanel()
            } label: {
                Image(systemName: isToolboxPanelVisible ? "chevron.down" : "square.grid.2x2.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isToolboxPanelVisible ? Color.black : Color.mint)
                    .frame(width: 34, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isToolboxPanelVisible ? Color.mint : Color.mint.opacity(0.14))
                    )
                    .padding(.horizontal, 5)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("多功能面板")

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
            if Self.isRepeatableSequence(str) {
                ShellScrollSafeRepeatKeyButton(
                    label: key.label,
                    theme: theme
                ) {
                    tab.sendText(str)
                }
            } else {
                extraKeyButton(key.label, highlighted: false, theme: theme) {
                    tab.sendText(str)
                }
            }
        }
    }

    private static func isRepeatableSequence(_ seq: String) -> Bool {
        switch seq {
        case "\u{1B}[A", "\u{1B}[B", "\u{1B}[C", "\u{1B}[D",
             "\u{1B}[3~", "\u{1B}[5~", "\u{1B}[6~":
            return true
        default:
            return false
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
        primaryAction: (() -> Void)?,
        secondaryTitle: String? = nil,
        secondaryAction: (() -> Void)? = nil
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
                HStack(spacing: 10) {
                    if let secondaryTitle, let secondaryAction {
                        Button(action: secondaryAction) {
                            Text(secondaryTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.mint)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(Color.mint.opacity(0.15)))
                        }
                    }
                    Button(action: primaryAction) {
                        Text(primaryTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.black)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(Color.mint))
                    }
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

    private func toggleToolboxPanel() {
        if isToolboxPanelVisible {
            withAnimation(.easeInOut(duration: 0.2)) {
                isToolboxPanelVisible = false
            }
        } else {
            tab.resignKeyboard()
            withAnimation(.easeInOut(duration: 0.2)) {
                isToolboxPanelVisible = true
            }
        }
    }

    private func openToolboxPanel(to panelTab: ShellTerminalPanelTab) {
        selectedToolboxTab = panelTab
        tab.resignKeyboard()
        withAnimation(.easeInOut(duration: 0.2)) {
            isToolboxPanelVisible = true
        }
    }

    private func toggleKeyboard() {
        let tv = tab.ensureTerminalView()
        if isToolboxPanelVisible {
            withAnimation(.easeInOut(duration: 0.2)) {
                isToolboxPanelVisible = false
            }
            tv.hideSystemKeyboard()
        } else if tv.isSystemKeyboardActive {
            tv.hideSystemKeyboard()
        } else {
            tv.showSystemKeyboard()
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

// MARK: - Selection Magnifying Loupe & Touch Observer

fileprivate final class ShellLoupeTouchObserverGestureRecognizer: UIGestureRecognizer {
    var onTouchEvent: (@MainActor (UITouch, UIGestureRecognizer.State, Int) -> Void)?
    private weak var trackedTouch: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let totalTouches = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        if totalTouches > 1 {
            if let existing = trackedTouch {
                onTouchEvent?(existing, .cancelled, totalTouches)
            }
            trackedTouch = nil
            state = .failed
            return
        }
        guard trackedTouch == nil, let touch = touches.first else { return }
        trackedTouch = touch
        state = .began
        onTouchEvent?(touch, .began, totalTouches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        let totalTouches = event.allTouches?.filter { $0.phase != .ended && $0.phase != .cancelled }.count ?? touches.count
        guard let tracked = trackedTouch else { return }
        if totalTouches > 1 {
            onTouchEvent?(tracked, .cancelled, totalTouches)
            trackedTouch = nil
            state = .cancelled
            return
        }
        guard touches.contains(tracked) else { return }
        state = .changed
        onTouchEvent?(tracked, .changed, totalTouches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        onTouchEvent?(tracked, .ended, 0)
        trackedTouch = nil
        state = .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        guard let tracked = trackedTouch, touches.contains(tracked) else { return }
        onTouchEvent?(tracked, .cancelled, 0)
        trackedTouch = nil
        state = .cancelled
    }

    override func reset() {
        super.reset()
        trackedTouch = nil
    }
}

fileprivate final class ShellSelectionLoupeView: UIView {
    private let loupeSize = CGSize(width: 152, height: 64)
    private let zoomScale: CGFloat = 1.85
    private let imageView = UIImageView()
    private let borderLayer = CAShapeLayer()
    private let topTick = UIView()
    private let bottomTick = UIView()
    private var isLoupeVisible = false
    private var lastRenderTime: CFAbsoluteTime = 0
    private var pendingRenderWorkItem: DispatchWorkItem?

    override init(frame: CGRect) {
        super.init(frame: CGRect(origin: .zero, size: CGSize(width: 152, height: 64)))
        isUserInteractionEnabled = false
        isHidden = true
        alpha = 0

        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.32
        layer.shadowRadius = 11
        layer.shadowOffset = CGSize(width: 0, height: 5)

        let cornerRadius = loupeSize.height * 0.5
        imageView.frame = bounds
        imageView.contentMode = .scaleToFill
        imageView.layer.cornerRadius = cornerRadius
        imageView.layer.masksToBounds = true
        addSubview(imageView)

        borderLayer.frame = bounds
        borderLayer.path = UIBezierPath(roundedRect: bounds.insetBy(dx: 0.6, dy: 0.6), cornerRadius: cornerRadius - 0.6).cgPath
        borderLayer.fillColor = UIColor.clear.cgColor
        borderLayer.lineWidth = 1.25
        layer.addSublayer(borderLayer)

        let tickColor = UIColor.systemMint.withAlphaComponent(0.92)
        topTick.frame = CGRect(x: loupeSize.width * 0.5 - 1.0, y: 2, width: 2.0, height: 6.5)
        topTick.layer.cornerRadius = 1.0
        topTick.backgroundColor = tickColor
        addSubview(topTick)

        bottomTick.frame = CGRect(x: loupeSize.width * 0.5 - 1.0, y: loupeSize.height - 8.5, width: 2.0, height: 6.5)
        bottomTick.layer.cornerRadius = 1.0
        bottomTick.backgroundColor = tickColor
        addSubview(bottomTick)

        applyTheme(isDark: true)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(isDark: Bool) {
        borderLayer.strokeColor = isDark
            ? UIColor.white.withAlphaComponent(0.32).cgColor
            : UIColor.black.withAlphaComponent(0.18).cgColor
        layer.shadowOpacity = isDark ? 0.42 : 0.24
    }

    func update(atHostPoint hostPoint: CGPoint, terminalView: UIView, hostView: UIView, backgroundColor: UIColor) {
        guard hostView.bounds.width > 0, hostView.bounds.height > 0 else { return }
        hostView.bringSubviewToFront(self)

        let halfW = loupeSize.width * 0.5
        let halfH = loupeSize.height * 0.5
        let marginX: CGFloat = 10
        let clampedX = min(max(hostPoint.x, halfW + marginX), max(halfW + marginX, hostView.bounds.width - halfW - marginX))
        let preferredY = hostPoint.y - 70
        let finalY: CGFloat = (preferredY - halfH < 4) ? min(hostView.bounds.height - halfH - 8, hostPoint.y + 66) : preferredY
        center = CGPoint(x: clampedX, y: finalY)

        if !isLoupeVisible {
            isLoupeVisible = true
            isHidden = false
            transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
            UIView.animate(withDuration: 0.14, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.6, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.alpha = 1.0
                self.transform = .identity
            }
        }

        let targetInVisibleTerminal = CGPoint(
            x: hostPoint.x - terminalView.frame.origin.x,
            y: hostPoint.y - terminalView.frame.origin.y
        )

        let now = CFAbsoluteTimeGetCurrent()
        let minInterval: CFAbsoluteTime = 0.032
        pendingRenderWorkItem?.cancel()

        let renderBlock = { [weak self, weak terminalView] in
            guard let self = self, let terminalView = terminalView, self.isLoupeVisible else { return }
            self.lastRenderTime = CFAbsoluteTimeGetCurrent()
            self.renderSnapshot(from: terminalView, visiblePoint: targetInVisibleTerminal, fillColor: backgroundColor)
        }

        if now - lastRenderTime >= minInterval {
            let work = DispatchWorkItem(block: renderBlock)
            pendingRenderWorkItem = work
            DispatchQueue.main.async(execute: work)
        } else {
            let delay = minInterval - (now - lastRenderTime)
            let work = DispatchWorkItem(block: renderBlock)
            pendingRenderWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func hide() {
        pendingRenderWorkItem?.cancel()
        pendingRenderWorkItem = nil
        guard isLoupeVisible else { return }
        isLoupeVisible = false
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.alpha = 0
            self.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
        } completion: { _ in
            if !self.isLoupeVisible {
                self.isHidden = true
                self.imageView.image = nil
            }
        }
    }

    private func renderSnapshot(from terminalView: UIView, visiblePoint: CGPoint, fillColor: UIColor) {
        let tvSize = terminalView.bounds.size
        guard tvSize.width > 1, tvSize.height > 1 else { return }

        let format = UIGraphicsImageRendererFormat()
        format.scale = UIScreen.main.scale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: loupeSize, format: format)
        let snapshot = renderer.image { ctx in
            fillColor.setFill()
            ctx.fill(CGRect(origin: .zero, size: loupeSize))

            // Use drawHierarchy with an explicit scaled viewport rect so UIScrollView contentOffset
            // changes (e.g. when the software keyboard shifts the terminal up) NEVER misalign the loupe.
            if terminalView.window != nil {
                let drawRect = CGRect(
                    x: loupeSize.width * 0.5 - visiblePoint.x * zoomScale,
                    y: loupeSize.height * 0.5 - visiblePoint.y * zoomScale,
                    width: tvSize.width * zoomScale,
                    height: tvSize.height * zoomScale
                )
                if terminalView.drawHierarchy(in: drawRect, afterScreenUpdates: false) {
                    return
                }
            }

            // Fallback to layer.render with scroll contentOffset explicitly compensated.
            let scrollOffset = (terminalView as? UIScrollView)?.contentOffset ?? .zero
            let contentPoint = CGPoint(x: visiblePoint.x + scrollOffset.x, y: visiblePoint.y + scrollOffset.y)
            let cg = ctx.cgContext
            cg.interpolationQuality = .high
            cg.translateBy(x: loupeSize.width * 0.5, y: loupeSize.height * 0.5)
            cg.scaleBy(x: zoomScale, y: zoomScale)
            cg.translateBy(x: -contentPoint.x, y: -contentPoint.y)

            let srcW = loupeSize.width / zoomScale + 4
            let srcH = loupeSize.height / zoomScale + 4
            let clipRect = CGRect(
                x: contentPoint.x - srcW * 0.5,
                y: contentPoint.y - srcH * 0.5,
                width: srcW,
                height: srcH
            )
            cg.clip(to: clipRect)
            terminalView.layer.render(in: cg)
        }
        imageView.image = snapshot
    }
}

fileprivate final class ShellTerminalContainerView: UIView {
    let loupeView = ShellSelectionLoupeView()
    weak var attachedTerminalView: ShellPilotTerminalView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        addSubview(loupeView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let tv = attachedTerminalView, tv.superview === self, tv.frame != bounds {
            tv.frame = bounds
        }
    }

    func attach(_ tv: ShellPilotTerminalView) {
        attachedTerminalView = tv
        if tv.superview !== self {
            tv.removeFromSuperview()
            tv.frame = bounds
            tv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            insertSubview(tv, belowSubview: loupeView)
        } else if tv.frame != bounds {
            tv.frame = bounds
        }
        bringSubviewToFront(loupeView)
    }
}

/// Synthetic ended tap gesture used to invoke SwiftTerm's native `doubleTap(_:)`
/// word/expression selection (`selectWordOrExpression`) directly from a long-press point.
fileprivate final class ShellSyntheticTapGestureRecognizer: UITapGestureRecognizer {
    private weak var syntheticView: UIView?
    private let syntheticPoint: CGPoint

    init(targetView: UIView, pointInTargetView: CGPoint) {
        self.syntheticView = targetView
        self.syntheticPoint = pointInTargetView
        super.init(target: nil, action: nil)
        self.numberOfTapsRequired = 2
        self.numberOfTouchesRequired = 1
    }

    override var view: UIView? {
        syntheticView
    }

    override var state: UIGestureRecognizer.State {
        get { .ended }
        set { /* synthetic ended state */ }
    }

    override func location(in view: UIView?) -> CGPoint {
        guard let target = syntheticView else { return syntheticPoint }
        guard let view else { return target.convert(syntheticPoint, to: nil) }
        if view === target { return syntheticPoint }
        return target.convert(syntheticPoint, to: view)
    }
}

// MARK: - SwiftTerm Container Representable (Preserves Tab TerminalView)

private struct ShellTerminalRepresentable: UIViewRepresentable {
    @ObservedObject var tab: ShellTerminalTab
    let onDoubleTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab, onDoubleTap: onDoubleTap)
    }

    func makeUIView(context: Context) -> ShellTerminalContainerView {
        let container = ShellTerminalContainerView(frame: .zero)
        container.backgroundColor = tab.activeTheme.backgroundUIColor
        container.loupeView.applyTheme(isDark: tab.activeTheme.isDark)

        // Pinch-to-zoom font size gesture
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        pinch.cancelsTouchesInView = false
        container.addGestureRecognizer(pinch)

        // Passive touch observer driving the magnifying loupe while dragging selection handles
        let loupeObserver = ShellLoupeTouchObserverGestureRecognizer()
        loupeObserver.cancelsTouchesInView = false
        loupeObserver.delaysTouchesBegan = false
        loupeObserver.delaysTouchesEnded = false
        loupeObserver.delegate = context.coordinator
        loupeObserver.onTouchEvent = { [weak coordinator = context.coordinator, weak container] touch, state, touchCount in
            guard let coordinator, let container else { return }
            coordinator.handleSelectionLoupeTouch(touch, state: state, touchCount: touchCount, in: container)
        }
        container.addGestureRecognizer(loupeObserver)
        context.coordinator.loupeObserverGesture = loupeObserver

        attachTerminal(into: container, coordinator: context.coordinator)
        return container
    }

    func updateUIView(_ uiView: ShellTerminalContainerView, context: Context) {
        context.coordinator.tab = tab
        context.coordinator.onDoubleTap = onDoubleTap
        uiView.backgroundColor = tab.activeTheme.backgroundUIColor
        uiView.loupeView.applyTheme(isDark: tab.activeTheme.isDark)
        attachTerminal(into: uiView, coordinator: context.coordinator)
        tab.applyThemeAndFont()
    }

    private func attachTerminal(into container: ShellTerminalContainerView, coordinator: Coordinator) {
        let tv = tab.ensureTerminalView()
        tv.inputAccessoryView = nil
        container.attach(tv)
        coordinator.installGesturesIfNeeded(on: tv)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var tab: ShellTerminalTab?
        var onDoubleTap: () -> Void
        weak var doubleTapGesture: UITapGestureRecognizer?
        weak var longPressWordGesture: UILongPressGestureRecognizer?
        weak var loupeObserverGesture: UIGestureRecognizer?
        private var startFontSize: Double = 14.0
        private var loupeTouchStartOffset: CGPoint = .zero
        private var loupeTouchStartPoint: CGPoint = .zero
        private var loupeWasSelectionActiveAtStart: Bool = false
        private var loupeActiveForCurrentTouch: Bool = false
        private var loupeDidTriggerLongPress: Bool = false
        private var loupeArmTask: Task<Void, Never>?

        init(tab: ShellTerminalTab, onDoubleTap: @escaping () -> Void) {
            self.tab = tab
            self.onDoubleTap = onDoubleTap
        }

        @MainActor
        func installGesturesIfNeeded(on tv: ShellPilotTerminalView) {
            if let existing = doubleTapGesture, existing.view === tv,
               let existingLP = longPressWordGesture, existingLP.view === tv {
                return
            }

            if let old = doubleTapGesture {
                old.view?.removeGestureRecognizer(old)
            }
            if let oldLP = longPressWordGesture {
                oldLP.view?.removeGestureRecognizer(oldLP)
            }

            // 1. Double-tap sends Tab (0x09) for shell auto-completion
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            doubleTap.numberOfTouchesRequired = 1
            doubleTap.cancelsTouchesInView = false
            doubleTap.delegate = self

            // 2. Crisp long-press (0.42s) directly selects word/expression & reveals handles + Copy menu
            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.name = "ShellWordSelectLongPress"
            longPress.minimumPressDuration = 0.42
            longPress.allowableMovement = 12
            longPress.cancelsTouchesInView = false
            longPress.delegate = self

            for existing in tv.gestureRecognizers ?? [] {
                if let existingTap = existing as? UITapGestureRecognizer,
                   existingTap.numberOfTapsRequired == 2,
                   existingTap.numberOfTouchesRequired == 1 {
                    existingTap.require(toFail: doubleTap)
                } else if let existingLP = existing as? UILongPressGestureRecognizer,
                          existingLP.name != "ShellWordSelectLongPress" {
                    // Disable SwiftTerm's sluggish 0.7s menu-only longPress so our direct word-select takes over
                    existingLP.isEnabled = false
                }
            }

            tv.addGestureRecognizer(doubleTap)
            tv.addGestureRecognizer(longPress)
            doubleTapGesture = doubleTap
            longPressWordGesture = longPress
        }

        @MainActor
        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            guard gr.state == .began,
                  let tv = gr.view as? ShellPilotTerminalView else { return }

            loupeDidTriggerLongPress = true
            let point = gr.location(in: tv)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()

            // Preserve the exact keyboard visibility state:
            // - If the software keyboard is currently closed, suppress it via dummy inputView
            //   so selection handles & the Copy menu work without popping up the keyboard.
            // - If the software keyboard is already open, keep it open untouched.
            if !tv.isSystemKeyboardActive {
                tv.suppressSystemKeyboard = true
                if tv.isFirstResponder {
                    tv.reloadInputViews()
                }
            }

            // Invoke SwiftTerm's built-in `doubleTap(_:)` word/expression selector at the exact
            // long-press location, temporarily bypassing mouse reporting so selection works even in vim/tmux.
            let doubleTapSel = NSSelectorFromString("doubleTap:")
            if tv.responds(to: doubleTapSel) {
                let prevMouse = tv.allowMouseReporting
                tv.allowMouseReporting = false
                let syntheticTap = ShellSyntheticTapGestureRecognizer(targetView: tv, pointInTargetView: point)
                _ = tv.perform(doubleTapSel, with: syntheticTap)
                tv.allowMouseReporting = prevMouse

                // If a word/phrase was selected, handles & Copy menu are already displayed.
                if tv.isTerminalSelectionActive {
                    return
                }
            }

            // Fallback (e.g. long-pressing on blank space): invoke SwiftTerm's native longPress menu
            // so the user can still Paste or Select All without opening the keyboard.
            let longPressSel = NSSelectorFromString("longPress:")
            if tv.responds(to: longPressSel) {
                _ = tv.perform(longPressSel, with: gr)
            }
        }

        @MainActor
        @objc func handlePinch(_ gr: UIPinchGestureRecognizer) {
            guard let tab else { return }
            switch gr.state {
            case .began:
                startFontSize = tab.fontSize
            case .changed:
                let scaled = max(10.0, min(26.0, (startFontSize * Double(gr.scale)).rounded()))
                if scaled != tab.fontSize {
                    tab.fontSize = scaled
                    tab.applyThemeAndFont()
                }
            default:
                break
            }
        }

        @MainActor
        @objc func handleDoubleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended else { return }
            if let tv = gr.view as? ShellPilotTerminalView, tv.isTerminalSelectionActive {
                return
            }
            onDoubleTap()
        }

        @MainActor
        fileprivate func handleSelectionLoupeTouch(
            _ touch: UITouch,
            state: UIGestureRecognizer.State,
            touchCount: Int,
            in container: ShellTerminalContainerView
        ) {
            guard let tv = container.attachedTerminalView else { return }
            let loupe = container.loupeView
            let pointInHost = touch.location(in: container)
            let bgColor = tab?.activeTheme.backgroundUIColor ?? UIColor.black

            switch state {
            case .began:
                loupeArmTask?.cancel()
                loupeTouchStartOffset = tv.contentOffset
                loupeTouchStartPoint = pointInHost
                loupeWasSelectionActiveAtStart = tv.isTerminalSelectionActive
                loupeActiveForCurrentTouch = false
                loupeDidTriggerLongPress = false

                if loupeWasSelectionActiveAtStart {
                    loupeArmTask = Task { @MainActor [weak self, weak container, weak touch] in
                        try? await Task.sleep(nanoseconds: 140_000_000)
                        guard !Task.isCancelled,
                              let self,
                              let container,
                              let touch,
                              let tv = container.attachedTerminalView else { return }
                        guard touch.phase != .ended, touch.phase != .cancelled else { return }
                        let scrolled = abs(tv.contentOffset.y - self.loupeTouchStartOffset.y) > 2.0
                            || abs(tv.contentOffset.x - self.loupeTouchStartOffset.x) > 2.0
                        guard !scrolled, tv.isTerminalSelectionActive else { return }
                        self.loupeActiveForCurrentTouch = true
                        let bg = self.tab?.activeTheme.backgroundUIColor ?? UIColor.black
                        container.loupeView.update(
                            atHostPoint: touch.location(in: container),
                            terminalView: tv,
                            hostView: container,
                            backgroundColor: bg
                        )
                    }
                }

            case .changed:
                if touchCount > 1 {
                    loupeArmTask?.cancel()
                    loupeActiveForCurrentTouch = false
                    loupe.hide()
                    return
                }

                let scrolled = abs(tv.contentOffset.y - loupeTouchStartOffset.y) > 2.0
                    || abs(tv.contentOffset.x - loupeTouchStartOffset.x) > 2.0
                if scrolled {
                    loupeArmTask?.cancel()
                    if loupeActiveForCurrentTouch {
                        loupeActiveForCurrentTouch = false
                        loupe.hide()
                    }
                    return
                }

                let selectionActive = tv.isTerminalSelectionActive
                let dx = pointInHost.x - loupeTouchStartPoint.x
                let dy = pointInHost.y - loupeTouchStartPoint.y
                let movedDistance = hypot(dx, dy)

                if selectionActive && (loupeActiveForCurrentTouch || movedDistance >= 2.0) {
                    loupeArmTask?.cancel()
                    loupeActiveForCurrentTouch = true
                    loupe.update(
                        atHostPoint: pointInHost,
                        terminalView: tv,
                        hostView: container,
                        backgroundColor: bgColor
                    )
                } else if !selectionActive && loupeActiveForCurrentTouch {
                    loupeActiveForCurrentTouch = false
                    loupe.hide()
                }

            case .ended, .cancelled, .failed:
                let wasSelectionAtStart = loupeWasSelectionActiveAtStart
                let didLongPress = loupeDidTriggerLongPress
                let moved = hypot(pointInHost.x - loupeTouchStartPoint.x, pointInHost.y - loupeTouchStartPoint.y)
                loupeArmTask?.cancel()
                loupeArmTask = nil
                loupeActiveForCurrentTouch = false
                loupeWasSelectionActiveAtStart = false
                loupeDidTriggerLongPress = false
                loupe.hide()

                if state == .ended && !didLongPress && tv.suppressSystemKeyboard && moved < 10 {
                    Task { @MainActor [weak tv] in
                        await Task.yield()
                        guard let tv, tv.suppressSystemKeyboard else { return }
                        if !tv.isTerminalSelectionActive {
                            if wasSelectionAtStart {
                                // Selection was just dismissed; keep keyboard closed and reset state.
                                tv.hideSystemKeyboard()
                            } else {
                                // User tapped the terminal with no selection active; restore normal keyboard.
                                tv.showSystemKeyboard()
                            }
                        }
                    }
                }

            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer === loupeObserverGesture || otherGestureRecognizer === loupeObserverGesture {
                return true
            }
            if gestureRecognizer === doubleTapGesture,
               let otherTap = otherGestureRecognizer as? UITapGestureRecognizer,
               otherTap.numberOfTapsRequired == 1 {
                return true
            }
            return false
        }
    }
}

// MARK: - Scroll-Safe Hold-to-Repeat Extra Key Button

private struct ShellScrollSafeRepeatKeyButton: View {
    let label: String
    let theme: SSHTerminalTheme
    let action: () -> Void

    @State private var isHolding: Bool = false
    @State private var didRepeat: Bool = false
    @State private var repeatTask: Task<Void, Never>? = nil

    var body: some View {
        Button {
            if didRepeat {
                didRepeat = false
                return
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(label)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(isHolding ? Color.black : theme.foregroundColor)
                .padding(.horizontal, 10)
                .frame(minWidth: 34, minHeight: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isHolding ? Color.mint : theme.foregroundColor.opacity(0.12))
                )
        }
        .buttonStyle(.plain)
        .onLongPressGesture(
            minimumDuration: 0.28,
            maximumDistance: 14,
            pressing: { pressing in
                if pressing {
                    startHoldRepeat()
                } else {
                    stopHoldRepeat()
                }
            },
            perform: {}
        )
        .onDisappear {
            stopHoldRepeat()
        }
    }

    private func startHoldRepeat() {
        repeatTask?.cancel()
        didRepeat = false
        repeatTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            isHolding = true
            didRepeat = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            while !Task.isCancelled {
                action()
                try? await Task.sleep(nanoseconds: 65_000_000)
            }
        }
    }

    private func stopHoldRepeat() {
        repeatTask?.cancel()
        repeatTask = nil
        isHolding = false
    }
}

// MARK: - Terminal Transcript Search Sheet

private struct ShellTerminalSearchSheet: View {
    @ObservedObject var tab: ShellTerminalTab
    @Environment(\.dismiss) private var dismiss
    let onCopied: (String) -> Void

    @State private var query: String = ""

    private var matches: [ShellTranscriptMatch] {
        tab.searchTranscript(query: query)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Color.secondary)
                    TextField("搜索终端输出关键词…", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Color.secondary)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 10).fill(AppTheme.card))
                .padding(12)

                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "text.magnifyingglass")
                            .font(.largeTitle)
                            .foregroundStyle(Color.mint)
                        Text("输入关键词搜索当前终端历史输出")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                        Text("按最新行优先展示，点击任意匹配行即可复制。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if matches.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.title2)
                            .foregroundStyle(Color.secondary)
                        Text("未找到包含「\(query)」的输出行")
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        Section("共找到 \(matches.count) 条匹配（最新优先）") {
                            ForEach(matches) { item in
                                Button {
                                    UIPasteboard.general.string = item.text
                                    onCopied("已复制第 \(item.lineNumber) 行")
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("L\(item.lineNumber)")
                                            .font(.caption2.weight(.bold).monospacedDigit())
                                            .foregroundStyle(Color.mint)
                                        Text(item.text)
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(Color.primary)
                                            .lineLimit(3)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .background(AppTheme.canvas.ignoresSafeArea())
            .navigationTitle("搜索终端输出")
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
