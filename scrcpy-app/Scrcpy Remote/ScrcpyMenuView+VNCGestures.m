//
//  ScrcpyMenuView+VNCGestures.m
//  Scrcpy Remote
//
//  VNC gesture handling category for ScrcpyMenuView
//

#import "ScrcpyMenuView+VNCGestures.h"
#import "ScrcpyMenuView+Private.h"
#import "ScrcpyConstants.h"
#import "ScrcpyVNCClient.h"
#import <SDL3/SDL_mouse.h>
#import <stdatomic.h>

extern float VNCRuntimeGetCurrentZoomScale(void);
extern float VNCRuntimeGetMaxZoomScale(void);
extern float RDPRuntimeGetCurrentZoomScale(void);
extern float RDPRuntimeGetMaxZoomScale(void);

static inline BOOL ScrcpyIsDesktopDeviceType(ScrcpyDeviceType t) {
    return (t == ScrcpyDeviceTypeVNC || t == ScrcpyDeviceTypeRDP);
}

static inline float ScrcpyDesktopCurrentZoomScale(ScrcpyDeviceType t) {
    return (t == ScrcpyDeviceTypeRDP) ? RDPRuntimeGetCurrentZoomScale() : VNCRuntimeGetCurrentZoomScale();
}

static inline float ScrcpyDesktopMaxZoomScale(ScrcpyDeviceType t) {
    return (t == ScrcpyDeviceTypeRDP) ? RDPRuntimeGetMaxZoomScale() : VNCRuntimeGetMaxZoomScale();
}

static NSString * const kVNCDoubleTapIntervalDefaultsKey = @"settings.vnc.double_tap_interval";
static NSString * const kVNCPointerModeDefaultsKey = @"settings.vnc.pointer_mode";

static _Atomic int g_cachedPointerMode = -1;

static inline ScrcpyDesktopPointerMode ScrcpyParsePointerModeString(NSString * _Nullable value) {
    if ([value isEqualToString:@"linear"]) {
        return ScrcpyDesktopPointerModeLinear;
    }
    if ([value isEqualToString:@"precision"]) {
        return ScrcpyDesktopPointerModePrecision;
    }
    return ScrcpyDesktopPointerModeResponsive;
}

void ScrcpyReloadDesktopPointerModeCache(void) {
    NSString *stored = [[NSUserDefaults standardUserDefaults] stringForKey:kVNCPointerModeDefaultsKey];
    int parsed = (int)ScrcpyParsePointerModeString(stored);
    atomic_store_explicit(&g_cachedPointerMode, parsed, memory_order_relaxed);
}

ScrcpyDesktopPointerMode ScrcpyGetDesktopPointerMode(void) {
    int cached = atomic_load_explicit(&g_cachedPointerMode, memory_order_relaxed);
    if (cached < 0) {
        ScrcpyReloadDesktopPointerModeCache();
        cached = atomic_load_explicit(&g_cachedPointerMode, memory_order_relaxed);
    }
    if (cached < 0 || cached > ScrcpyDesktopPointerModePrecision) {
        return ScrcpyDesktopPointerModeResponsive;
    }
    return (ScrcpyDesktopPointerMode)cached;
}

void ScrcpySetDesktopPointerMode(ScrcpyDesktopPointerMode mode) {
    NSString *val = @"responsive";
    int clamped = ScrcpyDesktopPointerModeResponsive;
    if (mode == ScrcpyDesktopPointerModeLinear) {
        val = @"linear";
        clamped = ScrcpyDesktopPointerModeLinear;
    } else if (mode == ScrcpyDesktopPointerModePrecision) {
        val = @"precision";
        clamped = ScrcpyDesktopPointerModePrecision;
    }
    atomic_store_explicit(&g_cachedPointerMode, clamped, memory_order_relaxed);
    [[NSUserDefaults standardUserDefaults] setObject:val forKey:kVNCPointerModeDefaultsKey];
}

static inline CFTimeInterval ScrcpyVNCDoubleTapInterval(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:kVNCDoubleTapIntervalDefaultsKey] == nil) {
        return 0.28; // 默认 280ms，兼顾双击选字顺手触发与防误触
    }
    double val = [defaults doubleForKey:kVNCDoubleTapIntervalDefaultsKey];
    return MAX(0.12, MIN(0.60, val));
}

// Trackpad pointer acceleration curve supporting 3 user-selectable modes:
// - Responsive (default): 1:1 feel for everyday icon/text pointing (22~100 pt/s -> 0.50..1.00),
//   gentle micro-nudge assist only below 22 pt/s, smooth fast-flick boost up to 1.70x.
// - Linear: constant 1.0x gain (strictly controlled by Mouse Sensitivity slider).
// - Precision: heavy low-speed damping (0.28x below 45 pt/s) for pixel-accurate 4K border resizing.
static inline CGFloat ScrcpyTrackpadGainForSpeed(CGFloat speedPtPerSec) {
    ScrcpyDesktopPointerMode mode = ScrcpyGetDesktopPointerMode();
    if (mode == ScrcpyDesktopPointerModeLinear) {
        return 1.0;
    }

    if (mode == ScrcpyDesktopPointerModePrecision) {
        if (speedPtPerSec <= 45.0) {
            return 0.28;
        } else if (speedPtPerSec <= 180.0) {
            CGFloat t = (speedPtPerSec - 45.0) / 135.0;
            return 0.28 + 0.62 * (t * t); // 0.28 -> 0.90
        } else if (speedPtPerSec <= 420.0) {
            CGFloat t = (speedPtPerSec - 180.0) / 240.0;
            return 0.90 + 0.40 * t;       // 0.90 -> 1.30
        } else {
            CGFloat t = MIN(1.0, (speedPtPerSec - 420.0) / 500.0);
            return 1.30 + 0.50 * t;       // 1.30 -> 1.80
        }
    }

    // Default: ScrcpyDesktopPointerModeResponsive
    if (speedPtPerSec <= 22.0) {
        return 0.50;
    } else if (speedPtPerSec <= 100.0) {
        CGFloat t = (speedPtPerSec - 22.0) / 78.0;
        return 0.50 + 0.50 * (t * t); // 0.50 -> 1.00
    } else if (speedPtPerSec <= 360.0) {
        CGFloat t = (speedPtPerSec - 100.0) / 260.0;
        return 1.00 + 0.38 * t;       // 1.00 -> 1.38
    } else {
        CGFloat t = MIN(1.0, (speedPtPerSec - 360.0) / 500.0);
        return 1.38 + 0.32 * t;       // 1.38 -> 1.70
    }
}

@implementation ScrcpyMenuView (VNCGestures)

#pragma mark - SDL Window Helper

- (UIWindow *)getSDLWindow {
    // Try to get window through SDL
    // SDL3 replaced SDL_GetWindowWMInfo with the per-window properties bag.
    SDL_Window *sdlWindow = SDL_GetMouseFocus();
    if (sdlWindow) {
        SDL_PropertiesID props = SDL_GetWindowProperties(sdlWindow);
        UIWindow *uiWindow = (__bridge UIWindow *)
            SDL_GetPointerProperty(props, SDL_PROP_WINDOW_UIKIT_WINDOW_POINTER, NULL);
        if (uiWindow) {
            return uiWindow;
        }
    }

    // Fallback: Find key window in active scene
    for (UIWindowScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            for (UIWindow *window in scene.windows) {
                if (window.isKeyWindow) {
                    return window;
                }
            }
        }
    }

    return nil;
}

#pragma mark - VNC Pinch Gesture Management

- (void)addPinchGesture {
    // Remove existing gesture if any
    [self removePinchGesture];

    // Get SDL window
    UIWindow *sdlWindow = [self getSDLWindow];
    if (!sdlWindow) {
        LOG_POSITION(@"⚠️ Cannot add pinch gesture - SDL window not found");
        return;
    }

    // Create pinch gesture recognizer
    self.pinchGesture = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(handleVNCPinch:)];
    self.pinchGesture.delegate = self;

    // Configure gesture properties (cancelsTouchesInView=NO so two-finger scroll & pinch
    // can both inspect initial motion cleanly before the intent lock picks one)
    self.pinchGesture.delaysTouchesBegan = NO;
    self.pinchGesture.delaysTouchesEnded = NO;
    self.pinchGesture.cancelsTouchesInView = NO;

    // Add to SDL window
    UIViewController *rootVC = sdlWindow.rootViewController;
    if (rootVC && rootVC.view && rootVC.view.window) {
        [rootVC.view.window addGestureRecognizer:self.pinchGesture];
        LOG_POSITION(@"✅ Added pinch gesture to SDL window");
    } else {
        LOG_POSITION(@"⚠️ Cannot add pinch gesture - SDL window or root view controller not found");
    }
}

