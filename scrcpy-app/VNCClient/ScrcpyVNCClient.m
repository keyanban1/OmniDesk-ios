//
//  ScrcpyVNCClient.m
//  VNCClient
//
//  Created by Ethan on 6/28/25.
//

#import "ScrcpyVNCClient.h"
#import "ScrcpyConstants.h"
#import "ScrcpyBlockWrapper.h"
#import "ScrcpyCommon.h"
#import "ScrcpyVNCRuntime.h"
#import <UIKit/UIKit.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <netinet/ip.h>
#import <os/lock.h>
#import <stdatomic.h>

// Local definition for modifier mask used to augment keys
typedef NS_OPTIONS(NSUInteger, ScrcpyModifierMask) {
    ScrcpyModifierMaskNone  = 0,
    ScrcpyModifierMaskMeta  = 1 << 0,
    ScrcpyModifierMaskCtrl  = 1 << 1,
    ScrcpyModifierMaskAlt   = 1 << 2,
    ScrcpyModifierMaskShift = 1 << 3,
};

// Uppercase mapping for letters when Shift is active
static inline int ScrcpyVNCShiftedKeysym(int keysym, BOOL shiftActive) {
    if (!shiftActive) return keysym;
    // Letters: a-z -> A-Z
    if (keysym >= XK_a && keysym <= XK_z) {
        return keysym - (XK_a - XK_A);
    }
    return keysym;
}


@interface ScrcpyVNCClient () <ScrcpyClientProtocol>
// NSOperationQueue to manange connections
@property (nonatomic, strong)   NSOperationQueue    *connectionQueue;
// Current connection operation
@property (nonatomic, strong)   NSBlockOperation    *currentConnectionOperation;
// Control force stop
@property (nonatomic, assign)   BOOL                forceStop;
// Cleanup flag to prevent multiple cleanup calls
@property (nonatomic, assign)   BOOL                isCleaningUp;

@end

@interface ScrcpyVNCClient ()
@property (nonatomic, assign) ScrcpyModifierMask lastAugmentedMask;
@property (nonatomic, assign) BOOL lockMeta, lockCtrl, lockAlt, lockShift;
@property (nonatomic, assign) BOOL candMeta, candCtrl, candAlt, candShift;
@property (nonatomic, assign) BOOL nextKeyAlreadyCombined;
// Track physical (real) modifier key down states from SDL events
@property (nonatomic, assign) BOOL physMetaDown, physCtrlDown, physAltDown, physShiftDown;
// Track RFB wire-level modifier key states (covers SDL keyboard, soft toolbar, and shortcut pills)
@property (nonatomic, assign) BOOL rfbSuperDown, rfbCtrlDown, rfbAltDown, rfbShiftDown;
// Debounce timestamp for VNC Windows lock-screen helper (Win+L)
@property (nonatomic, assign) CFAbsoluteTime lastLockTriggerTime;
// Generation & throttling state for post-resize / post-unlock black-frame auto-recovery
@property (nonatomic, assign) NSUInteger resizeRefreshGeneration;
@property (nonatomic, assign) NSInteger consecutiveBlackRecoveryCount;
@property (nonatomic, assign) BOOL blackRecoveryScheduled;
@property (nonatomic, assign) CFAbsoluteTime lastBlackRecoveryTime;
// Timestamp (CFAbsoluteTime) of last non-modifier key pressed while any modifier was active
@property (nonatomic, assign) CFAbsoluteTime lastKeyWithModifierTime;
// Timestamp of last non-modifier key press (for suppressing duplicate SDL_EVENT_TEXT_INPUT)
@property (nonatomic, assign) CFAbsoluteTime lastNonModifierKeyTime;
// Mutex serializing all RFB client-to-server socket writes across threads
@property (nonatomic, strong) NSLock *rfbWriteLock;
// Serial background queue for non-blocking clipboard & text paste transmission
@property (nonatomic, strong) dispatch_queue_t vncSendQueue;
// Semaphore signaled when vncMessageLoop exits so teardown never frees rfbClient mid-read
@property (nonatomic, strong) dispatch_semaphore_t messageLoopDoneSemaphore;
@property (nonatomic, assign) BOOL messageLoopRunning;
// Adaptive quality & control-priority scheduling state (protected by _adaptiveLock)
@property (nonatomic, assign) int baseCompressionLevel;
@property (nonatomic, assign) int adaptiveQualityTier;
@property (nonatomic, assign) BOOL framebufferUpdateInFlight;
@property (nonatomic, assign) BOOL deferredUpdateScheduled;
@property (nonatomic, assign) CFAbsoluteTime lastUpdateRequestSentTime;
@property (nonatomic, assign) CFAbsoluteTime lastControlEventTime;
@property (nonatomic, assign) CFAbsoluteTime lastPointerSendTime;
@property (nonatomic, assign) CFAbsoluteTime goodNetworkSinceTime;
@property (nonatomic, assign) CFAbsoluteTime lastSlowFrameTime;
@property (nonatomic, assign) CFAbsoluteTime lastTCPSampleTime;
@property (nonatomic, assign) double smoothedFrameRTTMs;
@property (nonatomic, assign) int consecutiveSlowFrames;
@property (nonatomic, assign) int consecutiveFastFrames;
@property (nonatomic, assign) int consecutiveHighRTTTicks;
// Sub-pixel fractional accumulators for silky 1-pixel precision mouse micro-adjustments
@property (nonatomic, assign) CGFloat dragAccumX;
@property (nonatomic, assign) CGFloat dragAccumY;
@end

@implementation ScrcpyVNCClient {
    os_unfair_lock _adaptiveLock;
    _Atomic uint64_t _sessionGeneration;
}

// Throttling for high-frequency logs
static CFAbsoluteTime kVNCLogThrottleInterval = 2.0; // seconds
static CFAbsoluteTime sLastIncrementalUpdateLogTime = 0;
static NSUInteger sSuppressedIncrementalUpdateLogs = 0;

- (instancetype)init {
    self = [super init];
    if (self) {
        self.sdlDelegate = [[SDLUIKitDelegate alloc] init];
        self.imagePixelsSize = CGSizeZero;
        self.currentRenderer = NULL;
        self.currentTexture = NULL;
        self.connected = NO;
        self.scrcpyStatus = ScrcpyStatusDisconnected;
        self.isCleaningUp = NO;
        self.rfbWriteLock = [[NSLock alloc] init];
        self.vncSendQueue = dispatch_queue_create("com.scrcpy.vnc.send", DISPATCH_QUEUE_SERIAL);
        self.messageLoopRunning = NO;
        _adaptiveLock = OS_UNFAIR_LOCK_INIT;
        atomic_init(&_sessionGeneration, 0);
        self.baseCompressionLevel = 6;
        self.adaptiveQualityTier = 0;
        
        // 初始化鼠标坐标（屏幕中心）
        self.currentMouseX = 0;
        self.currentMouseY = 0;
        
        // 初始化滚动累积器和上一次偏移量
        self.scrollAccumulatorY = 0.0;
        self.lastScrollOffset = CGPointZero;
        
        // 初始化缩放相关属性
        self.currentZoomScale = 1.0;
        self.zoomCenterX = 0.5;
        self.zoomCenterY = 0.5;
        self.zoomUpdatePending = NO;
        self.hasAppliedInitialDisplayMode = NO;
        
        // 初始化视图偏移量
        self.viewOffsetX = 0;
        self.viewOffsetY = 0;
        self.smoothOriginX = 0;
        self.smoothOriginY = 0;
        self.hasSmoothOrigin = NO;
        
        // 初始化渲染参数
        self.renderWidth = 0;
        self.renderHeight = 0;
        self.remoteDesktopWidth = 0;
        self.remoteDesktopHeight = 0;
        
        // 初始化连续更新状态（基于RoyalVNC实现）
        self.areContinuousUpdatesSupported = NO;
        self.areContinuousUpdatesEnabled = NO;
        self.incrementalUpdatesEnabled = NO;
        
        // Connection Queue
        self.connectionQueue = [[NSOperationQueue alloc] init];
        self.connectionQueue.maxConcurrentOperationCount = 1; // 确保串行执行连接操作
        self.connectionQueue.qualityOfService = NSQualityOfServiceUserInteractive;
        
        // 监听断开连接通知
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleDisconnectRequest:)
                                                     name:@"ScrcpyRequestDisconnectNotification"
                                                   object:nil];

        // 监听画质模式切换通知（悬浮工具栏分段控件 / 点击状态栏胶囊）
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleQualityModePreferenceChanged:)
                                                     name:ScrcpyVNCQualityModeDidChangeNotification
                                                   object:nil];
        
        // 监听VNC鼠标事件通知
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleVNCMouseEvent:)
                                                     name:kNotificationVNCMouseEvent
                                                   object:nil];
        
        // 监听VNC拖拽偏移量通知
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleVNCDragOffset:)
                                                     name:kNotificationVNCDragOffset
                                                   object:nil];
        
        // 监听VNC拖拽状态通知（用于记录拖拽开始位置）
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleVNCDragState:)
                                                     name:kNotificationVNCDrag
                                                   object:nil];
        
        // 监听VNC滚动事件通知
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleVNCScrollEvent:)
                                                     name:kNotificationVNCScrollEvent
                                                   object:nil];
        
        // 监听VNC缩放事件通知
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleVNCZoomEvent:)
                                                     name:@"ScrcpyVNCZoomNotification"
                                                   object:nil];
        
        // 监听VNC键盘事件通知
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleVNCKeyboardEvent:)
                                                     name:kNotificationVNCKeyboardEvent
                                                   object:nil];

        // Observe toolbar modifier state updates and next-key flag
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onModifierStateUpdated:)
                                                     name:kNotificationVNCModifierStateUpdated
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onNextKeyAlreadyCombined:)
                                                     name:kNotificationVNCNextKeyAlreadyCombined
                                                   object:nil];

        // 监听 VNC 同步剪贴板请求（由菜单触发）
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleVNCSyncClipboardRequest:)
                                                     name:kNotificationVNCSyncClipboardRequest
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    NSLog(@"🔌 [ScrcpyVNCClient] dealloc called");
    
    // 取消所有操作
    if (self.connectionQueue) {
        [self.connectionQueue cancelAllOperations];
    }
    
    // 清理当前操作引用
    self.currentConnectionOperation = nil;
    
    // 移除通知观察者
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    
    // 断开VNC连接
    [self disconnect];
    
    NSLog(@"🔌 [ScrcpyVNCClient] dealloc completed");
}

- (UIWindowScene *)currentScene {
    for (UIWindowScene *scene in [[UIApplication sharedApplication] connectedScenes]) {
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            return scene;
        }
    }
    return nil;
}

#pragma mark - VNC消息循环

- (void)vncMessageLoopWithDoneSemaphore:(dispatch_semaphore_t)doneSem {
    // 性能诊断
    static int sMessagesReceived = 0;
    static int sTimeouts = 0;
    static CFAbsoluteTime sLastStatTime = 0;

    @try {
        while (self.connected && !self.forceStop && ![[NSThread currentThread] isCancelled]) {
            // 检查当前连接操作是否被取消
            if (self.currentConnectionOperation && self.currentConnectionOperation.isCancelled) {
                NSLog(@"🔌 [ScrcpyVNCClient] Current connection operation cancelled, stopping message loop");
                break;
            }

            rfbClient *client = self.rfbClient;
            if (!client || client->sock == RFB_INVALID_SOCKET) {
                break;
            }

            // WaitForMessage 单位是微秒 (usecs)：有数据包时 select 立即 0ms 唤醒；
            // 空闲时放宽到 100ms/200ms 轮询显著减少 CPU 唤醒次数，disconnect 时 shutdown(sock) 会立刻唤醒 select。
            unsigned int timeout = self.areContinuousUpdatesEnabled ? 200000 : 100000;

            int i = WaitForMessage(client, timeout);

            if (self.forceStop || !self.connected) {
                break;
            }

            if (i < 0) {
                if (self.forceStop) {
                    break;
                }
                NSString *reason = VNCRuntimeLocalizedFailureReason() ?: @"VNC server closed connection";
                NSLog(@"🔌 [ScrcpyVNCClient] VNC message wait failed (%@), breaking loop", reason);
                self.connected = NO;
                self.scrcpyStatus = ScrcpyStatusDisconnected;
                ScrcpyUpdateStatus(ScrcpyStatusDisconnected, reason.UTF8String);
                break;
            }

            // 再次检查连接状态
            if (client->sock == RFB_INVALID_SOCKET) {
                break;
            }

            // 统计消息接收情况
            if (i > 0) {
                sMessagesReceived++;
            } else {
                sTimeouts++;
            }

            // 每 10 秒且有实际消息时输出一次统计（避免空闲时每秒刷日志唤醒磁盘 I/O）
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (now - sLastStatTime >= 10.0) {
                if (sMessagesReceived > 0) {
                    NSLog(@"📈 [VNC MsgLoop] 10s Received: %d msgs, Timeouts: %d, ContinuousUpdates: %@",
                          sMessagesReceived, sTimeouts, self.areContinuousUpdatesEnabled ? @"YES" : @"NO");
                }
                sMessagesReceived = 0;
                sTimeouts = 0;
                sLastStatTime = now;
            }

            if (i > 0) {
                CFAbsoluteTime handleStart = CFAbsoluteTimeGetCurrent();
                if (!HandleRFBServerMessage(client)) {
                    if (self.forceStop) {
                        break;
                    }
                    NSString *reason = VNCRuntimeLocalizedFailureReason() ?: @"VNC server closed connection";
                    NSLog(@"🔌 [ScrcpyVNCClient] VNC server message handling failed (%@), breaking loop", reason);
                    self.connected = NO;
                    self.scrcpyStatus = ScrcpyStatusDisconnected;
                    ScrcpyUpdateStatus(ScrcpyStatusDisconnected, reason.UTF8String);
                    break;
                }
                CFAbsoluteTime handleEnd = CFAbsoluteTimeGetCurrent();
                double handleTime = (handleEnd - handleStart) * 1000.0;
                if (handleTime > 50.0) {
                    NSLog(@"⚠️ [VNC MsgLoop] HandleRFBServerMessage took %.1fms", handleTime);
                }
                // 仅用真实消息读取+解码耗时评估（不含静止等待时间）
                [self evaluateAdaptiveQualityWithTransferMs:handleTime];
            }

            // 每秒采样内核 TCP_CONNECTION_INFO 的真实 RTT（LAN）或检查空闲恢复（Tailscale）
            if (now - self.lastTCPSampleTime >= 1.0) {
                self.lastTCPSampleTime = now;
                [self evaluateAdaptiveQualityPeriodicTick];
            }

            // 检查是否有连续更新相关的消息
            VNCRuntimeCheckForContinuousUpdatesMessage(client);

            // 传统增量模式下：桌面静止时服务器不回包属于完全正常行为，绝不判为卡顿或降档！
            // 仅在首帧迟迟未出现时强制发起一次非增量整屏刷新，其余情况只按需补发保活请求。
            if (i == 0 && !self.areContinuousUpdatesEnabled) {
                BOOL needFirstFrameRecovery = NO;
                os_unfair_lock_lock(&_adaptiveLock);
                if (self.scrcpyStatus < ScrcpyStatusSDLWindowAppeared &&
                    self.framebufferUpdateInFlight &&
                    self.lastUpdateRequestSentTime > 0 &&
                    (CFAbsoluteTimeGetCurrent() - self.lastUpdateRequestSentTime) >= 2.5) {
                    self.framebufferUpdateInFlight = NO;
                    needFirstFrameRecovery = YES;
                }
                os_unfair_lock_unlock(&_adaptiveLock);
                if (needFirstFrameRecovery) {
                    NSLog(@"🔄 [ScrcpyVNCClient] First frame pending >2.5s -> forcing full framebuffer refresh");
                    self.incrementalUpdatesEnabled = NO;
                }
                [self sendSmartFramebufferUpdateRequest];
            }
        }
    } @finally {
        if (self.messageLoopDoneSemaphore == doneSem) {
            self.messageLoopRunning = NO;
        }
        if (doneSem) {
            dispatch_semaphore_signal(doneSem);
        }
        NSLog(@"🔌 [ScrcpyVNCClient] VNC message loop ended");
    }
}

