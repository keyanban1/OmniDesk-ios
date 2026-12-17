//
//  SSHExtraKeys.swift
//  Scrcpy Remote
//
//  Customizable extra-keys toolbar model, persistence store, preset catalog,
//  and Settings management UI (add / edit / delete / reorder) for SSH sessions.
//

import Foundation
import SwiftUI
import UIKit

// MARK: - Data Model

enum SSHExtraKeyKind: Codable, Equatable, Hashable {
    case ctrlModifier
    case altModifier
    case paste
    case text(String)
    case rawBytes([UInt8])
}

struct SSHExtraKeyItem: Codable, Identifiable, Equatable, Hashable {
    var id: UUID = UUID()
    var label: String
    var kind: SSHExtraKeyKind

    var summaryDescription: String {
        switch kind {
        case .ctrlModifier:
            return NSLocalizedString("SSH Key Desc Ctrl Modifier", comment: "")
        case .altModifier:
            return NSLocalizedString("SSH Key Desc Alt Modifier", comment: "")
        case .paste:
            return NSLocalizedString("SSH Key Desc Paste", comment: "")
        case .rawBytes(let bytes):
            if bytes.count == 1 {
                let b = bytes[0]
                if b == 0x1B { return "ESC (0x1B)" }
                if b == 0x09 { return "TAB (0x09)" }
                if b >= 0x01 && b <= 0x1A {
                    let letter = Character(UnicodeScalar(64 + Int(b))!)
                    return String(format: "Ctrl+%@ (0x%02X)", String(letter), b)
                }
            }
            let hex = bytes.map { String(format: "0x%02X", $0) }.joined(separator: " ")
            return hex
        case .text(let seq):
            if seq.hasPrefix("\u{1B}") {
                let escaped = seq.replacingOccurrences(of: "\u{1B}", with: "\\e")
                return escaped
            }
            let display = seq
                .replacingOccurrences(of: "\n", with: "↵")
                .replacingOccurrences(of: "\r", with: "↵")
                .replacingOccurrences(of: "\t", with: "⇥")
            return display
        }
    }

    var isBuiltInAction: Bool {
        switch kind {
        case .ctrlModifier, .altModifier, .paste:
            return true
        case .text, .rawBytes:
            return false
        }
    }
}

struct SSHExtraKeyPresetGroup: Identifiable {
    let id: String
    let titleKey: String
    let items: [SSHExtraKeyItem]
}

// MARK: - Persistence Store

final class SSHExtraKeyStore: ObservableObject {
    static let shared = SSHExtraKeyStore()

    @Published var keys: [SSHExtraKeyItem] = []

    private let storageKey = "scrcpy.ssh.extra_keys.v1"

    static let defaultKeys: [SSHExtraKeyItem] = [
        SSHExtraKeyItem(label: "ESC", kind: .rawBytes([0x1B])),
        SSHExtraKeyItem(label: "TAB", kind: .rawBytes([0x09])),
        SSHExtraKeyItem(label: "CTRL", kind: .ctrlModifier),
        SSHExtraKeyItem(label: "ALT", kind: .altModifier),
        SSHExtraKeyItem(label: "↑", kind: .text("\u{1B}[A")),
        SSHExtraKeyItem(label: "↓", kind: .text("\u{1B}[B")),
        SSHExtraKeyItem(label: "←", kind: .text("\u{1B}[D")),
        SSHExtraKeyItem(label: "→", kind: .text("\u{1B}[C")),
        SSHExtraKeyItem(label: "^C", kind: .rawBytes([0x03])),
        SSHExtraKeyItem(label: "^D", kind: .rawBytes([0x04])),
        SSHExtraKeyItem(label: "^Z", kind: .rawBytes([0x1A])),
        SSHExtraKeyItem(label: "^L", kind: .rawBytes([0x0C])),
        SSHExtraKeyItem(label: "/", kind: .text("/")),
        SSHExtraKeyItem(label: "-", kind: .text("-")),
        SSHExtraKeyItem(label: "|", kind: .text("|")),
        SSHExtraKeyItem(label: "~", kind: .text("~")),
        SSHExtraKeyItem(label: "HOME", kind: .text("\u{1B}[H")),
        SSHExtraKeyItem(label: "END", kind: .text("\u{1B}[F")),
        SSHExtraKeyItem(label: "PGUP", kind: .text("\u{1B}[5~")),
        SSHExtraKeyItem(label: "PGDN", kind: .text("\u{1B}[6~")),
        SSHExtraKeyItem(label: "PASTE", kind: .paste)
    ]

