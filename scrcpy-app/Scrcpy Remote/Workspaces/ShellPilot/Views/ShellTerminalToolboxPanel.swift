//
//  ShellTerminalToolboxPanel.swift
//  OmniDesk
//
//  Termius-style inline 4-tab keyboard-replacement panel (Keypad / Snippets / History / Themes)
//  rendered directly below the extra-keys bar while keeping the upper terminal canvas live.
//

import SwiftUI
import UIKit

enum ShellTerminalPanelTab: String, CaseIterable, Identifiable {
    case keypad = "Keypad"
    case snippets = "Snippets"
    case history = "History"
    case themes = "Themes"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .keypad: return "dpad.fill"
        case .snippets: return "text.badge.star"
        case .history: return "clock.arrow.circlepath"
        case .themes: return "paintpalette.fill"
        }
    }
}

struct ShellTerminalToolboxPanel: View {
    @EnvironmentObject var store: ShellPilotStore
    @ObservedObject var tab: ShellTerminalTab
    @Binding var selectedTab: ShellTerminalPanelTab
    let onToast: (String) -> Void
    let onSwitchToKeyboard: () -> Void

    private var theme: SSHTerminalTheme { tab.activeTheme }

    var body: some View {
        VStack(spacing: 0) {
            // 4-Section Segmented Header
            HStack(spacing: 6) {
                ForEach(ShellTerminalPanelTab.allCases) { item in
                    let isSelected = (selectedTab == item)
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.easeInOut(duration: 0.16)) {
                            selectedTab = item
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: item.icon)
                                .font(.system(size: 11, weight: .semibold))
                            Text(item.rawValue)
                                .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isSelected ? Color.black : theme.foregroundColor.opacity(0.78))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? Color.mint : theme.foregroundColor.opacity(0.08))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 6)

            Divider()
                .background(theme.foregroundColor.opacity(0.12))

            // Active Tab Content
            Group {
                switch selectedTab {
                case .keypad:
                    keypadContent
                case .snippets:
                    snippetsContent
                case .history:
                    historyContent
                case .themes:
                    themesContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 276)
        .background(theme.backgroundColor)
        .overlay(
            Rectangle()
                .fill(theme.foregroundColor.opacity(0.14))
                .frame(height: 0.5),
            alignment: .top
        )
    }

    // MARK: - 1. Keypad Tab (Termius D-Pad + Control Grid + Combos/F-Keys Strip)