- (void)removePinchGesture {
    [self stopZoomSnapAnimation];
    self.isPinching = NO;
    self.twoFingerMode = ScrcpyTwoFingerModeUndecided;
    self.pinchPendingScale = 1.0;
    if (self.pinchGesture) {
        [self.pinchGesture.view removeGestureRecognizer:self.pinchGesture];
        self.pinchGesture = nil;
    }
    LOG_POSITION(@"🗑️ Removed VNC pinch gesture");
}

- (void)resetTwoFingerModeIfIdle {
    UIGestureRecognizerState pState = self.pinchGesture ? self.pinchGesture.state : UIGestureRecognizerStatePossible;
    UIGestureRecognizerState sState = self.scrollGesture ? self.scrollGesture.state : UIGestureRecognizerStatePossible;
    BOOL pinchActive = (pState == UIGestureRecognizerStateBegan || pState == UIGestureRecognizerStateChanged);
    BOOL scrollActive = (sState == UIGestureRecognizerStateBegan || sState == UIGestureRecognizerStateChanged);
    if (!pinchActive && !scrollActive) {
        self.twoFingerMode = ScrcpyTwoFingerModeUndecided;
        self.pinchPendingScale = 1.0;
        self.scrollBaselineTranslation = CGPointZero;
        self.isPinching = NO;
        self.isScrolling = NO;
    }
}

#pragma mark - Pinch Gesture Handler

- (void)stopZoomSnapAnimation {
    if (self.zoomSnapDisplayLink) {
        [self.zoomSnapDisplayLink invalidate];
        self.zoomSnapDisplayLink = nil;
    }
}

- (void)animateZoomSnapToScale:(CGFloat)targetScale centerX:(CGFloat)centerX centerY:(CGFloat)centerY {
    [self stopZoomSnapAnimation];
    self.zoomSnapStartScale = self.currentZoomScale;
    self.zoomSnapTargetScale = targetScale;
    self.zoomSnapCenterX = centerX;
    self.zoomSnapCenterY = centerY;
    self.zoomSnapStartTime = CACurrentMediaTime();

    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(handleZoomSnapTick:)];
    self.zoomSnapDisplayLink = link;
    [link addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)handleZoomSnapTick:(CADisplayLink *)link {
    const CFTimeInterval duration = 0.18;
    CFTimeInterval elapsed = CACurrentMediaTime() - self.zoomSnapStartTime;
    CGFloat progress = (CGFloat)MIN(1.0, MAX(0.0, elapsed / duration));
    // Cubic ease-out for silky Apple Photos-like settle
    CGFloat eased = 1.0 - pow(1.0 - progress, 3.0);
    CGFloat scale = self.zoomSnapStartScale + (self.zoomSnapTargetScale - self.zoomSnapStartScale) * eased;
    self.currentZoomScale = scale;

    if (progress >= 1.0) {
        [self stopZoomSnapAnimation];
        self.currentZoomScale = self.zoomSnapTargetScale;
        if ([self.delegate respondsToSelector:@selector(didPinchEndWithFinalScale:centerX:centerY:)]) {
            [self.delegate didPinchEndWithFinalScale:self.zoomSnapTargetScale centerX:self.zoomSnapCenterX centerY:self.zoomSnapCenterY];
        } else if ([self.delegate respondsToSelector:@selector(didPinchEndWithFinalScale:)]) {
            [self.delegate didPinchEndWithFinalScale:self.zoomSnapTargetScale];
        }
    } else {
        if ([self.delegate respondsToSelector:@selector(didPinchWithScale:centerX:centerY:)]) {
            [self.delegate didPinchWithScale:scale centerX:self.zoomSnapCenterX centerY:self.zoomSnapCenterY];
        } else if ([self.delegate respondsToSelector:@selector(didPinchWithScale:)]) {
            [self.delegate didPinchWithScale:scale];
        }
    }
}

- (void)handleVNCPinch:(UIPinchGestureRecognizer *)gesture {
    if (!ScrcpyIsDesktopDeviceType(self.currentDeviceType)) {
        return;
    }

    CGSize viewSize = gesture.view.bounds.size;
    if (viewSize.width <= 0 || viewSize.height <= 0) {
        return;
    }

    // Live focal center for smooth zoom + focal anchoring
    CGPoint pinchCenter = [gesture locationInView:gesture.view];
    CGFloat normalizedX = MAX(0.0, MIN(1.0, pinchCenter.x / viewSize.width));
    CGFloat normalizedY = MAX(0.0, MIN(1.0, pinchCenter.y / viewSize.height));

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            [self stopZoomSnapAnimation];
            [self flushDeferredFirstTapClick];
            self.armedForSelectionDrag = NO;
            self.lastSingleTapTime = 0;
            CGFloat runtimeZoom = (CGFloat)ScrcpyDesktopCurrentZoomScale(self.currentDeviceType);
            CGFloat maxZoom = (CGFloat)ScrcpyDesktopMaxZoomScale(self.currentDeviceType);
            self.currentZoomScale = MAX(kMinZoomScale, MIN(maxZoom, runtimeZoom));
            self.gestureStartZoomScale = self.currentZoomScale;
            self.gestureStartCenterX = pinchCenter.x;
            self.gestureStartCenterY = pinchCenter.y;
            self.pinchPendingScale = 1.0;
            gesture.scale = 1.0;
            // Wait inside deadzone until intent clearly locks to Pinch vs Scroll
            break;
        }

        case UIGestureRecognizerStateChanged: {
            if (self.twoFingerMode == ScrcpyTwoFingerModeScroll) {
                gesture.scale = 1.0;
                return;
            }

            if (self.twoFingerMode == ScrcpyTwoFingerModeUndecided) {
                self.pinchPendingScale *= gesture.scale;
                gesture.scale = 1.0;

                CGFloat scaleDelta = fabs(self.pinchPendingScale - 1.0);
                CGFloat panDist = 0.0;
                if (self.scrollGesture &&
                    (self.scrollGesture.state == UIGestureRecognizerStateBegan ||
                     self.scrollGesture.state == UIGestureRecognizerStateChanged)) {
                    CGPoint st = [self.scrollGesture translationInView:gesture.view];
                    panDist = hypot(st.x, st.y);
                }

                // Lock exclusively to Pinch when finger spacing changes unmistakably (>= 8%)
                if (scaleDelta >= 0.08 && (panDist < 32.0 || scaleDelta >= 0.14)) {
                    self.twoFingerMode = ScrcpyTwoFingerModePinch;
                    self.isPinching = YES;
                    self.isScrolling = NO;
                    if ([self.delegate respondsToSelector:@selector(didPinchWithScale:centerX:centerY:)]) {
                        [self.delegate didPinchWithScale:self.currentZoomScale centerX:normalizedX centerY:normalizedY];
                    } else if ([self.delegate respondsToSelector:@selector(didPinchWithScale:)]) {
                        [self.delegate didPinchWithScale:self.currentZoomScale];
                    }
                }
                return;
            }

            // Locked to Pinch: apply silky incremental zoom with zero scroll interference
            CGFloat deltaScale = gesture.scale;
            gesture.scale = 1.0;
            CGFloat maxZoom = (CGFloat)ScrcpyDesktopMaxZoomScale(self.currentDeviceType);
            CGFloat newScale = MAX(kMinZoomScale, MIN(maxZoom, self.currentZoomScale * deltaScale));
            self.currentZoomScale = newScale;

            if ([self.delegate respondsToSelector:@selector(didPinchWithScale:centerX:centerY:)]) {
                [self.delegate didPinchWithScale:newScale centerX:normalizedX centerY:normalizedY];
            } else if ([self.delegate respondsToSelector:@selector(didPinchWithScale:)]) {
                [self.delegate didPinchWithScale:newScale];
            }
            break;
        }

        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            BOOL wasPinchMode = (self.twoFingerMode == ScrcpyTwoFingerModePinch);
            gesture.scale = 1.0;
            self.isPinching = NO;

            if (wasPinchMode) {
                CGFloat maxZoom = (CGFloat)ScrcpyDesktopMaxZoomScale(self.currentDeviceType);
                CGFloat finalScale = MAX(kMinZoomScale, MIN(maxZoom, self.currentZoomScale));
                self.currentZoomScale = finalScale;

                // Magnetic smooth settle back to 1.0x when zoomed nearly all the way out
                if (finalScale > kMinZoomScale && finalScale < 1.06) {
                    [self animateZoomSnapToScale:kMinZoomScale centerX:normalizedX centerY:normalizedY];
                } else {
                    if ([self.delegate respondsToSelector:@selector(didPinchEndWithFinalScale:centerX:centerY:)]) {
                        [self.delegate didPinchEndWithFinalScale:finalScale centerX:normalizedX centerY:normalizedY];
                    } else if ([self.delegate respondsToSelector:@selector(didPinchEndWithFinalScale:)]) {
                        [self.delegate didPinchEndWithFinalScale:finalScale];
                    }
                }
            }
            [self resetTwoFingerModeIfIdle];
            break;
        }

        default:
            break;
    }
}