    static let presetGroups: [SSHExtraKeyPresetGroup] = [
        SSHExtraKeyPresetGroup(
            id: "modifiers",
            titleKey: "SSH Key Group Modifiers",
            items: [
                SSHExtraKeyItem(label: "ESC", kind: .rawBytes([0x1B])),
                SSHExtraKeyItem(label: "TAB", kind: .rawBytes([0x09])),
                SSHExtraKeyItem(label: "CTRL", kind: .ctrlModifier),
                SSHExtraKeyItem(label: "ALT", kind: .altModifier),
                SSHExtraKeyItem(label: "PASTE", kind: .paste)
            ]
        ),
        SSHExtraKeyPresetGroup(
            id: "navigation",
            titleKey: "SSH Key Group Navigation",
            items: [
                SSHExtraKeyItem(label: "↑", kind: .text("\u{1B}[A")),
                SSHExtraKeyItem(label: "↓", kind: .text("\u{1B}[B")),
                SSHExtraKeyItem(label: "←", kind: .text("\u{1B}[D")),
                SSHExtraKeyItem(label: "→", kind: .text("\u{1B}[C")),
                SSHExtraKeyItem(label: "HOME", kind: .text("\u{1B}[H")),
                SSHExtraKeyItem(label: "END", kind: .text("\u{1B}[F")),
                SSHExtraKeyItem(label: "PGUP", kind: .text("\u{1B}[5~")),
                SSHExtraKeyItem(label: "PGDN", kind: .text("\u{1B}[6~")),
                SSHExtraKeyItem(label: "INS", kind: .text("\u{1B}[2~")),
                SSHExtraKeyItem(label: "DEL", kind: .text("\u{1B}[3~"))
            ]
        ),
        SSHExtraKeyPresetGroup(
            id: "ctrl_combos",
            titleKey: "SSH Key Group Ctrl Combos",
            items: [
                SSHExtraKeyItem(label: "^C", kind: .rawBytes([0x03])),
                SSHExtraKeyItem(label: "^D", kind: .rawBytes([0x04])),
                SSHExtraKeyItem(label: "^Z", kind: .rawBytes([0x1A])),
                SSHExtraKeyItem(label: "^L", kind: .rawBytes([0x0C])),
                SSHExtraKeyItem(label: "^A", kind: .rawBytes([0x01])),
                SSHExtraKeyItem(label: "^E", kind: .rawBytes([0x05])),
                SSHExtraKeyItem(label: "^R", kind: .rawBytes([0x12])),
                SSHExtraKeyItem(label: "^W", kind: .rawBytes([0x17])),
                SSHExtraKeyItem(label: "^U", kind: .rawBytes([0x15])),
                SSHExtraKeyItem(label: "^K", kind: .rawBytes([0x0B])),
                SSHExtraKeyItem(label: "^B", kind: .rawBytes([0x02])),
                SSHExtraKeyItem(label: "^X", kind: .rawBytes([0x18]))
            ]
        ),
        SSHExtraKeyPresetGroup(
            id: "symbols",
            titleKey: "SSH Key Group Symbols",
            items: [
                SSHExtraKeyItem(label: "/", kind: .text("/")),
                SSHExtraKeyItem(label: "-", kind: .text("-")),
                SSHExtraKeyItem(label: "|", kind: .text("|")),
                SSHExtraKeyItem(label: "~", kind: .text("~")),
                SSHExtraKeyItem(label: "\\", kind: .text("\\")),
                SSHExtraKeyItem(label: "_", kind: .text("_")),
                SSHExtraKeyItem(label: "$", kind: .text("$")),
                SSHExtraKeyItem(label: "&", kind: .text("&")),
                SSHExtraKeyItem(label: "*", kind: .text("*")),
                SSHExtraKeyItem(label: "`", kind: .text("`")),
                SSHExtraKeyItem(label: "\"", kind: .text("\"")),
                SSHExtraKeyItem(label: "'", kind: .text("'")),
                SSHExtraKeyItem(label: "{", kind: .text("{")),
                SSHExtraKeyItem(label: "}", kind: .text("}")),
                SSHExtraKeyItem(label: "[", kind: .text("[")),
                SSHExtraKeyItem(label: "]", kind: .text("]")),
                SSHExtraKeyItem(label: ";", kind: .text(";")),
                SSHExtraKeyItem(label: ":", kind: .text(":"))
            ]
        ),
        SSHExtraKeyPresetGroup(
            id: "function_keys",
            titleKey: "SSH Key Group Function Keys",
            items: [
                SSHExtraKeyItem(label: "F1", kind: .text("\u{1B}OP")),
                SSHExtraKeyItem(label: "F2", kind: .text("\u{1B}OQ")),
                SSHExtraKeyItem(label: "F3", kind: .text("\u{1B}OR")),
                SSHExtraKeyItem(label: "F4", kind: .text("\u{1B}OS")),
                SSHExtraKeyItem(label: "F5", kind: .text("\u{1B}[15~")),
                SSHExtraKeyItem(label: "F6", kind: .text("\u{1B}[17~")),
                SSHExtraKeyItem(label: "F7", kind: .text("\u{1B}[18~")),
                SSHExtraKeyItem(label: "F8", kind: .text("\u{1B}[19~")),
                SSHExtraKeyItem(label: "F9", kind: .text("\u{1B}[20~")),
                SSHExtraKeyItem(label: "F10", kind: .text("\u{1B}[21~")),
                SSHExtraKeyItem(label: "F11", kind: .text("\u{1B}[23~")),
                SSHExtraKeyItem(label: "F12", kind: .text("\u{1B}[24~"))
            ]
        )
    ]

