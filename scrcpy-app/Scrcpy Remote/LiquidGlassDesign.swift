//
//  LiquidGlassDesign.swift
//  Scrcpy Remote
//
//  Unified iOS Liquid Glass design system & fluid spring animations
//  Compatible with iOS 15+ / Xcode 16.4 SDK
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

// MARK: - Ambient Breathing Aurora Backdrop

struct LiquidGlassAmbientBackground: View {
    var accent: Color = .blue
    var secondaryAccent: Color = .indigo

    @Environment(\.colorScheme) private var colorScheme

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        ZStack {
            (isDark
             ? Color(red: 0.045, green: 0.055, blue: 0.095)
             : Color(red: 0.945, green: 0.960, blue: 0.992))
                .ignoresSafeArea()

            // Static dual radial aurora backdrop: preserves the full Liquid Glass depth
            // while letting iOS cache CABackdropLayer (.ultraThinMaterial) blurs at 0% GPU.
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height

                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    accent.opacity(isDark ? 0.24 : 0.16),
                                    accent.opacity(isDark ? 0.06 : 0.04),
                                    Color.clear
                                ],
                                center: .center,
                                startRadius: 12,
                                endRadius: max(200, w * 0.62)
                            )
                        )
                        .frame(width: max(300, w * 0.95), height: max(300, w * 0.95))
                        .offset(x: -w * 0.08, y: -h * 0.12)

                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    secondaryAccent.opacity(isDark ? 0.22 : 0.14),
                                    Color.cyan.opacity(isDark ? 0.06 : 0.04),
                                    Color.clear
                                ],
                                center: .center,
                                startRadius: 16,
                                endRadius: max(220, w * 0.65)
                            )
                        )
                        .frame(width: max(320, w * 1.0), height: max(320, w * 1.0))
                        .offset(x: w * 0.12, y: h * 0.28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
        .animation(.easeInOut(duration: 0.45), value: isDark)
    }
}

// MARK: - Refractive Liquid Glass Card Surface

struct LiquidGlassCardSurface: View {
    var cornerRadius: CGFloat = 20
    var tint: Color? = nil
    var tintOpacity: Double = 0.12

    @Environment(\.colorScheme) private var colorScheme
    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            shape.fill(.ultraThinMaterial)

            // Adaptive luminance base so cards stay crisp and legible in both light & dark modes
            shape.fill(
                isDark
                    ? Color.white.opacity(0.035)
                    : Color.white.opacity(0.52)
            )

            if let tint = tint {
                shape.fill(
                    LinearGradient(
                        colors: [
                            tint.opacity(isDark ? tintOpacity : tintOpacity * 0.85),
                            tint.opacity(0.01)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            }

            // Top curved glass lens reflection
            shape.fill(
                LinearGradient(
                    colors: [
                        Color.white.opacity(isDark ? 0.20 : 0.62),
                        Color.white.opacity(isDark ? 0.03 : 0.12),
                        Color.clear,
                        Color.white.opacity(isDark ? 0.05 : 0.18)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .clipShape(shape)
        .overlay(
            // Diagonal refractive specular rim
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(isDark ? 0.42 : 0.92),
                        (tint ?? Color.white).opacity(isDark ? 0.12 : 0.24),
                        Color.white.opacity(isDark ? 0.22 : 0.58)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 1.0
            )
        )
        .shadow(
            color: (tint ?? Color.black).opacity(isDark ? 0.24 : 0.08),
            radius: 12,
            x: 0,
            y: 6
        )
    }
}

// MARK: - Form / List Frosted Row Background

struct LiquidGlassRowBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = (colorScheme == .dark)
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
            Rectangle().fill(isDark ? Color.white.opacity(0.04) : Color.white.opacity(0.58))
        }
    }
}

// MARK: - 3D Glowing Liquid Glass Icon Badge

struct LiquidGlassIconBadge: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 32
    var iconSize: CGFloat = 14.5
    var cornerRadius: CGFloat = 9.5

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            shape.fill(
                LinearGradient(
                    colors: [
                        color.opacity(0.95),
                        color.opacity(0.70)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )

            // Specular lens highlight
            shape.fill(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.45),
                        Color.white.opacity(0.08),
                        Color.clear,
                        Color.white.opacity(0.14)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )

            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundColor(.white)
                .shadow(color: Color.black.opacity(0.18), radius: 1, x: 0, y: 1)
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.75),
                        Color.white.opacity(0.16),
                        Color.white.opacity(0.40)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.85
            )
        )
        .shadow(color: color.opacity(0.32), radius: 5, x: 0, y: 3)
    }
}

// MARK: - Liquid Glass Primary Action Capsule / Pill Button Surface

struct LiquidGlassProminentBackground: View {
    var tint: Color = .accentColor
    var cornerRadius: CGFloat = 16
    var isCapsule: Bool = false

    var body: some View {
        Group {
            if isCapsule {
                capsuleBody
            } else {
                roundedBody
            }
        }
        .shadow(color: tint.opacity(0.34), radius: 10, x: 0, y: 5)
    }

    private var capsuleBody: some View {
        ZStack {
            Capsule().fill(.ultraThinMaterial)
            Capsule().fill(
                LinearGradient(
                    colors: [tint.opacity(0.88), tint.opacity(0.64)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            Capsule().fill(
                LinearGradient(
                    colors: [Color.white.opacity(0.40), Color.white.opacity(0.06), Color.clear, Color.white.opacity(0.12)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .clipShape(Capsule())
        .overlay(
            Capsule().strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.82), Color.white.opacity(0.18), Color.white.opacity(0.46)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 1.0
            )
        )
    }

    private var roundedBody: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return ZStack {
            shape.fill(.ultraThinMaterial)
            shape.fill(
                LinearGradient(
                    colors: [tint.opacity(0.88), tint.opacity(0.64)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            shape.fill(
                LinearGradient(
                    colors: [Color.white.opacity(0.40), Color.white.opacity(0.06), Color.clear, Color.white.opacity(0.12)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.82), Color.white.opacity(0.18), Color.white.opacity(0.46)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 1.0
            )
        )
    }
}

// MARK: - Tactile Spring Press ButtonStyle

struct LiquidGlassPressButtonStyle: ButtonStyle {
    var scaleAmount: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scaleAmount : 1.0)
            .brightness(configuration.isPressed ? 0.04 : 0.0)
            .animation(.spring(response: 0.25, dampingFraction: 0.68), value: configuration.isPressed)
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
                    .stroke(color.opacity(0.55), lineWidth: 1.5)
                    .frame(width: size, height: size)
                    .scaleEffect(pulse ? 2.4 : 1.0)
                    .opacity(pulse ? 0.0 : 0.85)
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .shadow(color: color.opacity(0.55), radius: 3, x: 0, y: 0)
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

// MARK: - Staggered Spring Entrance & Liquid Glass List Modifiers

private struct LiquidGlassAppearModifier: ViewModifier {
    let delay: Double
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 1.0 : 0.0)
            .offset(y: visible ? 0 : 12)
            .scaleEffect(visible ? 1.0 : 0.98)
            .onAppear {
                guard !visible else { return }
                withAnimation(.spring(response: 0.46, dampingFraction: 0.80).delay(delay)) {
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
            LiquidGlassAmbientBackground(accent: accent, secondaryAccent: secondaryAccent)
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
        tintOpacity: Double = 0.12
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