#pragma mark - Drag Gesture Management

- (void)addDragGesture {
    // Remove existing gestures if any
    [self removeDragGesture];

    // Get SDL window
    UIWindow *sdlWindow = [self getSDLWindow];
    if (!sdlWindow) {
        LOG_POSITION(@"⚠️ Cannot add drag gesture - SDL window not found");
        return;
    }

    // Create single-finger drag gesture (mouse movement)
    self.dragGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDrag:)];
    self.dragGesture.delegate = self;
    self.dragGesture.minimumNumberOfTouches = 1;
    self.dragGesture.maximumNumberOfTouches = 1;
    LOG_POSITION(@"✅ Created single-finger drag gesture: %@", self.dragGesture);

    // Create two-finger scroll gesture
    self.scrollGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleScroll:)];
    self.scrollGesture.delegate = self;
    self.scrollGesture.minimumNumberOfTouches = 2;
    self.scrollGesture.maximumNumberOfTouches = 2;
    self.scrollGesture.delaysTouchesBegan = NO;
    self.scrollGesture.delaysTouchesEnded = NO;
    self.scrollGesture.cancelsTouchesInView = NO;

    LOG_POSITION(@"✅ Created two-finger scroll gesture with priority settings: %@", self.scrollGesture);

    // Add to SDL window
    UIViewController *rootVC = sdlWindow.rootViewController;
    if (rootVC && rootVC.view && rootVC.view.window) {
        [rootVC.view.window addGestureRecognizer:self.dragGesture];
        [rootVC.view.window addGestureRecognizer:self.scrollGesture];
        LOG_POSITION(@"✅ Added drag and scroll gestures to SDL window: %@", rootVC.view.window);
    } else {
        LOG_POSITION(@"⚠️ Cannot add drag gesture - SDL window or root view controller not found");
    }
}

- (void)removeDragGesture {
    [self stopSelectionEdgeGlide];
    [self discardDeferredFirstTapClick];
    self.isSelectionDragging = NO;
    self.armedForSelectionDrag = NO;
    self.lastSingleTapTime = 0;
    self.lastDoubleClickTime = 0;
    [self hideSelectionDragIndicator];
    if (self.dragGesture) {
        [self.dragGesture.view removeGestureRecognizer:self.dragGesture];
        self.dragGesture = nil;
    }
    if (self.scrollGesture) {
        [self.scrollGesture.view removeGestureRecognizer:self.scrollGesture];
        self.scrollGesture = nil;
    }
    LOG_POSITION(@"🗑️ Removed VNC drag and scroll gestures");
}

- (void)resetDragOffset {
    self.currentDragOffset = CGPointZero;
    self.totalDragOffset = CGPointZero;
    self.dragStartLocation = CGPointZero;
    self.isDragging = NO;
    self.isScrolling = NO;
    LOG_POSITION(@"🔄 Reset drag offset and states to zero");
}

#pragma mark - Tap Gesture Management

- (void)addTapGesture {
    // Remove existing gestures if any
    [self removeTapGesture];

    // Get SDL window
    UIWindow *sdlWindow = [self getSDLWindow];
    if (!sdlWindow) {
        LOG_POSITION(@"⚠️ Cannot add tap gesture - SDL window not found");
        return;
    }

    // Create single-finger tap gesture (left click)
    self.vncTapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleVNCTap:)];
    self.vncTapGesture.delegate = self;
    self.vncTapGesture.numberOfTapsRequired = 1;
    self.vncTapGesture.numberOfTouchesRequired = 1;

    // Create two-finger tap gesture (right click, like TrackPad)
    self.vncTwoFingerTapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleVNCTwoFingerTap:)];
    self.vncTwoFingerTapGesture.delegate = self;
    self.vncTwoFingerTapGesture.numberOfTapsRequired = 1;
    self.vncTwoFingerTapGesture.numberOfTouchesRequired = 2;

    // Add to SDL window
    UIViewController *rootVC = sdlWindow.rootViewController;
    if (rootVC && rootVC.view && rootVC.view.window) {
        [rootVC.view.window addGestureRecognizer:self.vncTapGesture];
        [rootVC.view.window addGestureRecognizer:self.vncTwoFingerTapGesture];
        LOG_POSITION(@"✅ Added tap and two-finger tap gestures to SDL window");
    } else {
        LOG_POSITION(@"⚠️ Cannot add tap gesture - SDL window or root view controller not found");
    }
}

- (void)removeTapGesture {
    [self discardDeferredFirstTapClick];
    self.lastSingleTapTime = 0;
    self.lastDoubleClickTime = 0;
    self.armedForSelectionDrag = NO;
    if (self.vncTapGesture) {
        [self.vncTapGesture.view removeGestureRecognizer:self.vncTapGesture];
        self.vncTapGesture = nil;
    }
    if (self.vncTwoFingerTapGesture) {
        [self.vncTwoFingerTapGesture.view removeGestureRecognizer:self.vncTwoFingerTapGesture];
        self.vncTwoFingerTapGesture = nil;
    }
    LOG_POSITION(@"🗑️ Removed desktop tap gestures");
}

- (void)handleVNCTap:(UITapGestureRecognizer *)gesture {
    [self handleVNCTapGesture:gesture isRightClick:NO];
}

- (void)handleVNCTwoFingerTap:(UITapGestureRecognizer *)gesture {
    [self handleVNCTapGesture:gesture isRightClick:YES];
}

#pragma mark - Deferred First-Tap Helpers (Enables Pure Left-Down Drag for Files, Windows & Text)

- (void)postDesktopClickAtLocation:(CGPoint)location viewSize:(CGSize)viewSize isRightClick:(BOOL)isRightClick {
    NSDictionary *userInfo = @{
        kKeyType: kMouseEventTypeClick,
        kKeyLocation: [NSValue valueWithCGPoint:location],
        kKeyIsRightClick: @(isRightClick),
        kKeyViewSize: [NSValue valueWithCGSize:viewSize]
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCMouseEvent object:nil userInfo:userInfo];
}

- (void)cancelDeferredFirstTapTimerOnly {
    if (self.pendingFirstTapClickWorkItem) {
        dispatch_block_cancel(self.pendingFirstTapClickWorkItem);
        self.pendingFirstTapClickWorkItem = nil;
    }
}

- (void)discardDeferredFirstTapClick {
    [self cancelDeferredFirstTapTimerOnly];
    self.hasDeferredFirstTapClick = NO;
    self.armedDragSecondTouch = nil;
}

- (void)flushDeferredFirstTapClick {
    if (!self.hasDeferredFirstTapClick) {
        [self cancelDeferredFirstTapTimerOnly];
        return;
    }
    CGPoint loc = self.deferredFirstTapLocation;
    CGSize size = self.deferredFirstTapViewSize;
    [self discardDeferredFirstTapClick];
    self.lastSingleTapTime = 0;
    [self postDesktopClickAtLocation:loc viewSize:size isRightClick:NO];
}

- (void)scheduleArmedTouchFallbackCheckWithRemainingAttempts:(NSInteger)attempts {
    if (attempts <= 0) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.hasDeferredFirstTapClick || strongSelf.isSelectionDragging) {
            return;
        }
        UITouch *secondTouch = strongSelf.armedDragSecondTouch;
        if (!secondTouch || secondTouch.phase == UITouchPhaseEnded || secondTouch.phase == UITouchPhaseCancelled) {
            // 2nd finger held stationary past UITapGestureRecognizer timeout and lifted without dragging:
            // flush Tap #1 so no click is ever swallowed.
            strongSelf.armedForSelectionDrag = NO;
            [strongSelf flushDeferredFirstTapClick];
        } else {
            // 2nd finger is still resting on screen (user may pause before starting drag)
            [strongSelf scheduleArmedTouchFallbackCheckWithRemainingAttempts:attempts - 1];
        }
    });
}

