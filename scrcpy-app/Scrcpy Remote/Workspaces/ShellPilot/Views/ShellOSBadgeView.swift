//
//  ShellOSBadgeView.swift
//  OmniDesk
//
//  Crisp vector brand marks in official vendor palettes for detected server OS / hardware / cloud platforms.
//

import SwiftUI

struct ShellOSVendorPreset: Identifiable, Hashable {
    let id: String
    let label: String
    let brandColor: Color
}

enum ShellOSVendorCatalog {
    static let presets: [ShellOSVendorPreset] = [
        ShellOSVendorPreset(id: "", label: "自动检测", brandColor: .mint),
        ShellOSVendorPreset(id: "ubuntu", label: "Ubuntu", brandColor: Color(red: 0.91, green: 0.33, blue: 0.13)),
        ShellOSVendorPreset(id: "debian", label: "Debian", brandColor: Color(red: 0.66, green: 0.0, blue: 0.19)),
        ShellOSVendorPreset(id: "proxmox", label: "Proxmox VE", brandColor: Color(red: 0.90, green: 0.44, blue: 0.0)),
        ShellOSVendorPreset(id: "centos", label: "CentOS", brandColor: Color(red: 0.58, green: 0.13, blue: 0.47)),
        ShellOSVendorPreset(id: "rocky", label: "Rocky Linux", brandColor: Color(red: 0.06, green: 0.73, blue: 0.51)),
        ShellOSVendorPreset(id: "alma", label: "AlmaLinux", brandColor: Color(red: 0.06, green: 0.26, blue: 0.40)),
        ShellOSVendorPreset(id: "rhel", label: "Red Hat", brandColor: Color(red: 0.93, green: 0.0, blue: 0.0)),
        ShellOSVendorPreset(id: "fedora", label: "Fedora", brandColor: Color(red: 0.32, green: 0.64, blue: 0.85)),
        ShellOSVendorPreset(id: "arch", label: "Arch Linux", brandColor: Color(red: 0.09, green: 0.58, blue: 0.82)),
        ShellOSVendorPreset(id: "alpine", label: "Alpine Linux", brandColor: Color(red: 0.05, green: 0.35, blue: 0.50)),
        ShellOSVendorPreset(id: "opensuse", label: "openSUSE", brandColor: Color(red: 0.45, green: 0.73, blue: 0.15)),
        ShellOSVendorPreset(id: "kali", label: "Kali Linux", brandColor: Color(red: 0.15, green: 0.50, blue: 0.97)),
        ShellOSVendorPreset(id: "openwrt", label: "OpenWrt / iStoreOS", brandColor: Color(red: 0.0, green: 0.71, blue: 0.89)),
        ShellOSVendorPreset(id: "synology", label: "Synology DSM", brandColor: Color(red: 0.0, green: 0.45, blue: 0.81)),
        ShellOSVendorPreset(id: "fnos", label: "飞牛 fnOS", brandColor: Color(red: 0.12, green: 0.42, blue: 1.0)),
        ShellOSVendorPreset(id: "unraid", label: "Unraid", brandColor: Color(red: 0.95, green: 0.35, blue: 0.17)),
        ShellOSVendorPreset(id: "truenas", label: "TrueNAS", brandColor: Color(red: 0.0, green: 0.58, blue: 0.84)),
        ShellOSVendorPreset(id: "qnap", label: "QNAP", brandColor: Color(red: 0.0, green: 0.40, blue: 0.69)),
        ShellOSVendorPreset(id: "raspberrypi", label: "Raspberry Pi", brandColor: Color(red: 0.77, green: 0.10, blue: 0.29)),
        ShellOSVendorPreset(id: "armbian", label: "Armbian", brandColor: Color(red: 0.85, green: 0.16, blue: 0.20)),
        ShellOSVendorPreset(id: "macos", label: "macOS", brandColor: Color(red: 0.45, green: 0.47, blue: 0.52)),
        ShellOSVendorPreset(id: "windows", label: "Windows", brandColor: Color(red: 0.0, green: 0.47, blue: 0.83)),
        ShellOSVendorPreset(id: "freebsd", label: "FreeBSD", brandColor: Color(red: 0.67, green: 0.17, blue: 0.16)),
        ShellOSVendorPreset(id: "aliyun", label: "阿里云", brandColor: Color(red: 1.0, green: 0.42, blue: 0.0)),
        ShellOSVendorPreset(id: "tencent", label: "腾讯云", brandColor: Color(red: 0.0, green: 0.43, blue: 1.0)),
        ShellOSVendorPreset(id: "huawei", label: "华为云", brandColor: Color(red: 0.81, green: 0.04, blue: 0.13)),
        ShellOSVendorPreset(id: "aws", label: "AWS", brandColor: Color(red: 1.0, green: 0.60, blue: 0.0)),
        ShellOSVendorPreset(id: "openeuler", label: "openEuler", brandColor: Color(red: 0.0, green: 0.18, blue: 0.52)),
        ShellOSVendorPreset(id: "deepin", label: "deepin", brandColor: Color(red: 0.0, green: 0.60, blue: 0.96)),
        ShellOSVendorPreset(id: "nixos", label: "NixOS", brandColor: Color(red: 0.32, green: 0.47, blue: 0.76)),
        ShellOSVendorPreset(id: "linux", label: "Linux", brandColor: Color(red: 0.92, green: 0.70, blue: 0.10))
    ]

