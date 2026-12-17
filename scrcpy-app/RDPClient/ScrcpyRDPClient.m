//
//  ScrcpyRDPClient.m
//  RDPClient
//
//  Native iOS Windows RDP client built on FreeRDP 3.x + SDL3 Metal.
//  Supports LAN & Tailscale TCP forwarding, RDPGFX/H.264, CLIPRDR UTF-16LE
//  clipboard, RDPSND audio, DISP dynamic resizing, Trackpad & Direct-Touch modes.
//

#import "ScrcpyRDPClient.h"
#import "ScrcpyRDPRuntime.h"
#import "ScrcpyConstants.h"
#import <os/lock.h>
#import <math.h>
#import <unistd.h>

// Shared user preference getters from VNC runtime
extern float VNCRuntimeGetMouseSensitivity(void);
extern float VNCRuntimeGetScrollSpeed(void);

// MS-RDPBCGR Mouse Event Flags
static const uint16_t kRDPPtrFlagsMove          = 0x0800;
static const uint16_t kRDPPtrFlagsDown          = 0x8000;
static const uint16_t kRDPPtrFlagsButton1       = 0x1000;
static const uint16_t kRDPPtrFlagsButton2       = 0x2000;
static const uint16_t kRDPPtrFlagsWheel         = 0x0200;
static const uint16_t kRDPPtrFlagsWheelNegative = 0x0100;
static const uint16_t kRDPPtrFlagsWheelMask     = 0x01FF;

// RDP Scancode Extended flag (FreeRDP 3 freerdp_input_send_keyboard_event_ex convention)
static const uint32_t kRDPScancodeExtended      = 0x0100;

@interface ScrcpyRDPClient ()

@property (nonatomic, assign) BOOL forceStop;
@property (nonatomic, assign) BOOL messageLoopRunning;
@property (nonatomic, assign) BOOL sdlEventLoopRunning;
@property (nonatomic, strong, nullable) dispatch_semaphore_t messageLoopDoneSemaphore;
@property (nonatomic, strong, nullable) NSThread *rdpWorkerThread;
@property (nonatomic, strong, nullable) dispatch_queue_t rdpSendQueue;

// Dynamic resolution preferences
@property (nonatomic, assign) BOOL autoFitResolution;
@property (nonatomic, assign) int targetScaleFactor;
@property (nonatomic, strong, nullable) dispatch_block_t pendingResizeWorkItem;

// Toolbar modifier state (sticky / one-shot)
@property (nonatomic, assign) BOOL modLockCtrl;
@property (nonatomic, assign) BOOL modLockAlt;
@property (nonatomic, assign) BOOL modLockShift;
@property (nonatomic, assign) BOOL modLockSuper;
@property (nonatomic, assign) BOOL modCandCtrl;
@property (nonatomic, assign) BOOL modCandAlt;
@property (nonatomic, assign) BOOL modCandShift;
@property (nonatomic, assign) BOOL modCandSuper;
@property (nonatomic, assign) BOOL nextKeyAlreadyCombined;
@property (nonatomic, assign) CGFloat dragAccumX;
@property (nonatomic, assign) CGFloat dragAccumY;

@end

@implementation ScrcpyRDPClient {
    os_unfair_lock _sessionLock;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _sessionLock = OS_UNFAIR_LOCK_INIT;
        _connected = NO;
        _forceStop = NO;
        _currentZoomScale = 1.0;
        _targetScaleFactor = 150;
        _sdlDelegate = [[SDLUIKitDelegate alloc] init];
        _rdpSendQueue = dispatch_queue_create("com.scrcpy.rdp.send", DISPATCH_QUEUE_SERIAL);
        [self registerNotifications];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self disconnect];
}

- (UIWindowScene *)currentScene {
    return GetCurrentWindowScene();
}

#pragma mark - Notifications

- (void)registerNotifications {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(handleZoomNotification:) name:@"ScrcpyVNCZoomNotification" object:nil];
    [nc addObserver:self selector:@selector(handleDragState:) name:kNotificationVNCDrag object:nil];
    [nc addObserver:self selector:@selector(handleDragOffset:) name:kNotificationVNCDragOffset object:nil];
    [nc addObserver:self selector:@selector(handleMouseEvent:) name:kNotificationVNCMouseEvent object:nil];
    [nc addObserver:self selector:@selector(handleScrollEvent:) name:kNotificationVNCScrollEvent object:nil];
    [nc addObserver:self selector:@selector(handleKeyboardEvent:) name:kNotificationVNCKeyboardEvent object:nil];
    [nc addObserver:self selector:@selector(handleSyncClipboardRequest:) name:kNotificationVNCSyncClipboardRequest object:nil];
    [nc addObserver:self selector:@selector(handleModifierStateUpdated:) name:kNotificationVNCModifierStateUpdated object:nil];
    [nc addObserver:self selector:@selector(handleNextKeyAlreadyCombined:) name:kNotificationVNCNextKeyAlreadyCombined object:nil];
    [nc addObserver:self selector:@selector(handleViewportChanged:) name:kNotificationRDPViewportChanged object:nil];
    [nc addObserver:self selector:@selector(handleDisconnectRequest:) name:@"ScrcpyRequestDisconnectNotification" object:nil];
}

- (void)handleDisconnectRequest:(NSNotification *)notification {
    (void)notification;
    if (self.connected || self.rdpSessionHandle != NULL) {
        [self disconnect];
    }
}

- (void)handleViewportChanged:(NSNotification *)notification {
    if (!self.connected || !self.rdpSessionHandle) return;

    // Always re-render immediately for new screen bounds
    RDPRuntimeForceRender(self);

    if (!self.autoFitResolution) return;

    CGSize reportedSize = CGSizeZero;
    NSValue *sizeVal = notification.userInfo[kKeyViewSize];
    if (sizeVal) {
        reportedSize = [sizeVal CGSizeValue];
    }
    NSLog(@"📐 [ScrcpyRDPClient] Viewport notification %.1fx%.1f pt, Auto Fit enabled; DISP ready=%d",
          reportedSize.width, reportedSize.height,
          RDPRuntimeIsDisplayControlReady(self.rdpSessionHandle));

    // Debounce 250ms before sending DISP MonitorLayout resize on rotation
    if (self.pendingResizeWorkItem) {
        dispatch_block_cancel(self.pendingResizeWorkItem);
        self.pendingResizeWorkItem = nil;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_block_t work = dispatch_block_create(0, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.connected || !strongSelf.rdpSessionHandle) return;
        CGSize targetSize = (reportedSize.width >= 100.0 && reportedSize.height >= 100.0)
            ? [strongSelf computeAutoFitResolutionForScreenSize:reportedSize]
            : [strongSelf computeAutoFitResolutionForCurrentScreen];
        int w = (int)targetSize.width;
        int h = (int)targetSize.height;
        NSLog(@"🖥️ [ScrcpyRDPClient] Viewport rotated -> requesting autoFit %dx%d (current remote %dx%d)",
              w, h, strongSelf.remoteDesktopWidth, strongSelf.remoteDesktopHeight);
        if (abs(w - strongSelf.remoteDesktopWidth) < 16 && abs(h - strongSelf.remoteDesktopHeight) < 16) {
            return;
        }
        int scale = strongSelf.targetScaleFactor;
        dispatch_async(strongSelf.rdpSendQueue, ^{
            if (strongSelf.connected && strongSelf.rdpSessionHandle) {
                BOOL readyBeforeRequest = RDPRuntimeIsDisplayControlReady(strongSelf.rdpSessionHandle);
                BOOL sent = RDPRuntimeRequestDynamicResize(strongSelf.rdpSessionHandle, w, h, scale);
                NSString *result = sent ? @"sent" : (readyBeforeRequest ? @"send-failed" : @"queued-until-DISP-ready");
                NSLog(@"📐 [ScrcpyRDPClient] DISP resize request %dx%d scale=%d%%: %@ (ready before request=%d)",
                      w, h, scale, result, readyBeforeRequest);
            }
        });
    });
    self.pendingResizeWorkItem = work;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), work);
}