#pragma mark - SDL事件循环

- (void)SDLEventLoop {
    // 运行一小段时间等待其他UI事件
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, NO);

    // Drop any stale SDL_EVENT_QUIT still sitting in the PROCESS-GLOBAL SDL
    // event queue. SDL is linked once and shared between the ADB and VNC
    // sessions, and ADB's -stopScrcpy pushes SDL_EVENT_QUIT on disconnect. If
    // the user disconnects ADB and immediately connects VNC, that leftover
    // QUIT (or one synthesised by iOS during the previous VC's unbalanced
    // appearance transition) would be dequeued here and tear the fresh VNC
    // window down ~immediately after connect — the "connected but no picture"
    // bug. Flush it before we start honoring QUIT for this session.
    SDL_FlushEvent(SDL_EVENT_QUIT);

    SDL_SetiOSEventPump(true);
    SDL_Event e;

    // Guard window against a QUIT that slips in just after the flush — e.g.
    // the previous VC's unbalanced appearance transition can make iOS/SDL
    // emit a QUIT a few dozen ms into the new session (observed ~173ms after
    // connect). A genuine disconnect never arrives that fast; it comes via
    // -disconnect / -stopScrcpy setting forceStop directly. Ignore QUIT for
    // the first 800ms so it can't tear down a just-established session.
    const uint64_t quitGuardUntilMs = SDL_GetTicks() + 800;

    while (self.connected && !self.forceStop) {
        if (!SDL_PollEvent(&e)) {
            // 事件驱动休眠（50ms 超时 + returnAfterSourceHandled=true）：
            // 有任何触摸、键盘、Metal 渲染或主队列事件时 0ms 立即唤醒；
            // 静止画面下将主线程空转唤醒从 250Hz 降至 20Hz，显著降低 CPU 发热。
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true);
            continue;
        }
        
        switch (e.type) {
            // SDL3 flattened display + window events: there is no
            // SDL_DISPLAYEVENT / SDL_WINDOWEVENT wrapper; each sub-kind has
            // its own e.type value. Drop the display info log and promote
            // the inner window cases to peers of e.type.

            case SDL_EVENT_WINDOW_EXPOSED:
                if (self.rfbClient) {
                    // 使用智能帧更新请求
                    [self sendSmartFramebufferUpdateRequest];
                }
                break;

            case SDL_EVENT_WINDOW_RESIZED:
                // Re-render locally to fit the new window bounds rather than sending
                // SendExtDesktopSize (which sends iPhone logical points like 393x852 and
                // can cause RealVNC/TightVNC servers to drop the connection on foreground).
                if (self.connected) {
                    VNCRuntimeForceRender(self);
                }
                break;

            case SDL_EVENT_WINDOW_FOCUS_GAINED:
                // Do NOT auto-read UIPasteboard / send SendClientCutText on every focus regain:
                // on iOS 16+, reading UIPasteboard triggers the system "Allow Paste" modal which
                // steals focus in a loop and can desync/drop VNC sessions. Clipboard sync is
                // triggered cleanly via the explicit Clipboard Sync toolbar button instead.
                break;

            case SDL_EVENT_WINDOW_FOCUS_LOST:
                NSLog(@"SDL_EVENT_WINDOW_FOCUS_LOST");
                break;
                
            case SDL_EVENT_QUIT:
                if (SDL_GetTicks() < quitGuardUntilMs) {
                    NSLog(@"🔌 [ScrcpyVNCClient] Ignoring early SDL_EVENT_QUIT within startup guard window");
                    break;
                }
                // Only exit SDLEventLoop on intentional disconnect (self.forceStop == YES).
                // Modal alerts, iOS paste permission prompts, or UIKit focus transitions can
                // occasionally emit a spurious SDL_EVENT_QUIT on iOS and must NOT drop the VNC session.
                if (!self.forceStop) {
                    NSLog(@"🔌 [ScrcpyVNCClient] Ignoring non-disconnect SDL_EVENT_QUIT while session active");
                    break;
                }
                NSLog(@"🔌 [ScrcpyVNCClient] SDL_EVENT_QUIT event received (disconnect requested)");
                break;
                
            case SDL_EVENT_KEY_DOWN:
            case SDL_EVENT_KEY_UP:
                // 处理键盘按键事件
                [self handleSDLKeyboardEvent:&e];
                break;
                
            case SDL_EVENT_TEXT_INPUT:
                // 处理文本输入事件
                [self handleSDLTextInputEvent:&e];
                break;
                
            default:
                // 忽略其他事件，包括鼠标事件（由上层处理）
                break;
        }
    }

    // 1. Mark disconnected & unblock vncMessageLoop via socket shutdown BEFORE freeing rfbClient / SDL
    atomic_fetch_add(&_sessionGeneration, 1);
    self.connected = NO;
    self.isLeftButtonHeld = NO;
    self.forceStop = YES;
    rfbClient *clientToClean = self.rfbClient;
    if (clientToClean && clientToClean->sock != RFB_INVALID_SOCKET) {
        shutdown(clientToClean->sock, SHUT_RDWR);
    }
    dispatch_semaphore_t doneSem = self.messageLoopDoneSemaphore;
    self.messageLoopDoneSemaphore = nil;
    if (doneSem) {
        dispatch_semaphore_wait(doneSem,
                                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)));
    }
    self.messageLoopRunning = NO;

    // 2. Invalidate saved SDL pointers & callbacks first so any queued main-queue render block skips safely
    if (clientToClean) {
        VNCRuntimeCleanupCallbacks(clientToClean);
    }

    // 3. 清理全局光标纹理
    VNCRuntimeCleanupGlobalCursorTexture();

    // 4. 清理SDL纹理
    if (self.currentTexture) {
        SDL_DestroyTexture(self.currentTexture);
        self.currentTexture = NULL;
    }

    // 5. 清理SDL渲染器（Metal后端）
    if (self.currentRenderer) {
        SDL_DestroyRenderer(self.currentRenderer);
        self.currentRenderer = NULL;
    }

    // 6. 清理VNC客户端（在 rfbWriteLock 保护下置空并释放）
    if (clientToClean) {
        SDL_Surface *surface = rfbClientGetClientData(clientToClean, SDL_Init);
        if (surface) {
            SDL_DestroySurface(surface);
        }

        [self.rfbWriteLock lock];
        self.rfbClient = NULL;
        [self.rfbWriteLock unlock];

        rfbClientCleanup(clientToClean);
    }

    // 7. 在销毁 SDL UIWindow 之前先结束 SDL 窗口内的文本编辑与软键盘焦点，防止 UIKit 悬挂 FirstResponder
    if ([NSThread isMainThread]) {
        SDL_Window *focusWin = SDL_GetKeyboardFocus() ?: SDL_GetMouseFocus();
        if (focusWin) {
            SDL_StopTextInput(focusWin);
        }
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) { continue; }
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *win in windowScene.windows) {
                NSString *rootCls = win.rootViewController ? NSStringFromClass([win.rootViewController class]) : @"";
                if ([rootCls containsString:@"SDL"]) {
                    [win endEditing:YES];
                }
            }
        }
    }

    // 8. 重置系统边缘手势拦截并退出SDL
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "0");
    SDL_Quit();
    SDL_SetiOSEventPump(false);

    if (self.scrcpyStatus != ScrcpyStatusDisconnected) {
        self.scrcpyStatus = ScrcpyStatusDisconnected;
        ScrcpyUpdateStatus(ScrcpyStatusDisconnected, "VNC session ended");
    }

    NSLog(@"✅ [ScrcpyVNCClient] SDL main loop ended");
}

#pragma mark - VNC Clipboard

- (void)handleVNCSyncClipboardRequest:(NSNotification *)notification {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"📋 [ScrcpyVNCClient] Ignoring clipboard sync request: not connected");
        // 提示用户（无内容或未连接时提示）
        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClipboardSynced
                                                            object:nil
                                                          userInfo:@{ kKeyIsEmpty: @YES }];
        return;
    }
    // 复用现有的动作实现：1 = SyncClipboard
    [self executeVNCActions:@[@1] completion:^(BOOL success, NSString * _Nonnull error) {
        if (!success) {
            NSLog(@"❌ [ScrcpyVNCClient] Clipboard sync action failed: %@", error ?: @"unknown error");
        }
    }];
}

#pragma mark - VNC客户端主要方法

- (void)startWithArguments:(NSDictionary *)arguments completion:(void (^)(enum ScrcpyStatus, NSString *))completion {
    NSString *host = arguments[@"hostReal"];
    NSString *port = arguments[@"port"];
    NSString *user = arguments[@"vncOptions"][@"vncUser"];
    NSString *password = arguments[@"vncOptions"][@"vncPassword"];
    
    NSLog(@"✅ [ScrcpyVNCClient] Starting VNC client connection to %@:%@", host, port);
    
    // 确保清理之前的连接状态
    if (self.connected || self.rfbClient) {
        NSLog(@"⚠️ [ScrcpyVNCClient] Previous connection detected, cleaning up first");
        [self disconnect];
        
        // 等待清理完成
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self continueStartWithArguments:arguments completion:completion];
        });
        return;
    }
    
    [self continueStartWithArguments:arguments completion:completion];
}

- (void)continueStartWithArguments:(NSDictionary *)arguments completion:(void (^)(enum ScrcpyStatus, NSString *))completion {
    // Advance session generation so any delayed async tasks from a prior session abort cleanly
    atomic_fetch_add(&_sessionGeneration, 1);
    // Reset per-session state so reconnecting on the same ScrcpyVNCClient instance works cleanly
    self.forceStop = NO;
    self.connected = NO;
    self.areContinuousUpdatesSupported = NO;
    self.areContinuousUpdatesEnabled = NO;
    self.incrementalUpdatesEnabled = NO;
    self.imagePixelsSize = CGSizeZero;
    self.viewOffsetX = 0;
    self.viewOffsetY = 0;
    self.currentZoomScale = 1.0;
    self.hasAppliedInitialDisplayMode = NO;
    self.hasSmoothOrigin = NO;

    // 重置自适应画质与控制优先状态
    os_unfair_lock_lock(&_adaptiveLock);
    self.adaptiveQualityTier = 0;
    self.framebufferUpdateInFlight = NO;
    self.deferredUpdateScheduled = NO;
    self.lastUpdateRequestSentTime = 0;
    self.lastControlEventTime = 0;
    self.lastPointerSendTime = 0;
    self.goodNetworkSinceTime = 0;
    self.smoothedFrameRTTMs = 0;
    self.consecutiveSlowFrames = 0;
    os_unfair_lock_unlock(&_adaptiveLock);
    VNCRuntimeSetAdaptiveQualityTier(0);

    NSString *host = arguments[@"hostReal"];
    NSString *port = arguments[@"port"];
    NSString *user = arguments[@"vncOptions"][@"vncUser"];
    NSString *password = arguments[@"vncOptions"][@"vncPassword"];
    
    // 保存完成回调
    self.sessionCompletion = completion;
    self.sessionArguments = arguments;
    
    // 模拟ApplicationDelegate方法
    [self.sdlDelegate application:[UIApplication sharedApplication] didFinishLaunchingWithOptions:@{}];

    // 初始化SDL
    SDL_Init(SDL_INIT_VIDEO);
    atexit(SDL_Quit);
    signal(SIGINT, exit);
    
    // 更新状态
    self.scrcpyStatus = ScrcpyStatusSDLInited;
    ScrcpyUpdateStatus(ScrcpyStatusSDLInited, "SDL initialized successfully");
    
    __block SDL_Texture *sdlTexture = NULL;
    __block SDL_Renderer *sdlRenderer = NULL;
    __block SDL_Window *sdlWindow = nil;

    // 安装 libvncclient 日志捕获钩子，并清空上次的失败原因，以便本次连接
    // 失败时能拿到具体原因（密码错误 / 尝试次数过多 / 连接被拒绝等）。
    VNCRuntimeInstallLogCapture();
    VNCRuntimeResetLastFailureReason();

    // 初始化VNC客户端
    self.rfbClient = rfbGetClient(8, 3, 4);
    self.rfbClient->canHandleNewFBSize = true;
    self.rfbClient->listenPort = LISTEN_PORT_OFFSET;
    self.rfbClient->listen6Port = LISTEN_PORT_OFFSET;
    
    // 设置连接超时（30秒）
    self.rfbClient->connectTimeout = 30;
    
    // 设置读取超时（15秒）
    self.rfbClient->readTimeout = 15;
    
    // 使用远程指针:
    // - 不使用的话, 无法获取远程鼠标的位置变化, 导致发送点击事件时无法正确定位, 但好处是远程的鼠标指针会正确展示
    // - 使用的话, 可以正确获取鼠标位置, 但远程鼠标指针会被隐藏, 需要自己绘制
    self.rfbClient->appData.useRemoteCursor = true;
    
    // 设置帧缓冲区分配回调
    __weak typeof(self) weakSelf = self;
    GetSet_MallocFrameBufferBlockIMP(self.rfbClient, imp_implementationWithBlock(^rfbBool(rfbClient* client){
        // This runs on the connection (background) queue while rfbInitClient
        // is negotiating. If the ScrcpyVNCClient is being torn down at the
        // same time (user backs out / reconnects), weakSelf may already be
        // nil or in mid-dealloc. Pin it to a strong ref for the whole
        // allocation and bail out safely if it's gone — otherwise
        // VNCRuntimeMallocFrameBuffer dereferences a dead object
        // (crash: byte write to a tiny bogus address, ScrcpyVNCRuntime.m:325).
        __block rfbBool ok = FALSE;
        dispatch_sync(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.rfbClient == NULL || client == NULL) {
                NSLog(@"🔌 [ScrcpyVNCClient] MallocFrameBuffer skipped: client torn down");
                return;
            }
            ok = VNCRuntimeMallocFrameBuffer(client, strongSelf, &sdlWindow, &sdlRenderer, &sdlTexture);
        });
        return ok;
    }));
    self.rfbClient->MallocFrameBuffer = MallocFrameBufferBlock;
    
    // 设置鼠标指针位置更新回调
    self.rfbClient->HandleCursorPos = HandleCursorPosBlock;
    VNCRuntimeSetupHandleCursorPosCallback(self.rfbClient, &_currentMouseX, &_currentMouseY);
    
    // 设置认证回调
    self.rfbClient->GetPassword = GetPasswordBlock;
    VNCRuntimeSetupGetPasswordCallback(self.rfbClient, password);
    
    // 设置高级认证回调
    self.rfbClient->GetCredential = GetCredentialBlock;
    VNCRuntimeSetupGetCredentialCallback(self.rfbClient, user, password);

    // 设置远程主机剪贴板回传回调（远程电脑复制 -> 自动写入 iOS 系统剪贴板，可直接在 iOS 粘贴）
    VNCRuntimeSetupGotXCutTextCallback(self.rfbClient);
    
    // 设置连续更新支持
    VNCRuntimeSetupContinuousUpdatesHook(self.rfbClient);
    
    // 获取VNC选项
    NSDictionary *vncOptions = arguments[@"vncOptions"];
    NSString *compressionLevelString = vncOptions[@"compressionLevel"];
    NSString *qualityLevelString = vncOptions[@"qualityLevel"];
    
    // 准备VNC压缩等级参数（默认低延迟压缩等级 2，避免服务端在 level 6~9 上耗时 1~2 秒压缩整屏）
    int compressionLevel = 2; // 默认低延迟快压缩
    if (compressionLevelString) {
        if ([compressionLevelString isEqualToString:@"none"]) {
            compressionLevel = 0;
        } else if ([compressionLevelString isEqualToString:@"standard"]) {
            compressionLevel = 2;
        } else if ([compressionLevelString isEqualToString:@"maximum"]) {
            compressionLevel = 9;
        }
    }
    
    // 准备VNC质量等级参数（Tight+JPEG 下 default=6 兼顾清晰度与 10x+ 带宽压缩）
    int qualityLevel = 6; // 默认均衡高清质量
    if (qualityLevelString) {
        if ([qualityLevelString isEqualToString:@"lowest"]) {
            qualityLevel = 1;
        } else if ([qualityLevelString isEqualToString:@"low"]) {
            qualityLevel = 3;
        } else if ([qualityLevelString isEqualToString:@"standard"]) {
            qualityLevel = 6;
        } else if ([qualityLevelString isEqualToString:@"high"]) {
            qualityLevel = 7;
        } else if ([qualityLevelString isEqualToString:@"highest"]) {
            qualityLevel = 9;
        }
    }
    
    NSLog(@"✅ [ScrcpyVNCClient] Using compression level %d (%@), quality level %d (%@)", 
          compressionLevel, compressionLevelString ?: @"default", 
          qualityLevel, qualityLevelString ?: @"default");

    self.baseCompressionLevel = compressionLevel;

    // 在 rfbInitClient 之前预设画质档位、压缩与 JPEG 参数，确保 MallocFrameBuffer 内
    // 的 CustomSetFormatAndEncodings 一次性下发准确编码列表，避免连接后再重复发 SetEncodings 打断首帧。
    int prefMode = VNCRuntimeGetQualityModePreference();
    int initialTier = (prefMode >= 0) ? prefMode : 0;
    os_unfair_lock_lock(&_adaptiveLock);
    self.adaptiveQualityTier = initialTier;
    self.smoothedFrameRTTMs = 0.0;
    self.consecutiveSlowFrames = 0;
    self.consecutiveFastFrames = 0;
    self.consecutiveHighRTTTicks = 0;
    self.goodNetworkSinceTime = 0.0;
    self.lastSlowFrameTime = 0.0;
    self.lastTCPSampleTime = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_unlock(&_adaptiveLock);
    VNCRuntimeSetAdaptiveQualityTier(initialTier);

    self.rfbClient->appData.compressLevel = compressionLevel;
    self.rfbClient->appData.qualityLevel = qualityLevel;