// Unified VNC / RDP tap gesture handler
- (void)handleVNCTapGesture:(UITapGestureRecognizer *)gesture isRightClick:(BOOL)isRightClick {
    if (gesture.state != UIGestureRecognizerStateEnded) {
        return;
    }

    CGPoint location = [gesture locationInView:gesture.view];
    CGSize viewSize = gesture.view.bounds.size;

    if (isRightClick) {
        // Flush any pending left tap first (e.g., tap to select then two-finger tap for context menu)
        [self flushDeferredFirstTapClick];
        self.lastSingleTapTime = 0;
        self.lastDoubleClickTime = 0;
        self.armedForSelectionDrag = NO;

        NSLog(@"🎯 [ScrcpyMenuView] VNC two-finger (right click) tap gesture at (%.1f, %.1f), view size: (%.1fx%.1f)",
              location.x, location.y, viewSize.width, viewSize.height);
        [self postDesktopClickAtLocation:location viewSize:viewSize isRightClick:YES];
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();

    // Case 1: Tap #2 completed while Tap #1 was deferred -> real Double-Click (open file/folder, select word).
    // Send Click #1 immediately and Click #2 45ms later so Windows cleanly detects WM_LBUTTONDBLCLK.
    if (self.hasDeferredFirstTapClick) {
        CGPoint firstLoc = self.deferredFirstTapLocation;
        CGSize firstSize = self.deferredFirstTapViewSize;
        [self discardDeferredFirstTapClick];
        self.lastSingleTapTime = 0;
        self.lastDoubleClickTime = now;
        self.armedForSelectionDrag = NO;

        NSLog(@"🎯 [ScrcpyMenuView] Desktop double-click at (%.1f, %.1f), view size: (%.1fx%.1f)",
              location.x, location.y, viewSize.width, viewSize.height);
        [self postDesktopClickAtLocation:firstLoc viewSize:firstSize isRightClick:NO];

        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.045 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !ScrcpyIsDesktopDeviceType(strongSelf.currentDeviceType)) {
                return;
            }
            [strongSelf postDesktopClickAtLocation:location viewSize:viewSize isRightClick:NO];
        });
        return;
    }

    // Case 2: Rapid 3rd tap right after a double-click (triple-click to select paragraph/line) -> send immediately.
    if (self.lastDoubleClickTime > 0 && (now - self.lastDoubleClickTime) <= 0.35) {
        self.lastDoubleClickTime = 0;
        self.lastSingleTapTime = 0;
        self.armedForSelectionDrag = NO;
        [self postDesktopClickAtLocation:location viewSize:viewSize isRightClick:NO];
        return;
    }

    // Case 3: Tap #1 — defer sending left-click by the user's configured double-tap interval.
    // If a 2nd finger lands and drags within this window, Tap #1 is discarded and we emit a pure
    // Left-Down -> Move -> Left-Up sequence, allowing dragging files/icons/windows as well as text selection
    // without triggering Windows WM_LBUTTONDBLCLK (which opens files instead of dragging them).
    self.lastSingleTapTime = now;
    self.lastSingleTapLocation = location;
    self.lastDoubleClickTime = 0;
    self.armedForSelectionDrag = NO;
    self.hasDeferredFirstTapClick = YES;
    self.deferredFirstTapLocation = location;
    self.deferredFirstTapViewSize = viewSize;

    NSLog(@"🎯 [ScrcpyMenuView] Desktop tap #1 deferred (%.0fms window) at (%.1f, %.1f)",
          ScrcpyVNCDoubleTapInterval() * 1000.0, location.x, location.y);

    [self cancelDeferredFirstTapTimerOnly];
    CFTimeInterval delay = ScrcpyVNCDoubleTapInterval();
    __weak typeof(self) weakSelf = self;
    dispatch_block_t workItem = dispatch_block_create(0, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) { return; }
        if (strongSelf.hasDeferredFirstTapClick && !strongSelf.isSelectionDragging) {
            [strongSelf flushDeferredFirstTapClick];
        }
    });
    self.pendingFirstTapClickWorkItem = workItem;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), workItem);
}

#pragma mark - Selection Drag Visual Indicator

- (void)showSelectionDragIndicatorInWindow:(UIWindow *)window {
    if (!window) { return; }
    if (!self.vncSelectionIndicatorPill) {
        UIVisualEffectView *pill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        pill.layer.cornerRadius = 14.0;
        pill.clipsToBounds = YES;
        pill.layer.borderWidth = 0.85;
        pill.layer.borderColor = [UIColor colorWithRed:0.35 green:0.75 blue:1.0 alpha:0.65].CGColor;
        pill.userInteractionEnabled = NO;
        pill.alpha = 0.0;

        UILabel *label = [[UILabel alloc] init];
        label.text = NSLocalizedString(@"Selecting Text", @"Double-tap hold drag indicator");
        label.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        label.textColor = [UIColor whiteColor];
        label.textAlignment = NSTextAlignmentCenter;
        label.tag = 101;
        [pill.contentView addSubview:label];

        self.vncSelectionIndicatorPill = pill;
    }

    UIVisualEffectView *pill = (UIVisualEffectView *)self.vncSelectionIndicatorPill;
    UILabel *label = [pill.contentView viewWithTag:101];
    [label sizeToFit];
    CGFloat pillW = MAX(96.0, label.bounds.size.width + 26.0);
    CGFloat pillH = 28.0;
    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat topY = MAX(14.0, safe.top + 8.0);
    pill.frame = CGRectMake((window.bounds.size.width - pillW) * 0.5, topY, pillW, pillH);
    label.frame = pill.contentView.bounds;

    if (pill.superview != window) {
        [pill removeFromSuperview];
        [window addSubview:pill];
    }
    pill.layer.zPosition = 1100.0;
    [window bringSubviewToFront:pill];

    pill.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        pill.alpha = 1.0;
        pill.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)hideSelectionDragIndicator {
    UIView *pill = self.vncSelectionIndicatorPill;
    if (!pill || !pill.superview) { return; }
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        pill.alpha = 0.0;
        pill.transform = CGAffineTransformMakeScale(0.92, 0.92);
    } completion:^(BOOL finished) {
        if (!self.isSelectionDragging) {
            [pill removeFromSuperview];
        }
    }];
}

- (void)setupGesturePriorities {
    LOG_POSITION(@"🎯 Setting up VNC gesture priorities");

    if (self.vncTapGesture) {
        LOG_POSITION(@"✅ Tap gesture has highest priority for single finger touches");
    }
}

#pragma mark - VNC Gesture Helpers

- (BOOL)isVNCGesture:(UIGestureRecognizer *)gestureRecognizer {
    return gestureRecognizer == self.pinchGesture ||
           gestureRecognizer == self.dragGesture ||
           gestureRecognizer == self.scrollGesture ||
           gestureRecognizer == self.vncTapGesture ||
           gestureRecognizer == self.vncTwoFingerTapGesture;
}

- (NSString *)gestureNameForRecognizer:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == self.pinchGesture) return @"Pinch";
    if (gestureRecognizer == self.dragGesture) return @"Drag";
    if (gestureRecognizer == self.scrollGesture) return @"Scroll";
    if (gestureRecognizer == self.vncTapGesture) return @"Tap";
    if (gestureRecognizer == self.vncTwoFingerTapGesture) return @"TwoFingerTap";
    return @"Unknown";
}

- (CGPoint)normalizedOffsetForTranslation:(CGPoint)translation viewSize:(CGSize)viewSize {
    CGFloat normalizedOffsetX = viewSize.width > 0 ? translation.x / viewSize.width : 0;
    CGFloat normalizedOffsetY = viewSize.height > 0 ? translation.y / viewSize.height : 0;
    return CGPointMake(MAX(-1.0, MIN(1.0, normalizedOffsetX)), MAX(-1.0, MIN(1.0, normalizedOffsetY)));
}

#pragma mark - Delegate Notification Helpers

- (void)notifyDelegateWithDragState:(NSString *)state location:(CGPoint)location viewSize:(CGSize)viewSize offset:(CGPoint)offset {
    if ([self.delegate respondsToSelector:@selector(didDragWithState:location:viewSize:offset:)]) {
        [self.delegate didDragWithState:state location:location viewSize:viewSize offset:offset];
    } else if ([self.delegate respondsToSelector:@selector(didDragWithState:location:viewSize:)]) {
        [self.delegate didDragWithState:state location:location viewSize:viewSize];
    }
    [self sendDragNotificationWithState:state location:location viewSize:viewSize offset:offset];
}