    private init() {
        load()
    }

    func load() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([SSHExtraKeyItem].self, from: data) {
            keys = decoded
        } else {
            keys = Self.defaultKeys
            save()
        }
    }

    func save() {
        if let data = try? JSONEncoder().encode(keys) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func add(_ item: SSHExtraKeyItem) {
        let fresh = SSHExtraKeyItem(label: item.label, kind: item.kind)
        keys.append(fresh)
        save()
    }

    func update(_ item: SSHExtraKeyItem) {
        if let idx = keys.firstIndex(where: { $0.id == item.id }) {
            keys[idx] = item
            save()
        }
    }

    func move(from source: IndexSet, to destination: Int) {
        keys.move(fromOffsets: source, toOffset: destination)
        save()
    }

    func delete(at offsets: IndexSet) {
        keys.remove(atOffsets: offsets)
        save()
    }

    func delete(id: UUID) {
        keys.removeAll { $0.id == id }
        save()
    }

    func containsEquivalent(_ item: SSHExtraKeyItem) -> Bool {
        keys.contains { $0.kind == item.kind && $0.label == item.label }
    }

    func resetDefaults() {
        keys = Self.defaultKeys.map { SSHExtraKeyItem(label: $0.label, kind: $0.kind) }
        save()
    }
}

// MARK: - Settings Management View

struct SSHExtraKeysSettingsView: View {
    @ObservedObject private var store = SSHExtraKeyStore.shared
    @State private var editMode: EditMode = .inactive
    @State private var showingAddSheet: Bool = false
    @State private var editingItem: SSHExtraKeyItem? = nil
    @State private var showingResetAlert: Bool = false