#ifdef LIBVNCSERVER_HAVE_LIBJPEG
    self.rfbClient->appData.enableJPEG = TRUE;
#else
    self.rfbClient->appData.enableJPEG = FALSE;
#endif
    
    // 准备连接参数，包含压缩设置
    NSString *compressionLevelStr = [NSString stringWithFormat:@"%d", compressionLevel];
    NSString *hostPortStr = [NSString stringWithFormat:@"%@:%@", host, port];
    
    // 更新状态为连接中
    self.scrcpyStatus = ScrcpyStatusConnecting;
    ScrcpyUpdateStatus(ScrcpyStatusConnecting, [[NSString stringWithFormat:@"Connecting to %@:%@", host, port] UTF8String]);
    
    // 初始化VNC客户端连接（先分配 NSBlockOperation 再捕获弱引用，确保 isCancelled 真实生效）
    NSBlockOperation *connectionOperation = [[NSBlockOperation alloc] init];
    __weak NSBlockOperation *weakOp = connectionOperation;
    [connectionOperation addExecutionBlock:^{
        // 检查操作是否已被取消
        if (weakOp.isCancelled) {
            NSLog(@"🔌 [ScrcpyVNCClient] Connection operation was cancelled before starting");
            if (weakSelf.rfbClient) {
                VNCRuntimeCleanupCallbacks(weakSelf.rfbClient);
                rfbClientCleanup(weakSelf.rfbClient);
                weakSelf.rfbClient = NULL;
            }
            return;
        }

        const char *argv[] = {
            "vnc",
            "-compress", compressionLevelStr.UTF8String,
            hostPortStr.UTF8String
        };
        int argc = sizeof(argv) / sizeof(char *);

        // 再次检查取消状态
        if (weakOp.isCancelled) {
            NSLog(@"🔌 [ScrcpyVNCClient] Connection operation was cancelled before rfbInitClient");
            if (weakSelf.rfbClient) {
                VNCRuntimeCleanupCallbacks(weakSelf.rfbClient);
                rfbClientCleanup(weakSelf.rfbClient);
                weakSelf.rfbClient = NULL;
            }
            return;
        }

        rfbClient *initClient = weakSelf.rfbClient;
        if (!initClient || !rfbInitClient(initClient, &argc, (char **)argv)) {
            if (initClient) {
                VNCRuntimeCleanupCallbacks(initClient);
            }
            weakSelf.rfbClient = NULL;

            // 检查是否是由于取消操作导致的失败
            if (weakOp.isCancelled) {
                NSLog(@"🔌 [ScrcpyVNCClient] Connection cancelled during rfbInitClient");
                return;
            }

            // 取 libvncclient 捕获到的具体失败原因（密码错误 / 尝试次数过多 /
            // 连接被拒绝等），有则用它，否则回退到通用文案，让用户能区分
            // 是认证问题还是网络问题。
            NSString *specificReason = VNCRuntimeLocalizedFailureReason();
            NSString *userMessage = specificReason
                ?: [NSString stringWithFormat:NSLocalizedString(@"Failed to connect to VNC server %@:%@", nil), host, port];

            weakSelf.scrcpyStatus = ScrcpyStatusConnectingFailed;
            ScrcpyUpdateStatus(ScrcpyStatusConnectingFailed, userMessage.UTF8String);

            if (completion) {
                completion(ScrcpyStatusConnectingFailed, userMessage);
            }
            return;
        }

        // 再次检查是否被取消
        if (weakOp.isCancelled || weakSelf.forceStop) {
            NSLog(@"🔌 [ScrcpyVNCClient] Connection operation cancelled after rfbInitClient success");
            VNCRuntimeCleanupCallbacks(initClient);
            rfbClientCleanup(initClient);
            weakSelf.rfbClient = NULL;
            return;
        }

        // 调优 TCP 套接字参数：关闭 Nagle 并启用 iOS 交互级 QoS，确保鼠标/键盘控制包优先发出
        __strong typeof(weakSelf) strongInitSelf = weakSelf;
        if (!strongInitSelf) {
            return;
        }
        [strongInitSelf tuneVNCSocketForInteractiveControl:initClient->sock];
        // 注册活跃 socket fd 供内核 TCP_CONNECTION_INFO 真实网速与 RTT 统计使用
        VNCRuntimeSetActiveSocketFd(initClient->sock);
        os_unfair_lock_lock(&strongInitSelf->_adaptiveLock);
        strongInitSelf.lastTCPSampleTime = CFAbsoluteTimeGetCurrent();
        os_unfair_lock_unlock(&strongInitSelf->_adaptiveLock);

        NSLog(@"✅ [ScrcpyVNCClient] Applied interactive socket QoS (mode=%d, tier=%d, baseCompress=%d, quality=%d)",
              prefMode, initialTier, compressionLevel, qualityLevel);

        // 连接成功后清空握手阶段日志缓冲，避免旧日志干扰后续断连原因判定
        VNCRuntimeResetLastFailureReason();

        // 标记为已连接
        weakSelf.connected = YES;

        // 更新状态为已连接
        weakSelf.scrcpyStatus = ScrcpyStatusConnected;
        ScrcpyUpdateStatus(ScrcpyStatusConnected, "VNC client connected successfully");

        NSLog(@"✅ [ScrcpyVNCClient] VNC connection established successfully");

        // 初始化鼠标坐标到屏幕中心（作为默认值）
        weakSelf.currentMouseX = initClient->width / 2;
        weakSelf.currentMouseY = initClient->height / 2;
        NSLog(@"🐭 [ScrcpyVNCClient] Initialized default mouse position to center: (%d,%d)", weakSelf.currentMouseX, weakSelf.currentMouseY);

        if (initClient->canHandleNewFBSize) {
            NSLog(@"🔍 [ScrcpyVNCClient] Requesting current cursor position from VNC server");
        }

        [weakSelf.rfbWriteLock lock];
        if (weakSelf.rfbClient && weakSelf.connected) {
            SendPointerEvent(weakSelf.rfbClient, weakSelf.currentMouseX, weakSelf.currentMouseY, 0);
        }
        [weakSelf.rfbWriteLock unlock];

        // 请求初始全量帧缓冲更新（不再在 100ms 强插无锁 incremental=TRUE 抢跑打断首帧）
        if (weakSelf.rfbClient && !weakOp.isCancelled) {
            [weakSelf sendSmartFramebufferUpdateRequest];

            // UltraVNC GDI 轮询模式（关闭 ddengine/Mirror Driver）首次连入时分块冷启动扫屏，
            // 首帧可能只覆盖部分块（残缺/马赛克）；在 +0.45s / +1.2s 自动补发非增量全屏刷新拉齐完整画面。
            uint64_t connectGen = atomic_load(&strongInitSelf->_sessionGeneration);
            NSArray<NSNumber *> *initialFollowUpDelays = @[@(0.45), @(1.2)];
            for (NSNumber *delayNum in initialFollowUpDelays) {
                double delaySec = delayNum.doubleValue;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                               dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient || strongSelf.forceStop) {
                        return;
                    }
                    if (atomic_load(&strongSelf->_sessionGeneration) != connectGen) {
                        return;
                    }
                    [strongSelf requestImmediateFullFramebufferRefreshWithReason:
                        [NSString stringWithFormat:@"initial full-screen sync +%.2fs", delaySec]];
                });
            }
        }

        if (completion && !weakOp.isCancelled) {
            completion(ScrcpyStatusConnected, @"VNC connected successfully");
        }

        // 只有在没有被取消的情况下才启动消息循环
        if (!weakOp.isCancelled && !weakSelf.forceStop) {
            // Start audio streaming if enabled
            [weakSelf startAudioStreamingIfEnabled];

            // 在后台线程启动消息循环（通过参数持有本次会话独立信号量，避免重连覆盖）
            dispatch_semaphore_t loopDoneSem = dispatch_semaphore_create(0);
            weakSelf.messageLoopDoneSemaphore = loopDoneSem;
            weakSelf.messageLoopRunning = YES;
            [NSThread detachNewThreadSelector:@selector(vncMessageLoopWithDoneSemaphore:)
                                     toTarget:weakSelf
                                   withObject:loopDoneSem];

            // 启动SDL事件循环
            [weakSelf performSelectorOnMainThread:@selector(SDLEventLoop) withObject:nil waitUntilDone:NO];
        } else {
            NSLog(@"🔌 [ScrcpyVNCClient] Connection operation was cancelled, not starting loops");
            VNCRuntimeCleanupCallbacks(initClient);
            rfbClientCleanup(initClient);
            weakSelf.rfbClient = NULL;
        }
    }];
    
    // 保存当前连接操作的引用
    self.currentConnectionOperation = connectionOperation;
    
    // 将操作添加到队列
    [self.connectionQueue addOperation:connectionOperation];
}


- (void)tuneVNCSocketForInteractiveControl:(int)sock {
    if (sock < 0) {
        return;
    }
#ifdef TCP_NODELAY
    int nodelay = 1;
    setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
#endif
#ifdef SO_NET_SERVICE_TYPE
    int serviceType = NET_SERVICE_TYPE_VO;
    setsockopt(sock, SOL_SOCKET, SO_NET_SERVICE_TYPE, &serviceType, sizeof(serviceType));
#endif
#ifdef IP_TOS
    int tos = IPTOS_LOWDELAY;
    setsockopt(sock, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
#endif
}

- (void)markControlActivity {
    os_unfair_lock_lock(&_adaptiveLock);
    self.lastControlEventTime = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_unlock(&_adaptiveLock);
}

- (void)recordFrameCompletedWithRectCount:(int)rectCount {
    (void)rectCount;
    os_unfair_lock_lock(&_adaptiveLock);
    self.framebufferUpdateInFlight = NO;
    os_unfair_lock_unlock(&_adaptiveLock);
}

- (void)requestImmediateFullFramebufferRefreshWithReason:(NSString *)reason {
    if (!self.connected || !self.rfbClient || self.forceStop) {
        return;
    }

    os_unfair_lock_lock(&_adaptiveLock);
    self.framebufferUpdateInFlight = NO;
    self.lastUpdateRequestSentTime = 0;
    self.deferredUpdateScheduled = NO;
    os_unfair_lock_unlock(&_adaptiveLock);

    self.incrementalUpdatesEnabled = NO;
    NSLog(@"🔄 [ScrcpyVNCClient] Forcing full (non-incremental) framebuffer refresh (%@)", reason);

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient || strongSelf.forceStop) {
            return;
        }
        if (strongSelf.areContinuousUpdatesEnabled) {
            int w = strongSelf.rfbClient->width;
            int h = strongSelf.rfbClient->height;
            [strongSelf sendEnableContinuousUpdates:YES x:0 y:0 width:w height:h];
            [strongSelf.rfbWriteLock lock];
            if (strongSelf.connected && strongSelf.rfbClient && strongSelf.rfbClient->sock != RFB_INVALID_SOCKET) {
                SendFramebufferUpdateRequest(strongSelf.rfbClient, 0, 0, strongSelf.rfbClient->width, strongSelf.rfbClient->height, FALSE);
            }
            [strongSelf.rfbWriteLock unlock];
        } else {
            [strongSelf sendSmartFramebufferUpdateRequest];
        }
    });
}

- (void)requestFullFramebufferRefreshAfterResize {
    os_unfair_lock_lock(&_adaptiveLock);
    self.resizeRefreshGeneration += 1;
    NSUInteger gen = self.resizeRefreshGeneration;
    self.consecutiveBlackRecoveryCount = 0;
    self.blackRecoveryScheduled = NO;
    os_unfair_lock_unlock(&_adaptiveLock);

    // 1. Immediate full refresh after NewFBSize / desktop reinit
    [self requestImmediateFullFramebufferRefreshWithReason:@"resize/reinit immediate"];

    // 2. Follow-up full refreshes at 0.6s and 1.6s:
    // Windows Winlogon (lock screen) -> Default desktop transitions briefly render a black
    // transition frame right when UltraVNC emits NewFBSize; delayed non-incremental refreshes
    // ensure Explorer wallpaper & desktop icons appear automatically once desktop switch finishes.
    NSArray<NSNumber *> *delays = @[@(0.6), @(1.6)];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *delayNum in delays) {
        double delaySec = delayNum.doubleValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                       dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient || strongSelf.forceStop) {
                return;
            }
            os_unfair_lock_lock(&strongSelf->_adaptiveLock);
            BOOL sameGen = (strongSelf.resizeRefreshGeneration == gen);
            os_unfair_lock_unlock(&strongSelf->_adaptiveLock);
            if (!sameGen) {
                return;
            }
            [strongSelf requestImmediateFullFramebufferRefreshWithReason:
                [NSString stringWithFormat:@"post-resize follow-up +%.1fs", delaySec]];
        });
    }
}

- (void)noteNonBlackFrameReceived {
    os_unfair_lock_lock(&_adaptiveLock);
    self.consecutiveBlackRecoveryCount = 0;
    os_unfair_lock_unlock(&_adaptiveLock);
}

- (void)handleSuspectedBlackTransitionFrame {
    if (!self.connected || !self.rfbClient || self.forceStop) {
        return;
    }

    static const NSInteger kMaxConsecutiveBlackRecoveries = 3;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSInteger attempt = 0;
    double delaySec = 0.7;

    os_unfair_lock_lock(&_adaptiveLock);
    if (self.blackRecoveryScheduled || self.consecutiveBlackRecoveryCount >= kMaxConsecutiveBlackRecoveries) {
        os_unfair_lock_unlock(&_adaptiveLock);
        return;
    }
    if (self.lastBlackRecoveryTime > 0 && (now - self.lastBlackRecoveryTime) < 0.6) {
        os_unfair_lock_unlock(&_adaptiveLock);
        return;
    }
    self.consecutiveBlackRecoveryCount += 1;
    attempt = self.consecutiveBlackRecoveryCount;
    self.blackRecoveryScheduled = YES;
    self.lastBlackRecoveryTime = now;
    delaySec = (attempt == 1) ? 0.7 : (attempt == 2) ? 1.2 : 2.0;
    os_unfair_lock_unlock(&_adaptiveLock);

    NSLog(@"🖤 [ScrcpyVNCClient] Full black frame detected (possible Windows unlock desktop switch); scheduling full refresh #%ld in %.1fs",
          (long)attempt, delaySec);

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        os_unfair_lock_lock(&strongSelf->_adaptiveLock);
        strongSelf.blackRecoveryScheduled = NO;
        os_unfair_lock_unlock(&strongSelf->_adaptiveLock);

        if (!strongSelf.connected || !strongSelf.rfbClient || strongSelf.forceStop) {
            return;
        }
        [strongSelf requestImmediateFullFramebufferRefreshWithReason:
            [NSString stringWithFormat:@"black-frame recovery #%ld", (long)attempt]];
    });
}