    static func brandColor(for vendorId: String) -> Color {
        let key = vendorId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let match = presets.first(where: { $0.id == key && !$0.id.isEmpty }) {
            return match.brandColor
        }
        return .mint
    }
}

struct ShellOSBadgeView: View {
    let vendorId: String
    var isConnected: Bool = false
    var size: CGFloat = 42

    private var normalized: String {
        vendorId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var accent: Color {
        ShellOSVendorCatalog.brandColor(for: normalized)
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ZStack {
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [accent.opacity(0.95), accent.opacity(0.75)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: size, height: size)
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                            .stroke(Color.white.opacity(0.18), lineWidth: 0.8)
                    )

                emblemView
                    .frame(width: size * 0.62, height: size * 0.62)
            }

            if isConnected {
                Circle()
                    .fill(Color.green)
                    .frame(width: 11, height: 11)
                    .overlay(
                        Circle().stroke(AppTheme.card, lineWidth: 2)
                    )
                    .offset(x: 2, y: 2)
            }
        }
    }

    @ViewBuilder
    private var emblemView: some View {
        switch normalized {
        case "ubuntu":
            UbuntuEmblem()
        case "debian":
            DebianEmblem()
        case "proxmox":
            ProxmoxEmblem()
        case "centos":
            CentOSEmblem()
        case "rocky":
            RockyEmblem()
        case "alma":
            AlmaEmblem()
        case "rhel":
            RedHatEmblem()
        case "fedora":
            FedoraEmblem()
        case "arch":
            ArchEmblem()
        case "alpine":
            AlpineEmblem()
        case "opensuse":
            MonogramEmblem(text: "SUSE", fontSize: 9.5)
        case "kali":
            KaliEmblem()
        case "openwrt":
            OpenWrtEmblem()
        case "synology":
            SynologyEmblem()
        case "fnos":
            MonogramEmblem(text: "fnOS", fontSize: 10.5)
        case "unraid":
            UnraidEmblem()
        case "truenas":
            TrueNASEmblem()
        case "qnap":
            MonogramEmblem(text: "QNAP", fontSize: 9.0)
        case "raspberrypi":
            RaspberryPiEmblem()
        case "armbian":
            MonogramEmblem(text: "ARM", fontSize: 9.5)
        case "macos":
            Image(systemName: "apple.logo")
                .resizable()
                .scaledToFit()
                .foregroundStyle(Color.white)
                .padding(1)
        case "windows":
            WindowsEmblem()
        case "freebsd":
            FreeBSDEmblem()
        case "aliyun":
            AliyunEmblem()
        case "tencent":
            Image(systemName: "cloud.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(Color.white)
        case "huawei":
            HuaweiEmblem()
        case "aws":
            MonogramEmblem(text: "AWS", fontSize: 10.5)
        case "openeuler":
            MonogramEmblem(text: "oE", fontSize: 13.0)
        case "deepin":
            MonogramEmblem(text: "D", fontSize: 15.5)
        case "nixos":
            Image(systemName: "snowflake")
                .resizable()
                .scaledToFit()
                .foregroundStyle(Color.white)
        case "linux":
            Image(systemName: "terminal.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(Color.black.opacity(0.85))
                .padding(2)
        default:
            Image(systemName: isConnected ? "terminal.fill" : "server.rack")
                .resizable()
                .scaledToFit()
                .foregroundStyle(Color.white)
                .padding(2)
        }
    }
}

// MARK: - Official-Style Vector Emblems

/// Ubuntu "Circle of Friends" mark: segmented ring with 3 evenly spaced nodes.
private struct UbuntuEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let r = min(size.width, size.height) * 0.34
            var ring = Path()
            ring.addArc(center: c, radius: r, startAngle: .degrees(0), endAngle: .degrees(360), clockwise: false)
            ctx.stroke(ring, with: .color(.white), lineWidth: size.width * 0.11)

            let dotR = size.width * 0.115
            let angles: [Double] = [180, 60, 300]
            for deg in angles {
                let rad = deg * .pi / 180.0
                let p = CGPoint(
                    x: c.x + CGFloat(cos(rad)) * (r * 1.18),
                    y: c.y + CGFloat(sin(rad)) * (r * 1.18)
                )
                let cutout = Path(ellipseIn: CGRect(x: p.x - dotR * 1.38, y: p.y - dotR * 1.38, width: dotR * 2.76, height: dotR * 2.76))
                ctx.fill(cutout, with: .color(Color(red: 0.91, green: 0.33, blue: 0.13)))
                let dot = Path(ellipseIn: CGRect(x: p.x - dotR, y: p.y - dotR, width: dotR * 2, height: dotR * 2))
                ctx.fill(dot, with: .color(.white))
            }
        }
    }
}

