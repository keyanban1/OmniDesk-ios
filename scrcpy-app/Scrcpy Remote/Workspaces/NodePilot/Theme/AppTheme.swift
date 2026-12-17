import SwiftUI
import UIKit

enum AppAppearance: String, CaseIterable, Identifiable {
    case system
    case dark
    case light

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "跟随系统"
        case .dark: return "深色"
        case .light: return "浅色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }
}

enum AppTheme {
    static let canvas = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.043, green: 0.055, blue: 0.078, alpha: 1)
            : UIColor(red: 0.949, green: 0.961, blue: 0.976, alpha: 1)
    })

    static let card = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.078, green: 0.098, blue: 0.137, alpha: 1)
            : UIColor.white
    })

    static let cardElevated = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0.106, green: 0.133, blue: 0.188, alpha: 1)
            : UIColor(red: 0.945, green: 0.961, blue: 0.976, alpha: 1)
    })

    static let border = Color(UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor.white.withAlphaComponent(0.08)
            : UIColor(red: 0.059, green: 0.090, blue: 0.165, alpha: 0.08)
    })

    static let heroGradient = LinearGradient(
        colors: [
            Color(red: 0.09, green: 0.18, blue: 0.42),
            Color(red: 0.07, green: 0.10, blue: 0.18),
            Color(red: 0.14, green: 0.10, blue: 0.28)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let tailscaleGradient = LinearGradient(
        colors: [
            Color(red: 0.05, green: 0.21, blue: 0.19),
            Color(red: 0.07, green: 0.10, blue: 0.17),
            Color(red: 0.12, green: 0.09, blue: 0.25)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

struct PVECardModifier: ViewModifier {
    var padding: CGFloat = 15
    var cornerRadius: CGFloat = 20

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(AppTheme.card, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(AppTheme.border, lineWidth: 1)
            )
    }
}

extension View {
    func pveCard(padding: CGFloat = 15, cornerRadius: CGFloat = 20) -> some View {
        modifier(PVECardModifier(padding: padding, cornerRadius: cornerRadius))
    }
}

// MARK: - Circular Ring Gauge

struct RingGaugeCard: View {
    let title: String
    let subtitle: String
    let ratio: Double
    let tint: Color

    private var clamped: Double { min(1, max(0, ratio)) }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.18), lineWidth: 6.5)
                Circle()
                    .trim(from: 0, to: clamped)
                    .stroke(
                        tint,
                        style: StrokeStyle(lineWidth: 6.5, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(.easeOut(duration: 0.45), value: clamped)

                Text("\(Int((clamped * 100).rounded()))%")
                    .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
            }
            .frame(width: 62, height: 62)

            VStack(spacing: 2) {
                Text(title)
                    .font(.caption.weight(.bold))
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity)
        .pveCard(padding: 12, cornerRadius: 18)
    }
}

// MARK: - Sleek Capsule Progress Bar

struct CapsuleMetricBar: View {
    let label: String
    let valueText: String
    let ratio: Double
    var tint: Color = .blue

    private var clamped: Double { min(1, max(0, ratio)) }
    private var barColor: Color {
        if clamped > 0.88 { return .red }
        if clamped > 0.72 { return .orange }
        return tint
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit().weight(.semibold))
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(AppTheme.cardElevated)
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(4, geo.size.width * clamped))
                        .animation(.easeOut(duration: 0.35), value: clamped)
                }
            }
            .frame(height: 7)
        }
    }
}

// MARK: - Section Title Helper

struct SectionLabelRow: View {
    let title: String
    var trailing: String? = nil

    var body: some View {
        HStack {
            Text(title)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.secondary)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 2)
        .padding(.top, 6)
    }
}