- (void)notifyDelegateWithNormalizedOffset:(CGPoint)normalizedOffset viewSize:(CGSize)viewSize isEnd:(BOOL)isEnd {
    if (isEnd) {
        if ([self.delegate respondsToSelector:@selector(didDragEndWithNormalizedOffset:viewSize:)]) {
            [self.delegate didDragEndWithNormalizedOffset:normalizedOffset viewSize:viewSize];
        }
        [self sendDragEndNotificationWithNormalizedOffset:normalizedOffset viewSize:viewSize];
    } else {
        if ([self.delegate respondsToSelector:@selector(didDragWithNormalizedOffset:viewSize:)]) {
            [self.delegate didDragWithNormalizedOffset:normalizedOffset viewSize:viewSize];
        }
        [self sendDragOffsetNotificationWithNormalizedOffset:normalizedOffset viewSize:viewSize];
    }
}

#pragma mark - Double-Tap-and-Hold Edge Auto-Glide (Continuous Pan/Drag at Screen Edges)

- (CGPoint)selectionEdgeGlideVelocityForLocation:(CGPoint)location viewSize:(CGSize)viewSize {
    if (viewSize.width <= 1.0 || viewSize.height <= 1.0) {
        return CGPointZero;
    }
    UIWindow *win = [self getSDLWindow];
    UIEdgeInsets safe = win ? win.safeAreaInsets : UIEdgeInsetsZero;

    // Account softly for Dynamic Island / home indicator so the thumb doesn't have to crush into bezels
    CGFloat leftEdge = MAX(0.0, safe.left * 0.5);
    CGFloat rightEdge = viewSize.width - MAX(0.0, safe.right * 0.5);
    CGFloat topEdge = MAX(0.0, safe.top * 0.6);
    CGFloat bottomEdge = viewSize.height - MAX(0.0, safe.bottom * 0.5);

    const CGFloat kEdgeZone = 44.0;
    const CGFloat kMinSpeed = 36.0;  // pt/s when entering edge zone (gentle & controllable)
    const CGFloat kMaxSpeed = 180.0; // pt/s when held right against the screen edge

    CGFloat vx = 0.0;
    CGFloat vy = 0.0;

    CGFloat distLeft = location.x - leftEdge;
    CGFloat distRight = rightEdge - location.x;
    CGFloat distTop = location.y - topEdge;
    CGFloat distBottom = bottomEdge - location.y;

    if (distLeft < kEdgeZone) {
        CGFloat t = MAX(0.0, MIN(1.0, 1.0 - (distLeft / kEdgeZone)));
        vx = -(kMinSpeed + (kMaxSpeed - kMinSpeed) * (t * t));
    } else if (distRight < kEdgeZone) {
        CGFloat t = MAX(0.0, MIN(1.0, 1.0 - (distRight / kEdgeZone)));
        vx = (kMinSpeed + (kMaxSpeed - kMinSpeed) * (t * t));
    }

    if (distTop < kEdgeZone) {
        CGFloat t = MAX(0.0, MIN(1.0, 1.0 - (distTop / kEdgeZone)));
        vy = -(kMinSpeed + (kMaxSpeed - kMinSpeed) * (t * t));
    } else if (distBottom < kEdgeZone) {
        CGFloat t = MAX(0.0, MIN(1.0, 1.0 - (distBottom / kEdgeZone)));
        vy = (kMinSpeed + (kMaxSpeed - kMinSpeed) * (t * t));
    }

    return CGPointMake(vx, vy);
}

- (void)stopSelectionEdgeGlide {
    [self.selectionEdgeGlideTimer invalidate];
    self.selectionEdgeGlideTimer = nil;
    self.selectionEdgeGlideLastTick = 0;
}

- (void)updateSelectionEdgeGlideWithLocation:(CGPoint)location viewSize:(CGSize)viewSize {
    if (!self.isSelectionDragging || !self.isDragging || !ScrcpyIsDesktopDeviceType(self.currentDeviceType)) {
        [self stopSelectionEdgeGlide];
        return;
    }

    self.selectionDragLastLocation = location;
    self.selectionDragLastViewSize = viewSize;

    CGPoint vel = [self selectionEdgeGlideVelocityForLocation:location viewSize:viewSize];
    if (fabs(vel.x) < 0.1 && fabs(vel.y) < 0.1) {
        [self stopSelectionEdgeGlide];
        return;
    }

    if (!self.selectionEdgeGlideTimer) {
        self.selectionEdgeGlideLastTick = CACurrentMediaTime();
        __weak typeof(self) weakSelf = self;
        self.selectionEdgeGlideTimer = [NSTimer scheduledTimerWithTimeInterval:(1.0 / 30.0) repeats:YES block:^(NSTimer * _Nonnull timer) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                [timer invalidate];
                return;
            }
            [strongSelf handleSelectionEdgeGlideTick];
        }];
    }
}

