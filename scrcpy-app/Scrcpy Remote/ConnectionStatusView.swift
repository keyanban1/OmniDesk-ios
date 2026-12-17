//
//  ConnectionStatusView.swift
//  Scrcpy Remote
//
//  Created by Ethan on 1/1/25.
//

import SwiftUI

struct ConnectionStatusView: View {
    let session: ScrcpySession
    let connectionStatus: ScrcpyStatus
    let statusMessage: String?
    let onCancel: () -> Void

    @ObservedObject private var connectionManager = SessionConnectionManager.shared

    // Continuous 60fps SwiftUI animation states (no fighting timers)
    @State private var appeared: Bool = false
    @State private var spinAngle: Double = 0
    @State private var ripple1Expanded: Bool = false
    @State private var ripple2Expanded: Bool = false
    @State private var coreBreathing: Bool = false
    @State private var elapsedSeconds: Int = 0

    // Lightweight 1 Hz timer solely for live elapsed-time feedback ("3s")
    private let elapsedTimer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack {
            backgroundGradient

            VStack(spacing: 22) {
                Spacer()

                deviceInfoSection

                Spacer()
                    .frame(maxHeight: 16)

                connectionAnimationSection

                if isInProgress {
                    connectionStageIndicator
                }

                connectionProgressSection

                Spacer()

                cancelButton

                Spacer()
                    .frame(maxHeight: 28)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 44)
            .scaleEffect(appeared ? 1.0 : 0.95)
            .opacity(appeared ? 1.0 : 0.0)
        }
        .ignoresSafeArea()
        .onAppear {
            elapsedSeconds = 0
            withAnimation(.easeOut(duration: 0.22)) {
                appeared = true
            }
            startContinuousAnimations()
        }
        .onDisappear {
            appeared = false
            spinAngle = 0
            ripple1Expanded = false
            ripple2Expanded = false
            coreBreathing = false
        }
        .onReceive(elapsedTimer) { _ in
            if isInProgress {
                elapsedSeconds += 1
            }
        }
    }

    // MARK: - Animation Control

    private func startContinuousAnimations() {
        spinAngle = 0
        ripple1Expanded = false
        ripple2Expanded = false
        coreBreathing = false

        DispatchQueue.main.async {
            withAnimation(.linear(duration: 1.05).repeatForever(autoreverses: false)) {
                spinAngle = 360
            }
            withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) {
                ripple1Expanded = true
            }
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                coreBreathing = true
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            guard appeared else { return }
            withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) {
                ripple2Expanded = true
            }
        }
    }

    // MARK: - Computed Properties

    /// 优先使用正在连接的会话信息
    private var displaySession: ScrcpySession {
        if let connectingSessionModel = connectionManager.connectingSession {
            return ScrcpySession(sessionModel: connectingSessionModel)
        }
        return session
    }

    /// 只要覆盖层还在展示且未失败、未真正呈现远程画面，就持续保持流畅动画
    private var isInProgress: Bool {
        if connectionStatus == ScrcpyStatusConnectingFailed || connectionStatus == ScrcpyStatusSDLWindowAppeared {
            return false
        }
        return connectionManager.isConnecting
            || connectionStatus.isConnecting
            || connectionStatus == ScrcpyStatusConnected
            || connectionStatus == ScrcpyStatusDisconnected
    }

    private var accentColor: Color {
        if displaySession.deviceType == "adb" { return .green }
        if displaySession.deviceType == "rdp" { return .indigo }
        if displaySession.deviceType == "ssh" { return .teal }
        return .blue
    }

    /// 当前连接阶段（0: 网络, 1: 协议, 2: 画面）
    private var currentStageIndex: Int {
        switch connectionStatus {
        case ScrcpyStatusSDLWindowCreated, ScrcpyStatusConnected, ScrcpyStatusSDLWindowAppeared:
            return 2
        case ScrcpyStatusADBConnected:
            return 1
        default:
            return 0
        }
    }

    // MARK: - Background Gradient (Refractive Liquid Glass Aurora Veil)

    private var backgroundGradient: some View {
        ZStack {
            Color(red: 0.03, green: 0.04, blue: 0.08).opacity(0.84)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [accentColor.opacity(0.32), Color.clear],
                        center: .center,
                        startRadius: 12,
                        endRadius: 210
                    )
                )
                .frame(width: 400, height: 400)
                .offset(x: coreBreathing ? -36 : 24, y: -120)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color.cyan.opacity(0.22), Color.clear],
                        center: .center,
                        startRadius: 10,
                        endRadius: 200
                    )
                )
                .frame(width: 380, height: 380)
                .offset(x: coreBreathing ? 42 : -20, y: 140)

            Rectangle()
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
        }
    }

    // MARK: - Device Info Section

    private var deviceInfoSection: some View {
        VStack(spacing: 10) {
            deviceTypeIcon

            Text(displaySession.title)
                .font(.system(size: 21, weight: .bold, design: .rounded))
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            Text("\(displaySession.sessionModel.hostReal):\(displaySession.sessionModel.port)")
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.55))

            if displaySession.sessionModel.useTailscale {
                tailscaleIndicator
                    .padding(.top, 2)
            }
        }
    }

    private var deviceTypeIcon: some View {
        let iconName: String = {
            if displaySession.deviceType == "adb" { return "iphone" }
            if displaySession.deviceType == "ssh" { return "terminal.fill" }
            return "desktopcomputer"
        }()

        return LiquidGlassIconBadge(
            systemName: iconName,
            color: accentColor,
            size: 68,
            iconSize: 28,
            cornerRadius: 20
        )
        .scaleEffect(coreBreathing ? 1.03 : 0.98)
    }

    private var tailscaleIndicator: some View {
        HStack(spacing: 6) {
            Image(systemName: "network")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.cyan)

            Text("Tailscale")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundColor(.cyan)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(Color.cyan.opacity(0.14))
                .overlay(
                    Capsule()
                        .stroke(Color.cyan.opacity(0.32), lineWidth: 0.8)
                )
        )
    }

    // MARK: - Connection Animation Section

    private var connectionAnimationSection: some View {
        ZStack {
            if isInProgress {
                // Staggered expanding radar ripples
                Circle()
                    .stroke(accentColor.opacity(0.45), lineWidth: 2)
                    .frame(width: 82, height: 82)
                    .scaleEffect(ripple1Expanded ? 1.6 : 0.72)
                    .opacity(ripple1Expanded ? 0.0 : 0.65)

                Circle()
                    .stroke(Color.cyan.opacity(0.38), lineWidth: 1.5)
                    .frame(width: 82, height: 82)
                    .scaleEffect(ripple2Expanded ? 1.6 : 0.72)
                    .opacity(ripple2Expanded ? 0.0 : 0.55)

                // Subtle frosted track ring
                Circle()
                    .stroke(Color.white.opacity(0.14), lineWidth: 4.5)
                    .frame(width: 82, height: 82)

                // High-visibility glowing orbital spinner arc
                Circle()
                    .trim(from: 0.06, to: 0.68)
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [
                                accentColor.opacity(0.05),
                                accentColor.opacity(0.65),
                                Color.cyan,
                                Color.white
                            ]),
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(260)
                        ),
                        style: StrokeStyle(lineWidth: 4.5, lineCap: .round)
                    )
                    .frame(width: 82, height: 82)
                    .rotationEffect(.degrees(spinAngle))

                // Soft breathing inner core
                Circle()
                    .fill(accentColor.opacity(coreBreathing ? 0.24 : 0.12))
                    .frame(width: 52, height: 52)
                    .scaleEffect(coreBreathing ? 1.06 : 0.94)

                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(.white)
                    .scaleEffect(coreBreathing ? 1.07 : 0.95)
                    .opacity(coreBreathing ? 1.0 : 0.78)
            } else if connectionStatus == ScrcpyStatusConnectingFailed {
                Circle()
                    .fill(Color.red.opacity(0.18))
                    .frame(width: 86, height: 86)
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 46, weight: .medium))
                    .foregroundColor(.red)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Circle()
                    .fill(Color.green.opacity(0.18))
                    .frame(width: 86, height: 86)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 46, weight: .medium))
                    .foregroundColor(.green)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(height: 128)
    }

    // MARK: - 3-Step Connection Stage Indicator

    private var connectionStageIndicator: some View {
        let stages: [LocalizedStringKey] = [
            "Stage Network",
            displaySession.deviceType == "adb" ? "ADB" : (displaySession.deviceType == "rdp" ? "RDP" : (displaySession.deviceType == "ssh" ? "SSH" : "VNC")),
            "Stage Display"
        ]

        return HStack(spacing: 0) {
            ForEach(0..<stages.count, id: \.self) { index in
                let isDone = index < currentStageIndex
                let isCurrent = index == currentStageIndex

                HStack(spacing: 5) {
                    Circle()
                        .fill(isDone ? Color.green : (isCurrent ? accentColor : Color.white.opacity(0.25)))
                        .frame(width: 7, height: 7)
                        .scaleEffect(isCurrent && coreBreathing ? 1.3 : 1.0)
                    Text(stages[index])
                        .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                        .foregroundColor(isCurrent || isDone ? .white : .white.opacity(0.42))
                }

                if index < stages.count - 1 {
                    Rectangle()
                        .fill(index < currentStageIndex ? Color.green.opacity(0.75) : Color.white.opacity(0.18))
                        .frame(width: 22, height: 1.5)
                        .padding(.horizontal, 8)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(
            ZStack {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(Color.white.opacity(0.06))
            }
            .environment(\.colorScheme, .dark)
        )
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.38), Color.white.opacity(0.08), Color.white.opacity(0.22)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
        )
    }

    // MARK: - Connection Progress Section

    private var connectionProgressSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(connectionStatusHeadline)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)

                if isInProgress {
                    ConnectionBouncingDotsView(color: .white.opacity(0.85))
                }

                if isInProgress && elapsedSeconds > 0 {
                    Text("\(elapsedSeconds)s")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(.white.opacity(0.5))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.09))
                        .clipShape(Capsule())
                }
            }

            Text(resolvedDetailMessage)
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(.white.opacity(0.74))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 15)
        .background(
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.white.opacity(0.06))
            }
            .environment(\.colorScheme, .dark)
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.38), Color.white.opacity(0.08), Color.white.opacity(0.20)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
        )
        .shadow(color: Color.black.opacity(0.28), radius: 14, x: 0, y: 8)
    }

    private var connectionStatusHeadline: LocalizedStringKey {
        switch connectionStatus {
        case ScrcpyStatusConnecting:
            return "Connecting..."
        case ScrcpyStatusADBConnected:
            return "ADB Connected"
        case ScrcpyStatusSDLWindowCreated:
            return "Creating Display Window"
        case ScrcpyStatusConnected, ScrcpyStatusSDLWindowAppeared:
            return "Connected Successfully"
        case ScrcpyStatusConnectingFailed:
            return "Connection Failed"
        default:
            return "Connecting..."
        }
    }

    private var resolvedDetailMessage: String {
        if let message = statusMessage, !message.isEmpty {
            return message
        }
        if connectionStatus == ScrcpyStatusConnectingFailed {
            return NSLocalizedString("Connection failed. Please check your network settings and try again.", comment: "")
        }
        switch connectionStatus {
        case ScrcpyStatusConnecting:
            return String(
                format: NSLocalizedString("Connecting to %@:%d", comment: ""),
                displaySession.sessionModel.hostReal,
                Int(displaySession.sessionModel.port) ?? 5555
            )
        case ScrcpyStatusADBConnected:
            return NSLocalizedString("Starting remote display stream...", comment: "")
        case ScrcpyStatusSDLWindowCreated, ScrcpyStatusConnected:
            return NSLocalizedString("Waiting for first video frame...", comment: "")
        default:
            return NSLocalizedString("Preparing connection...", comment: "")
        }
    }

    // MARK: - Cancel Button

    private var cancelButton: some View {
        let isFailed = (connectionStatus == ScrcpyStatusConnectingFailed)
        return Button(action: onCancel) {
            HStack(spacing: 8) {
                Image(systemName: isFailed ? "xmark.circle" : "xmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                Text(isFailed ? "Dismiss" : "Cancel Connection")
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 26)
            .padding(.vertical, 13)
            .background(
                LiquidGlassProminentBackground(
                    tint: isFailed ? .gray : .red,
                    isCapsule: true
                )
            )
        }
        .buttonStyle(LiquidGlassPressButtonStyle())
    }
}

/// Smooth 3-dot bouncing indicator driven by native SwiftUI repeatForever animations
private struct ConnectionBouncingDotsView: View {
    let color: Color
    @State private var animate = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<3, id: \.self) { index in
                Circle()
                    .fill(color)
                    .frame(width: 5, height: 5)
                    .offset(y: animate ? -4 : 1)
                    .opacity(animate ? 1.0 : 0.35)
                    .animation(
                        .easeInOut(duration: 0.48)
                            .repeatForever(autoreverses: true)
                            .delay(Double(index) * 0.14),
                        value: animate
                    )
            }
        }
        .onAppear {
            animate = true
        }
        .onDisappear {
            animate = false
        }
    }
}

// MARK: - Preview
struct ConnectionStatusView_Previews: PreviewProvider {
    static var previews: some View {
        ConnectionStatusView(
            session: ScrcpySession(sessionModel: ScrcpySessionModel(host: "100.88.12.21", port: "5555", sessionName: "Pixel 8 Pro")),
            connectionStatus: ScrcpyStatusConnecting,
            statusMessage: nil,
            onCancel: {}
        )
    }
}