#pragma mark - Resolution Calculation

- (CGSize)computeAutoFitResolutionForScreenSize:(CGSize)screenPts {
    __block CGFloat nativeScale = 2.0;
    dispatch_block_t readScale = ^{
        nativeScale = UIScreen.mainScreen.nativeScale;
    };
    if ([NSThread isMainThread]) {
        readScale();
    } else {
        dispatch_sync(dispatch_get_main_queue(), readScale);
    }

    // Balanced retina multiplier capped at 1920px: crisp text at 150% DPI while cutting
    // FreeRDP CPU H.264/BGRA software decode & GPU texture upload load by ~32%-44%.
    CGFloat renderMultiplier = MIN(1.65, MAX(1.35, nativeScale * 0.6));
    int w = (int)lround(screenPts.width * renderMultiplier);
    int h = (int)lround(screenPts.height * renderMultiplier);
    if (w > 1920 || h > 1920) {
        CGFloat down = 1920.0 / (CGFloat)MAX(w, h);
        w = (int)lround(w * down);
        h = (int)lround(h * down);
    }
    w = MAX(640, (w & ~1));
    h = MAX(480, (h & ~1));
    return CGSizeMake(w, h);
}

- (CGSize)computeAutoFitResolutionForCurrentScreen {
    __block CGSize screenPts = CGSizeMake(844, 390);
    dispatch_block_t readScreen = ^{
        UIWindowScene *scene = self.currentScene;
        UIWindow *sdlWin = self.sdlDelegate.window;
        if (sdlWin && sdlWin.bounds.size.width >= 100.0 && sdlWin.bounds.size.height >= 100.0) {
            screenPts = sdlWin.bounds.size;
        } else if (scene && scene.coordinateSpace.bounds.size.width >= 100.0 && scene.coordinateSpace.bounds.size.height >= 100.0) {
            screenPts = scene.coordinateSpace.bounds.size;
        } else {
            screenPts = UIScreen.mainScreen.bounds.size;
        }

        // Cross-check against scene interfaceOrientation in case UIScreen bounds lag behind geometry update
        if (scene) {
            UIInterfaceOrientation orient = scene.interfaceOrientation;
            BOOL isLandscape = UIInterfaceOrientationIsLandscape(orient);
            BOOL isPortrait = UIInterfaceOrientationIsPortrait(orient);
            if (isLandscape && screenPts.width < screenPts.height) {
                screenPts = CGSizeMake(screenPts.height, screenPts.width);
            } else if (isPortrait && screenPts.width > screenPts.height) {
                screenPts = CGSizeMake(screenPts.height, screenPts.width);
            }
        }
    };
    if ([NSThread isMainThread]) {
        readScreen();
    } else {
        dispatch_sync(dispatch_get_main_queue(), readScreen);
    }

    return [self computeAutoFitResolutionForScreenSize:screenPts];
}

#pragma mark - ScrcpyClientProtocol: Start & Disconnect