/// Debian open-use spiral swirl mark.
private struct DebianEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            var path = Path()
            path.move(to: CGPoint(x: w * 0.56, y: h * 0.56))
            path.addCurve(
                to: CGPoint(x: w * 0.42, y: h * 0.36),
                control1: CGPoint(x: w * 0.40, y: h * 0.60),
                control2: CGPoint(x: w * 0.32, y: h * 0.44)
            )
            path.addCurve(
                to: CGPoint(x: w * 0.72, y: h * 0.42),
                control1: CGPoint(x: w * 0.52, y: h * 0.24),
                control2: CGPoint(x: w * 0.74, y: h * 0.28)
            )
            path.addCurve(
                to: CGPoint(x: w * 0.26, y: h * 0.58),
                control1: CGPoint(x: w * 0.70, y: h * 0.74),
                control2: CGPoint(x: w * 0.32, y: h * 0.78)
            )
            path.addCurve(
                to: CGPoint(x: w * 0.60, y: h * 0.12),
                control1: CGPoint(x: w * 0.14, y: h * 0.30),
                control2: CGPoint(x: w * 0.34, y: h * 0.10)
            )
            path.addCurve(
                to: CGPoint(x: w * 0.52, y: h * 0.90),
                control1: CGPoint(x: w * 0.94, y: h * 0.16),
                control2: CGPoint(x: w * 0.96, y: h * 0.80)
            )
            ctx.stroke(path, with: .color(.white), style: StrokeStyle(lineWidth: w * 0.10, lineCap: .round, lineJoin: .round))
        }
    }
}

