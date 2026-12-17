//
//  LiquidGlassDesign.swift
//  Scrcpy Remote / OmniDesk
//
//  Unified NodePilot-aligned design system primitives (clean solid canvas,
//  crisp elevated cards with 1px hairline border, soft tinted icon badges).
//

import SwiftUI
import UIKit

// MARK: - Animation Pause Environment Key (Saves GPU during fullscreen remote sessions)

private struct LiquidGlassAnimationsPausedKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var liquidGlassAnimationsPaused: Bool {
        get { self[LiquidGlassAnimationsPausedKey.self] }
        set { self[LiquidGlassAnimationsPausedKey.self] = newValue }
    }
}

// MARK: - Unified Canvas Backdrop (NodePilot AppTheme.canvas)

struct LiquidGlassAmbientBackground: View {
    var accent: Color = .blue
    var secondaryAccent: Color = .indigo

    var body: some View {
        AppTheme.canvas
            .ignoresSafeArea()
    }
}

// MARK: - Unified Card Surface (NodePilot AppTheme.card + AppTheme.border)

struct LiquidGlassCardSurface: View {
    var cornerRadius: CGFloat = 20
    var tint: Color? = nil
    var tintOpacity: Double = 0.12

    @Environment(\.colorScheme) private var colorScheme
    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            shape.fill(AppTheme.card)

            if let tint = tint, tintOpacity > 0 {
                shape.fill(tint.opacity(isDark ? min(0.08, tintOpacity * 0.45) : min(0.05, tintOpacity * 0.30)))
            }
        }
        .overlay(
            shape.strokeBorder(AppTheme.border, lineWidth: 1)
        )
    }
}

// MARK: - Form / List Card Row Background

struct LiquidGlassRowBackground: View {
    var body: some View {
        AppTheme.card
    }
}

// MARK: - Soft Tinted Icon Badge (NodePilot SettingsHub style)

struct LiquidGlassIconBadge: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 32
    var iconSize: CGFloat = 14.5
    var cornerRadius: CGFloat = 9.5

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            shape.fill(color.opacity(0.16))
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(color)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Primary Action Capsule / Pill Button Surface

struct LiquidGlassProminentBackground: View {
    var tint: Color = .accentColor
    var cornerRadius: CGFloat = 14
    var isCapsule: Bool = false

    var body: some View {
        Group {
            if isCapsule {
                Capsule().fill(tint)
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(tint)
            }
        }
    }
}

// MARK: - Tactile Spring Press ButtonStyle

struct LiquidGlassPressButtonStyle: ButtonStyle {
    var scaleAmount: CGFloat = 0.97

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scaleAmount : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.easeOut(duration: 0.16), value: configuration.isPressed)
    }
}

// MARK: - Live Pulsing Status Beacon

struct LiquidGlassPulseBeacon: View {
    let color: Color
    var isPulsing: Bool = true
    var size: CGFloat = 7

    @Environment(\.liquidGlassAnimationsPaused) private var animationsPaused
    @State private var pulse = false

    private var shouldAnimate: Bool {
        isPulsing && !animationsPaused
    }

    var body: some View {
        ZStack {
            if shouldAnimate {
                Circle()
                    .stroke(color.opacity(0.5), lineWidth: 1.5)
                    .frame(width: size, height: size)
                    .scaleEffect(pulse ? 2.2 : 1.0)
                    .opacity(pulse ? 0.0 : 0.8)
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .onAppear {
            updatePulseAnimation(active: shouldAnimate)
        }
        .onChange(of: shouldAnimate) { active in
            updatePulseAnimation(active: active)
        }
    }

    private func updatePulseAnimation(active: Bool) {
        if active {
            var resetTx = Transaction()
            resetTx.disablesAnimations = true
            withTransaction(resetTx) {
                pulse = false
            }
            withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) {
                pulse = true
            }
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                pulse = false
            }
        }
    }
}

// MARK: - Entrance & List Background Modifiers

private struct LiquidGlassAppearModifier: ViewModifier {
    let delay: Double
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1.0 : 0.0)
            .offset(y: visible ? 0 : 8)
            .onAppear {
                guard !visible else { return }
                withAnimation(.easeOut(duration: 0.25).delay(delay)) {
                    visible = true
                }
            }
    }
}

private struct LiquidGlassListContainerModifier: ViewModifier {
    var accent: Color
    var secondaryAccent: Color

    func body(content: Content) -> some View {
        ZStack {
            AppTheme.canvas.ignoresSafeArea()
            scrollStyled(content)
        }
    }

    @ViewBuilder
    private func scrollStyled(_ content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .scrollContentBackground(.hidden)
        } else {
            content
        }
    }
}

extension View {
    func liquidGlassCard(
        cornerRadius: CGFloat = 20,
        tint: Color? = nil,
        tintOpacity: Double = 0.0
    ) -> some View {
        self.background(
            LiquidGlassCardSurface(
                cornerRadius: cornerRadius,
                tint: tint,
                tintOpacity: tintOpacity
            )
        )
    }

    func liquidGlassAppear(delay: Double = 0.0) -> some View {
        self.modifier(LiquidGlassAppearModifier(delay: delay))
    }

    func liquidGlassListBackground(
        accent: Color = .blue,
        secondaryAccent: Color = .indigo
    ) -> some View {
        self.modifier(LiquidGlassListContainerModifier(accent: accent, secondaryAccent: secondaryAccent))
    }

    func liquidGlassRow() -> some View {
        self.listRowBackground(LiquidGlassRowBackground())
    }
}
