//
//  SessionConnectionManager.swift
//  Scrcpy Remote
//
//  Created by Ethan on 1/1/25.
//
//  断开连接处理逻辑：
//  - 所有断开连接都静默处理，不显示给用户
//  - 只记录日志用于调试
//
//  架构优化 (2025-01-01)：
//  - Action 执行逻辑已重构，通过 ScrcpyClientWrapper 进行任务透传
//  - VNC Actions 通过 ScrcpyClientWrapper.executeVNCActions 执行，确保上下文一致性
//  - ADB Actions 通过 ScrcpyClientWrapper.executeADB* 方法执行，支持设备序列号精确定位
//  - 避免使用单例 (shared instances)，防止异常情况和不必要的单例创建
//  - SessionConnectionManager 专注于连接管理和协调，所有执行任务通过 clientWrapper 透传
//  - 提高了代码的可维护性、可测试性和架构一致性

import Foundation
import UIKit

// MARK: - VNCQuickAction Extension

extension VNCQuickAction {
    /// 将 Swift 的 VNCQuickAction 枚举转换为 Objective-C 的 VNCQuickActionType
    /// - Returns: 对应的 VNCQuickActionType 原始值
    func toVNCQuickActionType() -> Int {
        switch self {
        case .inputKeys:
            return 0 // VNCQuickActionTypeInputKeys
        case .syncClipboard:
            return 1 // VNCQuickActionTypeSyncClipboard
        }
    }
}

// MARK: - VNCKeyModifier Extension

extension VNCKeyModifier {
    /// 将 VNC 键修饰符转换为对应的键码
    /// - Returns: VNC 键修饰符对应的键码
    func toVNCKeyCode() -> Int {
        switch self {
        case .ctrl:
            return 65507  // XK_Control_L (左 Ctrl)
        case .alt:
            return 65513  // XK_Alt_L (左 Alt)
        case .shift:
            return 65505  // XK_Shift_L (左 Shift)
        case .cmd:
            return 65515  // XK_Super_L (左 Super/Cmd)
        }
    }
}

// MARK: - Connection Callback Types

/// 连接状态回调闭包类型
/// - Parameters:
///   - status: 连接状态
///   - message: 状态消息
///   - isConnecting: 是否正在连接中
typealias ConnectionStatusCallback = (ScrcpyStatus, String?, Bool) -> Void

/// 连接错误回调闭包类型
/// - Parameters:
///   - title: 错误标题
///   - message: 错误消息
typealias ConnectionErrorCallback = (String, String) -> Void

/// Action 确认回调闭包类型
/// - Parameters:
///   - action: 需要确认的动作
///   - confirmCallback: 确认后的回调
typealias ActionConfirmationCallback = (ScrcpyAction, @escaping () -> Void) -> Void

/// 管理当前连接会话的状态
@objc class SessionConnectionManager: NSObject, ObservableObject {
    @objc static let shared = SessionConnectionManager()
    
    // MARK: - Connection State
    
    /// 当前连接的会话信息
    @objc @Published var currentSession: ScrcpySessionModel?
    
    /// 正在连接中的会话信息（用于在等待当前连接断开时临时保存）
    @Published var connectingSession: ScrcpySessionModel?
    
    /// 当前连接状态
    @Published var connectionStatus: ScrcpyStatus = ScrcpyStatusDisconnected
    
    /// 实际连接的主机地址（解析后的，可能通过 Tailscale 代理）
    @Published var actualHost: String?
    
    /// 实际连接的端口（解析后的，可能通过 Tailscale 代理）
    @Published var actualPort: String?
    
    /// 是否使用 Tailscale 连接
    @Published var isUsingTailscale: Bool = false
    
    /// Tailscale 本地转发端口（如果使用）
    @Published var tailscaleLocalPort: Int?
    
    /// 是否正在连接中
    @Published var isConnecting: Bool = false

    /// 供连接状态浮层显示的临时状态文案（例如 VNC 桌面会话切换自动重连）
    @Published var transientStatusMessage: String?

    /// 当前连接的开始时间
    @Published var connectionStartTime: Date?
    
    // MARK: - Private Properties
    
    /// 当前连接的回调闭包
    private var currentConnectionCallback: ConnectionStatusCallback?
    
    /// 当前错误回调闭包
    private var currentErrorCallback: ConnectionErrorCallback?
    
    /// 当前 Action 确认回调闭包
    private var currentActionConfirmationCallback: ActionConfirmationCallback?
    
    /// 当前等待确认的动作和回调
    private var pendingConfirmationAction: ScrcpyAction?
    private var pendingConfirmationCallback: (() -> Void)?
    
    /// Scrcpy 客户端包装器实例，用于直接管理连接
    private var scrcpyClientWrapper: ScrcpyClientWrapper?
    
    /// 后台断开连接计时器
    private var backgroundDisconnectTimer: Timer?

    /// 进行中的连接任务与延时调度（用于取消）
    private var connectionAttemptId: UUID = UUID()
    private var pendingConnectWorkItem: DispatchWorkItem?
    private var connectionTask: Task<Void, Never>?

    /// 标记本次断开是否由用户主动触发（区分用户点断开与服务端主动断开）
    private var isUserInitiatedDisconnect: Bool = false

    /// 记录上次已消费的 scrcpy 进程尾部输出，避免静态 C 缓冲在后续会话断开时重复误报
    private var lastConsumedScrcpyErrorOutput: String = ""

    /// VNC 远端桌面会话切换（如 Windows RDP 后在锁屏解锁）自动重连状态
    private var vncReconnectSession: ScrcpySessionModel?
    private var vncSessionSwitchRetryCount: Int = 0
    private var vncReconnectWorkItem: DispatchWorkItem?
    private var vncRetryResetWorkItem: DispatchWorkItem?
    private let maxVNCReconnectRetries: Int = 2

    /// 用于存储上次连接会话的 UserDefaults key
    private let lastSessionKey = "session_connection_manager.last_session"
    
    override private init() {
        super.init()
        setupNotificationObservers()
    }
    
    // MARK: - Notification Observers
    