/// Proxmox VE interlocking chevrons (X) mark.
private struct ProxmoxEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let lw = w * 0.13

            var top = Path()
            top.move(to: CGPoint(x: w * 0.20, y: h * 0.16))
            top.addLine(to: CGPoint(x: w * 0.50, y: h * 0.44))
            top.addLine(to: CGPoint(x: w * 0.80, y: h * 0.16))

            var bottom = Path()
            bottom.move(to: CGPoint(x: w * 0.20, y: h * 0.84))
            bottom.addLine(to: CGPoint(x: w * 0.50, y: h * 0.56))
            bottom.addLine(to: CGPoint(x: w * 0.80, y: h * 0.84))

            var left = Path()
            left.move(to: CGPoint(x: w * 0.14, y: h * 0.30))
            left.addLine(to: CGPoint(x: w * 0.36, y: h * 0.50))
            left.addLine(to: CGPoint(x: w * 0.14, y: h * 0.70))

            var right = Path()
            right.move(to: CGPoint(x: w * 0.86, y: h * 0.30))
            right.addLine(to: CGPoint(x: w * 0.64, y: h * 0.50))
            right.addLine(to: CGPoint(x: w * 0.86, y: h * 0.70))

            let style = StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round)
            ctx.stroke(top, with: .color(.white), style: style)
            ctx.stroke(bottom, with: .color(.white), style: style)
            ctx.stroke(left, with: .color(.white.opacity(0.85)), style: style)
            ctx.stroke(right, with: .color(.white.opacity(0.85)), style: style)
        }
    }
}

/// CentOS 4-quadrant geometric mark.
private struct CentOSEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let s = w * 0.34
            let gap = w * 0.08
            let rects: [(CGRect, Color)] = [
                (CGRect(x: w * 0.5 - s - gap / 2, y: h * 0.5 - s - gap / 2, width: s, height: s), Color(red: 0.98, green: 0.76, blue: 0.18)),
                (CGRect(x: w * 0.5 + gap / 2, y: h * 0.5 - s - gap / 2, width: s, height: s), Color(red: 0.58, green: 0.77, blue: 0.24)),
                (CGRect(x: w * 0.5 - s - gap / 2, y: h * 0.5 + gap / 2, width: s, height: s), Color(red: 0.18, green: 0.62, blue: 0.89)),
                (CGRect(x: w * 0.5 + gap / 2, y: h * 0.5 + gap / 2, width: s, height: s), Color.white)
            ]
            for (r, col) in rects {
                ctx.fill(Path(roundedRect: r, cornerRadius: 2), with: .color(col))
            }
        }
        .rotationEffect(.degrees(45))
        .scaleEffect(0.85)
    }
}

/// Rocky Linux circular mountain peak mark.
private struct RockyEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let circle = Path(ellipseIn: CGRect(x: w * 0.08, y: h * 0.08, width: w * 0.84, height: h * 0.84))
            ctx.stroke(circle, with: .color(.white), lineWidth: w * 0.10)

            var ridge = Path()
            ridge.move(to: CGPoint(x: w * 0.24, y: h * 0.72))
            ridge.addLine(to: CGPoint(x: w * 0.52, y: h * 0.36))
            ridge.addLine(to: CGPoint(x: w * 0.80, y: h * 0.68))
            ctx.stroke(ridge, with: .color(.white), style: StrokeStyle(lineWidth: w * 0.11, lineCap: .round, lineJoin: .round))
        }
    }
}

/// AlmaLinux 5-petal rosette mark.
private struct AlmaEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let colors: [Color] = [.red, .orange, .yellow, .green, .cyan]
            let r = size.width * 0.26
            for i in 0..<5 {
                let rad = Double(i) * 72.0 * .pi / 180.0 - .pi / 2
                let p = CGPoint(
                    x: c.x + CGFloat(cos(rad)) * r,
                    y: c.y + CGFloat(sin(rad)) * r
                )
                let d = size.width * 0.28
                let oval = Path(ellipseIn: CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d))
                ctx.fill(oval, with: .color(colors[i].opacity(0.92)))
            }
            let centerDot = Path(ellipseIn: CGRect(x: c.x - 3, y: c.y - 3, width: 6, height: 6))
            ctx.fill(centerDot, with: .color(.white))
        }
    }
}