- (void)applyQualityTier:(int)newTier reason:(NSString *)reason {
    int clamped = (newTier < 0) ? 0 : ((newTier > 2) ? 2 : newTier);
    int baseCompress = 6;
    os_unfair_lock_lock(&_adaptiveLock);
    self.adaptiveQualityTier = clamped;
    baseCompress = self.baseCompressionLevel;
    os_unfair_lock_unlock(&_adaptiveLock);

    VNCRuntimeSetAdaptiveQualityTier(clamped);
    NSLog(@"📶 [VNC Quality] Applied tier=%d (%@)", clamped, reason ?: @"update");

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.vncSendQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient) {
            return;
        }
        [strongSelf.rfbWriteLock lock];
        if (strongSelf.connected && strongSelf.rfbClient) {
            VNCRuntimeSendAdaptiveEncodings(strongSelf.rfbClient, clamped, baseCompress);
        }
        [strongSelf.rfbWriteLock unlock];
    });
}

- (void)handleQualityModePreferenceChanged:(NSNotification *)note {
    (void)note;
    int prefMode = VNCRuntimeGetQualityModePreference();
    int targetTier = (prefMode >= 0) ? prefMode : 0;

    os_unfair_lock_lock(&_adaptiveLock);
    self.smoothedFrameRTTMs = 0.0;
    self.consecutiveSlowFrames = 0;
    self.consecutiveFastFrames = 0;
    self.consecutiveHighRTTTicks = 0;
    self.goodNetworkSinceTime = 0.0;
    self.lastSlowFrameTime = 0.0;
    os_unfair_lock_unlock(&_adaptiveLock);

    if (self.connected && self.rfbClient) {
        NSString *desc = (prefMode < 0) ? @"switched to Auto" : [NSString stringWithFormat:@"manual tier %d", targetTier];
        [self applyQualityTier:targetTier reason:desc];
    } else {
        os_unfair_lock_lock(&_adaptiveLock);
        self.adaptiveQualityTier = targetTier;
        os_unfair_lock_unlock(&_adaptiveLock);
        VNCRuntimeSetAdaptiveQualityTier(targetTier);
    }
}

// 仅基于单帧实际传输+解码耗时（handleTime，不含静止等待）进行自动画质评估
- (void)evaluateAdaptiveQualityWithTransferMs:(double)transferMs {
    if (VNCRuntimeGetQualityModePreference() >= 0) {
        return; // 手动锁定模式，绝不自动升降档
    }

    double sample = fmax(1.0, fmin(3000.0, transferMs));
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    int oldTier = 0;
    int newTier = 0;

    os_unfair_lock_lock(&_adaptiveLock);
    oldTier = self.adaptiveQualityTier;
    newTier = oldTier;

    if (self.smoothedFrameRTTMs <= 0.0) {
        self.smoothedFrameRTTMs = sample;
    } else {
        self.smoothedFrameRTTMs = 0.70 * self.smoothedFrameRTTMs + 0.30 * sample;
    }

    if (oldTier == 0) {
        if (sample > 260.0) {
            self.consecutiveSlowFrames++;
            self.lastSlowFrameTime = now;
        } else {
            self.consecutiveSlowFrames = 0;
        }
        if (self.consecutiveSlowFrames >= 4 || self.smoothedFrameRTTMs > 300.0) {
            newTier = 1;
            self.consecutiveSlowFrames = 0;
            self.consecutiveFastFrames = 0;
            self.goodNetworkSinceTime = 0;
        }
    } else if (oldTier == 1) {
        if (sample > 520.0) {
            self.consecutiveSlowFrames++;
            self.consecutiveFastFrames = 0;
            self.lastSlowFrameTime = now;
            self.goodNetworkSinceTime = 0;
        } else if (sample < 120.0) {
            self.consecutiveSlowFrames = 0;
            self.consecutiveFastFrames++;
            if (self.goodNetworkSinceTime <= 0) {
                self.goodNetworkSinceTime = now;
            }
        } else {
            self.consecutiveSlowFrames = 0;
            self.consecutiveFastFrames = 0;
        }

        if (self.consecutiveSlowFrames >= 4 || self.smoothedFrameRTTMs > 560.0) {
            newTier = 2;
            self.consecutiveSlowFrames = 0;
            self.consecutiveFastFrames = 0;
            self.goodNetworkSinceTime = 0;
        } else if (self.consecutiveFastFrames >= 6 &&
                   self.smoothedFrameRTTMs < 110.0 &&
                   (now - self.goodNetworkSinceTime) >= 3.0) {
            newTier = 0;
            self.consecutiveFastFrames = 0;
            self.goodNetworkSinceTime = 0;
        }
    } else {
        if (sample > 400.0) {
            self.lastSlowFrameTime = now;
            self.consecutiveFastFrames = 0;
            self.goodNetworkSinceTime = 0;
        } else if (sample < 160.0) {
            self.consecutiveFastFrames++;
            if (self.goodNetworkSinceTime <= 0) {
                self.goodNetworkSinceTime = now;
            }
        } else {
            self.consecutiveFastFrames = 0;
        }

        if (self.consecutiveFastFrames >= 6 &&
            self.smoothedFrameRTTMs < 160.0 &&
            (now - self.goodNetworkSinceTime) >= 3.0) {
            newTier = 1;
            self.consecutiveFastFrames = 0;
            self.goodNetworkSinceTime = 0;
        }
    }

    double smoothedSnapshot = self.smoothedFrameRTTMs;
    os_unfair_lock_unlock(&_adaptiveLock);

    if (newTier != oldTier) {
        [self applyQualityTier:newTier
                        reason:[NSString stringWithFormat:@"auto transfer %.0fms (smooth=%.0fms)", sample, smoothedSnapshot]];
    }
}

// 每秒一次的真实 TCP RTT（LAN）与空闲防卡死恢复检查（静止画面绝不降档）
- (void)evaluateAdaptiveQualityPeriodicTick {
    if (VNCRuntimeGetQualityModePreference() >= 0) {
        return; // 手动锁定模式
    }

    uint32_t tcpRttMs = 0;
    BOOL isLoopback = NO;
    BOOL hasTCP = VNCRuntimeQueryTCPStats(NULL, &tcpRttMs, &isLoopback);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    int oldTier = 0;
    int newTier = 0;
    NSString *reason = nil;

    os_unfair_lock_lock(&_adaptiveLock);
    oldTier = self.adaptiveQualityTier;
    newTier = oldTier;
    CFAbsoluteTime sinceLastSlow = (self.lastSlowFrameTime > 0) ? (now - self.lastSlowFrameTime) : 999.0;

    if (hasTCP && !isLoopback && tcpRttMs > 0) {
        // 局域网直连：iOS 内核维护的真实 tcpi_srtt（不受桌面静止影响）
        if (tcpRttMs >= 160) {
            self.consecutiveHighRTTTicks++;
            self.goodNetworkSinceTime = 0;
            if (oldTier < 2 && self.consecutiveHighRTTTicks >= 3) {
                newTier = 2;
                self.consecutiveHighRTTTicks = 0;
                reason = [NSString stringWithFormat:@"auto TCP RTT=%ums", tcpRttMs];
            }
        } else if (tcpRttMs >= 75) {
            self.consecutiveHighRTTTicks++;
            self.goodNetworkSinceTime = 0;
            if (oldTier == 0 && self.consecutiveHighRTTTicks >= 3) {
                newTier = 1;
                self.consecutiveHighRTTTicks = 0;
                reason = [NSString stringWithFormat:@"auto TCP RTT=%ums", tcpRttMs];
            } else if (oldTier == 2 && sinceLastSlow >= 4.0) {
                newTier = 1;
                self.consecutiveHighRTTTicks = 0;
                reason = [NSString stringWithFormat:@"auto TCP RTT recovered=%ums", tcpRttMs];
            }
        } else {
            self.consecutiveHighRTTTicks = 0;
            if (oldTier > 0 && tcpRttMs < 55 && sinceLastSlow >= 3.0) {
                if (self.goodNetworkSinceTime <= 0) {
                    self.goodNetworkSinceTime = now;
                } else if ((now - self.goodNetworkSinceTime) >= 3.0) {
                    newTier = oldTier - 1;
                    self.goodNetworkSinceTime = 0;
                    reason = [NSString stringWithFormat:@"auto TCP RTT healthy=%ums", tcpRttMs];
                }
            }
        }
    } else if (oldTier > 0 && sinceLastSlow >= 15.0) {
        // Tailscale 本地代理（loopback）：若连续 15 秒无慢帧则平滑升档恢复，避免卡死在低画质
        newTier = oldTier - 1;
        self.lastSlowFrameTime = now;
        self.goodNetworkSinceTime = 0;
        reason = @"auto idle recovery";
    }
    os_unfair_lock_unlock(&_adaptiveLock);

    if (newTier != oldTier) {
        [self applyQualityTier:newTier reason:reason];
    }
}

- (void)moveMouseToX:(int)x y:(int)y {
    [self moveMouseToX:x y:y forceSend:NO];
}

- (void)moveMouseToX:(int)x y:(int)y forceSend:(BOOL)forceSend {
    if (!self.connected || !self.rfbClient) {
        return;
    }

    // 确保坐标在远程屏幕范围内
    int maxX = self.rfbClient->width - 1;
    int maxY = self.rfbClient->height - 1;

    int clampedX = MAX(0, MIN(x, maxX));
    int clampedY = MAX(0, MIN(y, maxY));

    // 记录本地指针活跃时间，屏蔽服务端延迟回传的 PointerPos 覆写
    VNCRuntimeNoteLocalPointerActivity();

    // 本地光标坐标与渲染立即更新（60/120fps 跟手，不受弱网节流或网络写锁阻塞影响）
    self.currentMouseX = clampedX;
    self.currentMouseY = clampedY;
    VNCRuntimeForceRender(self);

    // 按当前网络档位对高频拖拽指针包进行智能合并，防止弱网上行拥塞
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL shouldSend = forceSend;
    os_unfair_lock_lock(&_adaptiveLock);
    self.lastControlEventTime = now;
    if (!shouldSend) {
        CFAbsoluteTime minPointerInterval = (self.adaptiveQualityTier == 0) ? 0.016
                                          : (self.adaptiveQualityTier == 1) ? 0.033
                                          : 0.050;
        if ((now - self.lastPointerSendTime) >= minPointerInterval) {
            shouldSend = YES;
        }
    }
    if (shouldSend) {
        self.lastPointerSendTime = now;
    }
    os_unfair_lock_unlock(&_adaptiveLock);

    if (!shouldSend) {
        return;
    }

    // 异步在 vncSendQueue 发送指针事件，避免主线程同步争抢 rfbWriteLock 引起触摸帧卡顿
    int buttonMask = self.isLeftButtonHeld ? rfbButton1Mask : 0;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.vncSendQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient) {
            return;
        }
        [strongSelf.rfbWriteLock lock];
        if (strongSelf.connected && strongSelf.rfbClient) {
            SendPointerEvent(strongSelf.rfbClient, clampedX, clampedY, buttonMask);
        }
        [strongSelf.rfbWriteLock unlock];
    });
}

- (void)syncPointerFromZoomToX:(int)x y:(int)y forceSend:(BOOL)forceSend {
    if (!self.connected || !self.rfbClient) {
        return;
    }

    int clampedX = MAX(0, MIN(x, self.rfbClient->width - 1));
    int clampedY = MAX(0, MIN(y, self.rfbClient->height - 1));
    VNCRuntimeNoteLocalPointerActivity();
    self.currentMouseX = clampedX;
    self.currentMouseY = clampedY;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL shouldSend = forceSend;
    os_unfair_lock_lock(&_adaptiveLock);
    self.lastControlEventTime = now;
    if (!shouldSend && (now - self.lastPointerSendTime) >= 0.045) {
        shouldSend = YES;
    }
    if (shouldSend) {
        self.lastPointerSendTime = now;
    }
    os_unfair_lock_unlock(&_adaptiveLock);

    if (!shouldSend) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.vncSendQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient) {
            return;
        }
        [strongSelf.rfbWriteLock lock];
        if (strongSelf.connected && strongSelf.rfbClient) {
            SendPointerEvent(strongSelf.rfbClient, clampedX, clampedY, 0);
        }
        [strongSelf.rfbWriteLock unlock];
    });
}

#pragma mark - VNC Audio Streaming

- (void)startAudioStreamingIfEnabled {
    // Check if audio is enabled in session options
    NSDictionary *vncOptions = self.sessionArguments[@"vncOptions"];
    BOOL enableAudio = [vncOptions[@"enableAudio"] boolValue];

    if (!enableAudio) {
        NSLog(@"🔊 [ScrcpyVNCClient] Audio streaming not enabled in session options");
        return;
    }

    NSString *host = self.sessionArguments[@"hostReal"];
    NSString *audioPortString = vncOptions[@"audioPort"];
    NSNumber *audioBufferMsNumber = vncOptions[@"audioBufferMs"];

    // Calculate audio port: use specified port or default 4901
    int audioPort;
    if (audioPortString && audioPortString.length > 0) {
        audioPort = [audioPortString intValue];
    } else {
        audioPort = 4901;  // Default PCM audio streaming port
    }

    // Get buffer time (default 100ms)
    int bufferMs = audioBufferMsNumber ? [audioBufferMsNumber intValue] : 100;

    NSLog(@"🔊 [ScrcpyVNCClient] Starting audio streaming from %@:%d (buffer: %dms)", host, audioPort, bufferMs);

    // Create and start audio player
    self.audioPlayer = [[ScrcpyVNCAudioPlayer alloc] init];
    [self.audioPlayer startWithHost:host port:audioPort bufferMs:bufferMs completion:^(BOOL success, NSString * _Nullable error) {
        if (success) {
            NSLog(@"🔊 [ScrcpyVNCClient] Audio streaming started successfully");
        } else {
            NSLog(@"❌ [ScrcpyVNCClient] Failed to start audio streaming: %@", error ?: @"Unknown error");
            // Audio failure is not critical - VNC session continues without audio
        }
    }];
}

- (void)stopAudioStreaming {
    if (self.audioPlayer) {
        NSLog(@"🔊 [ScrcpyVNCClient] Stopping audio streaming");
        [self.audioPlayer stop];
        self.audioPlayer = nil;
    }
}

#pragma mark - Mouse Events

- (void)sendMouseClickAtX:(int)x y:(int)y isRightClick:(BOOL)isRightClick {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot send mouse click: VNC not connected");
        return;
    }
    
    // 确保坐标在远程屏幕范围内
    int maxX = self.rfbClient->width - 1;
    int maxY = self.rfbClient->height - 1;
    
    int clampedX = MAX(0, MIN(x, maxX));
    int clampedY = MAX(0, MIN(y, maxY));
    
    if (clampedX != x || clampedY != y) {
        NSLog(@"⚠️ [ScrcpyVNCClient] Mouse click coordinates clamped from (%d,%d) to (%d,%d) for screen size %dx%d", 
              x, y, clampedX, clampedY, self.rfbClient->width, self.rfbClient->height);
    }
    
    // 标记控制事件活动（弱网下优先让行控制包）
    VNCRuntimeNoteLocalPointerActivity();
    [self markControlActivity];

    // 确定鼠标按钮掩码，放入串行 vncSendQueue 保证与指针移动严格保序且不阻塞主线程
    int buttonMask = isRightClick ? rfbButton3Mask : rfbButton1Mask;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.vncSendQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient) {
            return;
        }
        BOOL ok = NO;
        [strongSelf.rfbWriteLock lock];
        if (strongSelf.connected && strongSelf.rfbClient) {
            ok = SendPointerEvent(strongSelf.rfbClient, clampedX, clampedY, buttonMask)
              && SendPointerEvent(strongSelf.rfbClient, clampedX, clampedY, 0);
        }
        [strongSelf.rfbWriteLock unlock];
        if (!ok) {
            NSLog(@"❌ [ScrcpyVNCClient] Failed to send mouse click events");
            return;
        }
        NSLog(@"🖱️ [ScrcpyVNCClient] %@ mouse click sent at position (%d,%d)",
              isRightClick ? @"Right" : @"Left", clampedX, clampedY);
    });
}