- (void)startWithArguments:(NSDictionary *)arguments completion:(void (^)(enum ScrcpyStatus, NSString *))completion {
    NSLog(@"🪟 [ScrcpyRDPClient] Starting RDP session...");

    if (self.connected || self.rdpSessionHandle != NULL) {
        [self disconnect];
    }

    self.sessionArguments = arguments;
    self.sessionCompletion = completion;
    self.forceStop = NO;
    self.connected = NO;
    self.currentZoomScale = 1.0;
    self.hasSmoothOrigin = NO;
    self.hasAppliedInitialDisplayMode = NO;
    self.isLeftButtonHeld = NO;
    self.scrollAccumulatorY = 0;
    self.lastScrollOffset = CGPointZero;
    RDPRuntimeResetStatsAndState();

    NSString *host = arguments[@"hostReal"] ?: arguments[@"host"] ?: @"";
    if ([host.lowercaseString hasPrefix:@"rdp://"]) {
        host = [host substringFromIndex:6];
    }
    NSString *portStr = arguments[@"port"] ?: @"3389";
    int port = [portStr intValue] > 0 ? [portStr intValue] : 3389;
    NSString *originalHost = arguments[@"tailscaleRemoteHost"] ?: arguments[@"originalHost"] ?: host;
    BOOL useTailscale = [arguments[@"isUsingTailscale"] boolValue] || [arguments[@"useTailscale"] boolValue];

    NSDictionary *rdpOpts = arguments[@"rdpOptions"] ?: @{};
    NSString *username = rdpOpts[@"username"] ?: @"";
    NSString *password = rdpOpts[@"password"] ?: @"";
    NSString *domain = rdpOpts[@"domain"] ?: @"";
    NSString *resolutionMode = rdpOpts[@"resolutionMode"] ?: @"autoFit";
    int customWidth = [rdpOpts[@"customWidth"] intValue];
    int customHeight = [rdpOpts[@"customHeight"] intValue];
    int scaleFactor = [rdpOpts[@"scaleFactor"] intValue];
    if (scaleFactor < 100 || scaleFactor > 500) scaleFactor = 150;
    BOOL enableAudio = (rdpOpts[@"enableAudio"] != nil) ? [rdpOpts[@"enableAudio"] boolValue] : YES;
    BOOL enableH264 = (rdpOpts[@"enableH264"] != nil) ? [rdpOpts[@"enableH264"] boolValue] : YES;
    BOOL enableClipboardSync = (rdpOpts[@"enableClipboardSync"] != nil) ? [rdpOpts[@"enableClipboardSync"] boolValue] : YES;
    BOOL verifyCertificate = [rdpOpts[@"verifyCertificate"] boolValue];

    self.targetScaleFactor = scaleFactor;
    self.autoFitResolution = [resolutionMode isEqualToString:@"autoFit"];

    int desktopW = 1920, desktopH = 1080;
    if ([resolutionMode isEqualToString:@"autoFit"]) {
        CGSize autoSize = [self computeAutoFitResolutionForCurrentScreen];
        desktopW = (int)autoSize.width;
        desktopH = (int)autoSize.height;
    } else if ([resolutionMode isEqualToString:@"hd720"]) {
        desktopW = 1280; desktopH = 720;
    } else if ([resolutionMode isEqualToString:@"fhd1080"]) {
        desktopW = 1920; desktopH = 1080;
    } else if ([resolutionMode isEqualToString:@"qhd1440"]) {
        desktopW = 2560; desktopH = 1440;
    } else if ([resolutionMode isEqualToString:@"custom"]) {
        desktopW = MAX(640, MIN(4096, customWidth > 0 ? customWidth : 1920));
        desktopH = MAX(480, MIN(4096, customHeight > 0 ? customHeight : 1080));
    }

    if (host.length == 0) {
        self.scrcpyStatus = ScrcpyStatusConnectingFailed;
        ScrcpyUpdateStatus(ScrcpyStatusConnectingFailed, "RDP host is empty");
        if (completion) completion(ScrcpyStatusConnectingFailed, @"RDP host is empty");
        return;
    }

    // Initialize SDLUIKitDelegate + SDL3 video subsystem on main thread (mirrors ScrcpyVNCClient)
    dispatch_block_t initSDL = ^{
        if (!self.sdlDelegate) {
            self.sdlDelegate = [[SDLUIKitDelegate alloc] init];
        }
        [self.sdlDelegate application:[UIApplication sharedApplication] didFinishLaunchingWithOptions:@{}];
        if (!SDL_WasInit(SDL_INIT_VIDEO)) {
            if (!SDL_Init(SDL_INIT_VIDEO)) {
                NSLog(@"❌ [ScrcpyRDPClient] SDL_Init(SDL_INIT_VIDEO) failed: %s", SDL_GetError());
            }
        }
        self.scrcpyStatus = ScrcpyStatusSDLInited;
        ScrcpyUpdateStatus(ScrcpyStatusSDLInited, "SDL initialized successfully");
    };
    if ([NSThread isMainThread]) {
        initSDL();
    } else {
        dispatch_sync(dispatch_get_main_queue(), initSDL);
    }

    self.scrcpyStatus = ScrcpyStatusConnecting;
    ScrcpyUpdateStatus(ScrcpyStatusConnecting,
                       [[NSString stringWithFormat:@"Connecting RDP %@:%d", originalHost, port] UTF8String]);

    __weak typeof(self) weakSelf = self;
    self.messageLoopDoneSemaphore = dispatch_semaphore_create(0);
    self.messageLoopRunning = YES;

    NSThread *workerThread = [[NSThread alloc] initWithBlock:^{
        @autoreleasepool {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || strongSelf.forceStop) {
                if (strongSelf) {
                    strongSelf.messageLoopRunning = NO;
                    dispatch_semaphore_t sem = strongSelf.messageLoopDoneSemaphore;
                    if (sem) dispatch_semaphore_signal(sem);
                }
                return;
            }

            void *handle = RDPRuntimeCreateSession(strongSelf,
                                                   host,
                                                   port,
                                                   originalHost,
                                                   username,
                                                   password,
                                                   domain,
                                                   desktopW,
                                                   desktopH,
                                                   scaleFactor,
                                                   enableAudio,
                                                   enableH264,
                                                   enableClipboardSync,
                                                   verifyCertificate,
                                                   useTailscale);
            if (!handle) {
                strongSelf.messageLoopRunning = NO;
                dispatch_semaphore_t sem = strongSelf.messageLoopDoneSemaphore;
                if (sem) dispatch_semaphore_signal(sem);
                dispatch_async(dispatch_get_main_queue(), ^{
                    strongSelf.scrcpyStatus = ScrcpyStatusConnectingFailed;
                    NSString *msg = NSLocalizedString(@"Failed to initialize RDP client context", nil);
                    ScrcpyUpdateStatus(ScrcpyStatusConnectingFailed, msg.UTF8String);
                    if (completion) completion(ScrcpyStatusConnectingFailed, msg);
                });
                return;
            }

            // Publish handle under lock; if user already cancelled before CreateSession finished, abort cleanly.
            BOOL alreadyStopped = NO;
            os_unfair_lock_lock(&strongSelf->_sessionLock);
            if (strongSelf.forceStop) {
                alreadyStopped = YES;
            } else {
                strongSelf.rdpSessionHandle = handle;
            }
            os_unfair_lock_unlock(&strongSelf->_sessionLock);

            if (alreadyStopped) {
                RDPRuntimeDisconnectAndDestroy(handle);
                strongSelf.messageLoopRunning = NO;
                dispatch_semaphore_t sem = strongSelf.messageLoopDoneSemaphore;
                if (sem) dispatch_semaphore_signal(sem);
                return;
            }

            NSString *connectError = nil;
            BOOL ok = RDPRuntimeConnect(handle, &connectError);
            if (!ok || strongSelf.forceStop) {
                // Worker thread is the SOLE owner of RDPRuntimeDisconnectAndDestroy(handle).
                os_unfair_lock_lock(&strongSelf->_sessionLock);
                if (strongSelf.rdpSessionHandle == handle) {
                    strongSelf.rdpSessionHandle = NULL;
                }
                os_unfair_lock_unlock(&strongSelf->_sessionLock);

                dispatch_sync(strongSelf.rdpSendQueue, ^{});
                RDPRuntimeDisconnectAndDestroy(handle);

                strongSelf.messageLoopRunning = NO;
                dispatch_semaphore_t sem = strongSelf.messageLoopDoneSemaphore;
                if (sem) dispatch_semaphore_signal(sem);
                if (strongSelf.forceStop) {
                    return;
                }
                NSString *userMsg = connectError
                    ?: [NSString stringWithFormat:NSLocalizedString(@"Failed to connect to RDP server %@:%d", nil), originalHost, port];
                dispatch_async(dispatch_get_main_queue(), ^{
                    strongSelf.scrcpyStatus = ScrcpyStatusConnectingFailed;
                    ScrcpyUpdateStatus(ScrcpyStatusConnectingFailed, userMsg.UTF8String);
                    if (completion) completion(ScrcpyStatusConnectingFailed, userMsg);
                });
                return;
            }

            strongSelf.connected = YES;
            strongSelf.scrcpyStatus = ScrcpyStatusConnected;
            ScrcpyUpdateStatus(ScrcpyStatusConnected, "RDP connected successfully");

            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) {
                    completion(ScrcpyStatusConnected, @"RDP connected successfully");
                }
            });

            // Start SDL UI event loop via CFRunLoop source on main thread (mirrors ScrcpyVNCClient).
            // CRITICAL: Do NOT use dispatch_async(dispatch_get_main_queue(), ...) because a while-loop
            // inside a main-queue block starves dispatch_get_main_queue() and blocks Metal rendering!
            [strongSelf performSelectorOnMainThread:@selector(runSDLEventLoop) withObject:nil waitUntilDone:NO];

            // Run FreeRDP event poll loop & unified handle destruction on this same 2MB-stack worker thread
            [strongSelf runRDPMessageLoopWithHandle:handle];
        }
    }];
    workerThread.name = @"com.scrcpy.rdp.worker";
    workerThread.stackSize = 2 * 1024 * 1024;
    workerThread.qualityOfService = NSQualityOfServiceUserInteractive;
    self.rdpWorkerThread = workerThread;
    [workerThread start];
}