- (void)handleSelectionEdgeGlideTick {
    if (!self.isSelectionDragging || !self.isDragging || !ScrcpyIsDesktopDeviceType(self.currentDeviceType)) {
        [self stopSelectionEdgeGlide];
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval dt = (self.selectionEdgeGlideLastTick > 0) ? (now - self.selectionEdgeGlideLastTick) : (1.0 / 30.0);
    self.selectionEdgeGlideLastTick = now;
    dt = MAX(0.005, MIN(0.08, dt));

    CGPoint vel = [self selectionEdgeGlideVelocityForLocation:self.selectionDragLastLocation
                                                     viewSize:self.selectionDragLastViewSize];
    if (fabs(vel.x) < 0.1 && fabs(vel.y) < 0.1) {
        [self stopSelectionEdgeGlide];
        return;
    }

    CGPoint stepPt = CGPointMake(vel.x * (CGFloat)dt, vel.y * (CGFloat)dt);
    self.currentDragOffset = CGPointMake(self.currentDragOffset.x + stepPt.x,
                                         self.currentDragOffset.y + stepPt.y);
    CGPoint normalizedDelta = [self normalizedOffsetForTranslation:stepPt viewSize:self.selectionDragLastViewSize];
    [self sendIncrementalDragOffset:normalizedDelta viewSize:self.selectionDragLastViewSize];
}

#pragma mark - Drag Gesture Handler

- (void)handleDrag:(UIPanGestureRecognizer *)gesture {
    LOG_POSITION(@"🎯 [ScrcpyMenuView] handleDrag called - state: %ld, deviceType: %ld", (long)gesture.state, (long)self.currentDeviceType);

    if (!ScrcpyIsDesktopDeviceType(self.currentDeviceType)) {
        LOG_POSITION(@"⚠️ [ScrcpyMenuView] handleDrag ignored - not desktop device");
        return;
    }

    CGPoint location = [gesture locationInView:gesture.view];
    CGSize viewSize = gesture.view.bounds.size;

    LOG_POSITION(@"🎯 VNC Single-finger drag gesture - state: %ld, location: (%.1f, %.1f)",
                 (long)gesture.state, location.x, location.y);

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            self.dragStartLocation = location;
            self.currentDragOffset = CGPointZero;
            self.smoothedDragSpeed = 0.0;
            self.isDragging = YES;
            // Zero out UIKit's ~8-10pt pan recognition deadzone jump so micro-positioning
            // onto thin 4-8px window borders never teleports the cursor 40-60 remote pixels.
            [gesture setTranslation:CGPointZero inView:gesture.view];

            if (self.armedForSelectionDrag) {
                // Discard deferred Tap #1 so Windows receives a pure Left-Down -> Drag -> Left-Up
                // (drags files/icons/windows cleanly AND selects text character-by-character).
                [self discardDeferredFirstTapClick];
                self.armedForSelectionDrag = NO;
                self.isSelectionDragging = YES;
                self.lastSingleTapTime = 0;
                UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
                [haptic impactOccurred];
                [self showSelectionDragIndicatorInWindow:[self getSDLWindow]];
            } else {
                // If a deferred Tap #1 was somehow still pending, flush it before cursor moves away
                if (self.hasDeferredFirstTapClick) {
                    [self flushDeferredFirstTapClick];
                }
                self.isSelectionDragging = NO;
            }

            LOG_POSITION(@"🎯 VNC Single-finger drag began - start location: (%.1f, %.1f), viewSize: (%.1f, %.1f), selectionDrag: %@",
                         location.x, location.y, viewSize.width, viewSize.height, self.isSelectionDragging ? @"YES" : @"NO");

            [self notifyDelegateWithDragState:kDragStateBegan location:location viewSize:viewSize offset:self.currentDragOffset];
            [self updateSelectionEdgeGlideWithLocation:location viewSize:viewSize];
            break;
        }

        case UIGestureRecognizerStateChanged: {
            CGPoint velocity = [gesture velocityInView:gesture.view];
            CGPoint stepPt = [gesture translationInView:gesture.view];
            [gesture setTranslation:CGPointZero inView:gesture.view];
            CGFloat rawSpeed = hypot(velocity.x, velocity.y);
            self.smoothedDragSpeed = (self.smoothedDragSpeed <= 0.1)
                ? rawSpeed
                : (0.55 * self.smoothedDragSpeed + 0.45 * rawSpeed);
            CGFloat gain = ScrcpyTrackpadGainForSpeed(self.smoothedDragSpeed);
            CGPoint scaledStep = CGPointMake(stepPt.x * gain, stepPt.y * gain);
            self.currentDragOffset = CGPointMake(self.currentDragOffset.x + scaledStep.x,
                                                 self.currentDragOffset.y + scaledStep.y);
            CGPoint normalizedDelta = [self normalizedOffsetForTranslation:scaledStep viewSize:viewSize];

            [self notifyDelegateWithDragState:kDragStateChanged location:location viewSize:viewSize offset:self.currentDragOffset];
            [self sendIncrementalDragOffset:normalizedDelta viewSize:viewSize];
            [self updateSelectionEdgeGlideWithLocation:location viewSize:viewSize];
            break;
        }

        case UIGestureRecognizerStateEnded: {
            [self stopSelectionEdgeGlide];
            CGPoint velocity = [gesture velocityInView:gesture.view];
            CGPoint stepPt = [gesture translationInView:gesture.view];
            [gesture setTranslation:CGPointZero inView:gesture.view];
            CGFloat rawSpeed = hypot(velocity.x, velocity.y);
            self.smoothedDragSpeed = (self.smoothedDragSpeed <= 0.1)
                ? rawSpeed
                : (0.55 * self.smoothedDragSpeed + 0.45 * rawSpeed);
            CGFloat gain = ScrcpyTrackpadGainForSpeed(self.smoothedDragSpeed);
            CGPoint scaledStep = CGPointMake(stepPt.x * gain, stepPt.y * gain);
            self.currentDragOffset = CGPointMake(self.currentDragOffset.x + scaledStep.x,
                                                 self.currentDragOffset.y + scaledStep.y);
            self.totalDragOffset = CGPointMake(self.totalDragOffset.x + self.currentDragOffset.x,
                                               self.totalDragOffset.y + self.currentDragOffset.y);
            CGPoint normalizedDelta = [self normalizedOffsetForTranslation:scaledStep viewSize:viewSize];

            if (fabs(scaledStep.x) > 0.001 || fabs(scaledStep.y) > 0.001) {
                [self sendIncrementalDragOffset:normalizedDelta viewSize:viewSize];
            }
            [self notifyDelegateWithDragState:kDragStateEnded location:location viewSize:viewSize offset:self.currentDragOffset];

            self.isDragging = NO;
            self.armedForSelectionDrag = NO;
            if (self.isSelectionDragging) {
                self.isSelectionDragging = NO;
                [self hideSelectionDragIndicator];
            }
            LOG_POSITION(@"🎯 VNC Single-finger drag ended - isDragging reset to: %@", self.isDragging ? @"YES" : @"NO");
            break;
        }

        case UIGestureRecognizerStateCancelled: {
            [self stopSelectionEdgeGlide];
            self.currentDragOffset = CGPointZero;

            LOG_POSITION(@"🎯 VNC Single-finger drag cancelled - location: (%.1f, %.1f)", location.x, location.y);

            [self notifyDelegateWithDragState:kDragStateCancelled location:location viewSize:viewSize offset:self.currentDragOffset];

            self.isDragging = NO;
            self.armedForSelectionDrag = NO;
            if (self.isSelectionDragging) {
                self.isSelectionDragging = NO;
                [self hideSelectionDragIndicator];
            }
            LOG_POSITION(@"🎯 VNC Single-finger drag cancelled - isDragging reset to: %@", self.isDragging ? @"YES" : @"NO");
            break;
        }

        default:
            break;
    }
}

#pragma mark - Scroll Gesture Handler

- (void)handleScroll:(UIPanGestureRecognizer *)gesture {
    if (!ScrcpyIsDesktopDeviceType(self.currentDeviceType)) {
        return;
    }

    CGPoint location = [gesture locationInView:gesture.view];
    CGSize viewSize = gesture.view.bounds.size;

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            [self flushDeferredFirstTapClick];
            self.armedForSelectionDrag = NO;
            self.lastSingleTapTime = 0;
            if (self.twoFingerMode == ScrcpyTwoFingerModePinch) {
                return;
            }
            self.dragStartLocation = location;
            self.currentDragOffset = CGPointZero;
            self.scrollBaselineTranslation = CGPointZero;
            // Wait inside deadzone until intent clearly locks to Scroll vs Pinch
            break;
        }

        case UIGestureRecognizerStateChanged: {
            if (self.twoFingerMode == ScrcpyTwoFingerModePinch) {
                return;
            }

            CGPoint translation = [gesture translationInView:gesture.view];

            if (self.twoFingerMode == ScrcpyTwoFingerModeUndecided) {
                CGFloat panDist = hypot(translation.x, translation.y);
                CGFloat effectivePendingScale = (self.pinchPendingScale > 0.01) ? self.pinchPendingScale : 1.0;
                CGFloat pinchDelta = fabs(effectivePendingScale - 1.0);

                // Lock exclusively to Scroll when both fingers translate >= 16pt in parallel
                if (panDist >= 16.0 && pinchDelta < 0.075) {
                    self.twoFingerMode = ScrcpyTwoFingerModeScroll;
                    self.isScrolling = YES;
                    self.isPinching = NO;
                    self.scrollBaselineTranslation = translation;
                    [self sendScrollNotificationWithState:kDragStateBegan
                                                  location:location
                                                  viewSize:viewSize
                                                    offset:CGPointZero];
                }
                return;
            }

            // Locked to Scroll: subtract baseline so scrolling starts smoothly from 0
            CGPoint adjusted = CGPointMake(translation.x - self.scrollBaselineTranslation.x,
                                           translation.y - self.scrollBaselineTranslation.y);
            self.currentDragOffset = adjusted;

            [self sendScrollNotificationWithState:kDragStateChanged
                                          location:location
                                          viewSize:viewSize
                                            offset:adjusted];
            break;
        }

        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            BOOL wasScrollMode = (self.twoFingerMode == ScrcpyTwoFingerModeScroll);
            if (wasScrollMode) {
                CGPoint translation = [gesture translationInView:gesture.view];
                CGPoint adjusted = (gesture.state == UIGestureRecognizerStateEnded)
                    ? CGPointMake(translation.x - self.scrollBaselineTranslation.x,
                                  translation.y - self.scrollBaselineTranslation.y)
                    : CGPointZero;
                self.currentDragOffset = adjusted;

                [self sendScrollNotificationWithState:(gesture.state == UIGestureRecognizerStateEnded ? kDragStateEnded : kDragStateCancelled)
                                              location:location
                                              viewSize:viewSize
                                                offset:adjusted];
            }

            self.isScrolling = NO;
            [self resetTwoFingerModeIfIdle];
            break;
        }

        default:
            break;
    }
}

#pragma mark - Notification Helpers

- (void)sendDragNotificationWithState:(NSString *)state location:(CGPoint)location viewSize:(CGSize)viewSize offset:(CGPoint)offset {
    NSDictionary *userInfo = @{
        kKeyState: state,
        kKeyLocation: [NSValue valueWithCGPoint:location],
        kKeyViewSize: [NSValue valueWithCGSize:viewSize],
        kKeyOffset: [NSValue valueWithCGPoint:offset],
        @"isLeftButtonHeld": @(self.isSelectionDragging)
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCDrag object:nil userInfo:userInfo];
}

- (void)sendIncrementalDragOffset:(CGPoint)normalizedDelta viewSize:(CGSize)viewSize {
    NSDictionary *userInfo = @{
        kKeyNormalizedOffset: [NSValue valueWithCGPoint:normalizedDelta],
        kKeyViewSize: [NSValue valueWithCGSize:viewSize],
        kKeyZoomScale: @(self.currentZoomScale),
        @"isIncremental": @YES
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCDragOffset object:nil userInfo:userInfo];
}

- (void)sendDragOffsetNotificationWithNormalizedOffset:(CGPoint)normalizedOffset viewSize:(CGSize)viewSize {
    NSDictionary *userInfo = @{
        kKeyNormalizedOffset: [NSValue valueWithCGPoint:normalizedOffset],
        kKeyViewSize: [NSValue valueWithCGSize:viewSize],
        kKeyZoomScale: @(self.currentZoomScale)
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCDragOffset object:nil userInfo:userInfo];
}