#pragma mark - SDL键盘事件处理

- (void)handleSDLKeyboardEvent:(SDL_Event *)event {
    if (!self.connected || !self.rfbClient) {
        return;
    }
    
    // 将SDL键码转换为VNC键码
    int vncKeyCode = [self convertSDLKeyToVNCKey:event->key.key];
    if (vncKeyCode == -1) {
        NSLog(@"⚠️ [ScrcpyVNCClient] Unknown SDL key: %d", event->key.key);
        return;
    }
    
    BOOL isPressed = (event->type == SDL_EVENT_KEY_DOWN);
    SDL_Keycode sdlKey = event->key.key;

    BOOL isModifier = (sdlKey == SDLK_LCTRL || sdlKey == SDLK_RCTRL ||
                       sdlKey == SDLK_LALT  || sdlKey == SDLK_RALT  ||
                       sdlKey == SDLK_LSHIFT|| sdlKey == SDLK_RSHIFT||
                       sdlKey == SDLK_LGUI  || sdlKey == SDLK_RGUI);

    // Maintain physical modifier states
    if (isModifier) {
        if (sdlKey == SDLK_LCTRL || sdlKey == SDLK_RCTRL)   { self.physCtrlDown  = isPressed; }
        else if (sdlKey == SDLK_LALT || sdlKey == SDLK_RALT){ self.physAltDown   = isPressed; }
        else if (sdlKey == SDLK_LSHIFT || sdlKey == SDLK_RSHIFT){ self.physShiftDown = isPressed; }
        else if (sdlKey == SDLK_LGUI || sdlKey == SDLK_RGUI){ self.physMetaDown  = isPressed; }
    }

    // 当接收到非修饰键的按下事件时，通知清除一次性（候选）修饰键状态
    if (isPressed) {
        if (!isModifier) {
            // Record timestamp for any plain (non-modifier) key press
            self.lastNonModifierKeyTime = CFAbsoluteTimeGetCurrent();
            // If toolbar already combined modifiers for this key, skip augmentation
            BOOL alreadyCombined = self.nextKeyAlreadyCombined;
            self.nextKeyAlreadyCombined = NO;
            if (!alreadyCombined) {
                // Augment with active modifiers (locked + candidates)
                ScrcpyModifierMask candMask = (self.candMeta?ScrcpyModifierMaskMeta:0) |
                                              (self.candCtrl?ScrcpyModifierMaskCtrl:0) |
                                              (self.candAlt?ScrcpyModifierMaskAlt:0) |
                                              (self.candShift?ScrcpyModifierMaskShift:0);
                ScrcpyModifierMask lockMask = (self.lockMeta?ScrcpyModifierMaskMeta:0) |
                                              (self.lockCtrl?ScrcpyModifierMaskCtrl:0) |
                                              (self.lockAlt?ScrcpyModifierMaskAlt:0) |
                                              (self.lockShift?ScrcpyModifierMaskShift:0);
                ScrcpyModifierMask mask = lockMask | candMask;
                self.lastAugmentedMask = mask;

                // Press modifiers
                if (mask & ScrcpyModifierMaskMeta)  { [self sendKeyEvent:[self convertSDLKeyToVNCKey:SDLK_LGUI]  isPressed:YES]; }
                if (mask & ScrcpyModifierMaskCtrl)  { [self sendKeyEvent:[self convertSDLKeyToVNCKey:SDLK_LCTRL] isPressed:YES]; }
                if (mask & ScrcpyModifierMaskAlt)   { [self sendKeyEvent:[self convertSDLKeyToVNCKey:SDLK_LALT]  isPressed:YES]; }
                if (mask & ScrcpyModifierMaskShift) { [self sendKeyEvent:[self convertSDLKeyToVNCKey:SDLK_LSHIFT] isPressed:YES]; }

                // Post UI update for candidate clearing
                if (candMask != ScrcpyModifierMaskNone) {
                    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClearCandidateModifiers object:nil];
                    // Clear local candidate states as well
                    self.candMeta = self.candCtrl = self.candAlt = self.candShift = NO;
                }
            } else {
                // Already combined by toolbar, do not augment; also ensure we don't release anything for it
                self.lastAugmentedMask = ScrcpyModifierMaskNone;
            }

            // Record a timestamp if any modifier is effectively active for this key
            BOOL anyModifierEffective = self.physCtrlDown || self.physAltDown || self.physShiftDown || self.physMetaDown ||
                                        self.lockMeta || self.lockCtrl || self.lockAlt || self.lockShift ||
                                        self.candMeta || self.candCtrl || self.candAlt || self.candShift ||
                                        (self.lastAugmentedMask != ScrcpyModifierMaskNone) || alreadyCombined;
            if (anyModifierEffective) {
                self.lastKeyWithModifierTime = CFAbsoluteTimeGetCurrent();
            }
        }
    }
    
    // 标记控制事件活动（弱网下优先传输按键，暂缓帧拉取）
    [self markControlActivity];

    // 发送键盘事件到VNC服务器（考虑Shift影响的keysym）
    BOOL shiftActiveNow = self.physShiftDown || (self.lastAugmentedMask & ScrcpyModifierMaskShift);
    int finalKeyCode = ScrcpyVNCShiftedKeysym(vncKeyCode, shiftActiveNow);
    [self sendKeyEvent:finalKeyCode isPressed:isPressed];

    // On key up of a non-modifier, release augmented modifiers
    if (!isPressed) {
        BOOL isModifier = (sdlKey == SDLK_LCTRL || sdlKey == SDLK_RCTRL ||
                           sdlKey == SDLK_LALT  || sdlKey == SDLK_RALT  ||
                           sdlKey == SDLK_LSHIFT|| sdlKey == SDLK_RSHIFT||
                           sdlKey == SDLK_LGUI  || sdlKey == SDLK_RGUI);
        if (!isModifier) {
            // Release any modifiers we pressed for this key (locked or candidate), then clear
            ScrcpyModifierMask mask = self.lastAugmentedMask;
            if (mask & ScrcpyModifierMaskShift) { [self sendKeyEvent:[self convertSDLKeyToVNCKey:SDLK_LSHIFT] isPressed:NO]; }
            if (mask & ScrcpyModifierMaskAlt)   { [self sendKeyEvent:[self convertSDLKeyToVNCKey:SDLK_LALT]  isPressed:NO]; }
            if (mask & ScrcpyModifierMaskCtrl)  { [self sendKeyEvent:[self convertSDLKeyToVNCKey:SDLK_LCTRL] isPressed:NO]; }
            if (mask & ScrcpyModifierMaskMeta)  { [self sendKeyEvent:[self convertSDLKeyToVNCKey:SDLK_LGUI]  isPressed:NO]; }
            self.lastAugmentedMask = ScrcpyModifierMaskNone;
        }
    }
}

#pragma mark - Modifier State Notifications

- (void)onModifierStateUpdated:(NSNotification *)note {
    NSDictionary *u = note.userInfo ?: @{};
    self.lockMeta = [u[@"lockMeta"] boolValue];
    self.lockCtrl = [u[@"lockCtrl"] boolValue];
    self.lockAlt  = [u[@"lockAlt"] boolValue];
    self.lockShift= [u[@"lockShift"] boolValue];
    self.candMeta = [u[@"candMeta"] boolValue];
    self.candCtrl = [u[@"candCtrl"] boolValue];
    self.candAlt  = [u[@"candAlt"] boolValue];
    self.candShift= [u[@"candShift"] boolValue];
}

- (void)onNextKeyAlreadyCombined:(NSNotification *)note {
    self.nextKeyAlreadyCombined = YES;
}

- (void)handleSDLTextInputEvent:(SDL_Event *)event {
    if (!self.connected || !self.rfbClient) {
        return;
    }
    // If any modifiers are active (physical or toolbar), ignore text input to avoid sending bare characters
    BOOL anyModActive = self.physCtrlDown || self.physAltDown || self.physShiftDown || self.physMetaDown ||
                        self.lockMeta || self.lockCtrl || self.lockAlt || self.lockShift ||
                        self.candMeta || self.candCtrl || self.candAlt || self.candShift ||
                        (self.lastAugmentedMask != ScrcpyModifierMaskNone) || self.nextKeyAlreadyCombined;

    // Additionally, if a non-modifier key with modifiers was pressed very recently,
    // suppress the following SDL_EVENT_TEXT_INPUT once (accounts for ordering where modifiers are released first)
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    const CFAbsoluteTime kSuppressWindow = 0.25; // seconds
    // Suppress after a recent non-modifier key press to avoid duplicate visible characters
    if (self.lastNonModifierKeyTime > 0 && (now - self.lastNonModifierKeyTime) <= kSuppressWindow) {
        anyModActive = YES;
    }
    // Also suppress if a key was sent with modifiers very recently
    if (!anyModActive && self.lastKeyWithModifierTime > 0 && (now - self.lastKeyWithModifierTime) <= kSuppressWindow) {
        anyModActive = YES;
        // Do not clear timestamps immediately; let time window expire naturally
    }
    if (anyModActive) {
        return;
    }

    // 获取输入的文本
    NSString *text = [NSString stringWithUTF8String:event->text.text];
    if (text && text.length > 0) {
        [self sendTextInput:text];
    }
}

// 将SDL键码转换为VNC键码（X11 KeySym）
- (int)convertSDLKeyToVNCKey:(SDL_Keycode)sdlKey {
    switch (sdlKey) {
        // 字母键
        case SDLK_A: return XK_a;
        case SDLK_B: return XK_b;
        case SDLK_C: return XK_c;
        case SDLK_D: return XK_d;
        case SDLK_E: return XK_e;
        case SDLK_F: return XK_f;
        case SDLK_G: return XK_g;
        case SDLK_H: return XK_h;
        case SDLK_I: return XK_i;
        case SDLK_J: return XK_j;
        case SDLK_K: return XK_k;
        case SDLK_L: return XK_l;
        case SDLK_M: return XK_m;
        case SDLK_N: return XK_n;
        case SDLK_O: return XK_o;
        case SDLK_P: return XK_p;
        case SDLK_Q: return XK_q;
        case SDLK_R: return XK_r;
        case SDLK_S: return XK_s;
        case SDLK_T: return XK_t;
        case SDLK_U: return XK_u;
        case SDLK_V: return XK_v;
        case SDLK_W: return XK_w;
        case SDLK_X: return XK_x;
        case SDLK_Y: return XK_y;
        case SDLK_Z: return XK_z;
        
        // 数字键
        case SDLK_0: return XK_0;
        case SDLK_1: return XK_1;
        case SDLK_2: return XK_2;
        case SDLK_3: return XK_3;
        case SDLK_4: return XK_4;
        case SDLK_5: return XK_5;
        case SDLK_6: return XK_6;
        case SDLK_7: return XK_7;
        case SDLK_8: return XK_8;
        case SDLK_9: return XK_9;
        
        // 功能键
        case SDLK_F1: return XK_F1;
        case SDLK_F2: return XK_F2;
        case SDLK_F3: return XK_F3;
        case SDLK_F4: return XK_F4;
        case SDLK_F5: return XK_F5;
        case SDLK_F6: return XK_F6;
        case SDLK_F7: return XK_F7;
        case SDLK_F8: return XK_F8;
        case SDLK_F9: return XK_F9;
        case SDLK_F10: return XK_F10;
        case SDLK_F11: return XK_F11;
        case SDLK_F12: return XK_F12;
        
        // 特殊键
        case SDLK_RETURN: return XK_Return;
        case SDLK_ESCAPE: return XK_Escape;
        case SDLK_BACKSPACE: return XK_BackSpace;
        case SDLK_TAB: return XK_Tab;
        case SDLK_SPACE: return XK_space;
        case SDLK_DELETE: return XK_Delete;
        
        // 修饰键
        case SDLK_LSHIFT: return XK_Shift_L;
        case SDLK_RSHIFT: return XK_Shift_R;
        case SDLK_LCTRL: return XK_Control_L;
        case SDLK_RCTRL: return XK_Control_R;
        case SDLK_LALT: return XK_Alt_L;
        case SDLK_RALT: return XK_Alt_R;
        case SDLK_LGUI: return XK_Super_L;
        case SDLK_RGUI: return XK_Super_R;
        
        // 方向键
        case SDLK_UP: return XK_Up;
        case SDLK_DOWN: return XK_Down;
        case SDLK_LEFT: return XK_Left;
        case SDLK_RIGHT: return XK_Right;
        
        // 其他常用键
        case SDLK_INSERT: return XK_Insert;
        case SDLK_HOME: return XK_Home;
        case SDLK_END: return XK_End;
        case SDLK_PAGEUP: return XK_Page_Up;
        case SDLK_PAGEDOWN: return XK_Page_Down;
        case SDLK_CAPSLOCK: return XK_Caps_Lock;
        case SDLK_SCROLLLOCK: return XK_Scroll_Lock;
        case SDLK_NUMLOCKCLEAR: return XK_Num_Lock;
        case SDLK_PRINTSCREEN: return XK_Print;
        case SDLK_PAUSE: return XK_Pause;
        
        // 符号键
        case SDLK_MINUS: return XK_minus;
        case SDLK_EQUALS: return XK_equal;
        case SDLK_LEFTBRACKET: return XK_bracketleft;
        case SDLK_RIGHTBRACKET: return XK_bracketright;
        case SDLK_BACKSLASH: return XK_backslash;
        case SDLK_SEMICOLON: return XK_semicolon;
        case SDLK_APOSTROPHE: return XK_apostrophe;
        case SDLK_GRAVE: return XK_grave;
        case SDLK_COMMA: return XK_comma;
        case SDLK_PERIOD: return XK_period;
        case SDLK_SLASH: return XK_slash;
        
        // 数字键盘
        case SDLK_KP_0: return XK_KP_0;
        case SDLK_KP_1: return XK_KP_1;
        case SDLK_KP_2: return XK_KP_2;
        case SDLK_KP_3: return XK_KP_3;
        case SDLK_KP_4: return XK_KP_4;
        case SDLK_KP_5: return XK_KP_5;
        case SDLK_KP_6: return XK_KP_6;
        case SDLK_KP_7: return XK_KP_7;
        case SDLK_KP_8: return XK_KP_8;
        case SDLK_KP_9: return XK_KP_9;
        case SDLK_KP_DECIMAL: return XK_KP_Decimal;
        case SDLK_KP_DIVIDE: return XK_KP_Divide;
        case SDLK_KP_MULTIPLY: return XK_KP_Multiply;
        case SDLK_KP_MINUS: return XK_KP_Subtract;
        case SDLK_KP_PLUS: return XK_KP_Add;
        case SDLK_KP_ENTER: return XK_KP_Enter;
        case SDLK_KP_EQUALS: return XK_KP_Equal;
        
        default:
            return -1; // 未知键
    }
}

#pragma mark - SDL Cleanup Methods

- (void)cleanup {
    NSLog(@"🔌 [ScrcpyVNCClient] Cleanup method called");
    
    // 参考 libvncclient 的 cleanup 实现
    // 重置边缘手势并重启 SDL 视频子系统来关闭 viewer 窗口
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "0");
    SDL_QuitSubSystem(SDL_INIT_VIDEO);
    SDL_InitSubSystem(SDL_INIT_VIDEO);
    
    if (self.rfbClient) {
        // 清理VNC运行时回调
        VNCRuntimeCleanupCallbacks(self.rfbClient);
        
        // 清理RFB客户端
        rfbClientCleanup(self.rfbClient);
        self.rfbClient = NULL;
    }
    
    // 标记为断开连接
    self.connected = NO;
    self.rfbSuperDown = NO;
    self.rfbCtrlDown = NO;
    self.rfbAltDown = NO;
    self.rfbShiftDown = NO;
    self.lastLockTriggerTime = 0;
    os_unfair_lock_lock(&_adaptiveLock);
    self.resizeRefreshGeneration += 1;
    self.consecutiveBlackRecoveryCount = 0;
    self.blackRecoveryScheduled = NO;
    self.lastBlackRecoveryTime = 0;
    os_unfair_lock_unlock(&_adaptiveLock);
    self.scrcpyStatus = ScrcpyStatusDisconnected;
    ScrcpyUpdateStatus(ScrcpyStatusDisconnected, "VNC client cleaned up");
    
    // 重置清理标志
    self.isCleaningUp = NO;
    
    NSLog(@"🔌 [ScrcpyVNCClient] Cleanup completed");
}