- (void)runRDPMessageLoopWithHandle:(void *)handle {
    @try {
        while (self.connected && !self.forceStop && handle != NULL) {
            int rc = RDPRuntimePollOnce(handle, 100);
            if (rc < 0) {
                if (!self.forceStop) {
                    NSString *reason = RDPRuntimeLocalizedLastError(handle) ?: @"RDP session ended";
                    NSLog(@"🔌 [ScrcpyRDPClient] RDP loop ended: %@", reason);
                    self.connected = NO;
                    self.scrcpyStatus = ScrcpyStatusDisconnected;
                    ScrcpyUpdateStatus(ScrcpyStatusDisconnected, reason.UTF8String);
                }
                break;
            }
        }
    } @finally {
        // Clear public handle and drain send queue BEFORE destroying FreeRDP bridge (single-owner lifetime).
        os_unfair_lock_lock(&_sessionLock);
        if (self.rdpSessionHandle == handle) {
            self.rdpSessionHandle = NULL;
        }
        os_unfair_lock_unlock(&_sessionLock);

        dispatch_sync(self.rdpSendQueue, ^{});
        if (handle) {
            RDPRuntimeDisconnectAndDestroy(handle);
        }

        self.messageLoopRunning = NO;
        dispatch_semaphore_t sem = self.messageLoopDoneSemaphore;
        if (sem) {
            dispatch_semaphore_signal(sem);
        }
        // Wake SDL event loop on main thread if the remote server closed the session
        if (!self.forceStop && self.sdlEventLoopRunning) {
            self.forceStop = YES;
            SDL_Event quitEvent;
            memset(&quitEvent, 0, sizeof(quitEvent));
            quitEvent.type = SDL_EVENT_QUIT;
            SDL_PushEvent(&quitEvent);
            CFRunLoopWakeUp(CFRunLoopGetMain());
        }
    }
}

- (void)runSDLEventLoop {
    if (self.sdlEventLoopRunning) return;
    self.sdlEventLoopRunning = YES;

    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, NO);
    SDL_FlushEvent(SDL_EVENT_QUIT);
    SDL_SetiOSEventPump(true);

    CFAbsoluteTime quitGuardUntil = CFAbsoluteTimeGetCurrent() + 0.8;
    SDL_Event e;

    // Keep ConnectionStatusView visible until the first real desktop frame renders from Windows;
    // reveal the dark-cleared SDL window after a 6s safety timeout if the remote desktop is completely static.
    void *initialHandle = self.rdpSessionHandle;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf && strongSelf.connected && !strongSelf.forceStop && strongSelf.rdpSessionHandle == initialHandle) {
            RDPRuntimeRevealWindowIfNeeded(initialHandle);
        }
    });

    while (self.connected && !self.forceStop) {
        if (!SDL_PollEvent(&e)) {
            // Event-driven idle sleep (50ms timeout, wakes in 0ms on any UIKit/GCD/render source)
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, YES);
            continue;
        }
        if (e.type == SDL_EVENT_QUIT) {
            if (CFAbsoluteTimeGetCurrent() < quitGuardUntil || !self.forceStop) {
                continue;
            }
            break;
        }
    }

    // Unified clean teardown AFTER SDL event loop exits (mirrors ScrcpyVNCClient)
    self.connected = NO;
    self.isLeftButtonHeld = NO;
    self.forceStop = YES;
    self.sdlEventLoopRunning = NO;

    os_unfair_lock_lock(&_sessionLock);
    void *handle = self.rdpSessionHandle;
    self.rdpSessionHandle = NULL;
    os_unfair_lock_unlock(&_sessionLock);
    if (handle) {
        RDPRuntimeRequestStop(handle);
    }

    // Pump main runloop while worker thread finishes RDPRuntimeDisconnectAndDestroy(handle)
    // so main-queue SDL teardown blocks never deadlock (never use dispatch_semaphore_wait on main thread!).
    CFAbsoluteTime waitDeadline = CFAbsoluteTimeGetCurrent() + 2.5;
    while (self.messageLoopRunning && CFAbsoluteTimeGetCurrent() < waitDeadline) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, YES);
    }
    self.messageLoopDoneSemaphore = nil;

    self.currentRenderer = NULL;
    self.currentTexture = NULL;
    RDPRuntimeResetStatsAndState();

    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "0");
    SDL_Quit();
    SDL_SetiOSEventPump(false);

    if (self.scrcpyStatus != ScrcpyStatusDisconnected) {
        self.scrcpyStatus = ScrcpyStatusDisconnected;
        ScrcpyUpdateStatus(ScrcpyStatusDisconnected, "RDP session ended");
    }

    NSLog(@"✅ [ScrcpyRDPClient] SDL main loop ended cleanly");
}

- (void)disconnect {
    os_unfair_lock_lock(&_sessionLock);
    BOOL alreadyDone = (self.forceStop && !self.connected && self.rdpSessionHandle == NULL && !self.sdlEventLoopRunning);
    if (alreadyDone) {
        os_unfair_lock_unlock(&_sessionLock);
        return;
    }
    NSLog(@"🔌 [ScrcpyRDPClient] Disconnecting RDP session...");
    self.forceStop = YES;
    self.connected = NO;
    void *handle = self.rdpSessionHandle;
    self.rdpSessionHandle = NULL;
    os_unfair_lock_unlock(&_sessionLock);

    [self.rdpWorkerThread cancel];
    self.rdpWorkerThread = nil;

    if (self.pendingResizeWorkItem) {
        dispatch_block_cancel(self.pendingResizeWorkItem);
        self.pendingResizeWorkItem = nil;
    }

    if (handle) {
        RDPRuntimeRequestStop(handle);
    }

    // If SDL event loop is active, simply wake it and let it perform unified teardown on exit
    if (self.sdlEventLoopRunning) {
        SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "0");
        SDL_Event quitEvent;
        memset(&quitEvent, 0, sizeof(quitEvent));
        quitEvent.type = SDL_EVENT_QUIT;
        SDL_PushEvent(&quitEvent);
        CFRunLoopWakeUp(CFRunLoopGetMain());
        return;
    }

    // Cancelled during connection before SDL loop started:
    // NEVER block main thread on a semaphore (worker thread's teardown dispatches to main queue!)
    // and NEVER destroy `handle` from main thread while worker thread is still unwinding freerdp_connect.
    // The worker thread retains strongSelf and owns RDPRuntimeDisconnectAndDestroy(handle).
    self.currentRenderer = NULL;
    self.currentTexture = NULL;
    RDPRuntimeResetStatsAndState();

    if (self.scrcpyStatus != ScrcpyStatusDisconnected) {
        self.scrcpyStatus = ScrcpyStatusDisconnected;
        ScrcpyUpdateStatus(ScrcpyStatusDisconnected, "RDP disconnected");
    }
}