    private var keypadContent: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                // Left: Ergonomic D-Pad (Arrows + Center Enter)
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Spacer().frame(width: 44, height: 42)
                        dpadKey(systemImage: "chevron.up", seq: "\u{1B}[A")
                        Spacer().frame(width: 44, height: 42)
                    }
                    HStack(spacing: 6) {
                        dpadKey(systemImage: "chevron.left", seq: "\u{1B}[D")
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            tab.sendBytes([0x0D])
                        } label: {
                            Image(systemName: "return")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(Color.black)
                                .frame(width: 44, height: 42)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.mint)
                                )
                        }
                        .buttonStyle(.plain)
                        dpadKey(systemImage: "chevron.right", seq: "\u{1B}[C")
                    }
                    HStack(spacing: 6) {
                        Spacer().frame(width: 44, height: 42)
                        dpadKey(systemImage: "chevron.down", seq: "\u{1B}[B")
                        Spacer().frame(width: 44, height: 42)
                    }
                }

                // Right: Core Control & Navigation Grid
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        controlKey("ESC") { tab.sendBytes([0x1B]) }
                        controlKey("TAB") { tab.sendBytes([0x09]) }
                    }
                    HStack(spacing: 6) {
                        controlKey(
                            tab.ctrlLocked ? "CTRL*" : "CTRL",
                            highlighted: tab.ctrlActive || tab.ctrlLocked
                        ) {
                            tab.toggleCtrlModifier()
                        }
                        controlKey("ALT", highlighted: tab.altActive) {
                            tab.toggleAltModifier()
                        }
                    }
                    HStack(spacing: 6) {
                        controlKey("HOME") { tab.sendText("\u{1B}[H") }
                        controlKey("END") { tab.sendText("\u{1B}[F") }
                    }
                    HStack(spacing: 6) {
                        controlKey("PGUP", repeatable: true) { tab.sendText("\u{1B}[5~") }
                        controlKey("PGDN", repeatable: true) { tab.sendText("\u{1B}[6~") }
                    }
                    HStack(spacing: 6) {
                        controlKey("DEL", repeatable: true) { tab.sendText("\u{1B}[3~") }
                        controlKey("PASTE") {
                            if let text = UIPasteboard.general.string, !text.isEmpty {
                                tab.sendText(text)
                                onToast("已粘贴")
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)

            // Bottom Strip: Ctrl Combos + F1-F12
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    comboKey("^C", byte: 0x03)
                    comboKey("^D", byte: 0x04)
                    comboKey("^Z", byte: 0x1A)
                    comboKey("^L", byte: 0x0C)
                    comboKey("^A", byte: 0x01)
                    comboKey("^E", byte: 0x05)
                    comboKey("^R", byte: 0x12)
                    comboKey("^W", byte: 0x17)

                    Divider()
                        .frame(height: 20)
                        .background(theme.foregroundColor.opacity(0.2))

                    fKey("F1", seq: "\u{1B}OP")
                    fKey("F2", seq: "\u{1B}OQ")
                    fKey("F3", seq: "\u{1B}OR")
                    fKey("F4", seq: "\u{1B}OS")
                    fKey("F5", seq: "\u{1B}[15~")
                    fKey("F6", seq: "\u{1B}[17~")
                    fKey("F7", seq: "\u{1B}[18~")
                    fKey("F8", seq: "\u{1B}[19~")
                    fKey("F9", seq: "\u{1B}[20~")
                    fKey("F10", seq: "\u{1B}[21~")
                    fKey("F11", seq: "\u{1B}[23~")
                    fKey("F12", seq: "\u{1B}[24~")
                }
                .padding(.horizontal, 12)
            }
            .padding(.bottom, 8)
        }
    }

    private func dpadKey(systemImage: String, seq: String) -> some View {
        ShellDirectRepeatKeyButton(
            onFire: { tab.sendText(seq) }
        ) { isPressed in
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(isPressed ? Color.black : theme.foregroundColor)
                .frame(width: 44, height: 42)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isPressed ? Color.mint : theme.foregroundColor.opacity(0.13))
                )
        }
    }

    @ViewBuilder
    private func controlKey(
        _ title: String,
        highlighted: Bool = false,
        repeatable: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        if repeatable {
            ShellDirectRepeatKeyButton(onFire: action) { isPressed in
                Text(title)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle((highlighted || isPressed) ? Color.black : theme.foregroundColor)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill((highlighted || isPressed) ? Color.mint : theme.foregroundColor.opacity(0.12))
                    )
            }
        } else {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                action()
            } label: {
                Text(title)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(highlighted ? Color.black : theme.foregroundColor)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(highlighted ? Color.mint : theme.foregroundColor.opacity(0.12))
                    )
            }
            .buttonStyle(.plain)
        }
    }

    private func comboKey(_ title: String, byte: UInt8) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            tab.sendBytes([byte])
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.foregroundColor)
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(theme.foregroundColor.opacity(0.11))
                )
        }
        .buttonStyle(.plain)
    }

    private func fKey(_ title: String, seq: String) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            tab.sendText(seq)
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.foregroundColor.opacity(0.9))
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(theme.foregroundColor.opacity(0.09))
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 2. Snippets Tab

    private var groupedSnippets: [(group: String, items: [ShellSnippet])] {
        let dict = Dictionary(grouping: store.snippets) { $0.normalizedGroup }
        return dict.keys.sorted().map { ($0, dict[$0] ?? []) }
    }

    private var snippetsContent: some View {
        Group {
            if store.snippets.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.badge.star")
                        .font(.title2)
                        .foregroundStyle(theme.foregroundColor.opacity(0.5))
                    Text("暂无自定义命令片段")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.foregroundColor.opacity(0.75))
                    Text("可在「工具箱 → 快捷命令片段」中新增常用命令。")
                        .font(.caption)
                        .foregroundStyle(theme.foregroundColor.opacity(0.5))
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(groupedSnippets, id: \.group) { section in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(section.group)
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(Color.mint)
                                    .padding(.horizontal, 4)

                                ForEach(section.items) { snippet in
                                    HStack(spacing: 8) {
                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            let payload = snippet.sendEnter ? (snippet.command + "\n") : snippet.command
                                            tab.sendText(payload, recordInHistory: snippet.sendEnter)
                                            onToast("已发送：\(snippet.title)")
                                        } label: {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(snippet.title)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(theme.foregroundColor)
                                                    .lineLimit(1)
                                                Text(snippet.command)
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(theme.foregroundColor.opacity(0.65))
                                                    .lineLimit(1)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                            tab.sendText(snippet.command, recordInHistory: false)
                                            onSwitchToKeyboard()
                                        } label: {
                                            Image(systemName: "arrow.up.left.square")
                                                .font(.system(size: 14))
                                                .foregroundStyle(theme.foregroundColor.opacity(0.7))
                                                .frame(width: 28, height: 28)
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("仅填入不回车")
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(theme.foregroundColor.opacity(0.08))
                                    )
                                }
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    // MARK: - 3. History Tab (Per-Host Recent 30 Commands)

    private var historyContent: some View {
        let items = store.commandHistory(for: tab.hostId)
        return VStack(spacing: 0) {
            if !items.isEmpty {
                HStack {
                    Text("本机最近命令 (\(items.count))")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.foregroundColor.opacity(0.6))
                    Spacer()
                    Button {
                        store.clearCommandHistory(for: tab.hostId)
                        onToast("已清空历史记录")
                    } label: {
                        Label("清空", systemImage: "trash")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(Color.red.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)
            }

            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title2)
                        .foregroundStyle(theme.foregroundColor.opacity(0.5))
                    Text("暂无历史命令")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.foregroundColor.opacity(0.75))
                    Text("在当前主机输入并执行命令后会自动记录（最多 30 条，已自动跳过密码输入）。")
                        .font(.caption)
                        .foregroundStyle(theme.foregroundColor.opacity(0.5))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(items, id: \.self) { cmd in
                            HStack(spacing: 8) {
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    tab.sendText(cmd + "\n", recordInHistory: true)
                                    onToast("已执行")
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "terminal")
                                            .font(.caption2)
                                            .foregroundStyle(Color.mint)
                                        Text(cmd)
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(theme.foregroundColor)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                }
                                .buttonStyle(.plain)

                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    tab.sendText(cmd, recordInHistory: false)
                                    onSwitchToKeyboard()
                                } label: {
                                    Image(systemName: "arrow.up.left.square")
                                        .font(.system(size: 14))
                                        .foregroundStyle(theme.foregroundColor.opacity(0.7))
                                        .frame(width: 28, height: 28)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("仅填入不回车")

                                Button {
                                    store.removeCommandHistory(hostId: tab.hostId, command: cmd)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(theme.foregroundColor.opacity(0.45))
                                        .frame(width: 24, height: 28)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(theme.foregroundColor.opacity(0.08))
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
            }
        }
    }

    // MARK: - 4. Themes Tab (9 Classic Palettes with Live Preview)

    private var themesContent: some View {
        let cols = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10)
        ]
        return ScrollView {
            LazyVGrid(columns: cols, spacing: 10) {
                ForEach(SSHTerminalTheme.all) { candidate in
                    let isSelected = (candidate.id == tab.activeThemeId)
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        tab.setTheme(candidate.id)
                        onToast("已切换主题：\(candidate.name)")
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(candidate.name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(candidate.foregroundColor)
                                    .lineLimit(1)
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.mint)
                                }
                            }

                            Text("$ ssh root@server")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(candidate.foregroundColor.opacity(0.8))
                                .lineLimit(1)

                            HStack(spacing: 4) {
                                ForEach([1, 2, 3, 4, 5, 6], id: \.self) { idx in
                                    if idx < candidate.ansiHexes.count {
                                        Circle()
                                            .fill(hexColor(candidate.ansiHexes[idx]))
                                            .frame(width: 8, height: 8)
                                    }
                                }
                                Spacer()
                            }
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(candidate.backgroundColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(
                                    isSelected ? Color.mint : candidate.foregroundColor.opacity(0.22),
                                    lineWidth: isSelected ? 2 : 0.8
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
        }
    }

    private func hexColor(_ hex: UInt32) -> Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0
        )
    }
}

// MARK: - Instant Touch-Down Hold-to-Repeat Key Button (D-Pad / Keypad)

private struct ShellDirectRepeatKeyButton<Label: View>: View {
    let onFire: () -> Void
    @ViewBuilder let label: (_ isPressed: Bool) -> Label

    @State private var isPressed: Bool = false
    @State private var repeatTask: Task<Void, Never>? = nil

    var body: some View {
        label(isPressed)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onFire()
                        startRepeatLoop()
                    }
                    .onEnded { _ in
                        stopRepeatLoop()
                    }
            )
            .onDisappear {
                stopRepeatLoop()
            }
    }

    private func startRepeatLoop() {
        repeatTask?.cancel()
        repeatTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            while !Task.isCancelled && isPressed {
                onFire()
                try? await Task.sleep(nanoseconds: 65_000_000)
            }
        }
    }

    private func stopRepeatLoop() {
        repeatTask?.cancel()
        repeatTask = nil
        isPressed = false
    }
}