#pragma mark - ScrcpyClientProtocol

- (void)disconnect {
    NSLog(@"🔌 [ScrcpyVNCClient] disconnect method called (ScrcpyClientProtocol)");

    // 防止重复清理
    if (self.isCleaningUp) {
        NSLog(@"⚠️ [ScrcpyVNCClient] Already cleaning up, skipping");
        return;
    }
    self.isCleaningUp = YES;
    atomic_fetch_add(&_sessionGeneration, 1);

    // Stop audio streaming first
    [self stopAudioStreaming];
    
    // 首先取消所有正在进行的连接操作
    if (self.connectionQueue) {
        NSLog(@"🔌 [ScrcpyVNCClient] Cancelling all connection operations");
        [self.connectionQueue cancelAllOperations];
        NSLog(@"🔌 [ScrcpyVNCClient] All connection operations cancelled");
    }
    
    // 清理当前操作引用
    self.currentConnectionOperation = nil;
    
    // 判断当前连接状态，分别处理
    self.forceStop = YES;
    if (self.connected && self.rfbClient) {
        NSLog(@"🔌 [ScrcpyVNCClient] Connected client detected, using SDL_Quit for normal exit");
        // 先还原系统边缘手势拦截（避免退回主界面后顶部通知栏需下拉两次）
        SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "0");
        // 仅通知 SDLEventLoop 退出（SDLEventLoop 统一负责关闭 socket、等待消息循环结束并释放光标/纹理/rfbClient）
        SDL_Event event = {0};
        event.type = SDL_EVENT_QUIT;
        SDL_PushEvent(&event);
        CFRunLoopWakeUp(CFRunLoopGetMain());
    } else if (self.rfbClient) {
        NSLog(@"🔌 [ScrcpyVNCClient] Connecting state detected, cancelling connection");
        // 如果连接还在 rfbInitClient 中，关闭 socket 加速中断，让 connectionOperation 退出路径安全清理 rfbClient
        if (self.rfbClient->sock != RFB_INVALID_SOCKET) {
            shutdown(self.rfbClient->sock, SHUT_RDWR);
        }
        [self.connectionQueue cancelAllOperations];

        self.connected = NO;
        self.scrcpyStatus = ScrcpyStatusDisconnected;
        ScrcpyUpdateStatus(ScrcpyStatusDisconnected, "VNC connection cancelled");
    } else {
        NSLog(@"🔌 [ScrcpyVNCClient] No active connection to disconnect");
    }

    // 重置清理标志
    self.isCleaningUp = NO;

    NSLog(@"🔌 [ScrcpyVNCClient] Disconnect completed");
}

#pragma mark - 通知处理

- (void)handleDisconnectRequest:(NSNotification *)notification {
    NSLog(@"🔔 [ScrcpyVNCClient] Received disconnect request notification");

    if (self.connected && self.scrcpyStatus != ScrcpyStatusDisconnected) {
        NSLog(@"🔌 [ScrcpyVNCClient] Stopping VNC connection due to disconnect request");
        [self disconnect];
    } else {
        NSLog(@"ℹ️ [ScrcpyVNCClient] No active VNC connection to disconnect");
    }
    // Keep observers intact across sessions; they are removed in -dealloc.
}

- (void)handleVNCMouseEvent:(NSNotification *)notification {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot handle mouse event: VNC not connected");
        return;
    }
    
    NSDictionary *userInfo = notification.userInfo;
    if (!userInfo) {
        NSLog(@"❌ [ScrcpyVNCClient] Mouse event notification missing userInfo");
        return;
    }
    
    NSString *eventType = userInfo[kKeyType];
    
    if (!eventType) {
        NSLog(@"❌ [ScrcpyVNCClient] Mouse event notification missing event type");
        return;
    }
    
    NSLog(@"🎯 [ScrcpyVNCClient] Mouse event: %@, using stored coordinates: (%d,%d) on %dx%d screen", 
          eventType, self.currentMouseX, self.currentMouseY, self.rfbClient->width, self.rfbClient->height);
    
    if ([eventType isEqualToString:kMouseEventTypeClick]) {
        // 处理点击事件 - 忽略传入的坐标，使用存储的鼠标坐标
        NSNumber *isRightClickNumber = userInfo[kKeyIsRightClick];
        BOOL isRightClick = [isRightClickNumber boolValue];
        
        [self sendMouseClickAtX:self.currentMouseX y:self.currentMouseY isRightClick:isRightClick];
    } else if ([eventType isEqualToString:kMouseEventTypeMove]) {
        // 处理鼠标移动事件 - 可以根据需要实现额外的鼠标移动逻辑
        // 这里可以添加基于其他输入源的鼠标移动逻辑
        NSLog(@"🐭 [ScrcpyVNCClient] Mouse move event received - current position maintained at (%d,%d)", 
              self.currentMouseX, self.currentMouseY);
    }
    // 其他事件类型（拖拽等）可以在此处添加处理
}

- (void)handleVNCDragOffset:(NSNotification *)notification {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot handle drag offset: VNC not connected");
        return;
    }
    
    NSDictionary *userInfo = notification.userInfo;
    if (!userInfo) {
        NSLog(@"❌ [ScrcpyVNCClient] Drag offset notification missing userInfo");
        return;
    }
    
    NSValue *normalizedOffsetValue = userInfo[kKeyNormalizedOffset];
    NSValue *viewSizeValue = userInfo[kKeyViewSize];
    NSNumber *zoomScaleNumber = userInfo[kKeyZoomScale];
    
    if (!normalizedOffsetValue || !viewSizeValue) {
        NSLog(@"❌ [ScrcpyVNCClient] Drag offset notification missing required data");
        return;
    }
    
    CGPoint normalizedOffset = [normalizedOffsetValue CGPointValue];
    CGSize viewSize = [viewSizeValue CGSizeValue];
    CGFloat zoomScale = zoomScaleNumber ? [zoomScaleNumber floatValue] : 1.0;
    
    // 直接将手势移动距离乘以远程桌面的缩放系数
    // 这样可以保持手势移动距离与远程鼠标移动距离的1:1对应关系
    
    // 获取远程屏幕尺寸
    int remoteWidth = self.rfbClient->width;
    int remoteHeight = self.rfbClient->height;
    
    // 始终以适应屏幕 (Fit) 为 1.0x 基准，并叠加当前真实缩放倍数（填满屏幕 Fill 模式下即 fillZoomScale）
    CGFloat scaleX = viewSize.width / (CGFloat)remoteWidth;
    CGFloat scaleY = viewSize.height / (CGFloat)remoteHeight;
    CGFloat displayScale = MIN(scaleX, scaleY);
    CGFloat effectiveZoom = MAX(1.0, (self.currentZoomScale > 1.001) ? self.currentZoomScale : zoomScale);

    // 将归一化偏移量转换为实际像素距离
    CGFloat pixelOffsetX = normalizedOffset.x * viewSize.width;
    CGFloat pixelOffsetY = normalizedOffset.y * viewSize.height;

    // 将手势移动距离乘以远程桌面的缩放系数（displayScale的倒数）并叠加用户鼠标灵敏度
    CGFloat sensitivity = (CGFloat)VNCRuntimeGetMouseSensitivity();
    CGFloat remoteOffsetX = (pixelOffsetX / displayScale) * sensitivity;
    CGFloat remoteOffsetY = (pixelOffsetY / displayScale) * sensitivity;
    
    // 考虑用户缩放倍数进行精细控制调整
    CGFloat finalOffsetX = remoteOffsetX / effectiveZoom;
    CGFloat finalOffsetY = remoteOffsetY / effectiveZoom;

    BOOL isIncremental = [userInfo[@"isIncremental"] boolValue];
    if (isIncremental) {
        self.dragAccumX += finalOffsetX;
        self.dragAccumY += finalOffsetY;
        int stepX = (int)trunc(self.dragAccumX);
        int stepY = (int)trunc(self.dragAccumY);
        if (stepX == 0 && stepY == 0) {
            return;
        }
        self.dragAccumX -= (CGFloat)stepX;
        self.dragAccumY -= (CGFloat)stepY;

        VNCRuntimeSetMouseMoved();
        int newMouseX = MAX(0, MIN(remoteWidth - 1, self.currentMouseX + stepX));
        int newMouseY = MAX(0, MIN(remoteHeight - 1, self.currentMouseY + stepY));
        [self moveMouseToX:newMouseX y:newMouseY];
        return;
    }

    // 兼容旧的累计偏移模式
    int offsetX = (int)round(finalOffsetX);
    int offsetY = (int)round(finalOffsetY);

    if (offsetX != 0 || offsetY != 0) {
        VNCRuntimeSetMouseMoved();
    }

    int newMouseX = self.dragStartMouseX + offsetX;
    int newMouseY = self.dragStartMouseY + offsetY;
    [self moveMouseToX:newMouseX y:newMouseY];
}

- (void)handleVNCDragState:(NSNotification *)notification {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot handle drag state: VNC not connected");
        return;
    }
    
    NSDictionary *userInfo = notification.userInfo;
    if (!userInfo) {
        NSLog(@"❌ [ScrcpyVNCClient] Drag state notification missing userInfo");
        return;
    }
    
    NSString *state = userInfo[kKeyState];
    if (!state) {
        NSLog(@"❌ [ScrcpyVNCClient] Drag state notification missing state");
        return;
    }
    
    if ([state isEqualToString:kDragStateBegan]) {
        // 拖拽开始时记录当前鼠标位置作为起点，并清空亚像素累积器
        VNCRuntimeNoteLocalPointerActivity();
        self.dragStartMouseX = self.currentMouseX;
        self.dragStartMouseY = self.currentMouseY;
        self.dragAccumX = 0.0;
        self.dragAccumY = 0.0;
        BOOL holdLeft = [userInfo[@"isLeftButtonHeld"] boolValue];
        self.isLeftButtonHeld = holdLeft;

        if (holdLeft) {
            [self markControlActivity];
            int clampedX = MAX(0, MIN(self.currentMouseX, self.rfbClient->width - 1));
            int clampedY = MAX(0, MIN(self.currentMouseY, self.rfbClient->height - 1));
            __weak typeof(self) weakSelf = self;
            dispatch_async(self.vncSendQueue, ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient) {
                    return;
                }
                [strongSelf.rfbWriteLock lock];
                if (strongSelf.connected && strongSelf.rfbClient) {
                    // Sync pointer to exact target coordinates before pressing left button (matches RDP drag start)
                    SendPointerEvent(strongSelf.rfbClient, clampedX, clampedY, 0);
                    SendPointerEvent(strongSelf.rfbClient, clampedX, clampedY, rfbButton1Mask);
                }
                [strongSelf.rfbWriteLock unlock];
            });
        }
        
        NSLog(@"🎯 [ScrcpyVNCClient] Drag began - recorded start position: (%d,%d), leftButtonHeld: %@", 
              self.dragStartMouseX, self.dragStartMouseY, holdLeft ? @"YES" : @"NO");
    } else if ([state isEqualToString:kDragStateEnded] || [state isEqualToString:kDragStateCancelled]) {
        BOOL wasHoldingLeft = self.isLeftButtonHeld || [userInfo[@"isLeftButtonHeld"] boolValue];
        // 拖拽结束时先强制同步最终鼠标坐标（若按住左键则先带左键到达终点，再在同一串行队列松开左键）
        [self moveMouseToX:self.currentMouseX y:self.currentMouseY forceSend:YES];
        if (wasHoldingLeft) {
            self.isLeftButtonHeld = NO;
            [self markControlActivity];
            int clampedX = MAX(0, MIN(self.currentMouseX, self.rfbClient->width - 1));
            int clampedY = MAX(0, MIN(self.currentMouseY, self.rfbClient->height - 1));
            __weak typeof(self) weakSelf = self;
            dispatch_async(self.vncSendQueue, ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient) {
                    return;
                }
                [strongSelf.rfbWriteLock lock];
                if (strongSelf.connected && strongSelf.rfbClient) {
                    SendPointerEvent(strongSelf.rfbClient, clampedX, clampedY, 0);
                }
                [strongSelf.rfbWriteLock unlock];
            });
        }
        NSLog(@"🎯 [ScrcpyVNCClient] Drag %@ - start position was: (%d,%d), final position: (%d,%d), releasedLeft: %@", 
              state, self.dragStartMouseX, self.dragStartMouseY, self.currentMouseX, self.currentMouseY, wasHoldingLeft ? @"YES" : @"NO");
    }
}

- (void)handleVNCScrollEvent:(NSNotification *)notification {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot handle scroll event: VNC not connected");
        return;
    }
    
    NSDictionary *userInfo = notification.userInfo;
    if (!userInfo) {
        NSLog(@"❌ [ScrcpyVNCClient] Scroll event notification missing userInfo");
        return;
    }
    
    NSString *state = userInfo[kKeyState];
    NSValue *offsetValue = userInfo[kKeyOffset];
    NSValue *viewSizeValue = userInfo[kKeyViewSize];
    NSNumber *zoomScaleNumber = userInfo[kKeyZoomScale];
    
    if (!state || !offsetValue || !viewSizeValue) {
        NSLog(@"❌ [ScrcpyVNCClient] Scroll event notification missing required data");
        return;
    }
    
    CGPoint offset = [offsetValue CGPointValue];
    CGSize viewSize = [viewSizeValue CGSizeValue];
    CGFloat zoomScale = zoomScaleNumber ? [zoomScaleNumber floatValue] : 1.0;
    BOOL isScrollStrip = [userInfo[@"isScrollStrip"] boolValue];
    
    if ([state isEqualToString:kDragStateBegan]) {
        // 滚动开始，记录起点位置并重置累积器
        self.dragStartMouseX = self.currentMouseX;
        self.dragStartMouseY = self.currentMouseY;
        self.scrollAccumulatorY = 0.0;  // 重置滚动累积器
        self.lastScrollOffset = CGPointZero;  // 重置上一次偏移量
        
        NSLog(@"📜 [ScrcpyVNCClient] Scroll began - recorded start position: (%d,%d), reset accumulator and last offset", 
              self.dragStartMouseX, self.dragStartMouseY);
    } else if ([state isEqualToString:kDragStateChanged]) {
        // 滚动过程中，计算滚动量并发送滚动事件
        [self sendMouseScrollWithOffset:offset viewSize:viewSize zoomScale:zoomScale isScrollStrip:isScrollStrip];
    } else if ([state isEqualToString:kDragStateEnded]) {
        // 滚动结束，发送最终滚动事件并重置累积器
        [self sendMouseScrollWithOffset:offset viewSize:viewSize zoomScale:zoomScale isScrollStrip:isScrollStrip];
        
        NSLog(@"📜 [ScrcpyVNCClient] Scroll ended - final offset: (%.1f,%.1f), final accumulator: %.2f", 
              offset.x, offset.y, self.scrollAccumulatorY);
        
        // 滚动结束后重置累积器和上一次偏移量
        self.scrollAccumulatorY = 0.0;
        self.lastScrollOffset = CGPointZero;
    } else if ([state isEqualToString:kDragStateCancelled]) {
        NSLog(@"📜 [ScrcpyVNCClient] Scroll cancelled - resetting accumulator and last offset");
        // 滚动取消时也重置累积器
        self.scrollAccumulatorY = 0.0;
        self.lastScrollOffset = CGPointZero;
    }
}

- (void)sendMouseScrollWithOffset:(CGPoint)offset viewSize:(CGSize)viewSize zoomScale:(CGFloat)zoomScale {
    [self sendMouseScrollWithOffset:offset viewSize:viewSize zoomScale:zoomScale isScrollStrip:NO];
}