#pragma mark - Pointer, Zoom, Drag & Scroll Input

- (void)clampAndSendPointerX:(int)x y:(int)y flags:(uint16_t)flags {
    if (!self.connected || !self.rdpSessionHandle) return;
    int maxW = MAX(1, self.remoteDesktopWidth);
    int maxH = MAX(1, self.remoteDesktopHeight);
    int cx = MAX(0, MIN(maxW - 1, x));
    int cy = MAX(0, MIN(maxH - 1, y));
    self.currentMouseX = cx;
    self.currentMouseY = cy;

    void *handle = self.rdpSessionHandle;
    dispatch_async(self.rdpSendQueue, ^{
        if (self.connected && self.rdpSessionHandle == handle) {
            RDPRuntimeSendMouseEvent(handle, flags, (uint16_t)cx, (uint16_t)cy);
        }
    });
}

- (void)syncPointerFromZoomToX:(int)x y:(int)y forceSend:(BOOL)forceSend {
    if (!self.connected || !self.rdpSessionHandle) return;
    int maxW = MAX(1, self.remoteDesktopWidth);
    int maxH = MAX(1, self.remoteDesktopHeight);
    self.currentMouseX = MAX(0, MIN(maxW - 1, x));
    self.currentMouseY = MAX(0, MIN(maxH - 1, y));
    if (forceSend) {
        [self clampAndSendPointerX:self.currentMouseX y:self.currentMouseY flags:kRDPPtrFlagsMove];
    }
}

- (void)handleZoomNotification:(NSNotification *)notification {
    if (!self.connected || !self.rdpSessionHandle) return;
    NSDictionary *info = notification.userInfo;
    if (!info) return;
    CGFloat scale = [info[@"scale"] floatValue];
    CGFloat cx = info[@"centerX"] ? [info[@"centerX"] floatValue] : 0.5;
    CGFloat cy = info[@"centerY"] ? [info[@"centerY"] floatValue] : 0.5;
    BOOL isFinal = [info[@"isFinished"] boolValue];
    if (scale <= 0.01) return;
    RDPRuntimeApplyZoomAndRender(self, scale, cx, cy, isFinal);
}

- (void)handleMouseEvent:(NSNotification *)notification {
    if (!self.connected || !self.rdpSessionHandle) return;
    NSDictionary *info = notification.userInfo;
    if (!info) return;

    NSString *eventType = info[kKeyType];
    if (![eventType isEqualToString:kMouseEventTypeClick]) return;

    BOOL isRightClick = [info[kKeyIsRightClick] boolValue];
    int targetX = self.currentMouseX;
    int targetY = self.currentMouseY;

    uint16_t buttonFlag = isRightClick ? kRDPPtrFlagsButton2 : kRDPPtrFlagsButton1;
    void *handle = self.rdpSessionHandle;
    dispatch_async(self.rdpSendQueue, ^{
        if (!self.connected || self.rdpSessionHandle != handle) return;
        RDPRuntimeSendMouseEvent(handle, kRDPPtrFlagsMove, (uint16_t)targetX, (uint16_t)targetY);
        RDPRuntimeSendMouseEvent(handle, (uint16_t)(kRDPPtrFlagsDown | buttonFlag), (uint16_t)targetX, (uint16_t)targetY);
        usleep(25000);
        RDPRuntimeSendMouseEvent(handle, buttonFlag, (uint16_t)targetX, (uint16_t)targetY);
    });
    RDPRuntimeForceRender(self);
}

- (void)handleDragState:(NSNotification *)notification {
    if (!self.connected || !self.rdpSessionHandle) return;
    NSDictionary *info = notification.userInfo;
    if (!info) return;

    NSString *state = info[kKeyState];

    if ([state isEqualToString:kDragStateBegan]) {
        self.dragStartMouseX = self.currentMouseX;
        self.dragStartMouseY = self.currentMouseY;
        self.dragAccumX = 0.0;
        self.dragAccumY = 0.0;

        BOOL holdLeft = [info[@"isLeftButtonHeld"] boolValue];
        self.isLeftButtonHeld = holdLeft;
        if (holdLeft) {
            [self clampAndSendPointerX:self.currentMouseX y:self.currentMouseY flags:kRDPPtrFlagsMove];
            [self clampAndSendPointerX:self.currentMouseX
                                     y:self.currentMouseY
                                 flags:(uint16_t)(kRDPPtrFlagsDown | kRDPPtrFlagsButton1)];
        }
    } else if ([state isEqualToString:kDragStateEnded] || [state isEqualToString:kDragStateCancelled]) {
        BOOL wasHolding = self.isLeftButtonHeld || [info[@"isLeftButtonHeld"] boolValue];
        self.isLeftButtonHeld = NO;
        if (wasHolding) {
            [self clampAndSendPointerX:self.currentMouseX y:self.currentMouseY flags:kRDPPtrFlagsButton1];
        } else {
            [self clampAndSendPointerX:self.currentMouseX y:self.currentMouseY flags:kRDPPtrFlagsMove];
        }
        RDPRuntimeForceRender(self);
    }
}