/// Red Hat fedora silhouette mark.
private struct RedHatEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            var crown = Path()
            crown.move(to: CGPoint(x: w * 0.26, y: h * 0.56))
            crown.addQuadCurve(to: CGPoint(x: w * 0.44, y: h * 0.24), control: CGPoint(x: w * 0.30, y: h * 0.28))
            crown.addQuadCurve(to: CGPoint(x: w * 0.62, y: h * 0.28), control: CGPoint(x: w * 0.52, y: h * 0.32))
            crown.addQuadCurve(to: CGPoint(x: w * 0.76, y: h * 0.56), control: CGPoint(x: w * 0.72, y: h * 0.32))
            crown.closeSubpath()
            ctx.fill(crown, with: .color(.white))

            var brim = Path()
            brim.addEllipse(in: CGRect(x: w * 0.08, y: h * 0.50, width: w * 0.84, height: h * 0.26))
            ctx.fill(brim, with: .color(.white))

            var band = Path()
            band.move(to: CGPoint(x: w * 0.27, y: h * 0.52))
            band.addQuadCurve(to: CGPoint(x: w * 0.74, y: h * 0.52), control: CGPoint(x: w * 0.50, y: h * 0.60))
            ctx.stroke(band, with: .color(Color(red: 0.93, green: 0.0, blue: 0.0)), lineWidth: h * 0.09)
        }
    }
}

/// Fedora stylized "f" inside rounded badge.
private struct FedoraEmblem: View {
    var body: some View {
        Text("f")
            .font(.system(size: 20, weight: .black, design: .rounded))
            .foregroundStyle(Color.white)
    }
}

/// Arch Linux sharp stylized A triangle.
private struct ArchEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            var path = Path()
            path.move(to: CGPoint(x: w * 0.50, y: h * 0.08))
            path.addLine(to: CGPoint(x: w * 0.88, y: h * 0.88))
            path.addQuadCurve(to: CGPoint(x: w * 0.58, y: h * 0.76), control: CGPoint(x: w * 0.72, y: h * 0.78))
            path.addQuadCurve(to: CGPoint(x: w * 0.50, y: h * 0.56), control: CGPoint(x: w * 0.58, y: h * 0.60))
            path.addQuadCurve(to: CGPoint(x: w * 0.42, y: h * 0.76), control: CGPoint(x: w * 0.42, y: h * 0.60))
            path.addQuadCurve(to: CGPoint(x: w * 0.12, y: h * 0.88), control: CGPoint(x: w * 0.28, y: h * 0.78))
            path.closeSubpath()
            ctx.fill(path, with: .color(.white))
        }
    }
}

/// Alpine Linux twin mountain peaks.
private struct AlpineEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            var peaks = Path()
            peaks.move(to: CGPoint(x: w * 0.08, y: h * 0.78))
            peaks.addLine(to: CGPoint(x: w * 0.38, y: h * 0.22))
            peaks.addLine(to: CGPoint(x: w * 0.60, y: h * 0.60))
            peaks.addLine(to: CGPoint(x: w * 0.72, y: h * 0.40))
            peaks.addLine(to: CGPoint(x: w * 0.92, y: h * 0.78))
            ctx.stroke(peaks, with: .color(.white), style: StrokeStyle(lineWidth: w * 0.12, lineCap: .round, lineJoin: .round))
        }
    }
}

/// Kali Linux sharp K mark.
private struct KaliEmblem: View {
    var body: some View {
        MonogramEmblem(text: "KALI", fontSize: 9.5)
    }
}

/// OpenWrt wireless gateway emblem.
private struct OpenWrtEmblem: View {
    var body: some View {
        Image(systemName: "wifi.router.fill")
            .resizable()
            .scaledToFit()
            .foregroundStyle(Color.white)
            .padding(1)
    }
}