    var body: some View {
        List {
            // Live Preview Bar
            Section(
                header: Text(LocalizedStringKey("SSH Extra Keys Preview")),
                footer: Text(LocalizedStringKey("SSH Extra Keys Reorder Hint"))
            ) {
                if store.keys.isEmpty {
                    Text(LocalizedStringKey("SSH Extra Keys Empty"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(store.keys) { key in
                                Text(key.label)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .padding(.horizontal, 10)
                                    .frame(minWidth: 36, minHeight: 30)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color.teal.opacity(0.16))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .stroke(Color.teal.opacity(0.32), lineWidth: 0.7)
                                    )
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .liquidGlassRow()

            // Active Keys (Drag to reorder, Swipe to delete, Tap to edit)
            Section(header: Text(String(format: NSLocalizedString("SSH Extra Keys Count Header", comment: ""), store.keys.count))) {
                ForEach(store.keys) { key in
                    HStack(spacing: 12) {
                        Text(key.label)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundColor(.primary)
                            .padding(.horizontal, 9)
                            .frame(minWidth: 46, minHeight: 28)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.secondary.opacity(0.16))
                            )

                        VStack(alignment: .leading, spacing: 2) {
                            Text(key.summaryDescription)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }

                        Spacer()

                        if editMode == .inactive && !key.isBuiltInAction {
                            Image(systemName: "pencil")
                                .font(.caption)
                                .foregroundColor(.secondary.opacity(0.7))
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard editMode == .inactive, !key.isBuiltInAction else { return }
                        editingItem = key
                    }
                }
                .onMove { source, destination in
                    store.move(from: source, to: destination)
                }
                .onDelete { offsets in
                    store.delete(at: offsets)
                }

                Button(action: {
                    showingAddSheet = true
                }) {
                    HStack(spacing: 10) {
                        LiquidGlassIconBadge(systemName: "plus", color: .teal, size: 28, iconSize: 13, cornerRadius: 8)
                        Text(LocalizedStringKey("SSH Add Extra Key"))
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.teal)
                    }
                }
            }
            .liquidGlassRow()

            // Reset Defaults
            Section {
                Button(action: {
                    showingResetAlert = true
                }) {
                    HStack(spacing: 10) {
                        LiquidGlassIconBadge(systemName: "arrow.counterclockwise", color: .orange, size: 28, iconSize: 13, cornerRadius: 8)
                        Text(LocalizedStringKey("SSH Reset Default Keys"))
                            .foregroundColor(.orange)
                    }
                }
            }
            .liquidGlassRow()
        }
        .listStyle(.insetGrouped)
        .liquidGlassListBackground(accent: .teal, secondaryAccent: .blue)
        .environment(\.editMode, $editMode)
        .navigationTitle(Text(LocalizedStringKey("SSH Extra Keys Setting")))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(action: {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        editMode = (editMode == .active) ? .inactive : .active
                    }
                }) {
                    Text(editMode == .active
                         ? LocalizedStringKey("Done")
                         : LocalizedStringKey("SSH Reorder Keys"))
                        .font(.body.weight(.medium))
                }

                Button(action: {
                    showingAddSheet = true
                }) {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                }
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            SSHAddExtraKeySheet(store: store)
        }
        .sheet(item: $editingItem) { item in
            SSHEditExtraKeySheet(item: item) { updated in
                store.update(updated)
            }
        }
        .alert(isPresented: $showingResetAlert) {
            Alert(
                title: Text(LocalizedStringKey("SSH Reset Default Keys")),
                message: Text(LocalizedStringKey("SSH Reset Default Keys Confirm")),
                primaryButton: .destructive(Text(LocalizedStringKey("Reset"))) {
                    withAnimation {
                        store.resetDefaults()
                    }
                },
                secondaryButton: .cancel()
            )
        }
    }
}

// MARK: - Add Key Sheet (Presets + Custom Key)

private enum SSHCustomKeyInputMode: Int, CaseIterable, Identifiable {
    case text = 0
    case ctrlCombo = 1

    var id: Int { rawValue }
}

private struct SSHAddExtraKeySheet: View {
    @ObservedObject var store: SSHExtraKeyStore
    @Environment(\.dismiss) private var dismiss

    @State private var inputMode: SSHCustomKeyInputMode = .text
    @State private var customLabel: String = ""
    @State private var customText: String = ""
    @State private var appendEnter: Bool = false
    @State private var ctrlLetter: String = "X"

    private var canAddCustom: Bool {
        let trimmedLabel = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        switch inputMode {
        case .text:
            return !trimmedLabel.isEmpty && !customText.isEmpty
        case .ctrlCombo:
            let letter = normalizedCtrlLetter
            return letter != nil
        }
    }

    private var normalizedCtrlLetter: Character? {
        let trimmed = ctrlLetter.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let ch = trimmed.first, let ascii = ch.asciiValue, ascii >= 65 && ascii <= 90 else {
            return nil
        }
        return ch
    }