- (void)handleDragOffset:(NSNotification *)notification {
    if (!self.connected || !self.rdpSessionHandle) return;
    NSDictionary *info = notification.userInfo;
    if (!info) return;

    NSValue *normVal = info[kKeyNormalizedOffset];
    NSValue *viewSizeVal = info[kKeyViewSize];
    if (!normVal || !viewSizeVal) return;

    CGPoint normOffset = [normVal CGPointValue];
    CGSize viewSize = [viewSizeVal CGSizeValue];
    CGFloat zoomScale = info[kKeyZoomScale] ? [info[kKeyZoomScale] floatValue] : 1.0;

    int remoteW = MAX(1, self.remoteDesktopWidth);
    int remoteH = MAX(1, self.remoteDesktopHeight);
    CGFloat displayScale = MIN(viewSize.width / (CGFloat)remoteW, viewSize.height / (CGFloat)remoteH);
    if (displayScale <= 0.0001) displayScale = 1.0;
    CGFloat effectiveZoom = MAX(1.0, (self.currentZoomScale > 1.001) ? self.currentZoomScale : zoomScale);

    CGFloat sensitivity = (CGFloat)VNCRuntimeGetMouseSensitivity();
    CGFloat dx = ((normOffset.x * viewSize.width) / displayScale) * sensitivity / effectiveZoom;
    CGFloat dy = ((normOffset.y * viewSize.height) / displayScale) * sensitivity / effectiveZoom;

    BOOL isIncremental = [info[@"isIncremental"] boolValue];
    if (isIncremental) {
        self.dragAccumX += dx;
        self.dragAccumY += dy;
        int stepX = (int)trunc(self.dragAccumX);
        int stepY = (int)trunc(self.dragAccumY);
        if (stepX == 0 && stepY == 0) {
            return;
        }
        self.dragAccumX -= (CGFloat)stepX;
        self.dragAccumY -= (CGFloat)stepY;

        RDPRuntimeSetMouseMoved();
        int newX = MAX(0, MIN(remoteW - 1, self.currentMouseX + stepX));
        int newY = MAX(0, MIN(remoteH - 1, self.currentMouseY + stepY));
        [self clampAndSendPointerX:newX y:newY flags:kRDPPtrFlagsMove];
        RDPRuntimeForceRender(self);
        return;
    }

    int offX = (int)llround(dx);
    int offY = (int)llround(dy);
    if (offX != 0 || offY != 0) {
        RDPRuntimeSetMouseMoved();
    }

    int newX = self.dragStartMouseX + offX;
    int newY = self.dragStartMouseY + offY;
    [self clampAndSendPointerX:newX y:newY flags:kRDPPtrFlagsMove];
    RDPRuntimeForceRender(self);
}

- (void)handleScrollEvent:(NSNotification *)notification {
    if (!self.connected || !self.rdpSessionHandle) return;
    NSDictionary *info = notification.userInfo;
    if (!info) return;

    NSString *state = info[kKeyState];
    NSValue *offsetVal = info[kKeyOffset];
    if (!state || !offsetVal) return;

    CGPoint offset = [offsetVal CGPointValue];
    CGFloat zoomScale = info[kKeyZoomScale] ? [info[kKeyZoomScale] floatValue] : 1.0;
    BOOL isScrollStrip = [info[@"isScrollStrip"] boolValue];

    if ([state isEqualToString:kDragStateBegan]) {
        self.scrollAccumulatorY = 0.0;
        self.lastScrollOffset = CGPointZero;
        return;
    }
    if ([state isEqualToString:kDragStateCancelled]) {
        self.scrollAccumulatorY = 0.0;
        self.lastScrollOffset = CGPointZero;
        return;
    }

    static const CGFloat kScrollPointsPerNotch = 14.0;
    CGFloat deltaY = offset.y - self.lastScrollOffset.y;
    self.lastScrollOffset = offset;

    CGFloat effectiveDelta = isScrollStrip ? deltaY : (deltaY / sqrt(MAX(1.0, zoomScale)));
    CGFloat speedMul = (CGFloat)VNCRuntimeGetScrollSpeed();
    self.scrollAccumulatorY += effectiveDelta * speedMul;

    if (fabs(self.scrollAccumulatorY) >= kScrollPointsPerNotch) {
        BOOL scrollUp = (self.scrollAccumulatorY > 0);
        int steps = MIN(8, (int)(fabs(self.scrollAccumulatorY) / kScrollPointsPerNotch));
        self.scrollAccumulatorY -= (scrollUp ? 1.0 : -1.0) * steps * kScrollPointsPerNotch;

        // MS-RDPBCGR vertical wheel: +120 (0x0078) = scroll up, -120 (0x0188 = NEGATIVE | 0x88) = scroll down
        uint16_t wheelFlags = scrollUp
            ? (uint16_t)(kRDPPtrFlagsWheel | (120 & kRDPPtrFlagsWheelMask))
            : (uint16_t)(kRDPPtrFlagsWheel | kRDPPtrFlagsWheelNegative | ((-120) & kRDPPtrFlagsWheelMask));

        int mx = MAX(0, MIN(MAX(1, self.remoteDesktopWidth) - 1, self.currentMouseX));
        int my = MAX(0, MIN(MAX(1, self.remoteDesktopHeight) - 1, self.currentMouseY));
        void *handle = self.rdpSessionHandle;

        dispatch_async(self.rdpSendQueue, ^{
            for (int i = 0; i < steps; i++) {
                if (!self.connected || self.rdpSessionHandle != handle) break;
                RDPRuntimeSendMouseEvent(handle, wheelFlags, (uint16_t)mx, (uint16_t)my);
            }
        });
    }

    if ([state isEqualToString:kDragStateEnded]) {
        self.scrollAccumulatorY = 0.0;
        self.lastScrollOffset = CGPointZero;
    }
}

#pragma mark - Keyboard (Scancode + Native UTF-16 Unicode)

- (void)handleModifierStateUpdated:(NSNotification *)notification {
    NSDictionary *info = notification.userInfo;
    if (!info) return;
    self.modLockCtrl = [info[@"lockCtrl"] boolValue];
    self.modLockAlt = [info[@"lockAlt"] boolValue];
    self.modLockShift = [info[@"lockShift"] boolValue];
    self.modLockSuper = [(info[@"lockMeta"] ?: info[@"lockSuper"]) boolValue];
    self.modCandCtrl = [info[@"candCtrl"] boolValue];
    self.modCandAlt = [info[@"candAlt"] boolValue];
    self.modCandShift = [info[@"candShift"] boolValue];
    self.modCandSuper = [(info[@"candMeta"] ?: info[@"candSuper"]) boolValue];
}

- (void)handleNextKeyAlreadyCombined:(NSNotification *)notification {
    (void)notification;
    self.nextKeyAlreadyCombined = YES;
}