- (void)sendMouseScrollWithOffset:(CGPoint)offset viewSize:(CGSize)viewSize zoomScale:(CGFloat)zoomScale isScrollStrip:(BOOL)isScrollStrip {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot send mouse scroll: VNC not connected");
        return;
    }

    // 滚轮事件是离散格数（每格通常滚动约 3 行），改用与远端分辨率/横竖屏无关的屏幕逻辑点阈值，
    // 14pt 触发 1 格，保证短距离滑动（20~70pt）立刻有清晰响应，同时避免 4K/竖屏跳页。
    static const CGFloat kScrollPointsPerNotch = 14.0;

    // 计算增量偏移（当前偏移 - 上一次偏移）
    CGFloat deltaY = offset.y - self.lastScrollOffset.y;
    self.lastScrollOffset = offset;

    // 竖向滚动条已在手势层完成按滑动距离的变速曲线，保持稳定手感；双指滚动在放大时略微细腻化
    CGFloat effectiveDeltaY = isScrollStrip
        ? deltaY
        : (deltaY / sqrt(MAX(1.0, zoomScale)));

    // 叠加用户自定义的滚动速度倍率（0.4x ~ 3.0x）
    CGFloat scrollSpeedMultiplier = (CGFloat)VNCRuntimeGetScrollSpeed();
    self.scrollAccumulatorY += effectiveDeltaY * scrollSpeedMultiplier;

    // 计算需要执行的滚动步数
    int scrollSteps = 0;
    int scrollButtonMask = 0;

    if (fabs(self.scrollAccumulatorY) >= kScrollPointsPerNotch) {
        // 确定滚动方向：Nature 自然滚动方向，跟着手势方向滚动
        BOOL scrollUp = (self.scrollAccumulatorY > 0);
        scrollButtonMask = scrollUp ? (1 << 3) : (1 << 4);  // rfbButton4Mask (上滚) or rfbButton5Mask (下滚)

        scrollSteps = (int)(fabs(self.scrollAccumulatorY) / kScrollPointsPerNotch);
        scrollSteps = MIN(scrollSteps, 5);  // 单次帧最多发 5 格，保证流畅不跳页

        CGFloat processedScroll = scrollSteps * kScrollPointsPerNotch;
        if (self.scrollAccumulatorY > 0) {
            self.scrollAccumulatorY -= processedScroll;
        } else {
            self.scrollAccumulatorY += processedScroll;
        }
    }

    if (scrollSteps > 0) {
        [self markControlActivity];
        int targetX = self.currentMouseX;
        int targetY = self.currentMouseY;
        __weak typeof(self) weakSelf = self;
        dispatch_async(self.vncSendQueue, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient) {
                return;
            }
            for (int i = 0; i < scrollSteps; i++) {
                BOOL ok = NO;
                [strongSelf.rfbWriteLock lock];
                if (strongSelf.connected && strongSelf.rfbClient) {
                    ok = SendPointerEvent(strongSelf.rfbClient, targetX, targetY, scrollButtonMask)
                      && SendPointerEvent(strongSelf.rfbClient, targetX, targetY, 0);
                }
                [strongSelf.rfbWriteLock unlock];
                if (!ok) {
                    NSLog(@"❌ [ScrcpyVNCClient] Failed to send scroll button events (step %d)", i + 1);
                    return;
                }
                if (i + 1 < scrollSteps) {
                    usleep(4000);
                }
            }
        });
    }
}

- (void)handleVNCZoomEvent:(NSNotification *)notification {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot handle zoom event: VNC not connected");
        return;
    }
    
    NSDictionary *userInfo = notification.userInfo;
    if (!userInfo) {
        NSLog(@"❌ [ScrcpyVNCClient] Zoom event notification missing userInfo");
        return;
    }
    
    NSNumber *scaleNumber = userInfo[@"scale"];
    NSNumber *centerXNumber = userInfo[@"centerX"];
    NSNumber *centerYNumber = userInfo[@"centerY"];
    NSNumber *isFinishedNumber = userInfo[@"isFinished"];
    
    if (!scaleNumber || !centerXNumber || !centerYNumber || !isFinishedNumber) {
        NSLog(@"❌ [ScrcpyVNCClient] Zoom event notification missing required data");
        return;
    }
    
    CGFloat scale = [scaleNumber floatValue];
    CGFloat centerX = [centerXNumber floatValue];
    CGFloat centerY = [centerYNumber floatValue];
    BOOL isFinished = [isFinishedNumber boolValue];
    
    NSLog(@"🔍 [ScrcpyVNCClient] Zoom event - scale: %.2f, center: (%.3f, %.3f), finished: %@", 
          scale, centerX, centerY, isFinished ? @"YES" : @"NO");
    
    // 这里应该实现实际的缩放逻辑，比如调整SDL视图的缩放
    // 由于VNC协议本身不支持缩放，这里需要在客户端实现视图缩放
    // 可以通过修改SDL渲染的视口和缩放来实现
    
    // 发送缩放更新到SDL渲染层
    [self applyZoomScale:scale withCenterX:centerX centerY:centerY isFinished:isFinished];
}

- (void)applyZoomScale:(CGFloat)scale withCenterX:(CGFloat)centerX centerY:(CGFloat)centerY isFinished:(BOOL)isFinished {
    // Render zoom locally on Metal GPU immediately (60/120fps fluid focal-point scaling,
    // zero network round-trip latency and zero integer pixel-snapping jitter).
    self.zoomUpdatePending = !isFinished;
    VNCRuntimeApplyZoomAndRender(self, scale, centerX, centerY, isFinished);
}

#pragma mark - 键盘事件处理

- (void)sendKeyEvent:(int)keyCode isPressed:(BOOL)isPressed {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot send key event: VNC not connected");
        return;
    }

    // Track RFB wire-level modifier state across all input paths (keyboard, soft bar, shortcut pills)
    if (keyCode == XK_Super_L || keyCode == XK_Super_R) {
        self.rfbSuperDown = isPressed;
    } else if (keyCode == XK_Control_L || keyCode == XK_Control_R) {
        self.rfbCtrlDown = isPressed;
    } else if (keyCode == XK_Alt_L || keyCode == XK_Alt_R) {
        self.rfbAltDown = isPressed;
    } else if (keyCode == XK_Shift_L || keyCode == XK_Shift_R) {
        self.rfbShiftDown = isPressed;
    }

    BOOL shouldTriggerWindowsLock = (isPressed &&
                                     (keyCode == XK_l || keyCode == XK_L) &&
                                     self.rfbSuperDown &&
                                     !self.rfbCtrlDown &&
                                     !self.rfbAltDown &&
                                     !self.rfbShiftDown);

    // 标记控制事件活动（弱网下优先传输按键，暂缓帧拉取）
    [self markControlActivity];

    // 发送键盘事件到VNC服务器
    BOOL sent = NO;
    [self.rfbWriteLock lock];
    if (self.connected && self.rfbClient) {
        sent = SendKeyEvent(self.rfbClient, keyCode, isPressed);
    }
    [self.rfbWriteLock unlock];
    if (!sent) {
        NSLog(@"❌ [ScrcpyVNCClient] Failed to send key event: keyCode=%d, pressed=%@", keyCode, isPressed ? @"YES" : @"NO");
        return;
    }
    
    NSLog(@"⌨️ [ScrcpyVNCClient] Key event sent: keyCode=%d, pressed=%@", keyCode, isPressed ? @"YES" : @"NO");

    // Windows blocks synthetic Win+L injected via SendInput/keybd_event by VNC servers
    // (UltraVNC/TightVNC/TigerVNC). Trigger LockWorkStation via Win+R as a reliable fallback.
    if (shouldTriggerWindowsLock) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - self.lastLockTriggerTime >= 1.5) {
            self.lastLockTriggerTime = now;
            [self triggerWindowsLockScreenAsync];
        }
    }
}

- (BOOL)sendWireKeyOnSendQueue:(int)keysym pressed:(BOOL)pressed {
    BOOL ok = NO;
    [self.rfbWriteLock lock];
    if (self.connected && self.rfbClient && !self.forceStop) {
        ok = SendKeyEvent(self.rfbClient, keysym, pressed ? TRUE : FALSE);
    }
    [self.rfbWriteLock unlock];
    return ok;
}

- (void)sendWireComboOnSendQueue:(int)modifierKey key:(int)mainKey {
    [self sendWireKeyOnSendQueue:modifierKey pressed:YES];
    usleep(30000);
    [self sendWireKeyOnSendQueue:mainKey pressed:YES];
    usleep(45000);
    [self sendWireKeyOnSendQueue:mainKey pressed:NO];
    usleep(25000);
    [self sendWireKeyOnSendQueue:modifierKey pressed:NO];
}

- (void)triggerWindowsLockScreenAsync {
    uint64_t expectedGen = atomic_load(&_sessionGeneration);
    rfbClient *expectedClient = self.rfbClient;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.vncSendQueue, ^{
        BOOL (^isSameActiveSession)(void) = ^BOOL {
            __strong typeof(weakSelf) s = weakSelf;
            return (s != nil &&
                    s.connected &&
                    !s.forceStop &&
                    s.rfbClient == expectedClient &&
                    expectedClient != NULL &&
                    atomic_load(&s->_sessionGeneration) == expectedGen);
        };
        if (!isSameActiveSession()) {
            return;
        }
        __strong typeof(weakSelf) strongSelf = weakSelf;

        NSLog(@"🔒 [ScrcpyVNCClient] Win+L detected over VNC; executing Windows LockWorkStation via Win+R");
        [strongSelf markControlActivity];

        // 1. Wait for caller's trailing L-up and Super_L-up (toolbar pill releases Super_L at ~80ms)
        usleep(140000);
        if (!isSameActiveSession()) { return; }

        // 2. Ensure no modifiers remain stuck before opening Run dialog
        [strongSelf sendWireKeyOnSendQueue:XK_Super_L pressed:NO];
        [strongSelf sendWireKeyOnSendQueue:XK_Super_R pressed:NO];
        [strongSelf sendWireKeyOnSendQueue:XK_Control_L pressed:NO];
        [strongSelf sendWireKeyOnSendQueue:XK_Alt_L pressed:NO];
        [strongSelf sendWireKeyOnSendQueue:XK_Shift_L pressed:NO];
        strongSelf.rfbSuperDown = NO;
        strongSelf.rfbCtrlDown = NO;
        strongSelf.rfbAltDown = NO;
        strongSelf.rfbShiftDown = NO;
        usleep(35000);
        if (!isSameActiveSession()) { return; }

        // 3. Push lock command to remote clipboard so Ctrl+V bypasses any active Chinese IME
        NSString *lockCmd = @"rundll32.exe user32.dll,LockWorkStation";
        NSData *utf8Data = [lockCmd dataUsingEncoding:NSUTF8StringEncoding];
        NSData *latin1Data = [lockCmd dataUsingEncoding:NSISOLatin1StringEncoding];
        VNCRuntimeNoteLocalClipboardSent(lockCmd);

        BOOL pushedClipboard = NO;
        [strongSelf.rfbWriteLock lock];
        if (isSameActiveSession()) {
            pushedClipboard = SendClientCutTextUTF8(strongSelf.rfbClient, (char *)utf8Data.bytes, (int)utf8Data.length);
            if (!pushedClipboard && latin1Data.length > 0) {
                pushedClipboard = SendClientCutText(strongSelf.rfbClient, (char *)latin1Data.bytes, (int)latin1Data.length);
            }
        }
        [strongSelf.rfbWriteLock unlock];
        if (!isSameActiveSession()) { return; }

        // 4. Open Windows Run dialog (Win+R)
        [strongSelf sendWireComboOnSendQueue:XK_Super_L key:XK_r];

        // 5. Wait for Run dialog to appear and take focus
        usleep(320000);
        if (!isSameActiveSession()) { return; }

        // 6. Select all existing text in Run box, then paste (or type fallback) the lock command
        [strongSelf sendWireComboOnSendQueue:XK_Control_L key:XK_a];
        usleep(30000);
        if (!isSameActiveSession()) { return; }

        if (pushedClipboard) {
            [strongSelf sendWireComboOnSendQueue:XK_Control_L key:XK_v];
        } else {
            [strongSelf typeUnicodeStringOnSendQueue:lockCmd];
        }

        // 7. Execute command with Return
        usleep(90000);
        if (!isSameActiveSession()) { return; }
        [strongSelf sendWireKeyOnSendQueue:XK_Return pressed:YES];
        usleep(45000);
        if (!isSameActiveSession()) { return; }
        [strongSelf sendWireKeyOnSendQueue:XK_Return pressed:NO];
    });
}

- (void)sendTextInput:(NSString *)text {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot send text input: VNC not connected");
        return;
    }
    
    if (!text || text.length == 0) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot send empty text input");
        return;
    }

    // 标记控制事件活动
    [self markControlActivity];

    // Normalize CRLF/CR to LF so Windows never receives double newlines,
    // cap single paste burst at 4096 chars, and dispatch off main thread.
    NSString *normalizedText = [[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                                stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSString *safeText = (normalizedText.length > 4096) ? [normalizedText substringToIndex:4096] : [normalizedText copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.vncSendQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient) {
            return;
        }
        [strongSelf typeUnicodeStringOnSendQueue:safeText];
        NSLog(@"📝 [ScrcpyVNCClient] Text input typed (%lu chars)", (unsigned long)safeText.length);
    });
}

// Must be called on self.vncSendQueue. Injects ASCII/Latin-1 and Chinese/Unicode text
// via X11 Unicode KeySyms (0x01000000 | codepoint -> Windows KEYEVENTF_UNICODE).
- (BOOL)typeUnicodeStringOnSendQueue:(NSString *)safeText {
    if (!self.connected || !self.rfbClient || safeText.length == 0) {
        return NO;
    }
    NSUInteger i = 0;
    BOOL anySent = NO;
    while (i < safeText.length) {
        if (!self.connected || !self.rfbClient || self.forceStop) {
            break;
        }
        unichar high = [safeText characterAtIndex:i++];
        uint32_t codepoint = 0;
        if (CFStringIsSurrogateHighCharacter(high)) {
            if (i < safeText.length) {
                unichar low = [safeText characterAtIndex:i];
                if (CFStringIsSurrogateLowCharacter(low)) {
                    codepoint = CFStringGetLongCharacterForSurrogatePair(high, low);
                    i++;
                } else {
                    continue;
                }
            } else {
                continue;
            }
        } else {
            codepoint = (uint32_t)high;
        }

        uint32_t keysym;
        if (codepoint == '\n' || codepoint == '\r') {
            keysym = XK_Return;
        } else if (codepoint == '\t') {
            keysym = XK_Tab;
        } else if (codepoint == 0x08) {
            keysym = XK_BackSpace;
        } else if (codepoint <= 0x00FF) {
            keysym = codepoint;
        } else {
            keysym = 0x01000000u | codepoint;
        }

        BOOL sentPair = NO;
        [self.rfbWriteLock lock];
        if (self.connected && self.rfbClient) {
            sentPair = SendKeyEvent(self.rfbClient, keysym, TRUE)
                    && SendKeyEvent(self.rfbClient, keysym, FALSE);
        }
        [self.rfbWriteLock unlock];
        if (!sentPair) {
            NSLog(@"❌ [ScrcpyVNCClient] Failed to send key event for codepoint U+%04X", codepoint);
            return anySent;
        }
        anySent = YES;
        // 3ms pacing prevents Windows SendInput / Electron / Chrome from dropping rapid Unicode keys
        usleep(3000);
    }
    return anySent;
}