- (void)sendDragEndNotificationWithNormalizedOffset:(CGPoint)normalizedOffset viewSize:(CGSize)viewSize {
    NSDictionary *userInfo = @{
        kKeyNormalizedOffset: [NSValue valueWithCGPoint:normalizedOffset],
        kKeyViewSize: [NSValue valueWithCGSize:viewSize],
        kKeyZoomScale: @(self.currentZoomScale)
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCDragOffset object:nil userInfo:userInfo];
}

- (void)sendScrollNotificationWithState:(NSString *)state location:(CGPoint)location viewSize:(CGSize)viewSize offset:(CGPoint)offset {
    CGFloat normalizedOffsetX = MAX(-1.0, MIN(1.0, offset.x / viewSize.width));
    CGFloat normalizedOffsetY = MAX(-1.0, MIN(1.0, offset.y / viewSize.height));
    CGPoint normalizedOffset = CGPointMake(normalizedOffsetX, normalizedOffsetY);

    LOG_POSITION(@"📜 [ScrcpyMenuView] Sending scroll notification - state: %@, offset: (%.1f, %.1f), normalized: (%.3f, %.3f)",
                 state, offset.x, offset.y, normalizedOffset.x, normalizedOffset.y);

    NSDictionary *userInfo = @{
        kKeyState: state,
        kKeyLocation: [NSValue valueWithCGPoint:location],
        kKeyViewSize: [NSValue valueWithCGSize:viewSize],
        kKeyOffset: [NSValue valueWithCGPoint:offset],
        kKeyNormalizedOffset: [NSValue valueWithCGPoint:normalizedOffset],
        kKeyZoomScale: @(self.currentZoomScale),
        kKeyType: kMouseEventTypeScroll
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCScrollEvent object:nil userInfo:userInfo];
}

#pragma mark - VNC Touch Event Forwarding

- (void)forwardTouchAsMouseMoveToVNC:(CGPoint)location {
    self.touchStartTime = [[NSDate date] timeIntervalSince1970];
    self.touchStartLocation = location;
    self.isDragging = NO;

    NSLog(@"🎯 [ScrcpyMenuView] Touch began at (%.1f, %.1f), forwarding as mouse move", location.x, location.y);

    NSDictionary *userInfo = @{
        kKeyType: kMouseEventTypeMove,
        kKeyLocation: [NSValue valueWithCGPoint:location],
        kKeyViewSize: [NSValue valueWithCGSize:self.bounds.size]
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCMouseEvent object:nil userInfo:userInfo];
}

- (void)forwardTouchAsMouseDragToVNC:(CGPoint)location {
    CGFloat deltaX = location.x - self.touchStartLocation.x;
    CGFloat deltaY = location.y - self.touchStartLocation.y;
    CGFloat distance = sqrt(deltaX * deltaX + deltaY * deltaY);

    const CGFloat dragThreshold = 5.0;
    if (distance > dragThreshold) {
        if (!self.isDragging) {
            self.isDragging = YES;
            NSLog(@"🎯 [ScrcpyMenuView] Drag started at (%.1f, %.1f)", self.touchStartLocation.x, self.touchStartLocation.y);

            NSDictionary *userInfo = @{
                kKeyType: kMouseEventTypeDragStart,
                kKeyLocation: [NSValue valueWithCGPoint:self.touchStartLocation],
                kKeyViewSize: [NSValue valueWithCGSize:self.bounds.size]
            };
            [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCMouseEvent object:nil userInfo:userInfo];
        }

        NSLog(@"🎯 [ScrcpyMenuView] Dragging to (%.1f, %.1f)", location.x, location.y);

        NSDictionary *userInfo = @{
            kKeyType: kMouseEventTypeDrag,
            kKeyLocation: [NSValue valueWithCGPoint:location],
            kKeyViewSize: [NSValue valueWithCGSize:self.bounds.size]
        };
        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCMouseEvent object:nil userInfo:userInfo];
    } else {
        [self forwardTouchAsMouseMoveToVNC:location];
    }
}

- (void)forwardTouchEndAsMouseEventToVNC:(CGPoint)location withTouch:(UITouch *)touch {
    NSTimeInterval currentTime = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval touchDuration = currentTime - self.touchStartTime;

    CGFloat deltaX = location.x - self.touchStartLocation.x;
    CGFloat deltaY = location.y - self.touchStartLocation.y;
    CGFloat distance = sqrt(deltaX * deltaX + deltaY * deltaY);

    const CGFloat clickThreshold = 5.0;
    const NSTimeInterval clickTimeThreshold = 0.5;

    if (self.isDragging) {
        NSLog(@"🎯 [ScrcpyMenuView] Drag ended at (%.1f, %.1f)", location.x, location.y);

        NSDictionary *userInfo = @{
            kKeyType: kMouseEventTypeDragEnd,
            kKeyLocation: [NSValue valueWithCGPoint:location],
            kKeyViewSize: [NSValue valueWithCGSize:self.bounds.size]
        };
        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCMouseEvent object:nil userInfo:userInfo];

        self.isDragging = NO;
    } else if (distance <= clickThreshold && touchDuration <= clickTimeThreshold) {
        BOOL isRightClick = (touch.tapCount == 2);

        NSLog(@"🎯 [ScrcpyMenuView] %@ click at (%.1f, %.1f), duration: %.3fs, distance: %.1f",
              isRightClick ? kLogLabelRight : kLogLabelLeft, location.x, location.y, touchDuration, distance);

        NSDictionary *userInfo = @{
            kKeyType: kMouseEventTypeClick,
            kKeyLocation: [NSValue valueWithCGPoint:location],
            kKeyIsRightClick: @(isRightClick),
            kKeyViewSize: [NSValue valueWithCGSize:self.bounds.size]
        };
        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCMouseEvent object:nil userInfo:userInfo];
    } else {
        NSLog(@"🎯 [ScrcpyMenuView] Touch ended without click or drag (duration: %.3fs, distance: %.1f)", touchDuration, distance);
    }

    self.isDragging = NO;
    self.touchStartTime = 0;
    self.touchStartLocation = CGPointZero;
}

- (void)forwardTouchCancelToVNC:(CGPoint)location {
    if (self.isDragging) {
        NSLog(@"🎯 [ScrcpyMenuView] Touch cancelled during drag at (%.1f, %.1f)", location.x, location.y);

        NSDictionary *userInfo = @{
            kKeyType: kMouseEventTypeDragEnd,
            kKeyLocation: [NSValue valueWithCGPoint:location],
            kKeyViewSize: [NSValue valueWithCGSize:self.bounds.size]
        };
        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCMouseEvent object:nil userInfo:userInfo];
    }

    self.isDragging = NO;
    self.touchStartTime = 0;
    self.touchStartLocation = CGPointZero;
}