/// Maps X11 KeySym / toolbar keyCode to Windows AT Set-1 RDP scancode (with 0x0100 extended bit)
- (uint32_t)rdpScancodeForKeySym:(int)ks {
    switch (ks) {
        // Modifiers
        case 0xFFE3: return 0x1D;                          // XK_Control_L
        case 0xFFE4: return 0x1D | kRDPScancodeExtended;   // XK_Control_R
        case 0xFFE1: return 0x2A;                          // XK_Shift_L
        case 0xFFE2: return 0x36;                          // XK_Shift_R
        case 0xFFE9: return 0x38;                          // XK_Alt_L
        case 0xFFEA: return 0x38 | kRDPScancodeExtended;   // XK_Alt_R
        case 0xFFEB: return 0x5B | kRDPScancodeExtended;   // XK_Super_L (Left Win)
        case 0xFFEC: return 0x5C | kRDPScancodeExtended;   // XK_Super_R (Right Win)

        // Control & Navigation
        case 0xFF1B: return 0x01;                          // XK_Escape
        case 0xFF08: return 0x0E;                          // XK_BackSpace
        case 0xFF09: return 0x0F;                          // XK_Tab
        case 0xFF0D: return 0x1C;                          // XK_Return
        case 0xFFE5: return 0x3A;                          // XK_Caps_Lock
        case 0xFF52: return 0x48 | kRDPScancodeExtended;   // XK_Up
        case 0xFF54: return 0x50 | kRDPScancodeExtended;   // XK_Down
        case 0xFF51: return 0x4B | kRDPScancodeExtended;   // XK_Left
        case 0xFF53: return 0x4D | kRDPScancodeExtended;   // XK_Right
        case 0xFF50: return 0x47 | kRDPScancodeExtended;   // XK_Home
        case 0xFF57: return 0x4F | kRDPScancodeExtended;   // XK_End
        case 0xFF55: return 0x49 | kRDPScancodeExtended;   // XK_Page_Up
        case 0xFF56: return 0x51 | kRDPScancodeExtended;   // XK_Page_Down
        case 0xFF63: return 0x52 | kRDPScancodeExtended;   // XK_Insert
        case 0xFFFF: return 0x53 | kRDPScancodeExtended;   // XK_Delete

        // Function keys F1-F12
        case 0xFFBE: return 0x3B; // F1
        case 0xFFBF: return 0x3C; // F2
        case 0xFFC0: return 0x3D; // F3
        case 0xFFC1: return 0x3E; // F4
        case 0xFFC2: return 0x3F; // F5
        case 0xFFC3: return 0x40; // F6
        case 0xFFC4: return 0x41; // F7
        case 0xFFC5: return 0x42; // F8
        case 0xFFC6: return 0x43; // F9
        case 0xFFC7: return 0x44; // F10
        case 0xFFC8: return 0x57; // F11
        case 0xFFC9: return 0x58; // F12

        // Digits & Space & Punctuation
        case ' ': return 0x39;
        case '1': case '!': return 0x02;
        case '2': case '@': return 0x03;
        case '3': case '#': return 0x04;
        case '4': case '$': return 0x05;
        case '5': case '%': return 0x06;
        case '6': case '^': return 0x07;
        case '7': case '&': return 0x08;
        case '8': case '*': return 0x09;
        case '9': case '(': return 0x0A;
        case '0': case ')': return 0x0B;
        case '-': case '_': return 0x0C;
        case '=': case '+': return 0x0D;
        case '[': case '{': return 0x1A;
        case ']': case '}': return 0x1B;
        case ';': case ':': return 0x27;
        case '\'': case '"': return 0x28;
        case '`': case '~': return 0x29;
        case '\\': case '|': return 0x2B;
        case ',': case '<': return 0x33;
        case '.': case '>': return 0x34;
        case '/': case '?': return 0x35;

        // Letters A-Z
        case 'a': case 'A': return 0x1E;
        case 'b': case 'B': return 0x30;
        case 'c': case 'C': return 0x2E;
        case 'd': case 'D': return 0x20;
        case 'e': case 'E': return 0x12;
        case 'f': case 'F': return 0x21;
        case 'g': case 'G': return 0x22;
        case 'h': case 'H': return 0x23;
        case 'i': case 'I': return 0x17;
        case 'j': case 'J': return 0x24;
        case 'k': case 'K': return 0x25;
        case 'l': case 'L': return 0x26;
        case 'm': case 'M': return 0x32;
        case 'n': case 'N': return 0x31;
        case 'o': case 'O': return 0x18;
        case 'p': case 'P': return 0x19;
        case 'q': case 'Q': return 0x10;
        case 'r': case 'R': return 0x13;
        case 's': case 'S': return 0x1F;
        case 't': case 'T': return 0x14;
        case 'u': case 'U': return 0x16;
        case 'v': case 'V': return 0x2F;
        case 'w': case 'W': return 0x11;
        case 'x': case 'X': return 0x2D;
        case 'y': case 'Y': return 0x15;
        case 'z': case 'Z': return 0x2C;
        default: return 0;
    }
}

- (BOOL)isModifierKeySym:(int)ks {
    return (ks == 0xFFE3 || ks == 0xFFE4 || ks == 0xFFE1 || ks == 0xFFE2 ||
            ks == 0xFFE9 || ks == 0xFFEA || ks == 0xFFEB || ks == 0xFFEC);
}

- (void)handleKeyboardEvent:(NSNotification *)notification {
    if (!self.connected || !self.rdpSessionHandle) return;
    NSDictionary *info = notification.userInfo;
    if (!info) return;

    NSString *eventType = info[kKeyType];
    if ([eventType isEqualToString:kKeyboardEventTypeKeyDown] || [eventType isEqualToString:kKeyboardEventTypeKeyUp]) {
        BOOL isDown = [eventType isEqualToString:kKeyboardEventTypeKeyDown];
        int keyCode = [info[kKeyKeyCode] intValue];
        uint32_t scancode = [self rdpScancodeForKeySym:keyCode];
        if (scancode == 0) return;

        BOOL alreadyCombined = self.nextKeyAlreadyCombined;
        if (!isDown) {
            self.nextKeyAlreadyCombined = NO;
        }

        BOOL wrapModifiers = isDown && !alreadyCombined && ![self isModifierKeySym:keyCode] &&
                             (self.modLockCtrl || self.modCandCtrl || self.modLockAlt || self.modCandAlt ||
                              self.modLockShift || self.modCandShift || self.modLockSuper || self.modCandSuper);
        BOOL useCtrl = self.modLockCtrl || self.modCandCtrl;
        BOOL useAlt = self.modLockAlt || self.modCandAlt;
        BOOL useShift = self.modLockShift || self.modCandShift;
        BOOL useSuper = self.modLockSuper || self.modCandSuper;
        BOOL clearCand = isDown && ![self isModifierKeySym:keyCode] &&
                         (self.modCandCtrl || self.modCandAlt || self.modCandShift || self.modCandSuper);

        void *handle = self.rdpSessionHandle;
        dispatch_async(self.rdpSendQueue, ^{
            if (!self.connected || self.rdpSessionHandle != handle) return;
            if (wrapModifiers) {
                if (useCtrl) RDPRuntimeSendKeyboardScancode(handle, YES, 0x1D);
                if (useAlt) RDPRuntimeSendKeyboardScancode(handle, YES, 0x38);
                if (useShift) RDPRuntimeSendKeyboardScancode(handle, YES, 0x2A);
                if (useSuper) RDPRuntimeSendKeyboardScancode(handle, YES, 0x5B | kRDPScancodeExtended);
            }
            RDPRuntimeSendKeyboardScancode(handle, isDown, scancode);
            if (wrapModifiers) {
                if (useSuper) RDPRuntimeSendKeyboardScancode(handle, NO, 0x5B | kRDPScancodeExtended);
                if (useShift) RDPRuntimeSendKeyboardScancode(handle, NO, 0x2A);
                if (useAlt) RDPRuntimeSendKeyboardScancode(handle, NO, 0x38);
                if (useCtrl) RDPRuntimeSendKeyboardScancode(handle, NO, 0x1D);
            }
        });

        if (clearCand) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClearCandidateModifiers object:nil];
            });
        }
    } else if ([eventType isEqualToString:kKeyboardEventTypeTextInput]) {
        NSString *text = info[kKeyText];
        if (text.length == 0) return;

        // If a sticky/candidate shortcut modifier (Ctrl/Alt/Win) is active and single ASCII letter typed, send as shortcut!
        BOOL hasShortcutMod = (self.modLockCtrl || self.modCandCtrl ||
                               self.modLockAlt || self.modCandAlt ||
                               self.modLockSuper || self.modCandSuper);
        if (hasShortcutMod && text.length == 1) {
            unichar ch = [text characterAtIndex:0];
            uint32_t sc = [self rdpScancodeForKeySym:(int)ch];
            if (sc != 0) {
                BOOL useCtrl = self.modLockCtrl || self.modCandCtrl;
                BOOL useAlt = self.modLockAlt || self.modCandAlt;
                BOOL useShift = self.modLockShift || self.modCandShift;
                BOOL useSuper = self.modLockSuper || self.modCandSuper;
                void *handle = self.rdpSessionHandle;
                dispatch_async(self.rdpSendQueue, ^{
                    if (!self.connected || self.rdpSessionHandle != handle) return;
                    if (useCtrl) RDPRuntimeSendKeyboardScancode(handle, YES, 0x1D);
                    if (useAlt) RDPRuntimeSendKeyboardScancode(handle, YES, 0x38);
                    if (useShift) RDPRuntimeSendKeyboardScancode(handle, YES, 0x2A);
                    if (useSuper) RDPRuntimeSendKeyboardScancode(handle, YES, 0x5B | kRDPScancodeExtended);
                    RDPRuntimeSendKeyboardScancode(handle, YES, sc);
                    usleep(15000);
                    RDPRuntimeSendKeyboardScancode(handle, NO, sc);
                    if (useSuper) RDPRuntimeSendKeyboardScancode(handle, NO, 0x5B | kRDPScancodeExtended);
                    if (useShift) RDPRuntimeSendKeyboardScancode(handle, NO, 0x2A);
                    if (useAlt) RDPRuntimeSendKeyboardScancode(handle, NO, 0x38);
                    if (useCtrl) RDPRuntimeSendKeyboardScancode(handle, NO, 0x1D);
                });
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClearCandidateModifiers object:nil];
                });
                return;
            }
        }

        [self sendUnicodeText:text];
    }
}