    private func setupNotificationObservers() {
        // 监听 scrcpy 状态更新
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScrcpyStatusUpdate(_:)),
            name: Notification.Name("ScrcpyStatusUpdated"),
            object: nil
        )

        // 监听工具栏主动断开请求，确保不会触发自动重连
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleUserRequestedDisconnect),
            name: Notification.Name("ScrcpyRequestDisconnectNotification"),
            object: nil
        )
        
        // 监听应用进入后台
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        
        // 监听应用即将进入前台（比 didBecomeActive 更早），尽早清除后台标志
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )

        // 监听应用变为活跃
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleApplicationDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    @objc private func handleApplicationWillEnterForeground() {
        // Earliest foreground signal — clear the background flag right away.
        SetApplicationBackgroundState(false)
    }
    
    @objc private func handleUserRequestedDisconnect() {
        let markUserDisconnect = {
            self.isUserInitiatedDisconnect = true
            self.cancelVNCAutoReconnect(clearStatusMessage: true)
        }
        if Thread.isMainThread {
            markUserDisconnect()
        } else {
            DispatchQueue.main.async(execute: markUserDisconnect)
        }
    }

    @objc private func handleScrcpyStatusUpdate(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let statusValue = userInfo["status"] as? Int else {
            print("⚠️ [SessionConnectionManager] Invalid notification: \(notification)")
            return
        }
        
        let statusMessage = userInfo["message"] as? String
        print("🔔 [SessionConnectionManager] Received status update: \(statusValue) from notification")
        
        DispatchQueue.main.async {
            let previousStatus = self.connectionStatus
            let newStatus = ScrcpyStatus(UInt32(statusValue))
            self.connectionStatus = newStatus
            
            switch newStatus {
            case ScrcpyStatusConnecting:
                print("🔄 [SessionConnectionManager] Status: Connecting")
                self.isConnecting = true
                
            case ScrcpyStatusSDLWindowAppeared:
                print("✅ [SessionConnectionManager] Status: SDL Window Appeared")
                self.isConnecting = false
                self.isUserInitiatedDisconnect = false
                self.transientStatusMessage = nil
                self.vncReconnectSession = nil
                self.vncReconnectWorkItem?.cancel()
                self.vncReconnectWorkItem = nil

                // 连接稳定 4 秒后重置 VNC 会话切换重试计数（允许后续再次解锁切换时重新自动重连）
                self.vncRetryResetWorkItem?.cancel()
                let resetItem = DispatchWorkItem { [weak self] in
                    guard let self = self, self.connectionStatus.isFullyConnected else { return }
                    self.vncSessionSwitchRetryCount = 0
                }
                self.vncRetryResetWorkItem = resetItem
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: resetItem)

                // 记录连接开始时间
                if self.connectionStartTime == nil {
                    self.connectionStartTime = Date()
                    print("⏰ [SessionConnectionManager] Connection start time recorded: \(self.connectionStartTime!)")
                }

                // 启用后台保活的静音音频（在 SDL audio session 起来之后,
                // 我们用 .playback + .mixWithOthers 覆盖,与 scrcpy/VNC 音频共存）。
                BackgroundKeepAliveManager.shared.sessionConnected()

                // 连接成功后,如果启用了自动重连,保存当前会话
                self.saveCurrentSessionIfAutoReconnectEnabled()

                // 执行待执行的动作
                self.executePendingActionIfNeeded()

                // 连接成功后，延迟清理回调以避免 ConnectionStatusView 在后台运行
                let successAttemptId = self.connectionAttemptId
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    guard self.connectionAttemptId == successAttemptId else { return }
                    self.cleanupCallbacksAfterSuccess()
                }

            case ScrcpyStatusSDLWindowCreated:
                print("✅ [SessionConnectionManager] Status: SDL Window Created")
                self.isConnecting = false

                // 记录连接开始时间
                if self.connectionStartTime == nil {
                    self.connectionStartTime = Date()
                    print("⏰ [SessionConnectionManager] Connection start time recorded: \(self.connectionStartTime!)")
                }

                BackgroundKeepAliveManager.shared.sessionConnected()

                // 连接成功后,如果启用了自动重连,保存当前会话
                self.saveCurrentSessionIfAutoReconnectEnabled()

                // 延迟执行待执行的动作，确保界面完全显示
                let createdAttemptId = self.connectionAttemptId
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard self.connectionAttemptId == createdAttemptId else { return }
                    print("⏰ [SessionConnectionManager] Window created delay completed, executing pending action")
                    self.executePendingActionIfNeeded()
                }

                // 连接成功后，延迟清理回调以避免 ConnectionStatusView 在后台运行
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                    guard self.connectionAttemptId == createdAttemptId else { return }
                    self.cleanupCallbacksAfterSuccess()
                }
                
            case ScrcpyStatusDisconnected:
                print("❌ [SessionConnectionManager] Status: Disconnected - clearing session")
                if let disconnectMessage = statusMessage, !disconnectMessage.isEmpty {
                    print("ℹ️ [SessionConnectionManager] Disconnect message: \(disconnectMessage)")
                }

                let disconnectedSession = self.currentSession
                let wasEstablishedSession = (self.connectionStartTime != nil) || previousStatus.isFullyConnected
                let isInBackground = UIApplication.shared.applicationState == .background
                let shouldAutoReconnectVNC = (
                    disconnectedSession?.deviceType == .vnc &&
                    wasEstablishedSession &&
                    !self.isUserInitiatedDisconnect &&
                    !isInBackground &&
                    self.vncSessionSwitchRetryCount < self.maxVNCReconnectRetries
                )

                // 仅在非用户主动断开且非后台断开的 ADB 会话异常中断时才检查 scrcpy 进程错误输出并弹窗；
                // 用户主动断开时同样消费当前输出缓冲，防止退出期 MediaCodec 噪声残留到下次会话误报。
                self.checkForErrorsAndShowAlert(
                    for: disconnectedSession,
                    isUserInitiated: self.isUserInitiatedDisconnect,
                    isInBackground: isInBackground
                )

                self.isConnecting = false
                // 被动断开时若在后台，保留 lastSession 以便回前台自动重连；同时清理 Tailscale 转发
                self.clearCurrentSession(
                    clearPendingAction: !self.isConnectingWithAction,
                    preserveLastSession: isInBackground
                )

                if shouldAutoReconnectVNC, let vncSession = disconnectedSession {
                    // Windows RDP 后在 VNC 锁屏输入密码解锁时，UltraVNC 服务会主动关闭当前会话以切换到用户桌面；
                    // 自动延时重连并展示状态浮层，避免画面瞬间消失退回主界面。
                    self.scheduleVNCAutoReconnect(for: vncSession, delay: 1.5)
                    WindowUtil.restoreMainAppWindowSystemChrome(allowWhileConnecting: true)
                } else {
                    self.isUserInitiatedDisconnect = false
                    // 恢复主窗口为 keyWindow 并刷新状态栏 / 系统边缘手势（防止退出 SDL 后下拉通知栏需滑两次）
                    WindowUtil.restoreMainAppWindowSystemChrome()
                }
                
            case ScrcpyStatusConnectingFailed:
                print("❌ [SessionConnectionManager] Status: Connection Failed")
                self.isConnecting = false

                // 错误信息现在通过状态回调传递到 ConnectionStatusView，不再调用错误回调
                if let errorMessage = statusMessage, !errorMessage.isEmpty {
                    print("📝 [SessionConnectionManager] Error message: \(errorMessage)")
                } else {
                    print("📝 [SessionConnectionManager] No specific error message, using default")
                }

                if let pendingVNCSession = self.vncReconnectSession,
                   !self.isUserInitiatedDisconnect,
                   UIApplication.shared.applicationState != .background,
                   self.vncSessionSwitchRetryCount < self.maxVNCReconnectRetries {
                    print("🔄 [SessionConnectionManager] VNC auto-reconnect attempt \(self.vncSessionSwitchRetryCount) failed, retrying...")
                    self.clearCurrentSession(
                        clearPendingAction: !self.isConnectingWithAction,
                        clearCallbacks: true,
                        preserveLastSession: false
                    )
                    self.scheduleVNCAutoReconnect(for: pendingVNCSession, delay: 2.5)
                    WindowUtil.restoreMainAppWindowSystemChrome(allowWhileConnecting: true)
                    return
                }

                if self.vncReconnectSession != nil {
                    self.transientStatusMessage = statusMessage ?? NSLocalizedString("VNC server closed connection", comment: "")
                    self.cancelVNCAutoReconnect(clearStatusMessage: false)
                }

                // Release only this session's Tailscale port forward and stale client state
                // without tearing down unrelated forwards.
                if self.isUsingTailscale {
                    if let sid = self.currentSession?.id ?? self.connectingSession?.id {
                        _ = SessionNetworking.shared.stopForwarding(for: sid)
                    } else {
                        _ = SessionNetworking.shared.stopAllForwarding()
                    }
                }
                self.currentSession = nil
                self.connectingSession = nil
                self.actualHost = nil
                self.actualPort = nil
                self.isUsingTailscale = false
                self.tailscaleLocalPort = nil
                self.scrcpyClientWrapper = nil

                WindowUtil.restoreMainAppWindowSystemChrome()
                
                // 连接失败后，不自动清理，等待用户主动 dismiss
                // 只清理回调以避免重复调用
                let failedAttemptId = self.connectionAttemptId
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    guard self.connectionAttemptId == failedAttemptId else { return }
                    self.cleanupCallbacksAfterFailure()
                }
                
            default:
                print("🔄 [SessionConnectionManager] Status update: \(statusValue)")
            }
            
            // 调用状态回调
            if let callback = self.currentConnectionCallback {
                callback(newStatus, statusMessage, self.isConnecting)
            }
        }
    }
    
    @objc private func handleApplicationDidEnterBackground() {
        // Set the background flag synchronously, before anything else. The
        // VideoToolbox decode session dies the instant we background, and the
        // decoder thread can hit avcodec_receive_frame's error path within a
        // few ms. BackgroundKeepAlive.evaluate() also sets this, but it runs
        // async via Combine (.receive(on:)) — too late. This direct @objc
        // observer fires synchronously when iOS posts the notification.
        SetApplicationBackgroundState(true)

        print("📱 [SessionConnectionManager] ========================================")
        print("📱 [SessionConnectionManager] Application did enter background")
        print("📱 [SessionConnectionManager] ========================================")

        // 打印当前连接状态
        print("📊 [SessionConnectionManager] Current connection status:")
        print("   - Connection status: \(connectionStatus.description)")
        print("   - Is active: \(connectionStatus.isActive)")
        print("   - Is connecting: \(isConnecting)")
        print("   - Current session: \(currentSession?.sessionName ?? "nil")")

        // 如果启用了自动重连并且当前有活跃连接，保存当前会话
        let autoReconnectEnabled = UserDefaults.standard.bool(forKey: "settings.auto_reconnect.enabled")
        print("⚙️ [SessionConnectionManager] Auto reconnect enabled: \(autoReconnectEnabled)")

        if autoReconnectEnabled && (connectionStatus.isActive || isConnecting),
           let session = currentSession ?? connectingSession {
            print("💾 [SessionConnectionManager] Re-saving current session on background...")
            print("   - Session name: \(session.sessionName)")
            print("   - Session host: \(session.hostReal)")
            print("   - Session port: \(session.port)")
            print("   - Device type: \(session.deviceType.rawValue)")
            saveLastSession(session)
            print("✅ [SessionConnectionManager] Session re-saved on background (backup)")
        } else {
            if !autoReconnectEnabled {
                print("⏭️ [SessionConnectionManager] Auto reconnect is disabled, skipping session save")
            } else if !connectionStatus.isActive {
                print("⏭️ [SessionConnectionManager] No active connection, skipping session save")
            } else {
                print("⏭️ [SessionConnectionManager] No current session, skipping session save")
            }
        }

        if let pendingSession = vncReconnectSession {
            if autoReconnectEnabled {
                saveLastSession(pendingSession)
            }
            cancelVNCAutoReconnect(clearStatusMessage: true)
            isConnecting = false
            connectingSession = nil
        }

        // 启动后台断开计时器
        startBackgroundDisconnectTimer()

        print("📱 [SessionConnectionManager] ========================================")
        print("📱 [SessionConnectionManager] Background handling completed")
        print("📱 [SessionConnectionManager] ========================================")
    }

    @objc private func handleApplicationDidBecomeActive() {
        // Clear the background flag synchronously and as early as possible, so
        // a genuine decode error right after foregrounding is not wrongly
        // suppressed as a background VT-session loss.
        SetApplicationBackgroundState(false)

        print("📱 [SessionConnectionManager] ========================================")
        print("📱 [SessionConnectionManager] Application did become active")
        print("📱 [SessionConnectionManager] ========================================")

        // 打印当前连接状态
        print("📊 [SessionConnectionManager] Current connection status:")
        print("   - Connection status: \(connectionStatus.description)")
        print("   - Is active: \(connectionStatus.isActive)")
        print("   - Is connecting: \(isConnecting)")
        print("   - Current session: \(currentSession?.sessionName ?? "nil")")

        // 取消后台断开计时器
        stopBackgroundDisconnectTimer()

        // 检查是否需要自动重连
        print("🔍 [SessionConnectionManager] Checking if auto reconnect is needed...")
        attemptAutoReconnectIfNeeded()

        print("📱 [SessionConnectionManager] ========================================")
        print("📱 [SessionConnectionManager] Foreground handling completed")
        print("📱 [SessionConnectionManager] ========================================")
    }

    // MARK: - Background Task Management

    private func startBackgroundDisconnectTimer() {
        guard (connectionStatus.isActive || isConnecting), backgroundDisconnectTimer == nil else {
            return
        }

        let rawDuration = UserDefaults.standard.string(forKey: "settings.background_active_duration") ?? BackgroundActiveDuration.oneMinute.rawValue
        let duration = BackgroundActiveDuration(rawValue: rawDuration) ?? .oneMinute
        guard let timeInterval = duration.seconds else {
            print("后台保持连接设置为永久，不启动断开计时器")
            return
        }

        print("Start the background disconnection timer, will disconnect after \(duration.rawValue)")

        backgroundDisconnectTimer = Timer.scheduledTimer(withTimeInterval: timeInterval, repeats: false) { [weak self] _ in
            print("后台时间到，断开连接")
            self?.disconnectCurrent(preserveLastSession: true)
        }
    }

    private func stopBackgroundDisconnectTimer() {
        if backgroundDisconnectTimer != nil {
            print("取消后台断开计时器")
            backgroundDisconnectTimer?.invalidate()
            backgroundDisconnectTimer = nil
        }
    }
    
    // MARK: - Connection Management
    
    /// 当前要执行的动作
    private var pendingAction: ScrcpyAction?
    
    /// 是否正在执行带 action 的连接（防止在重连过程中清除 pendingAction）
    private var isConnectingWithAction: Bool = false
    
    /// 是否已经执行过 pendingAction（防止重复执行）
    private var hasExecutedPendingAction: Bool = false
    
    /// 取消 VNC 会话切换自动重连
    private func cancelVNCAutoReconnect(clearStatusMessage: Bool = true) {
        vncReconnectWorkItem?.cancel()
        vncReconnectWorkItem = nil
        vncRetryResetWorkItem?.cancel()
        vncRetryResetWorkItem = nil
        vncReconnectSession = nil
        vncSessionSwitchRetryCount = 0
        if clearStatusMessage {
            transientStatusMessage = nil
        }
    }

    /// 安排 VNC 远端会话切换后的自动重连（如 Windows RDP 后锁屏解锁导致 UltraVNC 主动断连）
    private func scheduleVNCAutoReconnect(for session: ScrcpySessionModel, delay: TimeInterval) {
        vncReconnectWorkItem?.cancel()
        vncRetryResetWorkItem?.cancel()
        vncRetryResetWorkItem = nil

        let nextAttempt = vncSessionSwitchRetryCount + 1
        vncSessionSwitchRetryCount = nextAttempt
        vncReconnectSession = session
        connectingSession = session
        isConnecting = true
        let statusText = "远端桌面会话切换，正在自动重连 (\(nextAttempt)/\(maxVNCReconnectRetries))..."
        transientStatusMessage = statusText
        print("🔄 [SessionConnectionManager] Scheduling VNC auto-reconnect \(nextAttempt)/\(maxVNCReconnectRetries) in \(delay)s for \(session.hostReal):\(session.port)")

        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.vncReconnectWorkItem = nil
            guard !self.isUserInitiatedDisconnect,
                  UIApplication.shared.applicationState != .background,
                  let targetSession = self.vncReconnectSession,
                  !self.connectionStatus.isActive else {
                return
            }

            print("🚀 [SessionConnectionManager] Executing VNC auto-reconnect \(nextAttempt)/\(self.maxVNCReconnectRetries)...")
            self.connectToSession(
                targetSession,
                isAutoReconnect: true,
                statusCallback: { [weak self] status, message, _ in
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        if status == ScrcpyStatusConnectingFailed {
                            if let message = message, !message.isEmpty {
                                self.transientStatusMessage = message
                            }
                        } else if status != ScrcpyStatusSDLWindowAppeared {
                            self.transientStatusMessage = statusText
                        }
                    }
                },
                errorCallback: { [weak self] _, message in
                    DispatchQueue.main.async {
                        self?.transientStatusMessage = message
                    }
                }
            )
        }
        vncReconnectWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    /// 连接到指定会话
    /// - Parameters:
    ///   - session: 要连接的会话模型
    ///   - isAutoReconnect: 是否为内部触发的 VNC 会话切换自动重连
    ///   - statusCallback: 连接状态回调
    ///   - errorCallback: 错误回调
    func connectToSession(
        _ session: ScrcpySessionModel,
        isAutoReconnect: Bool = false,
        statusCallback: @escaping ConnectionStatusCallback,
        errorCallback: @escaping ConnectionErrorCallback
    ) {
        print("🚀 [SessionConnectionManager] Starting connection to session: \(session.sessionName)")

        isUserInitiatedDisconnect = false
        if !isAutoReconnect {
            cancelVNCAutoReconnect(clearStatusMessage: true)
        }
        
        // 取消任何先前进行中的连接任务或延迟重试
        pendingConnectWorkItem?.cancel()
        pendingConnectWorkItem = nil
        connectionTask?.cancel()
        connectionTask = nil
        let attemptId = UUID()
        connectionAttemptId = attemptId

        // 保存将要连接的会话信息
        connectingSession = session

        // 保存回调闭包
        currentConnectionCallback = statusCallback
        currentErrorCallback = errorCallback

        // 如果当前状态是活跃或正在连接，先断开现有连接（已失败状态已清理完毕，可直接发起新连接）
        if connectionStatus != ScrcpyStatusDisconnected && connectionStatus != ScrcpyStatusConnectingFailed {
            print("🔄 [SessionConnectionManager] Current status is \(connectionStatus.description), disconnecting first")
            disconnectCurrent(clearPendingAction: !isConnectingWithAction, clearCallbacks: false, cancelPendingAttempt: false)

            // 等待断开完成后再开始新连接
            let workItem = DispatchWorkItem { [weak self] in
                guard let self = self, self.connectionAttemptId == attemptId else { return }
                self.performConnection(to: session, attemptId: attemptId, statusCallback: statusCallback, errorCallback: errorCallback)
            }
            pendingConnectWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
        } else {
            // 直接开始连接
            performConnection(to: session, attemptId: attemptId, statusCallback: statusCallback, errorCallback: errorCallback)
        }
    }
    
    /// 连接到指定会话并执行动作
    /// - Parameters:
    ///   - session: 要连接的会话模型
    ///   - action: 要执行的动作
    ///   - statusCallback: 连接状态回调
    ///   - errorCallback: 错误回调
    ///   - actionConfirmationCallback: Action 确认回调（可选）
    @objc func connectToSessionWithAction(
        _ session: ScrcpySessionModel,
        action: ScrcpyAction,
        statusCallback: @escaping ConnectionStatusCallback,
        errorCallback: @escaping ConnectionErrorCallback,
        actionConfirmationCallback: ActionConfirmationCallback? = nil
    ) {
        print("🚀 [SessionConnectionManager] Starting connection with action: \(action.name) to session: \(session.sessionName)")
        print("📝 [SessionConnectionManager] Action details - Type: \(action.deviceType), Timing: \(action.executionTiming)")
        
        // 设置标志和保存要执行的动作
        isConnectingWithAction = true
        hasExecutedPendingAction = false
        pendingAction = action
        currentActionConfirmationCallback = actionConfirmationCallback
        print("💾 [SessionConnectionManager] Pending action saved: \(action.name)")
        
        // 调用原有的连接方法
        connectToSession(session, statusCallback: statusCallback, errorCallback: errorCallback)
    }
    
    /// 在当前会话上直接执行动作，不需要重新连接
    /// - Parameters:
    ///   - action: 要执行的动作
    ///   - statusCallback: 连接状态回调
    ///   - errorCallback: 错误回调
    ///   - actionConfirmationCallback: Action 确认回调（可选）
    @objc func executeActionOnCurrentSession(
        _ action: ScrcpyAction,
        statusCallback: @escaping ConnectionStatusCallback,
        errorCallback: @escaping ConnectionErrorCallback,
        actionConfirmationCallback: ActionConfirmationCallback? = nil
    ) {
        print("🎯 [SessionConnectionManager] Executing action on current session: \(action.name)")
        
        guard currentSession != nil else {
            print("❌ [SessionConnectionManager] Cannot execute action: no current session")
            errorCallback("No Active Session", "No active session found. Please connect to a device first.")
            return
        }
        
        guard connectionStatus.isActive else {
            print("❌ [SessionConnectionManager] Cannot execute action: session not active (status: \(connectionStatus))")
            errorCallback("Session Not Active", "Current session is not active. Please ensure the connection is established.")
            return
        }
        
        print("✅ [SessionConnectionManager] Current session is connected, executing action immediately")
        statusCallback(ScrcpyStatusConnected, "Executing action on current session", false)
        
        // 根据动作的执行时机决定如何执行
        switch action.executionTiming {
        case .immediate:
            print("⚡ [SessionConnectionManager] Executing action immediately on current session")
            executeAction(action)
            statusCallback(ScrcpyStatusConnected, "Action executed successfully", false)
        case .delayed:
            print("⏰ [SessionConnectionManager] Executing action after \(action.delaySeconds) seconds delay on current session")
            statusCallback(ScrcpyStatusConnected, "Action will execute in \(action.delaySeconds) seconds", false)
            DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(action.delaySeconds)) {
                self.executeAction(action)
                statusCallback(ScrcpyStatusConnected, "Action executed successfully", false)
            }
        case .confirmation:
            print("❓ [SessionConnectionManager] Action requires confirmation on current session")
            if let confirmationCallback = actionConfirmationCallback {
                confirmationCallback(action) { [weak self] in
                    print("✅ [SessionConnectionManager] User confirmed action, executing on current session")
                    self?.executeAction(action)
                    statusCallback(ScrcpyStatusConnected, "Action executed successfully", false)
                }
            } else {
                print("⚠️ [SessionConnectionManager] No confirmation callback, executing directly on current session")
                executeAction(action)
                statusCallback(ScrcpyStatusConnected, "Action executed successfully", false)
            }
        }
    }
    
    /// 执行实际的连接逻辑
    /// - Parameters:
    ///   - session: 要连接的会话模型
    ///   - statusCallback: 连接状态回调
    ///   - errorCallback: 错误回调
    private func performConnection(
        to session: ScrcpySessionModel,
        attemptId: UUID,
        statusCallback: @escaping ConnectionStatusCallback,
        errorCallback: @escaping ConnectionErrorCallback
    ) {
        print("🔗 [SessionConnectionManager] Performing connection to session: \(session.sessionName)")

        isConnecting = true
        statusCallback(ScrcpyStatusConnecting, "Preparing connection...", true)

        // Hook up SessionNetworking status callback for Tailscale/OAuth status updates
        SessionNetworking.shared.statusUpdateCallback = { [weak self] message in
            DispatchQueue.main.async {
                guard let self = self, self.connectionAttemptId == attemptId else { return }
                print("📡 [SessionConnectionManager] Network status: \(message)")
                statusCallback(ScrcpyStatusConnecting, message, true)
            }
        }

        connectionTask?.cancel()
        connectionTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                var connectionInfo = await SessionNetworking.shared.getConnectionInfo(for: session)
                if Task.isCancelled {
                    if connectionInfo?.isUsingTailscale == true {
                        _ = SessionNetworking.shared.stopForwarding(for: session.id)
                    }
                    return
                }

                // 如果是 Tailscale 连接且首次获取信息失败（且并非等待网页登录），则重试一次（重建 tsnet 节点）
                let tsNeedsLogin = await MainActor.run { UnifiedTailscaleStore.shared.needsLogin }
                if connectionInfo == nil && session.useTailscale && !tsNeedsLogin {
                    print("⚠️ [SessionConnectionManager] Failed to get Tailscale connection info, retrying once...")

                    // 停止当前转发并强制刷新 Tailscale 连接
                    _ = SessionNetworking.shared.stopForwarding(for: session.id)
                    _ = TailscaleManager.shared.ensureConnected(forceReconnect: true)
                    try await Task.sleep(nanoseconds: 1_000_000_000) // 1秒
                    if Task.isCancelled { return }

                    // 再次尝试获取连接信息
                    connectionInfo = await SessionNetworking.shared.getConnectionInfo(for: session)
                }

                if Task.isCancelled {
                    if connectionInfo?.isUsingTailscale == true {
                        _ = SessionNetworking.shared.stopForwarding(for: session.id)
                    }
                    return
                }

                guard let finalConnectionInfo = connectionInfo else {
                    await MainActor.run {
                        guard self.connectionAttemptId == attemptId else { return }
                        SessionNetworking.shared.statusUpdateCallback = nil
                        self.handleConnectionError(
                            title: "Connection Setup Failed",
                            message: "Failed to setup connection. Please check your network configuration and try again.",
                            errorCallback: errorCallback
                        )
                    }
                    return
                }

                print("📍 [SessionConnectionManager] Connection info obtained: \(finalConnectionInfo.description)")

                await MainActor.run {
                    guard self.connectionAttemptId == attemptId else {
                        // Connection attempt was cancelled or superseded; clean up any newly created forward
                        if finalConnectionInfo.isUsingTailscale {
                            _ = SessionNetworking.shared.stopForwarding(for: session.id)
                        }
                        return
                    }

                    self.setCurrentSession(session, connectionInfo: finalConnectionInfo)

                    var sessionDict = session.toDict()
                    sessionDict["hostReal"] = finalConnectionInfo.host
                    sessionDict["port"] = finalConnectionInfo.port

                    // Apply global "Clipboard Sync" setting from Settings
                    let globalClipboardSync = UserDefaults.standard.object(forKey: "settings.clipboard_sync.enabled") as? Bool ?? true
                    if !globalClipboardSync, var adbOpts = sessionDict["adbOptions"] as? [String: Any] {
                        adbOpts["enableClipboardSync"] = false
                        sessionDict["adbOptions"] = adbOpts
                    }
                    if !globalClipboardSync, var rdpOpts = sessionDict["rdpOptions"] as? [String: Any] {
                        rdpOpts["enableClipboardSync"] = false
                        sessionDict["rdpOptions"] = rdpOpts
                    }
                    sessionDict["originalHost"] = finalConnectionInfo.originalHost

                    if finalConnectionInfo.isUsingTailscale {
                        // Carry the real remote target through so a failed local
                        // forward can produce a Tailscale-aware error instead of
                        // the misleading "accept the adb authorization" tip.
                        sessionDict["isUsingTailscale"] = true
                        sessionDict["tailscaleRemoteHost"] = finalConnectionInfo.originalHost
                        sessionDict["tailscaleRemotePort"] = finalConnectionInfo.originalPort
                        print("🔗 [SessionConnectionManager] Using Tailscale connection: \(finalConnectionInfo.originalHost):\(finalConnectionInfo.originalPort) -> \(finalConnectionInfo.host):\(finalConnectionInfo.port)")
                    } else {
                        sessionDict["host"] = finalConnectionInfo.host
                        print("🔌 [SessionConnectionManager] Using direct connection: \(finalConnectionInfo.host):\(finalConnectionInfo.port)")
                    }

                    // Clear the status callback as we're done with network setup
                    SessionNetworking.shared.statusUpdateCallback = nil

                    self.startScrcpyConnection(sessionDict: sessionDict, connectionInfo: finalConnectionInfo)
                }

            } catch is CancellationError {
                print("🚫 [SessionConnectionManager] Connection task cancelled")
            } catch {
                await MainActor.run {
                    guard self.connectionAttemptId == attemptId else { return }
                    SessionNetworking.shared.statusUpdateCallback = nil
                    self.handleConnectionError(
                        title: "Connection Error",
                        message: "Failed to establish connection: \(error.localizedDescription)",
                        errorCallback: errorCallback
                    )
                }
            }
        }
    }
    
    /// 开始 Scrcpy 连接
    /// - Parameters:
    ///   - sessionDict: 会话字典
    ///   - connectionInfo: 连接信息
    private func startScrcpyConnection(sessionDict: [String: Any], connectionInfo: NetworkConnectionInfo) {
        print("🔗 [SessionConnectionManager] Starting Scrcpy client connection")
        
        // 创建或获取 ScrcpyClientWrapper 实例
        if scrcpyClientWrapper == nil {
            scrcpyClientWrapper = ScrcpyClientWrapper()
        }
        
        scrcpyClientWrapper?.startClient(sessionDict) { [weak self] statusCode, message in
            guard self != nil else { return }
            
            DispatchQueue.main.async {
                switch statusCode.rawValue {
                case ScrcpyStatusSDLWindowAppeared.rawValue:
                    print("✅ [SessionConnectionManager] Successfully connected to session")
                    
                case ScrcpyStatusConnectingFailed.rawValue:
                    print("❌ [SessionConnectionManager] Failed to connect to session")
                    // 重试逻辑已移至 performConnection，这里不再处理。
                    // 如果 Tailscale 已经成功分配 IP，但连接失败，通常是目标设备服务未运行或防火墙问题。
                    if connectionInfo.isUsingTailscale {
                        print("ℹ️ [SessionConnectionManager] Tailscale connection failed. This may be due to the target service not running or a network issue. No further retries will be attempted.")
                    }
                    
                default:
                    print("🔄 [SessionConnectionManager] Connection status: \(statusCode.description)")
                    if !message.isEmpty {
                        print("📝 [SessionConnectionManager] Status message: \(message)")
                    }
                }
            }
        }
    }
    
    /// 处理连接错误
    /// - Parameters:
    ///   - title: 错误标题
    ///   - message: 错误消息
    ///   - errorCallback: 错误回调
    private func handleConnectionError(title: String, message: String, errorCallback: ConnectionErrorCallback) {
        print("❌ [SessionConnectionManager] Connection error: \(title) - \(message)")

        if let pendingVNCSession = vncReconnectSession,
           !isUserInitiatedDisconnect,
           UIApplication.shared.applicationState != .background,
           vncSessionSwitchRetryCount < maxVNCReconnectRetries {
            print("🔄 [SessionConnectionManager] VNC auto-reconnect setup failed (\(message)), scheduling next retry...")
            clearCurrentSession(
                clearPendingAction: !isConnectingWithAction,
                clearCallbacks: true,
                preserveLastSession: false
            )
            scheduleVNCAutoReconnect(for: pendingVNCSession, delay: 2.5)
            return
        }

        if vncReconnectSession != nil {
            transientStatusMessage = message
            cancelVNCAutoReconnect(clearStatusMessage: false)
        }

        isConnecting = false
        connectionStatus = ScrcpyStatusConnectingFailed

        // 清除连接中的会话信息，因为连接失败了
        connectingSession = nil

        // 通过状态回调传递错误信息到 ConnectionStatusView
        if let callback = currentConnectionCallback {
            callback(ScrcpyStatusConnectingFailed, message, false)
        }

        // 通知调用方的 errorCallback（如自动重连失败后的清理）
        errorCallback(title, message)

        print("📝 [SessionConnectionManager] Error message passed to ConnectionStatusView: \(message)")
    }
    
    /// 设置当前连接的会话
    /// - Parameters:
    ///   - session: 会话模型
    ///   - connectionInfo: 连接信息（包含实际的 host 和 port）
    func setCurrentSession(_ session: ScrcpySessionModel, connectionInfo: NetworkConnectionInfo?) {
        currentSession = session
        
        // 清除连接中的会话信息，因为现在已经设置为当前会话
        connectingSession = nil
        
        if let info = connectionInfo {
            actualHost = info.host
            actualPort = info.port
            isUsingTailscale = info.isUsingTailscale
            tailscaleLocalPort = info.localForwardPort
        } else {
            actualHost = session.hostReal
            actualPort = session.port
            isUsingTailscale = false
            tailscaleLocalPort = nil
        }
        
        connectionStatus = ScrcpyStatusConnecting
        
        print("📱 [SessionConnectionManager] Current session set: \(session.sessionName)")
        print("📍 [SessionConnectionManager] Connection: \(actualHost ?? "unknown"):\(actualPort ?? "unknown")")
        if isUsingTailscale {
            print("🔗 [SessionConnectionManager] Using Tailscale (local port: \(tailscaleLocalPort ?? 0))")
        }
    }
    
    /// 清除当前会话信息
    func clearCurrentSession(
        clearPendingAction: Bool = true,
        clearCallbacks: Bool = true,
        preserveLastSession: Bool = false
    ) {
        let wasConnected = currentSession != nil
        let previousSessionId = currentSession?.id ?? connectingSession?.id
        let previousHost = actualHost
        let previousPort = actualPort
        let wasUsingTailscale = isUsingTailscale

        // 仅释放当前会话对应的 Tailscale 转发，避免误杀其他工作区/页面的端口转发
        if wasUsingTailscale {
            if let sid = previousSessionId {
                _ = SessionNetworking.shared.stopForwarding(for: sid)
            } else {
                _ = SessionNetworking.shared.stopAllForwarding()
            }
        }

        currentSession = nil
        if clearCallbacks {
            connectingSession = nil
        }
        actualHost = nil
        actualPort = nil
        isUsingTailscale = false
        tailscaleLocalPort = nil
        connectionStatus = ScrcpyStatusDisconnected
        isConnecting = false
        connectionStartTime = nil

        // Stop the silent-audio keep-alive engine if it was running —
        // there is nothing left to keep alive once the session is gone.
        BackgroundKeepAliveManager.shared.sessionDisconnected()

        // 只有在非后台被动/定时断开时才清除保存的上次会话，保证回前台自动重连可用
        if !preserveLastSession {
            clearLastSession()
        } else {
            print("💾 [SessionConnectionManager] Preserving last session for foreground auto-reconnect")
        }

        // 清理待执行的动作（如果需要）
        if clearPendingAction {
            pendingAction = nil
            isConnectingWithAction = false
            hasExecutedPendingAction = false
            currentActionConfirmationCallback = nil
            pendingConfirmationAction = nil
            pendingConfirmationCallback = nil
            print("🧹 [SessionConnectionManager] Pending action cleared")
        } else {
            print("💾 [SessionConnectionManager] Pending action preserved for reconnection")
        }

        // 清理 ScrcpyClientWrapper 实例
        scrcpyClientWrapper = nil

        if clearCallbacks {
            currentConnectionCallback = nil
            let clearAttemptId = self.connectionAttemptId
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                guard self.connectionAttemptId == clearAttemptId else { return }
                self.currentErrorCallback = nil
            }
        }

        if wasConnected {
            print("🧹 [SessionConnectionManager] Session cleared - was connected to \(previousHost ?? "unknown"):\(previousPort ?? "unknown")")
            print("⏰ [SessionConnectionManager] Connection time cleared")
        } else {
            print("🧹 [SessionConnectionManager] Session cleared - no previous connection")
        }
    }
    
    /// 连接成功后清理回调
    private func cleanupCallbacksAfterSuccess() {
        print("🧹 [SessionConnectionManager] Cleaning up callbacks after successful connection")
        
        // 清理状态回调，避免 ConnectionStatusView 继续接收更新
        currentConnectionCallback = nil
        
        // 清理错误回调
        currentErrorCallback = nil
        
        print("✅ [SessionConnectionManager] Callbacks cleaned up after successful connection")
    }
    
    /// 连接失败后清理回调
    private func cleanupCallbacksAfterFailure() {
        print("🧹 [SessionConnectionManager] Cleaning up callbacks after connection failure")
        
        // 清理状态回调
        currentConnectionCallback = nil
        
        // 错误回调已经在显示错误时处理，这里确保清理
        currentErrorCallback = nil
        
        print("❌ [SessionConnectionManager] Callbacks cleaned up after connection failure")
    }
    
    /// 检查是否需要重连到新会话
    /// - Parameters:
    ///   - newSession: 新的会话
    ///   - newConnectionInfo: 新会话的连接信息
    /// - Returns: 是否需要重连
    func shouldReconnect(to newSession: ScrcpySessionModel, with newConnectionInfo: NetworkConnectionInfo?) -> Bool {
        // 如果当前没有活跃连接（断开或上次连接失败），直接连接
        guard connectionStatus != ScrcpyStatusDisconnected && connectionStatus != ScrcpyStatusConnectingFailed else {
            print("🆕 [SessionConnectionManager] No active connection (\(connectionStatus.description)), will connect")
            return true
        }

        // 先检查会话类型是否相同（避免相同 host:port 但不同协议被误跳过）
        if let currentSession = currentSession, currentSession.deviceType != newSession.deviceType {
            print("🔀 [SessionConnectionManager] Different device type (\(currentSession.deviceType.rawValue) → \(newSession.deviceType.rawValue)), will reconnect")
            return true
        }

        // 若目标地址（原始或解析后）一致且相同会话，则无需重连
        if let currentSession = currentSession,
           currentSession.useTailscale == newSession.useTailscale,
           currentSession.hostReal == newSession.hostReal,
           currentSession.port == newSession.port {
            print("🔄 [SessionConnectionManager] Same connection (\(newSession.hostReal):\(newSession.port)), no reconnection needed")
            return false
        }

        let newHost = newConnectionInfo?.host ?? newSession.hostReal
        let newPort = newConnectionInfo?.port ?? newSession.port
        if actualHost == newHost && actualPort == newPort {
            print("🔄 [SessionConnectionManager] Same connection (\(newHost):\(newPort)), no reconnection needed")
            return false
        }

        print("🔀 [SessionConnectionManager] Different connection (\(actualHost ?? "unknown"):\(actualPort ?? "unknown") → \(newHost):\(newPort)), will reconnect")
        return true
    }

    /// 断开当前连接
    func disconnectCurrent(
        clearPendingAction: Bool = true,
        clearCallbacks: Bool = true,
        preserveLastSession: Bool = false,
        cancelPendingAttempt: Bool = true
    ) {
        if cancelPendingAttempt {
            isUserInitiatedDisconnect = true
            cancelVNCAutoReconnect(clearStatusMessage: true)
            connectingSession = nil
            connectionAttemptId = UUID()
            pendingConnectWorkItem?.cancel()
            pendingConnectWorkItem = nil
            connectionTask?.cancel()
            connectionTask = nil
            SessionNetworking.shared.statusUpdateCallback = nil
        }

        guard connectionStatus != ScrcpyStatusDisconnected || isConnecting || currentSession != nil else {
            print("🚫 [SessionConnectionManager] Already disconnected, no action needed")
            return
        }

        print("🔌 [SessionConnectionManager] Disconnecting current connection")

        // 使用 ScrcpyClientWrapper 的 disconnect 方法
        if let wrapper = scrcpyClientWrapper {
            wrapper.disconnectCurrentClient()
        } else if connectionStatus.isFullyConnected {
            // 备用方案：发送断开通知（用于向后兼容）
            print("⚠️ [SessionConnectionManager] No ScrcpyClientWrapper available, using notification fallback")
            NotificationCenter.default.post(
                name: Notification.Name("ScrcpyRequestDisconnectNotification"),
                object: nil
            )
        }

        // 清理当前会话并停止相关资源（包含仅停止当前会话的 Tailscale 转发）
        clearCurrentSession(
            clearPendingAction: clearPendingAction,
            clearCallbacks: clearCallbacks,
            preserveLastSession: preserveLastSession
        )
    }
    
    // MARK: - Utility Methods
    
    /// 获取当前连接的描述信息
    var connectionDescription: String {
        guard let session = currentSession else {
            return "No active connection"
        }
        
        let deviceType = session.deviceType.rawValue.uppercased()
        let sessionName = session.sessionName.isEmpty ? "\(session.hostReal):\(session.port)" : session.sessionName
        let connectionInfo = "\(actualHost ?? "unknown"):\(actualPort ?? "unknown")"
        
        var description = "[\(deviceType)] \(sessionName)"
        
        if isUsingTailscale {
            description += " via Tailscale (\(connectionInfo))"
        } else if actualHost != session.hostReal || actualPort != session.port {
            description += " → \(connectionInfo)"
        }
        
        return description
    }
    
    /// 获取连接状态的描述
    var statusDescription: String {
        return connectionStatus.description
    }
    
    /// 获取当前连接的持续时间（秒）
    var connectionDuration: TimeInterval {
        guard let startTime = connectionStartTime else {
            return 0
        }
        return Date().timeIntervalSince(startTime)
    }
    
    /// 获取格式化的连接持续时间字符串
    var formattedConnectionDuration: String {
        let duration = connectionDuration
        let minutes = Int(duration / 60)
        
        if minutes < 1 {
            return "< 1m"
        } else {
            return "\(minutes)m"
        }
    }
    
    // MARK: - Debug Methods
    
    /// 测试通知系统是否正常工作
    func testNotificationSystem() {
        print("🧪 [SessionConnectionManager] Testing notification system...")
        
        // 发送一个测试通知
        NotificationCenter.default.post(
            name: Notification.Name("ScrcpyStatusUpdated"),
            object: nil,
            userInfo: ["status": 0] // ScrcpyStatusDisconnected
        )
        
        print("🧪 [SessionConnectionManager] Test notification sent")
    }
    
    // MARK: - Action Execution Methods
    
    /// 执行待执行的动作（如果有）
    private func executePendingActionIfNeeded() {
        print("🔍 [SessionConnectionManager] Checking for pending action...")
        print("📊 [SessionConnectionManager] isConnectingWithAction: \(isConnectingWithAction)")
        print("📋 [SessionConnectionManager] pendingAction: \(pendingAction?.name ?? "nil")")
        print("✅ [SessionConnectionManager] hasExecutedPendingAction: \(hasExecutedPendingAction)")
        
        guard let action = pendingAction else {
            print("ℹ️ [SessionConnectionManager] No pending action to execute")
            return
        }
        
        guard !hasExecutedPendingAction else {
            print("⚠️ [SessionConnectionManager] Pending action already executed, skipping")
            return
        }
        
        print("🎬 [SessionConnectionManager] Executing pending action: \(action.name)")
        hasExecutedPendingAction = true
        
        switch action.executionTiming {
        case .immediate:
            print("⚡ [SessionConnectionManager] Executing action immediately")
            executeAction(action)
        case .delayed:
            print("⏰ [SessionConnectionManager] Executing action after \(action.delaySeconds) seconds delay")
            DispatchQueue.main.asyncAfter(deadline: .now() + TimeInterval(action.delaySeconds)) {
                self.executeAction(action)
            }
        case .confirmation:
            print("❓ [SessionConnectionManager] Action requires confirmation after connection")
            // 如果有确认回调，调用它；否则直接执行（兼容性）
            if let confirmationCallback = currentActionConfirmationCallback {
                confirmationCallback(action) { [weak self] in
                    print("✅ [SessionConnectionManager] User confirmed action, executing")
                    self?.executeAction(action)
                }
            } else {
                print("⚠️ [SessionConnectionManager] No confirmation callback, executing directly")
                executeAction(action)
            }
        }
        
        // 清理待执行的动作和标志
        pendingAction = nil
        isConnectingWithAction = false
        hasExecutedPendingAction = false
        currentActionConfirmationCallback = nil
        pendingConfirmationAction = nil
        pendingConfirmationCallback = nil
    }
    
    /// 执行具体的动作
    /// - Parameter action: 要执行的动作
    private func executeAction(_ action: ScrcpyAction) {
        guard let currentSession = currentSession else {
            print("❌ [SessionConnectionManager] Cannot execute action: no current session")
            return
        }
        
        print("🚀 [SessionConnectionManager] Executing action: \(action.name)")
        print("🔧 [SessionConnectionManager] Device type: \(currentSession.deviceType)")
        
        switch currentSession.deviceType {
        case .vnc, .rdp:
            print("🖥️ [SessionConnectionManager] Delegating desktop actions to VNC/RDP client")
            executeVNCActionsUsingClient(action)
        case .adb:
            print("📱 [SessionConnectionManager] Delegating ADB action to ADB client")
            executeADBActionUsingClient(action)
        case .ssh:
            print("ℹ️ [SessionConnectionManager] SSH sessions are managed by SSHTerminalView")
        case .web:
            print("ℹ️ [SessionConnectionManager] Web sessions are managed by WebBrowserView")
        @unknown default:
            print("⚠️ [SessionConnectionManager] Unknown device type: \(currentSession.deviceType)")
        }
        
        print("✅ [SessionConnectionManager] Action execution delegated successfully")
    }
    
    // MARK: - VNC Action Execution via Client
    
    /// 使用 ScrcpyClientWrapper 执行 VNC 动作
    /// - Parameter action: VNC 动作
    private func executeVNCActionsUsingClient(_ action: ScrcpyAction) {
        guard !action.vncQuickActions.isEmpty else {
            print("ℹ️ [SessionConnectionManager] No VNC actions to execute")
            return
        }
        
        guard let clientWrapper = scrcpyClientWrapper else {
            print("❌ [SessionConnectionManager] Cannot execute VNC actions: no ScrcpyClientWrapper available")
            return
        }
        
        print("🖥️ [SessionConnectionManager] Executing \(action.vncQuickActions.count) VNC actions via ScrcpyClientWrapper")
        
        // 检查是否包含 Input Keys 动作且需要键配置
        let hasInputKeys = action.vncQuickActions.contains(.inputKeys)
        if hasInputKeys && !action.vncInputKeysConfig.keys.isEmpty {
            // 执行带有键配置的 VNC 动作
            executeVNCActionsWithKeyConfig(action)
        } else {
            // 执行基本的 VNC 快捷动作
            let actionNumbers = action.vncQuickActions.compactMap { vncAction -> NSNumber? in
                return NSNumber(value: vncAction.toVNCQuickActionType())
            }
            
            clientWrapper.executeVNCActions(actionNumbers) { success, error  in
                DispatchQueue.main.async {
                    if success {
                        print("✅ [SessionConnectionManager] VNC actions executed successfully")
                    } else {
                        print("❌ [SessionConnectionManager] VNC actions execution failed: \(error)")
                    }
                }
            }
        }
    }
    
    /// 执行带有键配置的 VNC 动作
    /// - Parameter action: 包含键配置的 VNC 动作
    private func executeVNCActionsWithKeyConfig(_ action: ScrcpyAction) {
        guard let clientWrapper = scrcpyClientWrapper else {
            print("❌ [SessionConnectionManager] Cannot execute VNC key actions: no ScrcpyClientWrapper available")
            return
        }
        
        print("🔧 [SessionConnectionManager] Executing VNC actions with \(action.vncInputKeysConfig.keys.count) configured keys")
        
        // 构建键动作序列
        var keyActions: [[String: Any]] = []
        
        // 处理每个配置的键
        for vncKeyAction in action.vncInputKeysConfig.keys {
            if !vncKeyAction.modifiers.isEmpty {
                // 处理带修饰符的键
                for modifier in vncKeyAction.modifiers {
                    let modifierAction = [
                        "type": "key",
                        "keyCode": String(modifier.toVNCKeyCode()),
                        "action": "down" // 按下修饰符
                    ]
                    keyActions.append(modifierAction)
                }
                
                // 按下主键
                let mainKeyAction = [
                    "type": "key",
                    "keyCode": String(vncKeyAction.keyCode),
                    "action": "press" // 完整按键
                ]
                keyActions.append(mainKeyAction)
                
                // 释放修饰符（逆序）
                for modifier in vncKeyAction.modifiers.reversed() {
                    let modifierReleaseAction = [
                        "type": "key",
                        "keyCode": String(modifier.toVNCKeyCode()),
                        "action": "up" // 释放修饰符
                    ]
                    keyActions.append(modifierReleaseAction)
                }
            } else {
                // 处理简单键
                let keyAction = [
                    "type": "key",
                    "keyCode": String(vncKeyAction.keyCode),
                    "action": "press"
                ]
                keyActions.append(keyAction)
            }
        }
        
        // 如果还有其他 VNC 快捷动作（如 Sync Clipboard），也要执行
        let otherActions = action.vncQuickActions.filter { $0 != .inputKeys }
        if !otherActions.isEmpty {
            let actionNumbers = otherActions.compactMap { vncAction -> NSNumber? in
                return NSNumber(value: vncAction.toVNCQuickActionType())
            }
            
            // 先执行键动作，再执行其他快捷动作
            executeVNCKeyActionsDirectly(keyActions, intervalMs: action.vncInputKeysConfig.intervalMs) { success, error in
                if success {
                    print("✅ [SessionConnectionManager] VNC key actions executed successfully")
                    // 执行其他快捷动作
                    clientWrapper.executeVNCActions(actionNumbers) { success2, error2 in
                        DispatchQueue.main.async {
                            if success2 {
                                print("✅ [SessionConnectionManager] All VNC actions executed successfully")
                            } else {
                                print("❌ [SessionConnectionManager] VNC other actions failed: \(error2)")
                            }
                        }
                    }
                } else {
                    print("❌ [SessionConnectionManager] VNC key actions failed: \(error ?? "Unknown error")")
                }
            }
        } else {
            // 只执行键动作
            executeVNCKeyActionsDirectly(keyActions, intervalMs: action.vncInputKeysConfig.intervalMs) { success, error in
                DispatchQueue.main.async {
                    if success {
                        print("✅ [SessionConnectionManager] VNC key actions executed successfully")
                    } else {
                        print("❌ [SessionConnectionManager] VNC key actions failed: \(error ?? "Unknown error")")
                    }
                }
            }
        }
    }
    
    /// 直接执行 VNC 键动作（使用字典格式）
    /// - Parameters:
    ///   - keyActions: 键动作字典数组
    ///   - completion: 完成回调
    private func executeVNCKeyActionsDirectly(_ keyActions: [[String: Any]], intervalMs: Int, completion: @escaping (Bool, String?) -> Void) {
        guard scrcpyClientWrapper != nil else {
            completion(false, "No ScrcpyClientWrapper available")
            return
        }
        // 实际发送键事件到 VNC 客户端（通过通知）
        // 参照 ScrcpyVNCClient.m 中的 handleVNCKeyboardEvent -> sendKeyEvent 实现
        let notificationName = Notification.Name("ScrcpyVNCKeyboardEventNotification")
        let typeKey = "type" // kKeyType
        let keyCodeKey = "keyCode" // kKeyKeyCode
        let keyDown = "keyDown" // kKeyboardEventTypeKeyDown
        let keyUp = "keyUp"     // kKeyboardEventTypeKeyUp

        // 打印调试信息
        print("🔧 [SessionConnectionManager] Executing \(keyActions.count) VNC key actions (interval: \(intervalMs)ms)")

        // 事件调度：按顺序依次发送，支持 press/down/up
        let intervalSec = max(0, Double(intervalMs)) / 1000.0
        let pressHoldSec = min(0.06, max(0.02, intervalSec / 2.0)) // 按下到抬起的最小保持时间

        var cumulativeDelay: TimeInterval = 0

        for (index, keyAction) in keyActions.enumerated() {
            guard let codeStr = keyAction["keyCode"] as? String,
                  let code = Int(codeStr) else {
                print("⚠️ [SessionConnectionManager] Invalid key action (missing/invalid keyCode): \(keyAction)")
                continue
            }

            let action = (keyAction["action"] as? String ?? "press").lowercased()

            // 发送 keyDown
            if action == "down" || action == "press" {
                let delay = cumulativeDelay
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
                    NotificationCenter.default.post(name: notificationName, object: nil, userInfo: [typeKey: keyDown, keyCodeKey: NSNumber(value: code)])
                    print("⌨️ [SessionConnectionManager] -> keyDown \(code) (step \(index + 1))")
                }
            }

            // 发送 keyUp
            if action == "up" || action == "press" {
                let upDelay = cumulativeDelay + (action == "press" ? pressHoldSec : 0)
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + upDelay) {
                    NotificationCenter.default.post(name: notificationName, object: nil, userInfo: [typeKey: keyUp, keyCodeKey: NSNumber(value: code)])
                    print("⌨️ [SessionConnectionManager] -> keyUp \(code) (step \(index + 1))")
                }
            }

            // 累计间隔用于下一个按键
            cumulativeDelay += max(intervalSec, pressHoldSec)
        }

        // 在最后一个事件完成后回调完成
        let completionDelay = cumulativeDelay + 0.05
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + completionDelay) {
            completion(true, nil)
        }
    }
    
    // MARK: - ADB Action Execution via Client
    
    /// 使用 ScrcpyClientWrapper 执行 ADB 动作
    /// - Parameter action: ADB 动作
    private func executeADBActionUsingClient(_ action: ScrcpyAction) {
        guard let deviceSerial = getADBDeviceSerial() else {
            print("❌ [SessionConnectionManager] Cannot execute ADB action: no ADB device serial available")
            return
        }
        
        guard let clientWrapper = scrcpyClientWrapper else {
            print("❌ [SessionConnectionManager] Cannot execute ADB action: no ScrcpyClientWrapper available")
            return
        }
        
        print("📱 [SessionConnectionManager] Executing ADB action type: \(action.adbActionType.rawValue)")
        print("🎯 [SessionConnectionManager] Target ADB device serial: \(deviceSerial)")
        
        switch action.adbActionType {
        case .homeKey:
            print("🏠 [SessionConnectionManager] Executing Home key via ScrcpyClientWrapper")
            clientWrapper.executeADBHomeKey(onDevice: deviceSerial) { output, returnCode in
                DispatchQueue.main.async {
                    if returnCode == 0 {
                        print("✅ [SessionConnectionManager] Home key executed successfully on device: \(deviceSerial)")
                    } else {
                        print("❌ [SessionConnectionManager] Home key execution failed on device: \(deviceSerial), output: \(output ?? "N/A")")
                    }
                }
            }
            
        case .switchKey:
            print("🔀 [SessionConnectionManager] Executing Switch key via ScrcpyClientWrapper")
            clientWrapper.executeADBSwitchKey(onDevice: deviceSerial) { output, returnCode in
                DispatchQueue.main.async {
                    if returnCode == 0 {
                        print("✅ [SessionConnectionManager] Switch key executed successfully on device: \(deviceSerial)")
                    } else {
                        print("❌ [SessionConnectionManager] Switch key execution failed on device: \(deviceSerial), output: \(output ?? "N/A")")
                    }
                }
            }
            
        case .inputKeys:
            print("⌨️ [SessionConnectionManager] Executing input keys via ScrcpyClientWrapper")
            let keyCodes = action.adbInputKeysConfig.keys.map { NSNumber(value: $0.keyCode) }
            clientWrapper.executeADBKeySequence(keyCodes, onDevice: deviceSerial, interval: action.adbInputKeysConfig.intervalMs) { successCount, totalCount in
                DispatchQueue.main.async {
                    print("✅ [SessionConnectionManager] Key sequence execution completed: \(successCount)/\(totalCount) successful on device: \(deviceSerial)")
                }
            }
            
        case .shellCommands:
            print("💻 [SessionConnectionManager] Executing shell commands via ScrcpyClientWrapper")
            let commandLines = action.adbShellConfig.commands.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            clientWrapper.executeADBShellCommands(commandLines, onDevice: deviceSerial, interval: action.adbShellConfig.intervalMs) { successCount, totalCount in
                DispatchQueue.main.async {
                    print("✅ [SessionConnectionManager] Shell commands execution completed: \(successCount)/\(totalCount) successful on device: \(deviceSerial)")
                }
            }
        }
    }
    

    
    /// 获取当前设备地址（host:port格式）
    /// - Returns: 设备地址字符串，如果不可用则返回nil
    private func getDeviceAddress() -> String? {
        // 优先使用实际连接的地址（可能经过Tailscale代理）
        if let actualHost = actualHost, let actualPort = actualPort {
            return "\(actualHost):\(actualPort)"
        }
        
        // 备用方案：使用session中的原始地址
        if let session = currentSession {
            return "\(session.hostReal):\(session.port)"
        }
        
        return nil
    }
    
    /// 获取当前 ADB 设备的序列号（用于 ADB 命令执行）
    /// - Returns: ADB 设备序列号字符串，如果不可用则返回nil
    private func getADBDeviceSerial() -> String? {
        guard let session = currentSession, session.deviceType == .adb else {
            print("❌ [SessionConnectionManager] Cannot get ADB serial: no ADB session")
            return nil
        }
        
        // 如果通过 Tailscale 连接，使用 Tailscale 的本地转发地址作为设备序列号
        // 否则，使用原始的 host:port 作为设备序列号
        let adbSerial: String
        if isUsingTailscale, let host = actualHost, let port = actualPort {
            adbSerial = "\(host):\(port)"
            print("🔍 [SessionConnectionManager] ADB device serial (via Tailscale): \(adbSerial)")
        } else {
            adbSerial = "\(session.hostReal):\(session.port)"
            print("🔍 [SessionConnectionManager] ADB device serial: \(adbSerial)")
            if let actualHost = actualHost, let actualPort = actualPort,
               (actualHost != session.hostReal || actualPort != session.port) {
                print("🔗 [SessionConnectionManager] Connection via proxy: \(actualHost):\(actualPort)")
            }
        }
        
        return adbSerial
    }
    
    /// 设置等待确认的动作
    /// - Parameters:
    ///   - action: 等待确认的动作
    ///   - callback: 确认后的回调
    func setConfirmationAction(_ action: ScrcpyAction, callback: @escaping () -> Void) {
        pendingConfirmationAction = action
        pendingConfirmationCallback = callback
        print("💾 [SessionConnectionManager] Confirmation action set: \(action.name)")
    }
    
    /// 执行确认的动作
    func executeConfirmedAction() {
        guard let callback = pendingConfirmationCallback else {
            print("⚠️ [SessionConnectionManager] No pending confirmation callback")
            return
        }
        
        print("✅ [SessionConnectionManager] Executing confirmed action")
        callback()
        
        // 清理确认状态
        pendingConfirmationAction = nil
        pendingConfirmationCallback = nil
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    // MARK: - Objective-C Bridge Methods
    
    /// 获取当前连接的设备类型，供Objective-C代码调用
    /// - Returns: 设备类型字符串，"adb"或"vnc"，如果没有连接则返回nil
    @objc public func getCurrentDeviceType() -> String? {
        return currentSession?.deviceType.rawValue
    }
    
    /// 检查是否有当前活跃的连接，供Objective-C代码调用
    /// - Returns: 是否有活跃连接
    @objc public func hasActiveConnection() -> Bool {
        return currentSession != nil && connectionStatus.isActive
    }

    /// 获取当前 ADB 设备序列号（支持 Tailscale 代理地址），供 Objective-C 代码调用
    @objc public func getCurrentADBDeviceSerial() -> String? {
        return getADBDeviceSerial()
    }
    
    // MARK: - Error Detection Methods
    
    /// 检查scrcpy进程的最后输出中是否包含ERROR关键字，如果有则显示Alert
    private func checkForErrorsAndShowAlert(
        for session: ScrcpySessionModel?,
        isUserInitiated: Bool,
        isInBackground: Bool
    ) {
        // 仅 ADB/scrcpy 会话需要检查 scrcpy 进程输出（VNC/RDP 不应读取旧 ADB 静态缓冲）
        guard session?.deviceType == .adb else {
            return
        }

        // 调用C接口获取最后的输出
        guard let lastOutputCStr = scrcpy_process_get_last_output() else {
            print("ℹ️ [SessionConnectionManager] No last output available from scrcpy process")
            return
        }

        let lastOutput = String(cString: lastOutputCStr)
        let previousOutput = lastConsumedScrcpyErrorOutput
        lastConsumedScrcpyErrorOutput = lastOutput

        // 用户主动点断开或后台挂起断开时，不弹出「连接因错误已中断」警告框
        if isUserInitiated || isInBackground {
            print("ℹ️ [SessionConnectionManager] Suppressing scrcpy error alert (userInitiated=\(isUserInitiated), inBackground=\(isInBackground))")
            return
        }

        // 跳过空输出或与上次已消费完全一致的残留静态缓冲
        let trimmedOutput = lastOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOutput.isEmpty, lastOutput != previousOutput else {
            return
        }

        print("📝 [SessionConnectionManager] Last scrcpy output: \(lastOutput)")

        // 检查输出中是否包含错误关键字（不区分大小写）
        let errorKeywords = ["ERROR:", "FATAL:", "CRITICAL:", "FAILED:"]
        let upperOutput = lastOutput.uppercased()

        if let foundKeyword = errorKeywords.first(where: { upperOutput.contains($0) }) {
            // 提取错误相关的行，并过滤 Android 12+ MediaCodec 正常退出时的无害取消竞态日志
            let errorLines = extractErrorLines(from: lastOutput, keyword: foundKeyword)
            let meaningfulLines = errorLines
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.localizedCaseInsensitiveContains("Pending dequeue output buffer request cancelled") }

            guard !meaningfulLines.isEmpty else {
                print("ℹ️ [SessionConnectionManager] Ignoring benign MediaCodec teardown output")
                return
            }

            print("🚨 [SessionConnectionManager] Found \(foundKeyword) in scrcpy output, showing alert to user")

            let displayMessage = meaningfulLines.joined(separator: "\n")
            DispatchQueue.main.async {
                self.showErrorAlert(with: displayMessage)
            }
        } else {
            print("✅ [SessionConnectionManager] No error keywords found in scrcpy output")
        }
    }
    
    /// 从输出中提取包含错误关键字的行
    /// - Parameters:
    ///   - output: 完整的输出文本
    ///   - keyword: 找到的错误关键字
    /// - Returns: 包含错误的行组成的字符串
    private func extractErrorLines(from output: String, keyword: String) -> String {
        let lines = output.components(separatedBy: .newlines)
        let errorKeywords = ["ERROR:", "FATAL:", "CRITICAL:", "FAILED:"]
        
        // 查找包含任何错误关键字的行
        let errorLines = lines.filter { line in
            let upperLine = line.uppercased()
            return errorKeywords.contains { keyword in
                upperLine.contains(keyword)
            }
        }
        
        if errorLines.isEmpty {
            // 如果没有找到具体的错误行，返回整个输出的最后几行
            let lastLines = Array(lines.suffix(5)).joined(separator: "\n")
            return lastLines.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            // 返回错误行，但限制最多5行以免Alert过长
            let limitedErrorLines = Array(errorLines.prefix(5))
            return limitedErrorLines.joined(separator: "\n")
        }
    }
    
    /// 显示错误Alert给用户
    /// - Parameter errorMessage: 错误消息
    private func showErrorAlert(with errorMessage: String) {
        guard let frontmostWindow = getFrontmostWindow() else {
            print("❌ [SessionConnectionManager] No frontmost window found, cannot show error alert")
            return
        }
        
        print("🚨 [SessionConnectionManager] Showing error alert to user")
        
        // 限制错误消息长度，避免Alert过大
        let maxLength = 500
        let truncatedMessage = errorMessage.count > maxLength ? 
            String(errorMessage.prefix(maxLength)) + "..." : errorMessage
        
        let alert = UIAlertController(
            title: NSLocalizedString("Scrcpy Connection Error", comment: "Alert title when scrcpy connection fails"),
            message: String(
                format: NSLocalizedString("The connection was terminated due to an error:\n\n%@", comment: "Alert message for scrcpy connection error with details"),
                truncatedMessage
            ),
            preferredStyle: .alert
        )
        
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: "OK button"), style: .default) { _ in
            print("✅ [SessionConnectionManager] User acknowledged error alert")
        })
        
        // 如果消息被截断，添加"查看详情"按钮
        if errorMessage.count > maxLength {
            alert.addAction(UIAlertAction(title: NSLocalizedString("View Details", comment: "View details button"), style: .default) { _ in
                print("📋 [SessionConnectionManager] User requested full error details")
                self.showDetailedErrorAlert(with: errorMessage)
            })
        }
        
        // 从最前显示的窗口的根视图控制器展示Alert
        if let rootViewController = frontmostWindow.rootViewController {
            var topViewController = rootViewController
            
            // 找到最顶层的视图控制器
            while let presentedViewController = topViewController.presentedViewController {
                topViewController = presentedViewController
            }
            
            topViewController.present(alert, animated: true) {
                print("🎯 [SessionConnectionManager] Error alert presented successfully")
            }
        } else {
            print("❌ [SessionConnectionManager] No root view controller found on frontmost window")
        }
    }
    
    /// 获取最前显示的窗口
    /// - Returns: 最前显示的UIWindow实例
    private func getFrontmostWindow() -> UIWindow? {
        if #available(iOS 13.0, *) {
            // iOS 13+ 从活跃的 UIWindowScene 中获取关键窗口
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene,
                      windowScene.activationState == .foregroundActive else {
                    continue
                }
                
                // 获取该场景中的关键窗口
                for window in windowScene.windows {
                    if window.isKeyWindow {
                        return window
                    }
                }
                
                // 如果没有关键窗口，返回第一个可见窗口
                return windowScene.windows.first { $0.isHidden == false }
            }
        } else {
            // iOS 12 及以下使用传统方式
            if let keyWindow = UIApplication.shared.keyWindow {
                return keyWindow
            }
            return UIApplication.shared.windows.first { $0.isHidden == false }
        }
        
        return nil
    }
    
    /// 显示详细错误信息Alert
    /// - Parameter errorMessage: 完整的错误消息
    private func showDetailedErrorAlert(with errorMessage: String) {
        guard let frontmostWindow = getFrontmostWindow() else {
            print("❌ [SessionConnectionManager] No frontmost window found for detailed error alert")
            return
        }
        
        print("📋 [SessionConnectionManager] Showing detailed error alert")
        
        let alert = UIAlertController(
            title: NSLocalizedString("Detailed Error Information", comment: "Title for detailed error info alert"),
            message: errorMessage,
            preferredStyle: .alert
        )
        
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: "OK button"), style: .default) { _ in
            print("✅ [SessionConnectionManager] User closed detailed error alert")
        })
        
        // 从最前显示的窗口的根视图控制器展示Alert
        if let rootViewController = frontmostWindow.rootViewController {
            var topViewController = rootViewController
            
            // 找到最顶层的视图控制器
            while let presentedViewController = topViewController.presentedViewController {
                topViewController = presentedViewController
            }
            
            topViewController.present(alert, animated: true) {
                print("📋 [SessionConnectionManager] Detailed error alert presented successfully")
            }
        }
    }

    // MARK: - Auto Reconnect Methods

    /// 保存当前会话(如果启用了自动重连)
    private func saveCurrentSessionIfAutoReconnectEnabled() {
        let autoReconnectEnabled = UserDefaults.standard.bool(forKey: "settings.auto_reconnect.enabled")
        guard autoReconnectEnabled else {
            print("ℹ️ [SessionConnectionManager] Auto reconnect disabled, skip saving session on connect")
            return
        }

        guard let session = currentSession else {
            print("⚠️ [SessionConnectionManager] No current session to save on connect")
            return
        }

        print("💾 [SessionConnectionManager] Connection successful, saving session for auto-reconnect...")
        print("   - Session name: \(session.sessionName)")
        print("   - Session host: \(session.hostReal)")
        print("   - Session port: \(session.port)")
        print("   - Device type: \(session.deviceType.rawValue)")
        saveLastSession(session)
    }

    /// 保存上次连接的会话到 UserDefaults
    /// - Parameter session: 要保存的会话
    private func saveLastSession(_ session: ScrcpySessionModel) {
        do {
            let encoder = JSONEncoder()
            let data = try encoder.encode(session)
            UserDefaults.standard.set(data, forKey: lastSessionKey)
            print("✅ [SessionConnectionManager] Last session saved successfully to UserDefaults")
        } catch {
            print("❌ [SessionConnectionManager] Failed to save last session: \(error)")
        }
    }

    /// 从 UserDefaults 恢复上次连接的会话
    /// - Returns: 上次连接的会话,如果不存在或解析失败则返回 nil
    private func loadLastSession() -> ScrcpySessionModel? {
        guard let data = UserDefaults.standard.data(forKey: lastSessionKey) else {
            print("ℹ️ [SessionConnectionManager] No saved last session found")
            return nil
        }

        do {
            let decoder = JSONDecoder()
            let session = try decoder.decode(ScrcpySessionModel.self, from: data)
            print("📂 [SessionConnectionManager] Last session loaded successfully: \(session.sessionName)")
            return session
        } catch {
            print("❌ [SessionConnectionManager] Failed to load last session: \(error)")
            return nil
        }
    }

    /// 清除保存的上次连接会话
    private func clearLastSession() {
        UserDefaults.standard.removeObject(forKey: lastSessionKey)
        print("🧹 [SessionConnectionManager] Last session cleared")
    }

    /// 尝试自动重连(如果需要)
    private func attemptAutoReconnectIfNeeded() {
        print("🔍 [SessionConnectionManager] --- Auto Reconnect Check Start ---")

        // 检查是否有待处理的 URL scheme,如果有则优先处理 URL scheme
        if AppSchemeManagerV2.shared.pendingScheme != nil {
            print("⏭️ [SessionConnectionManager] URL scheme is pending, skipping auto reconnect")
            print("🔍 [SessionConnectionManager] --- Auto Reconnect Check End ---")
            return
        }

        // 检查是否启用了自动重连
        let autoReconnectEnabled = UserDefaults.standard.bool(forKey: "settings.auto_reconnect.enabled")
        print("⚙️ [SessionConnectionManager] Auto reconnect setting: \(autoReconnectEnabled)")

        guard autoReconnectEnabled else {
            print("⏭️ [SessionConnectionManager] Auto reconnect is disabled, skipping")
            print("🔍 [SessionConnectionManager] --- Auto Reconnect Check End ---")
            return
        }

        // 如果当前已经有活跃连接,不需要重连
        print("📊 [SessionConnectionManager] Checking current connection state...")
        print("   - Is active: \(connectionStatus.isActive)")
        print("   - Is connecting: \(isConnecting)")

        guard !connectionStatus.isActive else {
            print("✅ [SessionConnectionManager] Already connected, no need to reconnect")
            print("🧹 [SessionConnectionManager] Clearing saved session to avoid duplicate")
            clearLastSession()
            print("🔍 [SessionConnectionManager] --- Auto Reconnect Check End ---")
            return
        }

        // 如果正在连接中,不尝试重连
        guard !isConnecting else {
            print("🔄 [SessionConnectionManager] Already connecting, skip auto reconnect")
            print("🔍 [SessionConnectionManager] --- Auto Reconnect Check End ---")
            return
        }

        // 尝试加载上次保存的会话
        print("📂 [SessionConnectionManager] Loading saved session...")
        guard let lastSession = loadLastSession() else {
            print("ℹ️ [SessionConnectionManager] No saved session found, nothing to reconnect")
            print("🔍 [SessionConnectionManager] --- Auto Reconnect Check End ---")
            return
        }

        print("✅ [SessionConnectionManager] Found saved session to reconnect:")
        print("   - Session name: \(lastSession.sessionName)")
        print("   - Session host: \(lastSession.hostReal)")
        print("   - Session port: \(lastSession.port)")
        print("   - Device type: \(lastSession.deviceType.rawValue)")
        print("⏰ [SessionConnectionManager] Will attempt reconnect after 0.5 second delay...")

        // 延迟一小段时间再重连,避免在应用启动过程中立即连接
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self else { return }

            print("⏰ [SessionConnectionManager] Delay completed, rechecking connection state...")

            // 再次检查连接状态,确保在延迟期间没有建立连接
            guard !self.connectionStatus.isActive && !self.isConnecting else {
                print("✅ [SessionConnectionManager] Connection already established during delay")
                print("🧹 [SessionConnectionManager] Clearing saved session")
                self.clearLastSession()
                print("🔍 [SessionConnectionManager] --- Auto Reconnect Attempt Cancelled ---")
                return
            }

            print("🚀 [SessionConnectionManager] Starting auto reconnect...")
            print("🔍 [SessionConnectionManager] --- Auto Reconnect Check End ---")

            // 执行自动重连
            self.connectToSession(lastSession,
                statusCallback: { status, message, isConnecting in
                    print("🔄 [SessionConnectionManager] Auto reconnect status update:")
                    print("   - Status: \(status.description)")
                    print("   - Is connecting: \(isConnecting)")
                    if let msg = message {
                        print("   - Message: \(msg)")
                    }
                },
                errorCallback: { title, message in
                    print("❌ [SessionConnectionManager] Auto reconnect failed:")
                    print("   - Title: \(title)")
                    print("   - Message: \(message)")
                    print("🧹 [SessionConnectionManager] Clearing saved session after failure")
                    self.clearLastSession()
                }
            )
        }
    }
}
