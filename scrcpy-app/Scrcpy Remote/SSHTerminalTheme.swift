//
//  SSHTerminalTheme.swift
//  Scrcpy Remote
//
//  Built-in terminal color palettes (16 ANSI colors + foreground/background/cursor) for SwiftTerm.
//

import UIKit
import SwiftUI
import SwiftTerm

struct SSHTerminalTheme: Identifiable, Equatable {
    let id: String
    let name: String
    let isDark: Bool
    let backgroundHex: UInt32
    let foregroundHex: UInt32
    let cursorHex: UInt32
    let ansiHexes: [UInt32] // 16 ANSI colors (0..7 normal, 8..15 bright)

    var backgroundUIColor: UIColor { Self.uiColor(from: backgroundHex) }
    var foregroundUIColor: UIColor { Self.uiColor(from: foregroundHex) }
    var cursorUIColor: UIColor { Self.uiColor(from: cursorHex) }
    var backgroundColor: SwiftUI.Color { SwiftUI.Color(backgroundUIColor) }
    var foregroundColor: SwiftUI.Color { SwiftUI.Color(foregroundUIColor) }

    var swiftTermAnsiColors: [SwiftTerm.Color] {
        ansiHexes.map { Self.swiftTermColor(from: $0) }
    }

    private static func uiColor(from hex: UInt32) -> UIColor {
        let r = CGFloat((hex >> 16) & 0xFF) / 255.0
        let g = CGFloat((hex >> 8) & 0xFF) / 255.0
        let b = CGFloat(hex & 0xFF) / 255.0
        return UIColor(red: r, green: g, blue: b, alpha: 1.0)
    }

    private static func swiftTermColor(from hex: UInt32) -> SwiftTerm.Color {
        let r = UInt16((hex >> 16) & 0xFF)
        let g = UInt16((hex >> 8) & 0xFF)
        let b = UInt16(hex & 0xFF)
        return SwiftTerm.Color(red8: r, green8: g, blue8: b)
    }

    static let dark = SSHTerminalTheme(
        id: "dark",
        name: "Midnight Dark",
        isDark: true,
        backgroundHex: 0x0D1117,
        foregroundHex: 0xE6EDF3,
        cursorHex: 0x58A6FF,
        ansiHexes: [
            0x484F58, 0xFF7B72, 0x3FB950, 0xD29922, 0x58A6FF, 0xBC8CFF, 0x39C5CF, 0xB1BAC4,
            0x6E7681, 0xFFA198, 0x56D364, 0xE3B341, 0x79C0FF, 0xD2A8FF, 0x56D4DD, 0xF0F6FC
        ]
    )

    static let solarizedDark = SSHTerminalTheme(
        id: "solarized",
        name: "Solarized Dark",
        isDark: true,
        backgroundHex: 0x002B36,
        foregroundHex: 0x93A1A1,
        cursorHex: 0x2AA198,
        ansiHexes: [
            0x073642, 0xDC322F, 0x859900, 0xB58900, 0x268BD2, 0xD33682, 0x2AA198, 0xEEE8D5,
            0x586E75, 0xCB4B16, 0x586E75, 0x657B83, 0x839496, 0x6C71C4, 0x93A1A1, 0xFDF6E3
        ]
    )

    static let dracula = SSHTerminalTheme(
        id: "dracula",
        name: "Dracula",
        isDark: true,
        backgroundHex: 0x282A36,
        foregroundHex: 0xF8F8F2,
        cursorHex: 0xFF79C6,
        ansiHexes: [
            0x21222C, 0xFF5555, 0x50FA7B, 0xF1FA8C, 0xBD93F9, 0xFF79C6, 0x8BE9FD, 0xF8F8F2,
            0x6272A4, 0xFF6E6E, 0x69FF94, 0xFFFFA5, 0xD6ACFF, 0xFF92DF, 0xA4FFFF, 0xFFFFFF
        ]
    )

    static let light = SSHTerminalTheme(
        id: "light",
        name: "Paper Light",
        isDark: false,
        backgroundHex: 0xFAFBFD,
        foregroundHex: 0x1F2328,
        cursorHex: 0x0969DA,
        ansiHexes: [
            0x24292F, 0xCF222E, 0x116329, 0x9A6700, 0x0969DA, 0x8250DF, 0x1B7C83, 0x6E7781,
            0x57606A, 0xA40E26, 0x1A7F37, 0x7D4E00, 0x218BFF, 0xA475F9, 0x3192AA, 0x8C959F
        ]
    )

    static let oneDark = SSHTerminalTheme(
        id: "onedark",
        name: "One Dark",
        isDark: true,
        backgroundHex: 0x282C34,
        foregroundHex: 0xABB2BF,
        cursorHex: 0x528BFF,
        ansiHexes: [
            0x282C34, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xABB2BF,
            0x5C6370, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xFFFFFF
        ]
    )

    static let nord = SSHTerminalTheme(
        id: "nord",
        name: "Nord",
        isDark: true,
        backgroundHex: 0x2E3440,
        foregroundHex: 0xD8DEE9,
        cursorHex: 0x88C0D0,
        ansiHexes: [
            0x3B4252, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x88C0D0, 0xE5E9F0,
            0x4C566A, 0xBF616A, 0xA3BE8C, 0xEBCB8B, 0x81A1C1, 0xB48EAD, 0x8FBCBB, 0xECEFF4
        ]
    )

    static let tokyoNight = SSHTerminalTheme(
        id: "tokyonight",
        name: "Tokyo Night",
        isDark: true,
        backgroundHex: 0x1A1B26,
        foregroundHex: 0xC0CAF5,
        cursorHex: 0x7AA2F7,
        ansiHexes: [
            0x15161E, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xA9B1D6,
            0x414868, 0xF7768E, 0x9ECE6A, 0xE0AF68, 0x7AA2F7, 0xBB9AF7, 0x7DCFFF, 0xC0CAF5
        ]
    )

    static let gruvboxDark = SSHTerminalTheme(
        id: "gruvbox",
        name: "Gruvbox Dark",
        isDark: true,
        backgroundHex: 0x282828,
        foregroundHex: 0xEBDBB2,
        cursorHex: 0xFE8019,
        ansiHexes: [
            0x282828, 0xCC241D, 0x98971A, 0xD79921, 0x458588, 0xB16286, 0x689D6A, 0xA89984,
            0x928374, 0xFB4934, 0xB8BB26, 0xFABD2F, 0x83A598, 0xD3869B, 0x8EC07C, 0xEBDBB2
        ]
    )

    static let monokai = SSHTerminalTheme(
        id: "monokai",
        name: "Monokai Pro",
        isDark: true,
        backgroundHex: 0x2D2A2E,
        foregroundHex: 0xFCFCFA,
        cursorHex: 0xFFD866,
        ansiHexes: [
            0x403E41, 0xFF6188, 0xA9DC76, 0xFFD866, 0xFC9867, 0xAB9DF2, 0x78DCE8, 0xFCFCFA,
            0x727072, 0xFF6188, 0xA9DC76, 0xFFD866, 0xFC9867, 0xAB9DF2, 0x78DCE8, 0xFFFFFF
        ]
    )

    static let all: [SSHTerminalTheme] = [
        .dark, .oneDark, .tokyoNight, .dracula, .nord, .gruvboxDark, .monokai, .solarizedDark, .light
    ]

    static func theme(for id: String) -> SSHTerminalTheme {
        all.first(where: { $0.id == id }) ?? .dark
    }
}