- (void)handleVNCKeyboardEvent:(NSNotification *)notification {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot handle keyboard event: VNC not connected");
        return;
    }
    
    NSDictionary *userInfo = notification.userInfo;
    if (!userInfo) {
        NSLog(@"❌ [ScrcpyVNCClient] Keyboard event notification missing userInfo");
        return;
    }
    
    NSString *eventType = userInfo[kKeyType];
    if (!eventType) {
        NSLog(@"❌ [ScrcpyVNCClient] Keyboard event notification missing event type");
        return;
    }
    
    NSLog(@"⌨️ [ScrcpyVNCClient] Keyboard event received: %@", eventType);
    
    if ([eventType isEqualToString:kKeyboardEventTypeKeyDown]) {
        // 处理按键按下事件
        NSNumber *keyCodeNumber = userInfo[kKeyKeyCode];
        if (keyCodeNumber) {
            int keyCode = [keyCodeNumber intValue];
            [self sendKeyEvent:keyCode isPressed:YES];
        }
    } else if ([eventType isEqualToString:kKeyboardEventTypeKeyUp]) {
        // 处理按键释放事件
        NSNumber *keyCodeNumber = userInfo[kKeyKeyCode];
        if (keyCodeNumber) {
            int keyCode = [keyCodeNumber intValue];
            [self sendKeyEvent:keyCode isPressed:NO];
        }
    } else if ([eventType isEqualToString:kKeyboardEventTypeTextInput]) {
        // 处理文本输入事件
        NSString *text = userInfo[kKeyText];
        if (text) {
            [self sendTextInput:text];
        }
    }
}

#pragma mark - 连续更新支持

- (void)sendEnableContinuousUpdates:(BOOL)enable x:(int)x y:(int)y width:(int)width height:(int)height {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot send continuous updates message: VNC not connected");
        return;
    }
    
    // 构建EnableContinuousUpdates消息（消息类型150，RFB 协议采用大端字节序）
    uint8_t messageType = 150;
    uint8_t enableFlag = enable ? 1 : 0;
    uint16_t xPos = (uint16_t)x;
    uint16_t yPos = (uint16_t)y;
    uint16_t msgWidth = (uint16_t)width;
    uint16_t msgHeight = (uint16_t)height;

    // 直接按大端序打包，避免 htons() 后再次字节拆分造成小端序反转
    uint8_t message[10] = {
        messageType,           // 1字节：消息类型
        enableFlag,            // 1字节：启用标志
        (uint8_t)(xPos >> 8), (uint8_t)(xPos & 0xFF),         // 2字节：X坐标 (BE)
        (uint8_t)(yPos >> 8), (uint8_t)(yPos & 0xFF),         // 2字节：Y坐标 (BE)
        (uint8_t)(msgWidth >> 8), (uint8_t)(msgWidth & 0xFF), // 2字节：宽度 (BE)
        (uint8_t)(msgHeight >> 8), (uint8_t)(msgHeight & 0xFF) // 2字节：高度 (BE)
    };

    // 发送消息到VNC服务器
    BOOL sent = NO;
    [self.rfbWriteLock lock];
    if (self.connected && self.rfbClient) {
        sent = WriteToRFBServer(self.rfbClient, (char*)message, sizeof(message));
    }
    [self.rfbWriteLock unlock];
    if (!sent) {
        NSLog(@"❌ [ScrcpyVNCClient] Failed to send EnableContinuousUpdates message");
        return;
    }
    
    NSLog(@"📡 [ScrcpyVNCClient] Sent EnableContinuousUpdates: enable=%@, region=(%d,%d,%d,%d)", 
          enable ? @"YES" : @"NO", x, y, width, height);
}

- (void)sendSmartFramebufferUpdateRequest {
    if (!self.connected || !self.rfbClient) {
        return;
    }

    // 检查socket是否有效
    if (self.rfbClient->sock == RFB_INVALID_SOCKET) {
        return;
    }

    // 如果连续更新已启用，则不发送传统的更新请求
    if (self.areContinuousUpdatesEnabled) {
        return;
    }

    // 单在途信用窗口 + 自适应帧率节流 + 弱网控制优先窗口：
    // 1) 上一帧未返回前不重叠堆叠请求，彻底消除弱网 TCP 缓冲膨胀；
    // 2) 按网络档位动态调节请求间隔：高清 30fps / 均衡 15fps / 省流 8fps；
    // 3) 弱网下检测到刚发送鼠标/键盘事件时，短暂停顿 65ms/130ms 让控制包优先通过。
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime deferSeconds = 0.0;
    BOOL shouldScheduleDefer = NO;

    os_unfair_lock_lock(&_adaptiveLock);
    if (self.framebufferUpdateInFlight) {
        // 静止桌面下服务端在有像素变化前不回包属正常现象；放宽至 6 秒轻度保活重发，不降档
        if ((now - self.lastUpdateRequestSentTime) < 6.0) {
            os_unfair_lock_unlock(&_adaptiveLock);
            return;
        }
        self.framebufferUpdateInFlight = NO;
    }

    // 帧率上限与注释对齐：高清 30fps / 均衡 20fps / 省流 ~12fps（原 0.016s 实为 62.5fps 易引发 CPU/GPU 发热）
    CFAbsoluteTime minInterval = (self.adaptiveQualityTier == 0) ? 0.033
                               : (self.adaptiveQualityTier == 1) ? 0.050
                               : 0.085;
    CFAbsoluteTime controlPriorityWindow = (self.adaptiveQualityTier == 0) ? 0.0
                                         : (self.adaptiveQualityTier == 1) ? 0.025
                                         : 0.045;

    CFAbsoluteTime cadenceRemain = (self.lastUpdateRequestSentTime > 0)
                                 ? (minInterval - (now - self.lastUpdateRequestSentTime))
                                 : 0.0;
    CFAbsoluteTime controlRemain = (controlPriorityWindow > 0.0 && self.lastControlEventTime > 0)
                                 ? (controlPriorityWindow - (now - self.lastControlEventTime))
                                 : 0.0;
    deferSeconds = MAX(cadenceRemain, controlRemain);

    if (deferSeconds > 0.004) {
        if (!self.deferredUpdateScheduled) {
            self.deferredUpdateScheduled = YES;
            shouldScheduleDefer = YES;
        }
        os_unfair_lock_unlock(&_adaptiveLock);
        if (shouldScheduleDefer) {
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(deferSeconds * NSEC_PER_SEC)),
                           dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) { return; }
                os_unfair_lock_lock(&strongSelf->_adaptiveLock);
                strongSelf.deferredUpdateScheduled = NO;
                os_unfair_lock_unlock(&strongSelf->_adaptiveLock);
                [strongSelf sendSmartFramebufferUpdateRequest];
            });
        }
        return;
    }

    self.framebufferUpdateInFlight = YES;
    self.lastUpdateRequestSentTime = now;
    self.deferredUpdateScheduled = NO;
    os_unfair_lock_unlock(&_adaptiveLock);

    // 使用增量更新标志（首次为全量，后续为增量）
    BOOL incremental = self.incrementalUpdatesEnabled;

    BOOL sent = NO;
    [self.rfbWriteLock lock];
    if (self.connected && self.rfbClient && self.rfbClient->sock != RFB_INVALID_SOCKET) {
        sent = SendFramebufferUpdateRequest(self.rfbClient, 0, 0, self.rfbClient->width, self.rfbClient->height, incremental);
    }
    [self.rfbWriteLock unlock];
    if (!sent) {
        os_unfair_lock_lock(&_adaptiveLock);
        self.framebufferUpdateInFlight = NO;
        os_unfair_lock_unlock(&_adaptiveLock);
        NSLog(@"❌ [ScrcpyVNCClient] Failed to send framebuffer update request");
        return;
    }
    
    // 首次发送后启用增量更新
    if (!incremental) {
        self.incrementalUpdatesEnabled = YES;
        NSLog(@"🔄 [ScrcpyVNCClient] Sent full framebuffer update request, enabling incremental updates");
    } else {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if ((now - sLastIncrementalUpdateLogTime) >= kVNCLogThrottleInterval) {
            if (sSuppressedIncrementalUpdateLogs > 0) {
                NSLog(@"🔄 [ScrcpyVNCClient] Sent incremental framebuffer update request (suppressed %lu repeats)", (unsigned long)sSuppressedIncrementalUpdateLogs);
                sSuppressedIncrementalUpdateLogs = 0;
            } else {
                NSLog(@"🔄 [ScrcpyVNCClient] Sent incremental framebuffer update request");
            }
            sLastIncrementalUpdateLogTime = now;
        } else {
            sSuppressedIncrementalUpdateLogs++;
        }
    }
}

- (void)handleEndOfContinuousUpdates {
    if (!self.connected || !self.rfbClient) {
        NSLog(@"❌ [ScrcpyVNCClient] Cannot handle EndOfContinuousUpdates: VNC not connected");
        return;
    }
    
    // 检查是否是首次收到该消息
    BOOL isFirstTime = !self.areContinuousUpdatesSupported;
    
    // 标记服务器支持连续更新
    self.areContinuousUpdatesSupported = YES;
    
    if (isFirstTime) {
        // 首次收到 - 启用连续更新模式
        self.areContinuousUpdatesEnabled = YES;
        NSLog(@"✅ [ScrcpyVNCClient] Server supports continuous updates - enabling continuous mode");
        
        // 发送启用连续更新的消息
        [self sendEnableContinuousUpdates:YES 
                                        x:0 
                                        y:0 
                                    width:self.rfbClient->width 
                                   height:self.rfbClient->height];
    } else {
        // 非首次收到 - 禁用连续更新，回退到传统模式
        self.areContinuousUpdatesEnabled = NO;
        NSLog(@"⚠️ [ScrcpyVNCClient] Continuous updates disabled by server - falling back to traditional mode");
        
        // 立即发送传统的帧缓冲更新请求以确保连续性
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            [self sendSmartFramebufferUpdateRequest];
        });
    }
}

// MARK: - VNC Quick Actions

- (void)executeVNCActions:(NSArray<NSNumber *> *)vncActions completion:(void(^)(BOOL success, NSString *error))completion {
    if (!self.connected || !self.rfbClient) {
        if (completion) completion(NO, @"VNC not connected");
        return;
    }

    // Swift 侧映射：0 = InputKeys, 1 = SyncClipboard
    for (NSNumber *actionNum in vncActions) {
        NSInteger action = actionNum.integerValue;
        switch (action) {
            case 0: { // InputKeys
                // 键动作通过 SessionConnectionManager 直接以通知方式发送到本类
                // 这里无需处理，留作兼容占位以避免崩溃
                NSLog(@"🧩 [ScrcpyVNCClient] executeVNCActions: InputKeys placeholder (handled via notifications)");
                break;
            }
            case 1: { // SyncClipboard -> 智能一键粘贴（ASCII走剪贴板+Ctrl+V，中文/Unicode走原生Unicode键值无乱码输入）
                NSString *rawClip = [UIPasteboard generalPasteboard].string;
                if (rawClip.length == 0) {
                    NSLog(@"📋 [ScrcpyVNCClient] Local clipboard empty, notifying UI");
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClipboardSynced
                                                                            object:nil
                                                                          userInfo:@{ kKeyIsEmpty: @YES }];
                    });
                    break;
                }

                // LibVNCServer 0.9.15+ Extended Clipboard (UTF-8)：
                //  1. 优先尝试 SendClientCutTextUTF8 直接无损同步中英文/Emoji 剪贴板并发送 Ctrl+V 瞬时粘贴；
                //  2. 若旧服务端不支持 Extended Clipboard：
                //     - 纯 Latin-1 / ASCII：回退标准 SendClientCutText + Ctrl+V；
                //     - 含中文 / Unicode：回退 X11 Unicode KeySym 逐字输入，绝不向旧服务端写入 "???" 乱码。
                NSString *normalized = [[rawClip stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                                        stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
                NSString *clampedText = (normalized.length > 32768) ? [normalized substringToIndex:32768] : [normalized copy];
                NSData *utf8Data = [clampedText dataUsingEncoding:NSUTF8StringEncoding];
                if (utf8Data.length == 0) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClipboardSynced
                                                                            object:nil
                                                                          userInfo:@{ kKeyIsEmpty: @YES }];
                    });
                    break;
                }

                BOOL isPureLatin1 = [clampedText canBeConvertedToEncoding:NSISOLatin1StringEncoding];
                NSData *latin1Data = isPureLatin1 ? [clampedText dataUsingEncoding:NSISOLatin1StringEncoding] : nil;

                __weak typeof(self) weakSelf = self;
                dispatch_async(self.vncSendQueue, ^{
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf || !strongSelf.connected || !strongSelf.rfbClient) {
                        if (completion) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                completion(NO, @"VNC not connected");
                            });
                        }
                        return;
                    }

                    [strongSelf markControlActivity];
                    VNCRuntimeNoteLocalClipboardSent(clampedText);

                    // 1. 优先通过 Extended Clipboard (UTF-8) 推送剪贴板（支持 RealVNC/TigerVNC/TightVNC 完整中文）
                    BOOL sentViaClipboard = NO;
                    [strongSelf.rfbWriteLock lock];
                    if (strongSelf.connected && strongSelf.rfbClient) {
                        sentViaClipboard = SendClientCutTextUTF8(strongSelf.rfbClient, (char *)utf8Data.bytes, (int)utf8Data.length);
                        if (!sentViaClipboard && latin1Data.length > 0) {
                            sentViaClipboard = SendClientCutText(strongSelf.rfbClient, (char *)latin1Data.bytes, (int)latin1Data.length);
                        }
                    }
                    [strongSelf.rfbWriteLock unlock];

                    if (sentViaClipboard) {
                        if (strongSelf.connected && !strongSelf.forceStop) {
                            // 等待 60ms 让远端主机完成剪贴板写入，随后自动发送 Ctrl+V 粘贴到当前光标处
                            usleep(60000);
                            [strongSelf.rfbWriteLock lock];
                            if (strongSelf.connected && strongSelf.rfbClient) {
                                SendKeyEvent(strongSelf.rfbClient, XK_Control_L, TRUE);
                            }
                            [strongSelf.rfbWriteLock unlock];
                            usleep(20000);
                            [strongSelf.rfbWriteLock lock];
                            if (strongSelf.connected && strongSelf.rfbClient) {
                                SendKeyEvent(strongSelf.rfbClient, XK_v, TRUE);
                            }
                            [strongSelf.rfbWriteLock unlock];
                            usleep(40000);
                            [strongSelf.rfbWriteLock lock];
                            if (strongSelf.connected && strongSelf.rfbClient) {
                                SendKeyEvent(strongSelf.rfbClient, XK_v, FALSE);
                            }
                            [strongSelf.rfbWriteLock unlock];
                            usleep(15000);
                            [strongSelf.rfbWriteLock lock];
                            if (strongSelf.connected && strongSelf.rfbClient) {
                                SendKeyEvent(strongSelf.rfbClient, XK_Control_L, FALSE);
                            }
                            [strongSelf.rfbWriteLock unlock];
                        }

                        dispatch_async(dispatch_get_main_queue(), ^{
                            NSLog(@"📋 [ScrcpyVNCClient] Synced clipboard (UTF-8/Latin-1) & sent Ctrl+V (%lu bytes)", (unsigned long)utf8Data.length);
                            [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClipboardSynced
                                                                                object:nil
                                                                              userInfo:@{ kKeyIsEmpty: @NO, @"message": @"已同步并粘贴剪贴板" }];
                            if (completion) completion(YES, nil);
                        });
                        return;
                    }

                    // 2. 旧服务端不支持 Extended Clipboard 且包含中文/Unicode：回退 X11 Unicode KeySym 直接输入
                    NSString *safeText = (clampedText.length > 4096) ? [clampedText substringToIndex:4096] : clampedText;
                    BOOL typed = [strongSelf typeUnicodeStringOnSendQueue:safeText];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (typed) {
                            NSLog(@"📋 [ScrcpyVNCClient] Typed Unicode/Chinese clipboard directly (%lu chars)", (unsigned long)safeText.length);
                            [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClipboardSynced
                                                                                object:nil
                                                                              userInfo:@{ kKeyIsEmpty: @NO, @"message": @"已直接输入中文文本" }];
                            if (completion) completion(YES, nil);
                        } else {
                            if (completion) completion(NO, @"Failed to sync clipboard to VNC server");
                        }
                    });
                });
                return;
            }
            default:
                NSLog(@"⚠️ [ScrcpyVNCClient] Unknown VNC action: %ld", (long)action);
                break;
        }
    }

    if (completion) completion(YES, nil);
}

@end