/// Synology stylized S-ribbon emblem.
private struct SynologyEmblem: View {
    var body: some View {
        Text("S")
            .font(.system(size: 18, weight: .heavy, design: .rounded))
            .foregroundStyle(Color.white)
    }
}

/// Unraid vertical pulse bars mark.
private struct UnraidEmblem: View {
    var body: some View {
        HStack(spacing: 2.5) {
            Capsule().fill(Color.white).frame(width: 2.5, height: 10)
            Capsule().fill(Color.white).frame(width: 2.5, height: 18)
            Capsule().fill(Color.white).frame(width: 2.5, height: 13)
            Capsule().fill(Color.white).frame(width: 2.5, height: 18)
            Capsule().fill(Color.white).frame(width: 2.5, height: 10)
        }
    }
}

/// TrueNAS isometric cube/fin emblem.
private struct TrueNASEmblem: View {
    var body: some View {
        Image(systemName: "cube.transparent.fill")
            .resizable()
            .scaledToFit()
            .foregroundStyle(Color.white)
    }
}

/// Raspberry Pi berry emblem.
private struct RaspberryPiEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let berry = Path(ellipseIn: CGRect(x: w * 0.22, y: h * 0.30, width: w * 0.56, height: h * 0.60))
            ctx.fill(berry, with: .color(.white))
            let leafL = Path(ellipseIn: CGRect(x: w * 0.24, y: h * 0.10, width: w * 0.26, height: h * 0.18))
            let leafR = Path(ellipseIn: CGRect(x: w * 0.50, y: h * 0.10, width: w * 0.26, height: h * 0.18))
            ctx.fill(leafL, with: .color(.green.opacity(0.9)))
            ctx.fill(leafR, with: .color(.green.opacity(0.9)))
        }
    }
}

/// Windows 4-pane grid mark.
private struct WindowsEmblem: View {
    var body: some View {
        let gap: CGFloat = 2
        VStack(spacing: gap) {
            HStack(spacing: gap) {
                Rectangle().fill(Color.white)
                Rectangle().fill(Color.white)
            }
            HStack(spacing: gap) {
                Rectangle().fill(Color.white)
                Rectangle().fill(Color.white)
            }
        }
        .padding(2)
    }
}

/// FreeBSD horned orb mark.
private struct FreeBSDEmblem: View {
    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let orb = Path(ellipseIn: CGRect(x: w * 0.18, y: h * 0.24, width: w * 0.64, height: h * 0.64))
            ctx.fill(orb, with: .color(.white))
            var hornL = Path()
            hornL.move(to: CGPoint(x: w * 0.24, y: h * 0.36))
            hornL.addLine(to: CGPoint(x: w * 0.10, y: h * 0.12))
            hornL.addLine(to: CGPoint(x: w * 0.40, y: h * 0.26))
            hornL.closeSubpath()
            var hornR = Path()
            hornR.move(to: CGPoint(x: w * 0.76, y: h * 0.36))
            hornR.addLine(to: CGPoint(x: w * 0.90, y: h * 0.12))
            hornR.addLine(to: CGPoint(x: w * 0.60, y: h * 0.26))
            hornR.closeSubpath()
            ctx.fill(hornL, with: .color(.white))
            ctx.fill(hornR, with: .color(.white))
        }
    }
}

/// Alibaba Cloud `[-]` official geometric mark.
private struct AliyunEmblem: View {
    var body: some View {
        Text("[-]")
            .font(.system(size: 13.5, weight: .black, design: .monospaced))
            .foregroundStyle(Color.white)
    }
}

/// Huawei petal/fan mark.
private struct HuaweiEmblem: View {
    var body: some View {
        Image(systemName: "sun.horizon.fill")
            .resizable()
            .scaledToFit()
            .foregroundStyle(Color.white)
            .padding(1)
    }
}

private struct MonogramEmblem: View {
    let text: String
    let fontSize: CGFloat

    var body: some View {
        Text(text)
            .font(.system(size: fontSize, weight: .heavy, design: .rounded))
            .foregroundStyle(Color.white)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
    }
}