- (void)sendUnicodeText:(NSString *)text {
    if (!self.connected || !self.rdpSessionHandle || text.length == 0) return;
    NSString *normalized = [[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                            stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSString *safeText = (normalized.length > 4096) ? [normalized substringToIndex:4096] : [normalized copy];
    void *handle = self.rdpSessionHandle;

    dispatch_async(self.rdpSendQueue, ^{
        for (NSUInteger i = 0; i < safeText.length; i++) {
            if (!self.connected || self.forceStop || self.rdpSessionHandle != handle) break;
            unichar ch = [safeText characterAtIndex:i];
            if (ch == '\n') {
                RDPRuntimeSendKeyboardScancode(handle, YES, 0x1C);
                RDPRuntimeSendKeyboardScancode(handle, NO, 0x1C);
            } else if (ch == '\t') {
                RDPRuntimeSendKeyboardScancode(handle, YES, 0x0F);
                RDPRuntimeSendKeyboardScancode(handle, NO, 0x0F);
            } else if (ch == 0x08) {
                RDPRuntimeSendKeyboardScancode(handle, YES, 0x0E);
                RDPRuntimeSendKeyboardScancode(handle, NO, 0x0E);
            } else {
                RDPRuntimeSendUnicodeCodeUnit(handle, YES, (uint16_t)ch);
                RDPRuntimeSendUnicodeCodeUnit(handle, NO, (uint16_t)ch);
            }
            usleep(2000);
        }
    });
}

#pragma mark - Clipboard Sync (CLIPRDR UTF-16LE + Ctrl+V) & Quick Actions

- (void)handleSyncClipboardRequest:(NSNotification *)notification {
    (void)notification;
    if (!self.connected || !self.rdpSessionHandle) return;
    [self executeRDPActions:@[@1] completion:nil];
}

- (void)executeRDPActions:(NSArray<NSNumber *> *)actions completion:(void (^)(BOOL, NSString * _Nullable))completion {
    if (!self.connected || !self.rdpSessionHandle) {
        if (completion) completion(NO, @"RDP not connected");
        return;
    }

    for (NSNumber *actionNum in actions) {
        NSInteger action = [actionNum integerValue];
        if (action == 1) { // SyncClipboard + Ctrl+V
            NSString *rawClip = [UIPasteboard generalPasteboard].string;
            if (!rawClip || rawClip.length == 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClipboardSynced
                                                                        object:nil
                                                                      userInfo:@{ kKeyIsEmpty: @YES }];
                    if (completion) completion(YES, nil);
                });
                return;
            }

            NSString *clamped = (rawClip.length > 65536) ? [rawClip substringToIndex:65536] : [rawClip copy];
            void *handle = self.rdpSessionHandle;

            dispatch_async(self.rdpSendQueue, ^{
                if (!self.connected || self.rdpSessionHandle != handle) {
                    if (completion) {
                        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"RDP not connected"); });
                    }
                    return;
                }

                BOOL sentViaCliprdr = RDPRuntimeSendClipboardText(handle, clamped);
                if (sentViaCliprdr) {
                    // Allow Windows 80ms to fetch CF_UNICODETEXT via CLIPRDR, then send Ctrl+V
                    usleep(80000);
                    if (self.connected && !self.forceStop && self.rdpSessionHandle == handle) {
                        RDPRuntimeSendKeyboardScancode(handle, YES, 0x1D); // Left Ctrl down
                        usleep(18000);
                        RDPRuntimeSendKeyboardScancode(handle, YES, 0x2F); // V down
                        usleep(35000);
                        RDPRuntimeSendKeyboardScancode(handle, NO, 0x2F);  // V up
                        usleep(15000);
                        RDPRuntimeSendKeyboardScancode(handle, NO, 0x1D);  // Left Ctrl up
                    }
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClipboardSynced
                                                                            object:nil
                                                                          userInfo:@{ kKeyIsEmpty: @NO, @"message": @"已同步并粘贴剪贴板" }];
                        if (completion) completion(YES, nil);
                    });
                } else {
                    // Fallback if CLIPRDR channel hasn't initialized yet: direct UTF-16 Unicode input
                    [self sendUnicodeText:clamped];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClipboardSynced
                                                                            object:nil
                                                                          userInfo:@{ kKeyIsEmpty: @NO, @"message": @"已直接输入中文文本" }];
                        if (completion) completion(YES, nil);
                    });
                }
            });
            return;
        }
    }

    if (completion) completion(YES, nil);
}

@end