    var body: some View {
        NavigationView {
            List {
                // Custom Key Creator
                Section(
                    header: Text(LocalizedStringKey("SSH Custom Key Section")),
                    footer: Text(LocalizedStringKey("SSH Custom Key Footer"))
                ) {
                    Picker(LocalizedStringKey("SSH Key Type"), selection: $inputMode) {
                        Text(LocalizedStringKey("SSH Key Type Text")).tag(SSHCustomKeyInputMode.text)
                        Text(LocalizedStringKey("SSH Key Type Ctrl")).tag(SSHCustomKeyInputMode.ctrlCombo)
                    }
                    .pickerStyle(.segmented)

                    if inputMode == .text {
                        TextField(LocalizedStringKey("SSH Key Label Placeholder"), text: $customLabel)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)

                        TextField(LocalizedStringKey("SSH Key Content Placeholder"), text: $customText)
                            .font(.system(.body, design: .monospaced))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)

                        Toggle(LocalizedStringKey("SSH Key Append Enter"), isOn: $appendEnter)
                    } else {
                        HStack {
                            Text("Ctrl +")
                                .font(.system(.body, design: .monospaced).weight(.semibold))
                            TextField("A-Z", text: $ctrlLetter)
                                .font(.system(.body, design: .monospaced))
                                .autocapitalization(.allCharacters)
                                .disableAutocorrection(true)
                                .onChange(of: ctrlLetter) { newValue in
                                    let filtered = newValue.uppercased().filter { $0 >= "A" && $0 <= "Z" }
                                    let single = filtered.isEmpty ? "" : String(filtered.suffix(1))
                                    if single != newValue {
                                        ctrlLetter = single
                                    }
                                }
                        }

                        TextField(LocalizedStringKey("SSH Key Optional Label Placeholder"), text: $customLabel)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }

                    Button(action: addCustomKey) {
                        HStack {
                            Spacer()
                            Label(LocalizedStringKey("SSH Add Custom Key Button"), systemImage: "plus.circle.fill")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                    }
                    .disabled(!canAddCustom)
                    .foregroundColor(canAddCustom ? .teal : .secondary)
                }

                // Categorized Presets
                ForEach(SSHExtraKeyStore.presetGroups) { group in
                    Section(header: Text(LocalizedStringKey(group.titleKey))) {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 68), spacing: 8)],
                            spacing: 8
                        ) {
                            ForEach(group.items) { preset in
                                let exists = store.containsEquivalent(preset)
                                Button(action: {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    store.add(preset)
                                }) {
                                    HStack(spacing: 4) {
                                        Text(preset.label)
                                            .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.75)
                                        if exists {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 9.5, weight: .bold))
                                                .foregroundColor(.teal)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 34)
                                    .padding(.horizontal, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(exists ? Color.teal.opacity(0.18) : Color.secondary.opacity(0.14))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .stroke(exists ? Color.teal.opacity(0.45) : Color.clear, lineWidth: 1)
                                    )
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(.primary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(Text(LocalizedStringKey("SSH Add Extra Key")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(LocalizedStringKey("Done")) {
                        dismiss()
                    }
                    .font(.body.weight(.semibold))
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func addCustomKey() {
        switch inputMode {
        case .text:
            let label = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, !customText.isEmpty else { return }
            let payload = appendEnter ? (customText + "\n") : customText
            store.add(SSHExtraKeyItem(label: label, kind: .text(payload)))
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            customLabel = ""
            customText = ""
            appendEnter = false
            dismiss()

        case .ctrlCombo:
            guard let ch = normalizedCtrlLetter, let ascii = ch.asciiValue else { return }
            let byte = UInt8(ascii - 64)
            let trimmedLabel = customLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = trimmedLabel.isEmpty ? "^\(ch)" : trimmedLabel
            store.add(SSHExtraKeyItem(label: label, kind: .rawBytes([byte])))
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            dismiss()
        }
    }
}

// MARK: - Edit Custom Key Sheet

private struct SSHEditExtraKeySheet: View {
    let item: SSHExtraKeyItem
    let onSave: (SSHExtraKeyItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var label: String
    @State private var textPayload: String
    @State private var appendEnter: Bool
    @State private var isRawBytes: Bool

    init(item: SSHExtraKeyItem, onSave: @escaping (SSHExtraKeyItem) -> Void) {
        self.item = item
        self.onSave = onSave
        _label = State(initialValue: item.label)
        switch item.kind {
        case .text(let str):
            let hasNewline = str.hasSuffix("\n") && str.count > 1
            _textPayload = State(initialValue: hasNewline ? String(str.dropLast()) : str)
            _appendEnter = State(initialValue: hasNewline)
            _isRawBytes = State(initialValue: false)
        default:
            _textPayload = State(initialValue: "")
            _appendEnter = State(initialValue: false)
            _isRawBytes = State(initialValue: true)
        }
    }

    private var canSave: Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        if !isRawBytes && textPayload.isEmpty { return false }
        return true
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text(LocalizedStringKey("SSH Edit Key Section"))) {
                    TextField(LocalizedStringKey("SSH Key Label Placeholder"), text: $label)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    if !isRawBytes {
                        TextField(LocalizedStringKey("SSH Key Content Placeholder"), text: $textPayload)
                            .font(.system(.body, design: .monospaced))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)

                        Toggle(LocalizedStringKey("SSH Key Append Enter"), isOn: $appendEnter)
                    } else {
                        HStack {
                            Text(LocalizedStringKey("SSH Key Payload"))
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(item.summaryDescription)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(Text(LocalizedStringKey("SSH Edit Extra Key")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedStringKey("Cancel")) {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(LocalizedStringKey("Save")) {
                        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
                        var updated = item
                        updated.label = trimmed
                        if !isRawBytes {
                            let payload = appendEnter ? (textPayload + "\n") : textPayload
                            updated.kind = .text(payload)
                        }
                        onSave(updated)
                        dismiss()
                    }
                    .disabled(!canSave)
                    .font(.body.weight(.semibold))
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