#pragma mark - UIGestureRecognizerDelegate

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    LOG_POSITION(@"🤝 [ScrcpyMenuView] shouldRecognizeSimultaneously - gesture1: %@, gesture2: %@",
                 gestureRecognizer.class, otherGestureRecognizer.class);

    // During drag or scroll, prevent tap gestures from recognizing simultaneously
    if (self.isDragging || self.isScrolling) {
        if (gestureRecognizer == self.vncTapGesture || gestureRecognizer == self.vncTwoFingerTapGesture ||
            otherGestureRecognizer == self.vncTapGesture || otherGestureRecognizer == self.vncTwoFingerTapGesture) {
            return NO;
        }
    }

    // Two-finger scroll and single-finger drag are mutually exclusive
    if ((gestureRecognizer == self.scrollGesture && otherGestureRecognizer == self.dragGesture) ||
        (gestureRecognizer == self.dragGesture && otherGestureRecognizer == self.scrollGesture)) {
        LOG_POSITION(@"⛔ [ScrcpyMenuView] Preventing simultaneous drag and scroll");
        return NO;
    }

    // Tap gestures don't work with drag gestures
    if ((gestureRecognizer == self.vncTapGesture && (otherGestureRecognizer == self.dragGesture || otherGestureRecognizer == self.scrollGesture)) ||
        ((gestureRecognizer == self.dragGesture || gestureRecognizer == self.scrollGesture) && otherGestureRecognizer == self.vncTapGesture)) {
        return NO;
    }

    // Two-finger tap doesn't work with drag or scroll
    if ((gestureRecognizer == self.vncTwoFingerTapGesture && (otherGestureRecognizer == self.dragGesture || otherGestureRecognizer == self.scrollGesture)) ||
        ((gestureRecognizer == self.dragGesture || gestureRecognizer == self.scrollGesture) && otherGestureRecognizer == self.vncTwoFingerTapGesture)) {
        return NO;
    }

    // Allow scroll and pinch to compete
    if ((gestureRecognizer == self.scrollGesture && otherGestureRecognizer == self.pinchGesture) ||
        (gestureRecognizer == self.pinchGesture && otherGestureRecognizer == self.scrollGesture)) {
        LOG_POSITION(@"🤝 [ScrcpyMenuView] Allowing scroll and pinch to compete");
        return YES;
    }

    // Allow pinch and single-finger drag together
    if ((gestureRecognizer == self.pinchGesture && otherGestureRecognizer == self.dragGesture) ||
        (gestureRecognizer == self.dragGesture && otherGestureRecognizer == self.pinchGesture)) {
        return YES;
    }

    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    // While the secondary shortcuts panel is open, disable window-level desktop gestures so
    // sliders/buttons inside vncShortcutsPanel work smoothly and tapping outside cleanly hits
    // maskView to auto-dismiss without leaking stray clicks/drags to the remote desktop.
    if (self.isShortcutsPanelVisible) {
        return NO;
    }

    // Never steal touches belonging to the keyboard input bar, floating orb, expanded toolbar, or VNC shortcuts panel
    UIView *touchedView = touch.view;
    if (touchedView) {
        // Ignore touches inside ScrcpyInputMaskView's keyboard accessory toolbar or floating FPS/stats HUD
        UIView *ancestor = touchedView;
        while (ancestor) {
            NSString *clsName = NSStringFromClass([ancestor class]);
            if ([clsName isEqualToString:@"ScrcpyInputMaskView"] || [clsName isEqualToString:@"ScrcpyStatsHUDView"]) {
                return NO;
            }
            ancestor = ancestor.superview;
        }
        if (self.vncShortcutsPanel && !self.vncShortcutsPanel.hidden &&
            (touchedView == self.vncShortcutsPanel || [touchedView isDescendantOfView:self.vncShortcutsPanel])) {
            return NO;
        }
        if (self.vncScrollStripView && !self.vncScrollStripView.hidden &&
            (touchedView == self.vncScrollStripView || [touchedView isDescendantOfView:self.vncScrollStripView])) {
            return NO;
        }
    }
    if (self.isScrollStripVisible && self.vncScrollStripView && !self.vncScrollStripView.hidden && self.vncScrollStripView.superview) {
        CGPoint ptInStrip = [touch locationInView:self.vncScrollStripView];
        if (CGRectContainsPoint(CGRectInset(self.vncScrollStripView.bounds, -6.0, -6.0), ptInStrip)) {
            return NO;
        }
    }
    if (touchedView) {
        if (self.isExpanded && self.menuView && !self.menuView.hidden &&
            (touchedView == self.menuView || [touchedView isDescendantOfView:self.menuView])) {
            return NO;
        }
        if (self.capsuleView && (touchedView == self.capsuleView || [touchedView isDescendantOfView:self.capsuleView])) {
            return NO;
        }
    }

    // Arm double-tap-and-hold-drag (file/window drag & text selection) when a 2nd single-finger touch
    // lands within the user's configured interval.
    // NOTE: Do NOT reset armedForSelectionDrag when scrollGesture/pinchGesture receives a 1-finger touch here,
    // because UIKit invokes shouldReceiveTouch: on ALL window gesture recognizers for every finger-down!
    // Two-finger cancellation is handled cleanly in handleScroll:/handleVNCPinch: Began instead.
    if (gestureRecognizer == self.dragGesture && touch.phase == UITouchPhaseBegan &&
        ScrcpyIsDesktopDeviceType(self.currentDeviceType)) {
        CFTimeInterval dt = CACurrentMediaTime() - self.lastSingleTapTime;
        CFTimeInterval maxInterval = ScrcpyVNCDoubleTapInterval();
        CGPoint pt = [touch locationInView:gestureRecognizer.view];
        CGFloat dist = hypot(pt.x - self.lastSingleTapLocation.x, pt.y - self.lastSingleTapLocation.y);
        // 严格按用户在设置中自定义的双击间隔（默认 280ms，范围 120~600ms）判定，
        // 不再额外混用系统 touch.tapCount（约 350ms 固定阈值），确保调短间隔后即时生效不误触。
        BOOL isSecondTouchInWindow = (self.lastSingleTapTime > 0 && dt >= 0.01 && dt <= maxInterval && dist <= 80.0);
        self.armedForSelectionDrag = isSecondTouchInWindow;
        if (isSecondTouchInWindow) {
            // Pause the deferred Tap #1 timer immediately so holding finger #2 before moving never fires Tap #1
            [self cancelDeferredFirstTapTimerOnly];
            self.armedDragSecondTouch = touch;
            [self scheduleArmedTouchFallbackCheckWithRemainingAttempts:25];
        } else if (self.hasDeferredFirstTapClick) {
            // Touch landed outside the double-tap window/radius: flush Tap #1 now before cursor moves
            [self flushDeferredFirstTapClick];
        }
    }

    LOG_POSITION(@"🐆 [ScrcpyMenuView] shouldReceiveTouch - gesture: %@, isDragging: %@, isScrolling: %@, deviceType: %ld",
                 gestureRecognizer.class, self.isDragging ? @"YES" : @"NO", self.isScrolling ? @"YES" : @"NO", (long)self.currentDeviceType);

    // Block tap gestures during drag or scroll
    if (self.isDragging || self.isScrolling) {
        if (gestureRecognizer == self.vncTapGesture || gestureRecognizer == self.vncTwoFingerTapGesture) {
            NSLog(@"🚫 [ScrcpyMenuView] Blocking tap gesture during drag/scroll");
            return NO;
        }
    }

    // Block single-finger drag during scroll
    if (self.isScrolling && gestureRecognizer == self.dragGesture) {
        NSLog(@"🚫 [ScrcpyMenuView] Blocking single-finger drag during scroll");
        return NO;
    }

    // Suppress scroll while actively pinching so two-finger zoom never fights scroll wheel
    if (self.isPinching && gestureRecognizer == self.scrollGesture) {
        return NO;
    }

    // Block two-finger scroll during single-finger drag
    if (self.isDragging && gestureRecognizer == self.scrollGesture) {
        NSLog(@"🚫 [ScrcpyMenuView] Blocking two-finger scroll during drag");
        return NO;
    }

    // Ensure desktop gestures only respond for VNC / RDP devices
    if ([self isVNCGesture:gestureRecognizer]) {
        BOOL shouldReceive = ScrcpyIsDesktopDeviceType(self.currentDeviceType);
        LOG_POSITION(@"🔍 [ScrcpyMenuView] Desktop gesture %@ shouldReceive: %@",
                     [self gestureNameForRecognizer:gestureRecognizer], shouldReceive ? @"YES" : @"NO");
        return shouldReceive;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRequireFailureOfGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    LOG_POSITION(@"⏳ [ScrcpyMenuView] shouldRequireFailure - gesture: %@, waitFor: %@",
                 gestureRecognizer.class, otherGestureRecognizer.class);

    // Let non-tap gestures wait for tap to fail
    if (otherGestureRecognizer == self.vncTapGesture) {
        if (gestureRecognizer != self.dragGesture && gestureRecognizer != self.scrollGesture) {
            LOG_POSITION(@"⏳ [ScrcpyMenuView] Gesture %@ will wait for tap to fail", gestureRecognizer.class);
            return YES;
        }
    }

    // Let pinch and scroll compete naturally
    if (gestureRecognizer == self.pinchGesture && otherGestureRecognizer == self.scrollGesture) {
        LOG_POSITION(@"🤝 [ScrcpyMenuView] Pinch and scroll gestures compete naturally");
        return NO;
    }

    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return NO;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    // Smart detection based on gesture characteristics
    if (gestureRecognizer == self.pinchGesture || gestureRecognizer == self.scrollGesture) {
        if (gestureRecognizer == self.pinchGesture && self.isScrolling) {
            if (gestureRecognizer.numberOfTouches >= 2) {
                LOG_POSITION(@"🤔 [ScrcpyMenuView] Pinch gesture wants to start during scroll - allowing competition");
            }
            return YES;
        }

        if (gestureRecognizer == self.scrollGesture && self.pinchGesture.state == UIGestureRecognizerStateChanged) {
            LOG_POSITION(@"🤔 [ScrcpyMenuView] Scroll gesture wants to start during pinch - allowing competition");
            return YES;
        }
    }

    return YES;
}

@end
