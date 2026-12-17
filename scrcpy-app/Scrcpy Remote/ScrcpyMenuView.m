//
//  ScrcpyMenuView.m
//  Scrcpy Remote
//
//  Core implementation of ScrcpyMenuView
//

#import "ScrcpyMenuView.h"
#import "ScrcpyMenuView+Private.h"
#import "ScrcpyMenuView+VNCGestures.h"
#import "Scrcpy_Remote-Swift.h"
#import "ScrcpyMenuMaskView.h"
#import "ScrcpyConstants.h"
#import <SDL3/SDL_system.h>
#import <SDL3/SDL_mouse.h>
#import "ScrcpyADBClient.h"
#import "ScrcpyVNCClient.h"

extern float VNCRuntimeGetMouseSensitivity(void);
extern void VNCRuntimeSetMouseSensitivity(float sensitivity);
extern float VNCRuntimeGetScrollSpeed(void);
extern void VNCRuntimeSetScrollSpeed(float speed);
extern int VNCRuntimeGetQualityModePreference(void);
extern void VNCRuntimeSetQualityModePreference(int mode);
extern NSString * const ScrcpyVNCQualityModeDidChangeNotification;

// Floating Orb Constants (Draggable & Edge-Snapping)
static const CGFloat kCapsuleWidth = 44.0f;
static const CGFloat kCapsuleHeight = 44.0f;
static const CGFloat kCapsuleCornerRadius = 22.0f;
static const CGFloat kCapsuleHandleIconWidth = 20.0f;
static const CGFloat kCapsuleHandleIconHeight = 20.0f;
static const CGFloat kCapsuleHandleIconX = 12.0f;
static const CGFloat kCapsuleHandleIconY = 12.0f;
static const CGFloat kCapsuleEdgeInset = 12.0f;

// Overlay Opacity UserDefaults Keys (adjustable in Settings: 15% ~ 100%)
static NSString * const kToolbarOpacityDefaultsKey = @"settings.overlay.toolbar_opacity";
static NSString * const kScrollStripOpacityDefaultsKey = @"settings.overlay.scroll_strip_opacity";

static inline CGFloat ScrcpyToolbarOpacity(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:kToolbarOpacityDefaultsKey] == nil) {
        return 0.85;
    }
    double val = [defaults doubleForKey:kToolbarOpacityDefaultsKey];
    return (CGFloat)MAX(0.15, MIN(1.0, val));
}

static inline CGFloat ScrcpyScrollStripOpacity(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:kScrollStripOpacityDefaultsKey] == nil) {
        return 0.78;
    }
    double val = [defaults doubleForKey:kScrollStripOpacityDefaultsKey];
    return (CGFloat)MAX(0.15, MIN(1.0, val));
}

// Menu View Constants (Frosted Icon-Only Pill)
static const CGFloat kMenuHeight = 54.0f;
static const CGFloat kMenuCornerRadius = 27.0f;
static const CGFloat kMenuHorizontalPadding = 8.0f;
static const CGFloat kMenuVerticalSpacing = 10.0f;

// Button Constants
static const CGFloat kButtonWidth = 46.0f;
static const CGFloat kButtonHeight = 48.0f;
static const CGFloat kButtonSpacing = 2.0f;

// Animation Constants
static const CGFloat kAnimationDuration = 0.15f;
static const CGFloat kMenuAnimationDuration = 0.25f;
static const CGFloat kMenuAnimationDelay = 0.0f;
static const CGFloat kMenuAnimationSpringDamping = 0.6f;
static const CGFloat kMenuAnimationSpringVelocity = 0.5f;
static const CGFloat kFadeTimerInterval = 3.0f;

// Position Constants
static const CGFloat kDefaultPositionRatioX = 0.8f;
static const CGFloat kDefaultPositionRatioY = 0.8f;

// Dynamic Island avoidance constants
static const CGFloat kDynamicIslandWidth = 100.0f;

@interface ScrcpyMenuView () <ScrcpyMenuMaskViewDelegate, ScrcpyMenuViewDelegate>

@property (nonatomic, strong) ScrcpyMenuMaskView *maskView;

@end

@implementation ScrcpyMenuView

#pragma mark - Initialization

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _isExpanded = NO;
        _currentDeviceType = ScrcpyDeviceTypeADB;
        _currentZoomScale = 1.0;
        _gestureStartZoomScale = 1.0;
        _pinchPendingScale = 1.0;
        _twoFingerMode = ScrcpyTwoFingerModeUndecided;
        _dragStartLocation = CGPointZero;
        _currentDragOffset = CGPointZero;
        _totalDragOffset = CGPointZero;

        LOG_POSITION(@"Initializing menu view with frame: (%.1f, %.1f, %.1f, %.1f)",
                     frame.origin.x, frame.origin.y, frame.size.width, frame.size.height);

        self.userInteractionEnabled = YES;

        // Load saved position ratio or use default
        _positionRatio = [self loadPositionRatio];
        LOG_POSITION(@"Loaded position ratio: (%.3f, %.3f)", _positionRatio.x, _positionRatio.y);

        [self setupViews];
        [self setupGestures];
        [self startFadeTimer];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleOverlayOpacityDefaultsChanged:)
                                                     name:NSUserDefaultsDidChangeNotification
                                                   object:nil];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleVNCQualityModeExternalChange:)
                                                     name:ScrcpyVNCQualityModeDidChangeNotification
                                                   object:nil];

        // Set initial frame size based on capsule dimensions
        self.frame = CGRectMake(0, 0, kCapsuleWidth, kCapsuleHeight);

        // Initialize gesture states
        self.isDragging = NO;
        self.isScrolling = NO;
        self.currentZoomScale = 1.0;
        self.currentDragOffset = CGPointZero;
        self.totalDragOffset = CGPointZero;

        // Register for orientation change notifications
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(orientationDidChange:)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_fadeTimer invalidate];
    _fadeTimer = nil;
    [_zoomSnapDisplayLink invalidate];
    _zoomSnapDisplayLink = nil;
    [_selectionEdgeGlideTimer invalidate];
    _selectionEdgeGlideTimer = nil;

    // Clean up window-attached dismiss gestures and popups
    [self releaseAllHeldVNCModifiers];
    if (_menuDismissTapGesture && _menuDismissTapGesture.view) {
        [_menuDismissTapGesture.view removeGestureRecognizer:_menuDismissTapGesture];
    }
    [_menuView removeFromSuperview];
    [_vncShortcutsPanel removeFromSuperview];
    [_vncScrollStripView removeFromSuperview];

    // Clean up gestures
    [self removePinchGesture];
    [self removeDragGesture];
    [self removeTapGesture];
}

- (void)orientationDidChange:(NSNotification *)notification {
    LOG_POSITION(@"Device orientation changed, updating layout");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self updateLayout];
    });
}

#pragma mark - Position Management

- (CGPoint)loadPositionRatio {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    CGFloat savedRatioX = [defaults floatForKey:kUserDefaultsPositionRatioX];
    CGFloat savedRatioY = [defaults floatForKey:kUserDefaultsPositionRatioY];

    if (savedRatioX >= -1 && savedRatioX <= 1 && savedRatioY >= -1 && savedRatioY <= 1) {
        if (savedRatioX == 0 && savedRatioY == 0) {
            LOG_POSITION(@"No saved position, using default (%.3f, %.3f)", kDefaultPositionRatioX, kDefaultPositionRatioY);
            return CGPointMake(kDefaultPositionRatioX, kDefaultPositionRatioY);
        }
        LOG_POSITION(@"Using saved position ratio");
        return CGPointMake(savedRatioX, savedRatioY);
    } else {
        LOG_POSITION(@"Invalid saved position, using default (%.3f, %.3f)", kDefaultPositionRatioX, kDefaultPositionRatioY);
        return CGPointMake(kDefaultPositionRatioX, kDefaultPositionRatioY);
    }
}

- (void)savePositionRatio:(CGPoint)ratio {
    LOG_POSITION(@"Saving position ratio: (%.3f, %.3f)", ratio.x, ratio.y);
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setFloat:ratio.x forKey:kUserDefaultsPositionRatioX];
    [defaults setFloat:ratio.y forKey:kUserDefaultsPositionRatioY];
    [defaults synchronize];
}

- (void)updatePositionFromRatio {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    LOG_POSITION(@"updatePositionFromRatio called - Current ratio: (%.3f, %.3f)",
                 self.positionRatio.x, self.positionRatio.y);

    CGRect screenBounds = window.bounds;
    CGFloat screenWidth = screenBounds.size.width;
    CGFloat screenHeight = screenBounds.size.height;

    LOG_POSITION(@"Screen size: %.1f x %.1f", screenWidth, screenHeight);

    // Calculate screen center
    CGFloat screenCenterX = screenWidth / 2.0;
    CGFloat screenCenterY = screenHeight / 2.0;

    // Calculate reachable boundaries
    CGFloat minFrameX = 0;
    CGFloat maxFrameX = screenWidth - self.frame.size.width;
    CGFloat minFrameY = 0;
    CGFloat maxFrameY = screenHeight - self.frame.size.height;

    // Calculate the reachable center positions
    CGFloat minCenterX = minFrameX + self.frame.size.width / 2.0;
    CGFloat maxCenterX = maxFrameX + self.frame.size.width / 2.0;
    CGFloat minCenterY = minFrameY + self.frame.size.height / 2.0;
    CGFloat maxCenterY = maxFrameY + self.frame.size.height / 2.0;

    // Calculate maximum offsets from center
    CGFloat maxOffsetX = MAX(fabs(minCenterX - screenCenterX), fabs(maxCenterX - screenCenterX));
    CGFloat maxOffsetY = MAX(fabs(minCenterY - screenCenterY), fabs(maxCenterY - screenCenterY));

    LOG_POSITION(@"Screen center: (%.1f, %.1f), Max offsets: (%.1f, %.1f)",
                 screenCenterX, screenCenterY, maxOffsetX, maxOffsetY);

    // Calculate capsule center position using center-relative ratio
    CGFloat capsuleCenterX = screenCenterX + (maxOffsetX * self.positionRatio.x);
    CGFloat capsuleCenterY = screenCenterY + (maxOffsetY * self.positionRatio.y);

    LOG_POSITION(@"Target capsule center: (%.1f, %.1f)", capsuleCenterX, capsuleCenterY);

    // Convert center position to top-left corner position
    CGFloat x = capsuleCenterX - self.frame.size.width / 2.0;
    CGFloat y = capsuleCenterY - self.frame.size.height / 2.0;

    // Ensure position is within screen bounds
    CGFloat originalX = x, originalY = y;
    x = MAX(0, MIN(screenWidth - self.frame.size.width, x));
    y = MAX(0, MIN(screenHeight - self.frame.size.height, y));

    if (originalX != x || originalY != y) {
        LOG_POSITION(@"Position was clamped from (%.1f, %.1f) to (%.1f, %.1f)", originalX, originalY, x, y);
    }

    LOG_POSITION(@"Final position: (%.1f, %.1f)", x, y);

    // Update frame
    self.frame = CGRectMake(x, y, self.frame.size.width, self.frame.size.height);

    // Check for Dynamic Island overlap and adjust if necessary
    if ([self doesCapsuleOverlapDynamicIsland:window]) {
        LOG_POSITION(@"Position overlaps with Dynamic Island, adjusting...");
        CGPoint adjustedPosition = [self adjustPositionToAvoidDynamicIsland:window];
        self.frame = CGRectMake(adjustedPosition.x, adjustedPosition.y, self.frame.size.width, self.frame.size.height);
        LOG_POSITION(@"Position adjusted to: (%.1f, %.1f)", adjustedPosition.x, adjustedPosition.y);
    }
}

- (void)updateRatioFromPosition {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    LOG_POSITION(@"updateRatioFromPosition called - Current frame: (%.1f, %.1f, %.1f, %.1f)",
                 self.frame.origin.x, self.frame.origin.y, self.frame.size.width, self.frame.size.height);

    CGRect screenBounds = window.bounds;
    CGFloat screenWidth = screenBounds.size.width;
    CGFloat screenHeight = screenBounds.size.height;

    // Calculate screen center
    CGFloat screenCenterX = screenWidth / 2.0;
    CGFloat screenCenterY = screenHeight / 2.0;

    // Calculate current capsule center
    CGFloat capsuleCenterX = self.frame.origin.x + self.frame.size.width / 2.0;
    CGFloat capsuleCenterY = self.frame.origin.y + self.frame.size.height / 2.0;

    // Calculate reachable boundaries
    CGFloat minFrameX = 0;
    CGFloat maxFrameX = screenWidth - self.frame.size.width;
    CGFloat minFrameY = 0;
    CGFloat maxFrameY = screenHeight - self.frame.size.height;

    // Calculate the reachable center positions
    CGFloat minCenterX = minFrameX + self.frame.size.width / 2.0;
    CGFloat maxCenterX = maxFrameX + self.frame.size.width / 2.0;
    CGFloat minCenterY = minFrameY + self.frame.size.height / 2.0;
    CGFloat maxCenterY = maxFrameY + self.frame.size.height / 2.0;

    // Calculate maximum offsets from center
    CGFloat maxOffsetX = MAX(fabs(minCenterX - screenCenterX), fabs(maxCenterX - screenCenterX));
    CGFloat maxOffsetY = MAX(fabs(minCenterY - screenCenterY), fabs(maxCenterY - screenCenterY));

    LOG_POSITION(@"Screen center: (%.1f, %.1f), Capsule center: (%.1f, %.1f)", screenCenterX, screenCenterY, capsuleCenterX, capsuleCenterY);
    LOG_POSITION(@"Reachable center range - X: [%.1f, %.1f], Y: [%.1f, %.1f]", minCenterX, maxCenterX, minCenterY, maxCenterY);
    LOG_POSITION(@"Max offsets: (%.1f, %.1f)", maxOffsetX, maxOffsetY);

    // Calculate center-relative ratio
    CGFloat ratioX = 0;
    CGFloat ratioY = 0;

    if (maxOffsetX > 0) {
        ratioX = (capsuleCenterX - screenCenterX) / maxOffsetX;
        ratioX = MAX(-1, MIN(1, ratioX));
    }

    if (maxOffsetY > 0) {
        ratioY = (capsuleCenterY - screenCenterY) / maxOffsetY;
        ratioY = MAX(-1, MIN(1, ratioY));
    }

    LOG_POSITION(@"Calculated center-relative ratio: (%.3f, %.3f)", ratioX, ratioY);
    LOG_POSITION(@"Previous ratio was: (%.3f, %.3f)", self.positionRatio.x, self.positionRatio.y);

    // Store the center-relative ratio
    self.positionRatio = CGPointMake(ratioX, ratioY);
    [self savePositionRatio:self.positionRatio];

    LOG_POSITION(@"Stored new center-relative ratio: (%.3f, %.3f)", ratioX, ratioY);
}

#pragma mark - Liquid Glass Chrome Helper

static NSString * const kLiquidGlassSheenLayerName = @"ScrcpyLiquidGlassSheen";
static NSString * const kLiquidGlassRimLayerName = @"ScrcpyLiquidGlassRim";
static const NSInteger kMenuGlassBgTag = 9401;

- (void)applyLiquidGlassChromeToContainer:(UIView *)container cornerRadius:(CGFloat)radius {
    container.layer.cornerRadius = radius;
    container.clipsToBounds = YES;
    container.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];

    // 1. Real-time ultra-thin translucent optical blur
    UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    blurView.frame = container.bounds;
    blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blurView.userInteractionEnabled = NO;
    [container addSubview:blurView];

    // 2. Curved liquid lens inner specular sheen (top-to-bottom glossy refraction)
    CAGradientLayer *sheenLayer = [CAGradientLayer layer];
    sheenLayer.name = kLiquidGlassSheenLayerName;
    sheenLayer.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.34].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.07].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.00].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.12].CGColor
    ];
    sheenLayer.locations = @[@0.0, @0.38, @0.68, @1.0];
    sheenLayer.startPoint = CGPointMake(0.2, 0.0);
    sheenLayer.endPoint = CGPointMake(0.8, 1.0);
    [container.layer addSublayer:sheenLayer];

    // 3. Diagonal refractive bright rim stroke (signature Liquid Glass highlight edge)
    CAGradientLayer *rimLayer = [CAGradientLayer layer];
    rimLayer.name = kLiquidGlassRimLayerName;
    rimLayer.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.78].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.14].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.46].CGColor
    ];
    rimLayer.locations = @[@0.0, @0.5, @1.0];
    rimLayer.startPoint = CGPointMake(0.0, 0.0);
    rimLayer.endPoint = CGPointMake(1.0, 1.0);

    CAShapeLayer *rimMask = [CAShapeLayer layer];
    rimMask.fillColor = [UIColor clearColor].CGColor;
    rimMask.strokeColor = [UIColor whiteColor].CGColor;
    rimMask.lineWidth = 1.25f;
    rimLayer.mask = rimMask;
    [container.layer addSublayer:rimLayer];

    [self layoutLiquidGlassChromeForContainer:container cornerRadius:radius];
}

- (void)layoutLiquidGlassChromeForContainer:(UIView *)container cornerRadius:(CGFloat)radius {
    CGRect bounds = container.bounds;
    if (CGRectIsEmpty(bounds)) { return; }
    for (CALayer *layer in container.layer.sublayers) {
        if ([layer.name isEqualToString:kLiquidGlassSheenLayerName]) {
            layer.frame = bounds;
        } else if ([layer.name isEqualToString:kLiquidGlassRimLayerName]) {
            layer.frame = bounds;
            if ([layer.mask isKindOfClass:[CAShapeLayer class]]) {
                CAShapeLayer *mask = (CAShapeLayer *)layer.mask;
                mask.frame = bounds;
                CGRect insetRect = CGRectInset(bounds, 0.625f, 0.625f);
                mask.path = [UIBezierPath bezierPathWithRoundedRect:insetRect cornerRadius:MAX(0, radius - 0.625f)].CGPath;
            }
        }
    }
}

#pragma mark - Setup Views

- (void)setupViews {
    // Floating orb view (outer container holds ambient drop shadow)
    self.capsuleView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kCapsuleWidth, kCapsuleHeight)];
    self.capsuleView.clipsToBounds = NO;
    self.capsuleView.layer.shadowColor = [UIColor blackColor].CGColor;
    self.capsuleView.layer.shadowOpacity = 0.28f;
    self.capsuleView.layer.shadowRadius = 10.0f;
    self.capsuleView.layer.shadowOffset = CGSizeMake(0, 4.0f);

    // Liquid Glass orb surface
    self.capsuleBackgroundView = [[UIView alloc] initWithFrame:self.capsuleView.bounds];
    [self applyLiquidGlassChromeToContainer:self.capsuleBackgroundView cornerRadius:kCapsuleCornerRadius];

    // Minimalist orb center glyph
    UIImageSymbolConfiguration *orbIconConfig = [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightMedium];
    self.capsuleHandleIcon = [[UIImageView alloc] initWithFrame:CGRectMake(kCapsuleHandleIconX, kCapsuleHandleIconY, kCapsuleHandleIconWidth, kCapsuleHandleIconHeight)];
    self.capsuleHandleIcon.image = [UIImage systemImageNamed:kIconCapsuleHandle withConfiguration:orbIconConfig];
    self.capsuleHandleIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    self.capsuleHandleIcon.contentMode = UIViewContentModeScaleAspectFit;

    [self.capsuleView addSubview:self.capsuleBackgroundView];
    [self.capsuleView addSubview:self.capsuleHandleIcon];
    [self addSubview:self.capsuleView];

    // Menu view (expanded Liquid Glass icon pill with outer ambient shadow)
    UIWindow *window = [self activeWindow];
    self.activeWindow = window;

    CGFloat initialMenuWidth = 7 * kButtonWidth + 6 * kButtonSpacing + kMenuHorizontalPadding * 2;
    CGFloat maxAvailableWidth = window.bounds.size.width - (kMenuHorizontalPadding * 2);
    if (maxAvailableWidth > 0) {
        initialMenuWidth = MIN(initialMenuWidth, maxAvailableWidth);
    }

    self.menuView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, initialMenuWidth, kMenuHeight)];
    self.menuView.clipsToBounds = NO;
    self.menuView.layer.shadowColor = [UIColor blackColor].CGColor;
    self.menuView.layer.shadowOpacity = 0.30f;
    self.menuView.layer.shadowRadius = 14.0f;
    self.menuView.layer.shadowOffset = CGSizeMake(0, 6.0f);
    self.menuView.alpha = 0;
    self.menuView.hidden = YES;

    UIView *menuGlassBg = [[UIView alloc] initWithFrame:self.menuView.bounds];
    menuGlassBg.tag = kMenuGlassBgTag;
    menuGlassBg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    menuGlassBg.userInteractionEnabled = NO;
    [self applyLiquidGlassChromeToContainer:menuGlassBg cornerRadius:kMenuCornerRadius];
    [self.menuView addSubview:menuGlassBg];

    // Create uniform icon-only buttons
    CGRect tempButtonFrame = CGRectMake(0, 0, kButtonWidth, kButtonHeight);

    self.backButton = [self createButtonWithIcon:kIconBackButton position:tempButtonFrame];
    [self.menuView addSubview:self.backButton];

    self.homeButton = [self createButtonWithIcon:kIconHomeButton position:tempButtonFrame];
    [self.menuView addSubview:self.homeButton];

    self.switchButton = [self createButtonWithIcon:kIconSwitchButton position:tempButtonFrame];
    [self.menuView addSubview:self.switchButton];

    self.keyboardButton = [self createButtonWithIcon:kIconKeyboardButton position:tempButtonFrame];
    [self.menuView addSubview:self.keyboardButton];

    // Rotate button (manual portrait / landscape toggle)
    self.rotateButton = [self createButtonWithIcon:kIconRotateButton position:tempButtonFrame];
    [self.menuView addSubview:self.rotateButton];

    // Real-time FPS & network rate HUD toggle button
    self.statsButton = [self createButtonWithIcon:kIconStatsButton position:tempButtonFrame];
    [self.menuView addSubview:self.statsButton];

    // VNC Common Windows Shortcuts & Modifiers button (VNC only)
    self.shortcutsButton = [self createButtonWithIcon:kIconShortcutsButton position:tempButtonFrame];
    [self.menuView addSubview:self.shortcutsButton];

    // VNC Right-Edge Vertical Mouse Scroll Strip toggle button (VNC only)
    self.scrollStripButton = [self createButtonWithIcon:kIconScrollStripButton position:tempButtonFrame];
    [self.menuView addSubview:self.scrollStripButton];

    // Clipboard Sync button (VNC & RDP)
    self.clipboardSyncButton = [self createButtonWithIcon:kIconClipboardSyncButton position:tempButtonFrame];
    [self.menuView addSubview:self.clipboardSyncButton];

    // Disconnect button (uniform white monochrome style matching all other buttons)
    self.disconnectButton = [self createButtonWithIcon:kIconDisconnectButton position:tempButtonFrame];
    [self.menuView addSubview:self.disconnectButton];
}

- (UIButton *)createButtonWithIcon:(NSString *)iconName position:(CGRect)frame {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = frame;

    UIImageSymbolConfiguration *iconConfig = [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightMedium];
    UIImage *icon = [UIImage systemImageNamed:iconName withConfiguration:iconConfig];
    [button setImage:icon forState:UIControlStateNormal];
    button.tintColor = [UIColor whiteColor];
    button.exclusiveTouch = YES;

    [button addTarget:self action:@selector(buttonTouchDown:) forControlEvents:UIControlEventTouchDown];
    [button addTarget:self action:@selector(buttonTouchUpInside:) forControlEvents:UIControlEventTouchUpInside];
    [button addTarget:self action:@selector(buttonTouchUpOutside:) forControlEvents:UIControlEventTouchUpOutside];
    [button addTarget:self action:@selector(buttonTouchCancel:) forControlEvents:UIControlEventTouchCancel];

    button.accessibilityIdentifier = iconName;

    return button;
}

#pragma mark - Setup Gestures

- (void)setupGestures {
    UITapGestureRecognizer *tapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
    tapGesture.cancelsTouchesInView = YES;
    tapGesture.delaysTouchesEnded = YES;
    [self.capsuleView addGestureRecognizer:tapGesture];

    UIPanGestureRecognizer *panGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    panGesture.cancelsTouchesInView = YES;
    panGesture.delaysTouchesEnded = YES;
    [self.capsuleView addGestureRecognizer:panGesture];

    UITapGestureRecognizer *dismissTapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDismissTap:)];
    dismissTapGesture.cancelsTouchesInView = YES;
    self.menuDismissTapGesture = dismissTapGesture;
    [[self activeWindow] addGestureRecognizer:dismissTapGesture];
}

- (void)handleTap:(UITapGestureRecognizer *)gesture {
    [self toggleMenuExpansion];
}

- (void)handleDismissTap:(UITapGestureRecognizer *)gesture {
    UIWindow *win = self.window ?: [self activeWindow];
    if (!win) { return; }
    CGPoint location = [gesture locationInView:win];
    if (self.isShortcutsPanelVisible && self.vncShortcutsPanel) {
        if (![self.vncShortcutsPanel pointInside:[self.vncShortcutsPanel convertPoint:location fromView:win] withEvent:nil]) {
            [self hideVNCShortcutsPanel];
        }
    }
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    self.capsuleBackgroundView.alpha = 1.0;
    self.capsuleView.alpha = MAX(ScrcpyToolbarOpacity(), 0.88);

    UIView *referenceView = self.superview;
    if (!referenceView) {
        referenceView = [self activeWindow];
    }

    CGPoint translation = [gesture translationInView:referenceView];

    if (gesture.state == UIGestureRecognizerStateBegan) {
        LOG_POSITION(@"Pan gesture began at position: (%.1f, %.1f)", self.frame.origin.x, self.frame.origin.y);
        LOG_POSITION(@"Current ratio: (%.3f, %.3f)", self.positionRatio.x, self.positionRatio.y);
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        CGFloat newX = self.frame.origin.x + translation.x;
        CGFloat newY = self.frame.origin.y + translation.y;

        self.frame = CGRectMake(newX, newY, self.frame.size.width, self.frame.size.height);
        [gesture setTranslation:CGPointZero inView:referenceView];

        if (self.isExpanded) {
            [self updateMenuPosition];
        }

        LOG_POSITION(@"Dragging to position: (%.1f, %.1f)", newX, newY);
    } else if (gesture.state == UIGestureRecognizerStateEnded) {
        LOG_POSITION(@"Pan gesture ended, snapping to nearest edge and saving position");

        UIWindow *window = [self activeWindow];
        if (window) {
            CGRect bounds = window.bounds;
            UIEdgeInsets safe = UIEdgeInsetsZero;
            if (@available(iOS 11.0, *)) {
                safe = window.safeAreaInsets;
            }
            CGFloat midX = CGRectGetMidX(self.frame);
            CGFloat snappedX = (midX < bounds.size.width / 2.0f)
                ? MAX(kCapsuleEdgeInset, safe.left + kCapsuleEdgeInset)
                : MIN(bounds.size.width - self.frame.size.width - kCapsuleEdgeInset,
                      bounds.size.width - safe.right - self.frame.size.width - kCapsuleEdgeInset);
            CGFloat minY = MAX(kCapsuleEdgeInset, safe.top + kCapsuleEdgeInset);
            CGFloat maxY = MAX(minY, bounds.size.height - safe.bottom - self.frame.size.height - kCapsuleEdgeInset);
            CGFloat snappedY = MAX(minY, MIN(maxY, self.frame.origin.y));

            CGRect targetFrame = CGRectMake(snappedX, snappedY, self.frame.size.width, self.frame.size.height);
            self.frame = targetFrame;
            if ([self doesCapsuleOverlapDynamicIsland:window]) {
                CGPoint adjusted = [self adjustPositionToAvoidDynamicIsland:window];
                targetFrame.origin = adjusted;
            }

            [UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^{
                self.frame = targetFrame;
                if (self.isExpanded) {
                    [self updateMenuPosition];
                }
            } completion:^(BOOL finished) {
                [self updateRatioFromPosition];
            }];
        } else {
            [self updateRatioFromPosition];
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!self.isExpanded) {
                [UIView animateWithDuration:0.15 animations:^{
                    self.capsuleView.alpha = ScrcpyToolbarOpacity();
                }];
            }
        });
    }
}

#pragma mark - Menu Expansion

- (void)toggleMenuExpansion {
    if (self.isShortcutsPanelVisible) {
        [self hideVNCShortcutsPanel];
    }
    if (self.isExpanded) {
        [UIView animateWithDuration:kAnimationDuration animations:^{
            self.menuView.alpha = 0;
            self.menuView.transform = CGAffineTransformMakeScale(0.5, 0.5);
            self.capsuleView.alpha = ScrcpyToolbarOpacity();
        } completion:^(BOOL finished) {
            self.menuView.hidden = YES;
            self.menuView.transform = CGAffineTransformIdentity;
            [self.menuView removeFromSuperview];
        }];
    } else {
        [self updateMenuPosition];
        [self updateButtonLayout];
        self.menuView.hidden = NO;
        self.menuView.alpha = 0;
        self.menuView.transform = CGAffineTransformMakeScale(0.5, 0.5);

        UIWindow *window = [self activeWindow];
        if (window) {
            self.menuView.layer.zPosition = 970.0;
            if (self.menuView.superview != window) {
                [self.menuView removeFromSuperview];
                [window addSubview:self.menuView];
            }
            [window bringSubviewToFront:self.menuView];
        }

        [UIView animateWithDuration:kMenuAnimationDuration
                              delay:kMenuAnimationDelay
             usingSpringWithDamping:kMenuAnimationSpringDamping
              initialSpringVelocity:kMenuAnimationSpringVelocity
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self.menuView.alpha = ScrcpyToolbarOpacity();
            self.menuView.transform = CGAffineTransformIdentity;
            self.capsuleBackgroundView.alpha = 1.0;
            self.capsuleView.alpha = MAX(ScrcpyToolbarOpacity(), 0.90);
        } completion:nil];
    }

    self.isExpanded = !self.isExpanded;
}

- (void)updateMenuPosition {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    CGRect screenBounds = window.bounds;

    NSInteger visibleButtonCount = [self visibleButtonCount];
    CGFloat totalButtonsWidth = visibleButtonCount * kButtonWidth + (visibleButtonCount - 1) * kButtonSpacing;
    CGFloat menuWidth = totalButtonsWidth + kMenuHorizontalPadding * 2;

    CGFloat maxMenuWidth = 420.0f;
    CGFloat availableWidth = screenBounds.size.width - (kMenuHorizontalPadding * 2);
    menuWidth = MIN(MIN(maxMenuWidth, availableWidth), menuWidth);

    CGFloat menuHeight = self.menuView.frame.size.height;

    CGRect capsuleFrameInWindow = [self.capsuleView convertRect:self.capsuleView.bounds toView:window];

    CGFloat spaceAbove = capsuleFrameInWindow.origin.y;
    CGFloat spaceBelow = screenBounds.size.height - (capsuleFrameInWindow.origin.y + capsuleFrameInWindow.size.height);

    CGFloat menuY;
    BOOL showAbove = (spaceAbove > spaceBelow) && (spaceAbove >= menuHeight + kMenuVerticalSpacing * 2);

    if (showAbove) {
        menuY = capsuleFrameInWindow.origin.y - menuHeight - kMenuVerticalSpacing;
    } else {
        menuY = capsuleFrameInWindow.origin.y + capsuleFrameInWindow.size.height + kMenuVerticalSpacing;
    }

    menuY = MAX(kMenuHorizontalPadding,
                MIN(screenBounds.size.height - menuHeight - kMenuHorizontalPadding, menuY));

    CGFloat menuX;
    CGFloat screenCenterX = screenBounds.size.width / 2.0f;
    CGFloat capsuleCenterX = CGRectGetMidX(capsuleFrameInWindow);

    if (menuWidth >= maxMenuWidth) {
        if (capsuleCenterX < screenCenterX) {
            menuX = capsuleFrameInWindow.origin.x;
        } else {
            menuX = capsuleFrameInWindow.origin.x + capsuleFrameInWindow.size.width - menuWidth;
        }
    } else {
        menuX = (screenBounds.size.width - menuWidth) / 2.0f;
    }

    menuX = MAX(kMenuHorizontalPadding,
                MIN(screenBounds.size.width - menuWidth - kMenuHorizontalPadding, menuX));

    CGRect dynamicIslandRect = [self getDynamicIslandRect:window];
    if (dynamicIslandRect.size.height > 0) {
        CGRect proposedMenuRect = CGRectMake(menuX, menuY, menuWidth, menuHeight);

        if (CGRectIntersectsRect(proposedMenuRect, dynamicIslandRect)) {
            LOG_POSITION(@"Menu would overlap with Dynamic Island, adjusting position");

            CGFloat dynamicIslandBottom = dynamicIslandRect.origin.y + dynamicIslandRect.size.height;
            menuY = MAX(menuY, dynamicIslandBottom + kMenuVerticalSpacing);
            menuY = MIN(menuY, screenBounds.size.height - menuHeight - kMenuHorizontalPadding);

            LOG_POSITION(@"Menu position adjusted to avoid Dynamic Island: Y = %.1f", menuY);
        }
    }

    self.menuView.frame = CGRectMake(menuX, menuY, menuWidth, menuHeight);

    UIView *menuGlassBg = [self.menuView viewWithTag:kMenuGlassBgTag];
    if (menuGlassBg) {
        menuGlassBg.frame = self.menuView.bounds;
        [self layoutLiquidGlassChromeForContainer:menuGlassBg cornerRadius:kMenuCornerRadius];
    }

    LOG_POSITION(@"🔧 updateMenuPosition completed, menu frame: (%.2f, %.2f, %.2f, %.2f)",
                 self.menuView.frame.origin.x, self.menuView.frame.origin.y,
                 self.menuView.frame.size.width, self.menuView.frame.size.height);

    if (!self.isUpdatingButtonLayout) {
        [self updateButtonLayout];
    }
}

#pragma mark - Fade Timer

- (void)startFadeTimer {
    [self.fadeTimer invalidate];
    self.fadeTimer = [NSTimer scheduledTimerWithTimeInterval:kFadeTimerInterval target:self selector:@selector(fadeCapsule) userInfo:nil repeats:NO];
}

- (void)fadeCapsule {
    if (!self.isExpanded) {
        [UIView animateWithDuration:kAnimationDuration animations:^{
            self.capsuleBackgroundView.alpha = 1.0;
            self.capsuleView.alpha = ScrcpyToolbarOpacity();
        }];
    }
}

- (void)handleOverlayOpacityDefaultsChanged:(NSNotification *)note {
    ScrcpyReloadDesktopPointerModeCache();
    dispatch_async(dispatch_get_main_queue(), ^{
        [self syncVNCPointerModeSegmentSelection];
        CGFloat toolbarAlpha = ScrcpyToolbarOpacity();
        CGFloat stripAlpha = ScrcpyScrollStripOpacity();
        self.capsuleBackgroundView.alpha = 1.0;
        self.capsuleView.alpha = self.isExpanded ? MAX(toolbarAlpha, 0.90) : toolbarAlpha;
        if (self.isExpanded && !self.menuView.hidden) {
            self.menuView.alpha = toolbarAlpha;
        }
        if (self.isScrollStripVisible && self.vncScrollStripView && !self.vncScrollStripView.hidden) {
            self.vncScrollStripView.alpha = stripAlpha;
        }
    });
}

#pragma mark - Button Actions

- (void)backButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if ([self.delegate respondsToSelector:@selector(didTapBackButton)]) {
        [self.delegate didTapBackButton];
    }
}

- (void)homeButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if ([self.delegate respondsToSelector:@selector(didTapHomeButton)]) {
        [self.delegate didTapHomeButton];
    }
}

- (void)switchButtonTapped:(UIButton *)sender {
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if ([self.delegate respondsToSelector:@selector(didTapSwitchButton)]) {
        [self.delegate didTapSwitchButton];
    }
}

- (void)keyboardButtonTapped:(UIButton *)sender {
    // Collapse menu first so its teardown never interferes with keyboard first-responder focus
    if (self.isExpanded) {
        [self toggleMenuExpansion];
    }
    if ([self.delegate respondsToSelector:@selector(didTapKeyboardButton)]) {
        [self.delegate didTapKeyboardButton];
    }
}

- (void)rotateButtonTapped:(UIButton *)sender {
    if (self.isExpanded) {
        [self toggleMenuExpansion];
    }
    if ([self.delegate respondsToSelector:@selector(didTapRotateButton)]) {
        [self.delegate didTapRotateButton];
    }
}

- (void)statsButtonTapped:(UIButton *)sender {
    if (self.isExpanded) {
        [self toggleMenuExpansion];
    }
    if ([self.delegate respondsToSelector:@selector(didTapStatsButton)]) {
        [self.delegate didTapStatsButton];
    }
}

- (void)setStatsOverlayEnabled:(BOOL)enabled {
    self.statsButton.tintColor = enabled
        ? [UIColor colorWithRed:0.35 green:0.88 blue:0.65 alpha:1.0]
        : [UIColor whiteColor];
}

- (void)disconnectButtonTapped:(UIButton *)sender {
    [self releaseAllHeldVNCModifiers];
    [self hideVNCShortcutsPanel];
    [self hideVNCScrollStrip];
    SDL_StopTextInput(SDL_GetKeyboardFocus());
    if ([self.delegate respondsToSelector:@selector(didTapDisconnectButton)]) {
        [self.delegate didTapDisconnectButton];
    }
    [self toggleMenuExpansion];
}

#pragma mark - VNC Shortcuts & Modifier Keys Panel (Liquid Glass)

static const NSInteger kVNCShortcutsBgTag = 9402;

- (void)postVNCKeySym:(int)keysym pressed:(BOOL)pressed {
    NSDictionary *info = @{
        kKeyType: pressed ? kKeyboardEventTypeKeyDown : kKeyboardEventTypeKeyUp,
        kKeyKeyCode: @(keysym)
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCKeyboardEvent
                                                        object:nil
                                                      userInfo:info];
}

- (void)sendVNCKeyCombo:(NSArray<NSNumber *> *)keysyms autoDismiss:(BOOL)autoDismiss {
    if (keysyms.count == 0) { return; }
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    // Stagger modifier press -> main key press -> main key release -> modifier release
    // so Windows / RealVNC reliably registers combos like Ctrl+V, Ctrl+C, Ctrl+Shift+Esc.
    if (keysyms.count == 1) {
        int ks = keysyms.firstObject.intValue;
        [self postVNCKeySym:ks pressed:YES];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.045 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self postVNCKeySym:ks pressed:NO];
        });
    } else {
        NSInteger lastIdx = (NSInteger)keysyms.count - 1;
        for (NSInteger i = 0; i < lastIdx; i++) {
            [self postVNCKeySym:keysyms[i].intValue pressed:YES];
        }
        int mainKey = keysyms[lastIdx].intValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.020 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self postVNCKeySym:mainKey pressed:YES];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.045 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self postVNCKeySym:mainKey pressed:NO];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.015 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    for (NSInteger i = lastIdx - 1; i >= 0; i--) {
                        [self postVNCKeySym:keysyms[i].intValue pressed:NO];
                    }
                });
            });
        });
    }

    if (autoDismiss) {
        [self hideVNCShortcutsPanel];
    }
}

- (void)releaseAllHeldVNCModifiers {
    if (self.vncHeldCtrl)  { [self postVNCKeySym:XK_Control_L pressed:NO]; self.vncHeldCtrl = NO; }
    if (self.vncHeldAlt)   { [self postVNCKeySym:XK_Alt_L pressed:NO];     self.vncHeldAlt = NO; }
    if (self.vncHeldWin)   { [self postVNCKeySym:XK_Super_L pressed:NO];   self.vncHeldWin = NO; }
    if (self.vncHeldShift) { [self postVNCKeySym:XK_Shift_L pressed:NO];   self.vncHeldShift = NO; }
    [self refreshVNCModifierButtonsAppearance];
}

- (void)refreshVNCModifierButtonsAppearance {
    void (^styleMod)(UIButton *, BOOL) = ^(UIButton *btn, BOOL held) {
        if (!btn) { return; }
        if (held) {
            btn.backgroundColor = [UIColor colorWithRed:0.12 green:0.56 blue:1.0 alpha:0.78];
            btn.layer.borderColor = [UIColor colorWithRed:0.65 green:0.88 blue:1.0 alpha:0.95].CGColor;
            [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        } else {
            btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
            btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
            [btn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.95] forState:UIControlStateNormal];
        }
    };
    styleMod(self.vncModCtrlBtn, self.vncHeldCtrl);
    styleMod(self.vncModAltBtn, self.vncHeldAlt);
    styleMod(self.vncModWinBtn, self.vncHeldWin);
    styleMod(self.vncModShiftBtn, self.vncHeldShift);

    BOOL anyHeld = (self.vncHeldCtrl || self.vncHeldAlt || self.vncHeldWin || self.vncHeldShift);
    self.shortcutsButton.tintColor = anyHeld
        ? [UIColor colorWithRed:0.36 green:0.80 blue:1.0 alpha:1.0]
        : [UIColor whiteColor];
}

- (UIButton *)createShortcutPillWithTitle:(NSString *)title tag:(NSInteger)tag action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.tag = tag;
    [btn setTitle:title forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.78;
    [btn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.95] forState:UIControlStateNormal];
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.13];
    btn.layer.cornerRadius = 11.0;
    btn.layer.borderWidth = 0.75;
    btn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
    btn.clipsToBounds = YES;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)ensureVNCShortcutsPanelCreated {
    if (self.vncShortcutsPanel) { return; }

    CGFloat panelW = 336.0;
    CGFloat panelH = 274.0;
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(0, 0, panelW, panelH)];
    panel.clipsToBounds = NO;
    panel.layer.shadowColor = [UIColor blackColor].CGColor;
    panel.layer.shadowOpacity = 0.34f;
    panel.layer.shadowRadius = 16.0f;
    panel.layer.shadowOffset = CGSizeMake(0, 8.0f);
    panel.layer.zPosition = 980.0;
    panel.alpha = 0.0;
    panel.hidden = YES;

    UIView *glassBg = [[UIView alloc] initWithFrame:panel.bounds];
    glassBg.tag = kVNCShortcutsBgTag;
    glassBg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    glassBg.userInteractionEnabled = NO;
    [self applyLiquidGlassChromeToContainer:glassBg cornerRadius:22.0];
    [panel addSubview:glassBg];

    CGFloat pad = 12.0;
    CGFloat colGap = 7.0;
    CGFloat rowGap = 8.0;
    CGFloat btnW = (panelW - pad * 2.0 - colGap * 3.0) / 4.0;
    CGFloat btnH = 38.0;

    // Row 0: System & Power-User Shortcuts (Esc / Tab / Ctrl / Alt / Shift / Win / Arrows live on keyboard top bar)
    NSArray<UIButton *> *row0 = @[
        [self createShortcutPillWithTitle:@"任务管理器" tag:201 action:@selector(handleVNCShortcutPillTapped:)],
        [self createShortcutPillWithTitle:@"Ctrl+Alt+Del" tag:202 action:@selector(handleVNCShortcutPillTapped:)],
        [self createShortcutPillWithTitle:@"Alt+Tab" tag:203 action:@selector(handleVNCShortcutPillTapped:)],
        [self createShortcutPillWithTitle:@"Alt+F4" tag:204 action:@selector(handleVNCShortcutPillTapped:)]
    ];

    // Row 1: Windows System Combos
    NSArray<UIButton *> *row1 = @[
        [self createShortcutPillWithTitle:@"开始 (Win)" tag:301 action:@selector(handleVNCShortcutPillTapped:)],
        [self createShortcutPillWithTitle:@"显示桌面" tag:302 action:@selector(handleVNCShortcutPillTapped:)],
        [self createShortcutPillWithTitle:@"锁屏" tag:303 action:@selector(handleVNCShortcutPillTapped:)],
        [self createShortcutPillWithTitle:@"运行" tag:304 action:@selector(handleVNCShortcutPillTapped:)]
    ];

    // Row 2: Common Edit Combos
    NSArray<UIButton *> *row2 = @[
        [self createShortcutPillWithTitle:@"全选" tag:401 action:@selector(handleVNCShortcutPillTapped:)],
        [self createShortcutPillWithTitle:@"复制" tag:402 action:@selector(handleVNCShortcutPillTapped:)],
        [self createShortcutPillWithTitle:@"粘贴" tag:403 action:@selector(handleVNCShortcutPillTapped:)],
        [self createShortcutPillWithTitle:@"Del" tag:404 action:@selector(handleVNCShortcutPillTapped:)]
    ];

    NSArray<NSArray<UIButton *> *> *rows = @[row0, row1, row2];
    for (NSInteger r = 0; r < (NSInteger)rows.count; r++) {
        NSArray<UIButton *> *rowBtns = rows[r];
        CGFloat y = pad + r * (btnH + rowGap);
        for (NSInteger c = 0; c < (NSInteger)rowBtns.count; c++) {
            UIButton *b = rowBtns[c];
            b.frame = CGRectMake(pad + c * (btnW + colGap), y, btnW, btnH);
            [panel addSubview:b];
        }
    }

    // Divider between shortcut pills and live mouse/scroll speed sliders
    UIView *divider = [[UIView alloc] initWithFrame:CGRectMake(pad + 2.0, 150.0, panelW - (pad + 2.0) * 2.0, 0.75)];
    divider.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.20];
    divider.userInteractionEnabled = NO;
    [panel addSubview:divider];

    UIColor *accentCyan = [UIColor colorWithRed:0.36 green:0.82 blue:1.0 alpha:1.0];
    CGFloat labelW = 68.0;
    CGFloat valueW = 38.0;
    CGFloat sliderX = pad + labelW + 6.0;
    CGFloat sliderW = panelW - sliderX - pad - valueW - 6.0;

    // Row 3: Mouse Sensitivity Slider (0.4x ~ 3.0x)
    CGFloat row3Y = 158.0;
    UILabel *mouseLabel = [[UILabel alloc] initWithFrame:CGRectMake(pad, row3Y, labelW, 32.0)];
    mouseLabel.text = @"鼠标灵敏度";
    mouseLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    mouseLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.90];
    [panel addSubview:mouseLabel];

    UISlider *mouseSlider = [[UISlider alloc] initWithFrame:CGRectMake(sliderX, row3Y, sliderW, 32.0)];
    mouseSlider.minimumValue = 0.4f;
    mouseSlider.maximumValue = 3.0f;
    mouseSlider.value = VNCRuntimeGetMouseSensitivity();
    mouseSlider.minimumTrackTintColor = accentCyan;
    mouseSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [mouseSlider addTarget:self action:@selector(handleVNCMouseSensSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:mouseSlider];
    self.vncMouseSensSlider = mouseSlider;

    UILabel *mouseVal = [[UILabel alloc] initWithFrame:CGRectMake(panelW - pad - valueW, row3Y, valueW, 32.0)];
    mouseVal.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
    mouseVal.textColor = accentCyan;
    mouseVal.textAlignment = NSTextAlignmentRight;
    mouseVal.text = [NSString stringWithFormat:@"%.1f×", mouseSlider.value];
    [panel addSubview:mouseVal];
    self.vncMouseSensValueLabel = mouseVal;

    // Row 4: Scroll Speed Slider (0.4x ~ 3.0x)
    CGFloat row4Y = 194.0;
    UILabel *scrollLabel = [[UILabel alloc] initWithFrame:CGRectMake(pad, row4Y, labelW, 32.0)];
    scrollLabel.text = @"滚动速度";
    scrollLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    scrollLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.90];
    [panel addSubview:scrollLabel];

    UISlider *scrollSlider = [[UISlider alloc] initWithFrame:CGRectMake(sliderX, row4Y, sliderW, 32.0)];
    scrollSlider.minimumValue = 0.4f;
    scrollSlider.maximumValue = 3.0f;
    scrollSlider.value = VNCRuntimeGetScrollSpeed();
    scrollSlider.minimumTrackTintColor = accentCyan;
    scrollSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [scrollSlider addTarget:self action:@selector(handleVNCScrollSpeedSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:scrollSlider];
    self.vncScrollSpeedSlider = scrollSlider;

    UILabel *scrollVal = [[UILabel alloc] initWithFrame:CGRectMake(panelW - pad - valueW, row4Y, valueW, 32.0)];
    scrollVal.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold];
    scrollVal.textColor = accentCyan;
    scrollVal.textAlignment = NSTextAlignmentRight;
    scrollVal.text = [NSString stringWithFormat:@"%.1f×", scrollSlider.value];
    [panel addSubview:scrollVal];
    self.vncScrollSpeedValueLabel = scrollVal;

    // Row 5: Desktop Pointer Mode Segmented Control (Responsive / Linear / Precision — shown for VNC & RDP)
    CGFloat row5Y = 232.0;
    UILabel *pointerLabel = [[UILabel alloc] initWithFrame:CGRectMake(pad, row5Y, labelW, 30.0)];
    pointerLabel.text = @"指针模式";
    pointerLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    pointerLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.90];
    [panel addSubview:pointerLabel];
    self.vncPointerModeLabel = pointerLabel;

    UISegmentedControl *pointerSeg = [[UISegmentedControl alloc] initWithItems:@[@"跟手", @"匀速", @"精细"]];
    pointerSeg.frame = CGRectMake(sliderX, row5Y, panelW - sliderX - pad, 30.0);
    pointerSeg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    pointerSeg.selectedSegmentTintColor = [UIColor colorWithRed:0.36 green:0.82 blue:1.0 alpha:0.38];
    [pointerSeg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.85],
        NSFontAttributeName: [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium]
    } forState:UIControlStateNormal];
    [pointerSeg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSFontAttributeName: [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold]
    } forState:UIControlStateSelected];
    [pointerSeg addTarget:self action:@selector(handleVNCPointerModeSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:pointerSeg];
    self.vncPointerModeSegmentedControl = pointerSeg;
    [self syncVNCPointerModeSegmentSelection];

    // Row 6: VNC Quality Mode Segmented Control (Auto / HD / Balanced / LowBW — shown only for VNC)
    CGFloat row6Y = 270.0;
    UILabel *qualityLabel = [[UILabel alloc] initWithFrame:CGRectMake(pad, row6Y, labelW, 30.0)];
    qualityLabel.text = @"画质模式";
    qualityLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    qualityLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.90];
    [panel addSubview:qualityLabel];
    self.vncQualityModeLabel = qualityLabel;

    UISegmentedControl *qualitySeg = [[UISegmentedControl alloc] initWithItems:@[@"自动", @"高清", @"均衡", @"省流"]];
    qualitySeg.frame = CGRectMake(sliderX, row6Y, panelW - sliderX - pad, 30.0);
    qualitySeg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    qualitySeg.selectedSegmentTintColor = [UIColor colorWithRed:0.36 green:0.82 blue:1.0 alpha:0.38];
    [qualitySeg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.85],
        NSFontAttributeName: [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium]
    } forState:UIControlStateNormal];
    [qualitySeg setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor whiteColor],
        NSFontAttributeName: [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold]
    } forState:UIControlStateSelected];
    [qualitySeg addTarget:self action:@selector(handleVNCQualitySegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [panel addSubview:qualitySeg];
    self.vncQualitySegmentedControl = qualitySeg;
    [self syncVNCQualitySegmentSelection];

    self.vncShortcutsPanel = panel;
    [self refreshVNCModifierButtonsAppearance];
}

- (void)syncVNCPointerModeSegmentSelection {
    if (!self.vncPointerModeSegmentedControl) { return; }
    NSInteger idx = (NSInteger)ScrcpyGetDesktopPointerMode();
    if (idx < 0 || idx > 2) { idx = 0; }
    if (self.vncPointerModeSegmentedControl.selectedSegmentIndex != idx) {
        self.vncPointerModeSegmentedControl.selectedSegmentIndex = idx;
    }
}

- (void)handleVNCPointerModeSegmentChanged:(UISegmentedControl *)seg {
    NSInteger idx = seg.selectedSegmentIndex;
    ScrcpyDesktopPointerMode mode = (idx == 1) ? ScrcpyDesktopPointerModeLinear
                                  : (idx == 2) ? ScrcpyDesktopPointerModePrecision
                                  : ScrcpyDesktopPointerModeResponsive;
    ScrcpySetDesktopPointerMode(mode);
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
}

- (void)syncVNCQualitySegmentSelection {
    if (!self.vncQualitySegmentedControl) { return; }
    int pref = VNCRuntimeGetQualityModePreference();
    NSInteger idx = (pref < 0) ? 0 : ((pref <= 2) ? (pref + 1) : 0);
    if (self.vncQualitySegmentedControl.selectedSegmentIndex != idx) {
        self.vncQualitySegmentedControl.selectedSegmentIndex = idx;
    }
}

- (void)handleVNCQualityModeExternalChange:(NSNotification *)note {
    (void)note;
    [self syncVNCQualitySegmentSelection];
}

- (void)handleVNCQualitySegmentChanged:(UISegmentedControl *)seg {
    NSInteger idx = seg.selectedSegmentIndex;
    int mode = (idx <= 0) ? -1 : (int)(idx - 1);
    VNCRuntimeSetQualityModePreference(mode);
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];
}

- (void)handleVNCMouseSensSliderChanged:(UISlider *)slider {
    float snapped = roundf(slider.value * 10.0f) / 10.0f;
    VNCRuntimeSetMouseSensitivity(snapped);
    self.vncMouseSensValueLabel.text = [NSString stringWithFormat:@"%.1f×", snapped];
}

- (void)handleVNCScrollSpeedSliderChanged:(UISlider *)slider {
    float snapped = roundf(slider.value * 10.0f) / 10.0f;
    VNCRuntimeSetScrollSpeed(snapped);
    self.vncScrollSpeedValueLabel.text = [NSString stringWithFormat:@"%.1f×", snapped];
}

- (void)positionVNCShortcutsPanelInWindow:(UIWindow *)window {
    if (!window || !self.vncShortcutsPanel) { return; }
    CGRect bounds = window.bounds;
    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat w = MIN(336.0, bounds.size.width - MAX(16.0, safe.left + safe.right + 16.0));
    BOOL showQualityRow = (self.currentDeviceType == ScrcpyDeviceTypeVNC);
    CGFloat h = showQualityRow ? 312.0 : 274.0;
    CGFloat x = (bounds.size.width - w) / 2.0;
    CGFloat y = bounds.size.height - MAX(24.0, safe.bottom + 24.0) - h;
    y = MAX(safe.top + 16.0, y);

    self.vncShortcutsPanel.frame = CGRectMake(x, y, w, h);
    if (self.vncPointerModeSegmentedControl) {
        CGFloat segX = CGRectGetMinX(self.vncPointerModeSegmentedControl.frame);
        self.vncPointerModeSegmentedControl.frame = CGRectMake(segX, 232.0, MAX(140.0, w - segX - 12.0), 30.0);
    }
    self.vncQualityModeLabel.hidden = !showQualityRow;
    self.vncQualitySegmentedControl.hidden = !showQualityRow;
    if (showQualityRow && self.vncQualitySegmentedControl) {
        CGFloat segX = CGRectGetMinX(self.vncQualitySegmentedControl.frame);
        self.vncQualitySegmentedControl.frame = CGRectMake(segX, 270.0, MAX(140.0, w - segX - 12.0), 30.0);
    }
    UIView *glassBg = [self.vncShortcutsPanel viewWithTag:kVNCShortcutsBgTag];
    if (glassBg) {
        glassBg.frame = self.vncShortcutsPanel.bounds;
        [self layoutLiquidGlassChromeForContainer:glassBg cornerRadius:22.0];
    }
}

- (void)showVNCShortcutsPanel {
    UIWindow *window = [self activeWindow];
    if (!window) { return; }
    [self ensureVNCShortcutsPanelCreated];
    [self positionVNCShortcutsPanelInWindow:window];

    // Sync sliders & quality mode with persisted preferences when opening
    float ms = VNCRuntimeGetMouseSensitivity();
    float ss = VNCRuntimeGetScrollSpeed();
    self.vncMouseSensSlider.value = ms;
    self.vncMouseSensValueLabel.text = [NSString stringWithFormat:@"%.1f×", ms];
    self.vncScrollSpeedSlider.value = ss;
    self.vncScrollSpeedValueLabel.text = [NSString stringWithFormat:@"%.1f×", ss];
    ScrcpyReloadDesktopPointerModeCache();
    [self syncVNCPointerModeSegmentSelection];
    [self syncVNCQualitySegmentSelection];

    if (!self.maskView) {
        self.maskView = [[ScrcpyMenuMaskView alloc] initWithFrame:window.bounds];
        self.maskView.delegate = self;
    }
    [self.maskView showInView:window];

    // Ensure vncShortcutsPanel sits strictly ABOVE both self (ScrcpyMenuView) and maskView
    // so every button, slider, and segmented control receives touches cleanly while taps
    // anywhere outside the panel hit maskView and auto-dismiss the secondary panel.
    self.vncShortcutsPanel.layer.zPosition = 980.0;
    if (self.vncShortcutsPanel.superview != window) {
        [self.vncShortcutsPanel removeFromSuperview];
        [window addSubview:self.vncShortcutsPanel];
    }
    [window bringSubviewToFront:self.vncShortcutsPanel];

    self.vncShortcutsPanel.hidden = NO;
    self.vncShortcutsPanel.alpha = 0.0;
    self.vncShortcutsPanel.transform = CGAffineTransformMakeScale(0.92, 0.92);
    self.isShortcutsPanelVisible = YES;

    [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.5 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.vncShortcutsPanel.alpha = 1.0;
        self.vncShortcutsPanel.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)hideVNCShortcutsPanel {
    if (!self.isShortcutsPanelVisible && (!self.vncShortcutsPanel || self.vncShortcutsPanel.hidden)) {
        return;
    }
    self.isShortcutsPanelVisible = NO;
    [UIView animateWithDuration:0.16 animations:^{
        self.vncShortcutsPanel.alpha = 0.0;
        self.vncShortcutsPanel.transform = CGAffineTransformMakeScale(0.92, 0.92);
    } completion:^(BOOL finished) {
        if (!self.isShortcutsPanelVisible) {
            self.vncShortcutsPanel.hidden = YES;
            self.vncShortcutsPanel.transform = CGAffineTransformIdentity;
            [self.vncShortcutsPanel removeFromSuperview];
        }
    }];
    [self.maskView hide];
}

- (void)shortcutsButtonTapped:(UIButton *)sender {
    if (self.isExpanded) {
        [self toggleMenuExpansion];
    }
    if (self.isShortcutsPanelVisible) {
        [self hideVNCShortcutsPanel];
    } else {
        [self showVNCShortcutsPanel];
    }
}

- (void)handleVNCModifierPillTapped:(UIButton *)sender {
    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    switch (sender.tag) {
        case 101:
            self.vncHeldCtrl = !self.vncHeldCtrl;
            [self postVNCKeySym:XK_Control_L pressed:self.vncHeldCtrl];
            break;
        case 102:
            self.vncHeldAlt = !self.vncHeldAlt;
            [self postVNCKeySym:XK_Alt_L pressed:self.vncHeldAlt];
            break;
        case 103:
            self.vncHeldWin = !self.vncHeldWin;
            [self postVNCKeySym:XK_Super_L pressed:self.vncHeldWin];
            break;
        case 104:
            self.vncHeldShift = !self.vncHeldShift;
            [self postVNCKeySym:XK_Shift_L pressed:self.vncHeldShift];
            break;
        default:
            break;
    }
    [self refreshVNCModifierButtonsAppearance];
}

- (void)handleVNCShortcutPillTapped:(UIButton *)sender {
    switch (sender.tag) {
        case 201: // 任务管理器 (Ctrl+Shift+Esc)
            [self sendVNCKeyCombo:@[@(XK_Control_L), @(XK_Shift_L), @(XK_Escape)] autoDismiss:YES];
            break;
        case 202: // Ctrl+Alt+Del
            [self sendVNCKeyCombo:@[@(XK_Control_L), @(XK_Alt_L), @(XK_Delete)] autoDismiss:YES];
            break;
        case 203: // Alt+Tab
            [self sendVNCKeyCombo:@[@(XK_Alt_L), @(XK_Tab)] autoDismiss:YES];
            break;
        case 204: // Alt+F4
            [self sendVNCKeyCombo:@[@(XK_Alt_L), @(XK_F4)] autoDismiss:YES];
            break;
        case 301: // 开始菜单 (Win)
            [self sendVNCKeyCombo:@[@(XK_Super_L)] autoDismiss:YES];
            break;
        case 302: // 显示桌面 (Win+D)
            [self sendVNCKeyCombo:@[@(XK_Super_L), @(XK_d)] autoDismiss:YES];
            break;
        case 303: // 锁屏 (Win+L)
            [self sendVNCKeyCombo:@[@(XK_Super_L), @(XK_l)] autoDismiss:YES];
            break;
        case 304: // 运行 (Win+R)
            [self sendVNCKeyCombo:@[@(XK_Super_L), @(XK_r)] autoDismiss:YES];
            break;
        case 401: // 全选 (Ctrl+A)
            [self sendVNCKeyCombo:@[@(XK_Control_L), @(XK_a)] autoDismiss:YES];
            break;
        case 402: // 复制 (Ctrl+C)
            [self sendVNCKeyCombo:@[@(XK_Control_L), @(XK_c)] autoDismiss:YES];
            break;
        case 403: // 粘贴 (Ctrl+V)
            [self sendVNCKeyCombo:@[@(XK_Control_L), @(XK_v)] autoDismiss:YES];
            break;
        case 404: // Del
            [self sendVNCKeyCombo:@[@(XK_Delete)] autoDismiss:NO];
            break;
        default:
            break;
    }
}

#pragma mark - VNC Right-Edge Vertical Mouse Scroll Strip (Liquid Glass)

static const NSInteger kVNCScrollStripBgTag = 9410;
static const NSInteger kVNCScrollStripUpTag = 9411;
static const NSInteger kVNCScrollStripDownTag = 9412;
static const CGFloat kVNCScrollStripWidth = 36.0;
static const CGFloat kVNCScrollStripThumbW = 4.0;
static const CGFloat kVNCScrollStripThumbH = 60.0;

- (void)ensureVNCScrollStripCreated {
    if (self.vncScrollStripView) { return; }

    CGFloat w = kVNCScrollStripWidth;
    CGFloat h = 210.0;
    UIView *strip = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    strip.clipsToBounds = NO;
    strip.layer.shadowColor = [UIColor blackColor].CGColor;
    strip.layer.shadowOpacity = 0.30f;
    strip.layer.shadowRadius = 10.0f;
    strip.layer.shadowOffset = CGSizeMake(0, 4.0f);
    strip.layer.zPosition = 940.0;
    strip.alpha = 0.0;
    strip.hidden = YES;
    strip.userInteractionEnabled = YES;

    UIView *glassBg = [[UIView alloc] initWithFrame:strip.bounds];
    glassBg.tag = kVNCScrollStripBgTag;
    glassBg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    glassBg.userInteractionEnabled = NO;
    [self applyLiquidGlassChromeToContainer:glassBg cornerRadius:(w / 2.0)];
    [strip addSubview:glassBg];

    UIImageSymbolConfiguration *chevCfg = [UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightSemibold];
    UIImageView *upIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.up" withConfiguration:chevCfg]];
    upIcon.tag = kVNCScrollStripUpTag;
    upIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    upIcon.contentMode = UIViewContentModeCenter;
    upIcon.userInteractionEnabled = NO;
    [strip addSubview:upIcon];

    UIImageView *downIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.down" withConfiguration:chevCfg]];
    downIcon.tag = kVNCScrollStripDownTag;
    downIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    downIcon.contentMode = UIViewContentModeCenter;
    downIcon.userInteractionEnabled = NO;
    [strip addSubview:downIcon];

    UIView *thumb = [[UIView alloc] initWithFrame:CGRectMake((w - kVNCScrollStripThumbW) / 2.0,
                                                             (h - kVNCScrollStripThumbH) / 2.0,
                                                             kVNCScrollStripThumbW,
                                                             kVNCScrollStripThumbH)];
    thumb.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.85];
    thumb.layer.cornerRadius = kVNCScrollStripThumbW / 2.0;
    thumb.userInteractionEnabled = NO;
    [strip addSubview:thumb];
    self.vncScrollStripThumb = thumb;

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleVNCScrollStripPan:)];
    pan.minimumNumberOfTouches = 1;
    pan.maximumNumberOfTouches = 1;
    pan.cancelsTouchesInView = YES;
    [strip addGestureRecognizer:pan];

    self.vncScrollStripView = strip;
}

- (void)positionVNCScrollStripInWindow:(UIWindow *)window {
    if (!window || !self.vncScrollStripView) { return; }
    CGRect bounds = window.bounds;
    UIEdgeInsets safe = window.safeAreaInsets;

    CGFloat usableH = bounds.size.height - safe.top - safe.bottom;
    CGFloat stripW = kVNCScrollStripWidth;
    CGFloat stripH = MIN(usableH - 28.0, MIN(360.0, MAX(222.0, usableH * 0.63)));
    CGFloat rightMargin = MAX(10.0, safe.right + 8.0);
    CGFloat x = bounds.size.width - rightMargin - stripW;
    CGFloat y = safe.top + (usableH - stripH) / 2.0;

    self.vncScrollStripView.frame = CGRectMake(x, y, stripW, stripH);

    UIView *glassBg = [self.vncScrollStripView viewWithTag:kVNCScrollStripBgTag];
    if (glassBg) {
        glassBg.frame = self.vncScrollStripView.bounds;
        [self layoutLiquidGlassChromeForContainer:glassBg cornerRadius:(stripW / 2.0)];
    }

    UIView *upIcon = [self.vncScrollStripView viewWithTag:kVNCScrollStripUpTag];
    if (upIcon) {
        upIcon.frame = CGRectMake(0, 10.0, stripW, 18.0);
    }
    UIView *downIcon = [self.vncScrollStripView viewWithTag:kVNCScrollStripDownTag];
    if (downIcon) {
        downIcon.frame = CGRectMake(0, stripH - 28.0, stripW, 18.0);
    }
    if (self.vncScrollStripThumb) {
        self.vncScrollStripThumb.center = CGPointMake(stripW / 2.0, stripH / 2.0);
    }
}

- (void)showVNCScrollStrip {
    UIWindow *window = [self activeWindow];
    if (!window) { return; }
    [self ensureVNCScrollStripCreated];
    [self positionVNCScrollStripInWindow:window];

    if (self.vncScrollStripView.superview != window) {
        [self.vncScrollStripView removeFromSuperview];
        [window addSubview:self.vncScrollStripView];
    }
    // Place ABOVE ScrcpyMenuView (self) because ScrcpyMenuView claims full-screen
    // hit-testing in VNC mode; expanded menu / shortcuts panel still bring themselves to front.
    [window bringSubviewToFront:self.vncScrollStripView];
    if (self.isExpanded && self.menuView.superview == window) {
        [window bringSubviewToFront:self.menuView];
    }
    if (self.isShortcutsPanelVisible && self.vncShortcutsPanel.superview == window) {
        [window bringSubviewToFront:self.vncShortcutsPanel];
    }

    self.vncScrollStripView.hidden = NO;
    self.vncScrollStripView.alpha = 0.0;
    self.vncScrollStripView.transform = CGAffineTransformMakeTranslation(20.0, 0.0);
    self.isScrollStripVisible = YES;
    self.scrollStripButton.tintColor = [UIColor colorWithRed:0.36 green:0.82 blue:1.0 alpha:1.0];

    [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.5 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.vncScrollStripView.alpha = ScrcpyScrollStripOpacity();
        self.vncScrollStripView.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)hideVNCScrollStrip {
    self.isScrollStripVisible = NO;
    self.scrollStripButton.tintColor = [UIColor whiteColor];
    if (!self.vncScrollStripView || self.vncScrollStripView.hidden) {
        return;
    }
    [UIView animateWithDuration:0.18 animations:^{
        self.vncScrollStripView.alpha = 0.0;
        self.vncScrollStripView.transform = CGAffineTransformMakeTranslation(20.0, 0.0);
    } completion:^(BOOL finished) {
        if (!self.isScrollStripVisible) {
            self.vncScrollStripView.hidden = YES;
            self.vncScrollStripView.transform = CGAffineTransformIdentity;
            [self.vncScrollStripView removeFromSuperview];
        }
    }];
}

- (void)scrollStripButtonTapped:(UIButton *)sender {
    if (self.isExpanded) {
        [self toggleMenuExpansion];
    }
    if (self.isScrollStripVisible) {
        [self hideVNCScrollStrip];
    } else {
        [self showVNCScrollStrip];
    }
}

- (void)handleVNCScrollStripPan:(UIPanGestureRecognizer *)gesture {
    UIWindow *window = [self activeWindow];
    CGSize viewSize = window ? window.bounds.size : UIScreen.mainScreen.bounds.size;
    CGPoint translation = [gesture translationInView:self.vncScrollStripView];

    CGFloat stripH = self.vncScrollStripView.bounds.size.height;
    CGFloat maxThumbTravel = MAX(12.0, (stripH - 72.0 - kVNCScrollStripThumbH) / 2.0);
    CGFloat clampedThumbDy = MAX(-maxThumbTravel, MIN(maxThumbTravel, translation.y * 0.52));

    NSString *stateStr = nil;
    CGFloat progress = 0.0;
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            stateStr = kDragStateBegan;
            self.scrollStripLastRawY = 0.0;
            self.scrollStripAnchorY = 0.0;
            self.scrollStripLastDir = 0;
            self.scrollStripVirtualY = 0.0;
            UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [haptic impactOccurred];
            [UIView animateWithDuration:0.12 animations:^{
                self.vncScrollStripView.alpha = MIN(1.0, ScrcpyScrollStripOpacity() + 0.22);
                self.vncScrollStripThumb.backgroundColor = [UIColor colorWithRed:0.45 green:0.86 blue:1.0 alpha:1.0];
            }];
            break;
        }
        case UIGestureRecognizerStateChanged:
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            CGFloat rawDy = translation.y - self.scrollStripLastRawY;
            self.scrollStripLastRawY = translation.y;

            // 反向滑动时重置当前方向的连续距离起点，使反向微调立刻回到慢速精准档
            if (self.scrollStripLastDir != 0 && rawDy * (CGFloat)self.scrollStripLastDir < 0.0 && fabs(rawDy) > 1.5) {
                self.scrollStripAnchorY = translation.y - rawDy;
            }
            if (fabs(rawDy) > 0.5) {
                self.scrollStripLastDir = (rawDy > 0.0) ? 1 : -1;
            }

            // 按连续滑动距离动态调节滚动速度：
            // 20~70pt 短距离立即起效（1~4 格慢速精准滚动），70~160pt 中速浏览，160~220pt+ 长距离高速翻页
            CGFloat fullSpan = MIN(220.0, MAX(140.0, stripH - 56.0));
            CGFloat travelDist = fabs(translation.y - self.scrollStripAnchorY);
            progress = MIN(1.0, travelDist / fullSpan);
            CGFloat distanceGain = 0.70 + 2.60 * pow(progress, 1.85);
            self.scrollStripVirtualY += rawDy * distanceGain;

            if (gesture.state == UIGestureRecognizerStateChanged) {
                stateStr = kDragStateChanged;
                self.vncScrollStripThumb.center = CGPointMake(kVNCScrollStripWidth / 2.0, stripH / 2.0 + clampedThumbDy);
                // 按当前速度档位呈现细腻的滑块色彩反馈（浅蓝慢速 -> 亮蓝中速 -> 靛紫高速）
                if (progress >= 0.72) {
                    self.vncScrollStripThumb.backgroundColor = [UIColor colorWithRed:0.48 green:0.58 blue:1.0 alpha:1.0];
                } else if (progress >= 0.35) {
                    self.vncScrollStripThumb.backgroundColor = [UIColor colorWithRed:0.25 green:0.72 blue:1.0 alpha:1.0];
                } else {
                    self.vncScrollStripThumb.backgroundColor = [UIColor colorWithRed:0.45 green:0.86 blue:1.0 alpha:1.0];
                }
            } else {
                stateStr = (gesture.state == UIGestureRecognizerStateEnded) ? kDragStateEnded : kDragStateCancelled;
                [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^{
                    self.vncScrollStripView.alpha = ScrcpyScrollStripOpacity();
                    self.vncScrollStripThumb.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.85];
                    self.vncScrollStripThumb.center = CGPointMake(kVNCScrollStripWidth / 2.0, stripH / 2.0);
                } completion:nil];
            }
            break;
        }
        default:
            return;
    }

    if (stateStr) {
        CGPoint scrollOffset = CGPointMake(0.0, self.scrollStripVirtualY);
        NSDictionary *userInfo = @{
            kKeyState: stateStr,
            kKeyOffset: [NSValue valueWithCGPoint:scrollOffset],
            kKeyViewSize: [NSValue valueWithCGSize:viewSize],
            kKeyZoomScale: @(MAX(1.0, self.currentZoomScale)),
            @"isScrollStrip": @YES
        };
        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCScrollEvent
                                                            object:nil
                                                          userInfo:userInfo];
    }
}

#pragma mark - ScrcpyMenuMaskViewDelegate

- (void)didTapMenuMask {
    // Only auto-dismiss the secondary multi-function panel; keep 1st-level toolbar manual-toggle
    if (self.isShortcutsPanelVisible) {
        [self hideVNCShortcutsPanel];
    }
}

#pragma mark - Hit Testing

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.userInteractionEnabled || self.hidden || self.alpha <= 0.01) {
        return nil;
    }

    // While the secondary shortcuts panel is visible, never swallow touches so controls inside
    // vncShortcutsPanel and taps outside on maskView both work cleanly.
    if (self.isShortcutsPanelVisible) {
        return nil;
    }

    if (CGRectContainsPoint(self.capsuleView.frame, point)) {
        return self.capsuleView;
    }

    if (self.isExpanded && !self.menuView.hidden && self.menuView.superview) {
        CGPoint menuPoint = [self convertPoint:point toView:self.menuView];
        if ([self.menuView pointInside:menuPoint withEvent:event]) {
            return [self.menuView hitTest:menuPoint withEvent:event];
        }
    }

    // Never swallow touches landing on the right-edge vertical scroll strip or freely draggable FPS/stats HUD
    if (self.isScrollStripVisible && self.vncScrollStripView && !self.vncScrollStripView.hidden && self.vncScrollStripView.superview) {
        CGPoint stripPoint = [self convertPoint:point toView:self.vncScrollStripView];
        if ([self.vncScrollStripView pointInside:stripPoint withEvent:event]) {
            return nil;
        }
    }
    if (self.superview) {
        for (UIView *sibling in self.superview.subviews) {
            if (!sibling.hidden && sibling.alpha > 0.01 &&
                [NSStringFromClass([sibling class]) isEqualToString:@"ScrcpyStatsHUDView"]) {
                CGPoint hudPoint = [self convertPoint:point toView:sibling];
                if ([sibling pointInside:hudPoint withEvent:event]) {
                    return nil;
                }
            }
        }
    }

    if (self.currentDeviceType == ScrcpyDeviceTypeVNC || self.currentDeviceType == ScrcpyDeviceTypeRDP) {
        return self;
    }

    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.isShortcutsPanelVisible) {
        return NO;
    }

    if (CGRectContainsPoint(self.capsuleView.frame, point)) {
        return YES;
    }

    if (self.isExpanded && !self.menuView.hidden && self.menuView.superview) {
        CGPoint menuPoint = [self convertPoint:point toView:self.menuView];
        if ([self.menuView pointInside:menuPoint withEvent:event]) {
            return YES;
        }
    }

    if (self.isScrollStripVisible && self.vncScrollStripView && !self.vncScrollStripView.hidden && self.vncScrollStripView.superview) {
        CGPoint stripPoint = [self convertPoint:point toView:self.vncScrollStripView];
        if ([self.vncScrollStripView pointInside:stripPoint withEvent:event]) {
            return NO;
        }
    }
    if (self.superview) {
        for (UIView *sibling in self.superview.subviews) {
            if (!sibling.hidden && sibling.alpha > 0.01 &&
                [NSStringFromClass([sibling class]) isEqualToString:@"ScrcpyStatsHUDView"]) {
                CGPoint hudPoint = [self convertPoint:point toView:sibling];
                if ([sibling pointInside:hudPoint withEvent:event]) {
                    return NO;
                }
            }
        }
    }

    if (self.currentDeviceType == ScrcpyDeviceTypeVNC || self.currentDeviceType == ScrcpyDeviceTypeRDP) {
        return YES;
    }

    return NO;
}

#pragma mark - Window Helper

- (UIWindow *)activeWindow {
    // SDL3 replaced SDL_GetWindowWMInfo with the per-window properties bag.
    SDL_Window *window = SDL_GetMouseFocus();
    if (window) {
        SDL_PropertiesID props = SDL_GetWindowProperties(window);
        UIWindow *uiWindow = (__bridge UIWindow *)
            SDL_GetPointerProperty(props, SDL_PROP_WINDOW_UIKIT_WINDOW_POINTER, NULL);
        if (uiWindow) {
            return uiWindow;
        }
    }
    return [UIApplication sharedApplication].keyWindow;
}

#pragma mark - Public Methods

- (void)addToActiveWindow {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    LOG_POSITION(@"addToActiveWindow called");

    [self updateLayout];

    self.userInteractionEnabled = YES;
    self.capsuleView.userInteractionEnabled = YES;
    self.menuView.userInteractionEnabled = YES;

    for (UIView *subview in self.menuView.subviews) {
        if ([subview isKindOfClass:[UIButton class]]) {
            UIButton *button = (UIButton *)subview;
            button.exclusiveTouch = YES;
        }
    }

    self.maskView = [[ScrcpyMenuMaskView alloc] initWithFrame:window.bounds];
    self.maskView.delegate = self;

    self.capsuleBackgroundView.alpha = 1.0;
    self.capsuleView.alpha = ScrcpyToolbarOpacity();

    [window addSubview:self];
}

- (void)updateLayout {
    UIWindow *window = [self activeWindow];
    if (!window) return;

    LOG_POSITION(@"updateLayout called");

    [self updatePositionFromRatio];

    if (self.isExpanded) {
        [self updateMenuPosition];
    }
    if (self.isShortcutsPanelVisible) {
        [self positionVNCShortcutsPanelInWindow:window];
    }
    if (self.isScrollStripVisible) {
        [self positionVNCScrollStripInWindow:window];
    }
}

#pragma mark - Device Type Configuration

- (NSInteger)visibleButtonCount {
    NSInteger count = 0;
    if (!self.backButton.hidden) count++;
    if (!self.homeButton.hidden) count++;
    if (!self.switchButton.hidden) count++;
    if (!self.keyboardButton.hidden) count++;
    if (!self.rotateButton.hidden) count++;
    if (!self.statsButton.hidden) count++;
    if (!self.shortcutsButton.hidden) count++;
    if (!self.scrollStripButton.hidden) count++;
    if (!self.clipboardSyncButton.hidden) count++;
    if (!self.disconnectButton.hidden) count++;
    return count;
}

+ (ScrcpyDeviceType)deviceTypeFromString:(NSString *)deviceTypeString {
    NSString *lower = deviceTypeString.lowercaseString;
    if ([lower isEqualToString:kDeviceTypeVNC]) {
        return ScrcpyDeviceTypeVNC;
    } else if ([lower isEqualToString:kDeviceTypeRDP]) {
        return ScrcpyDeviceTypeRDP;
    } else if ([lower isEqualToString:kDeviceTypeADB]) {
        return ScrcpyDeviceTypeADB;
    } else {
        return ScrcpyDeviceTypeADB;
    }
}

- (void)configureForDeviceType:(ScrcpyDeviceType)deviceType {
    self.currentDeviceType = deviceType;

    if (deviceType == ScrcpyDeviceTypeADB) {
        self.backButton.hidden = NO;
        self.homeButton.hidden = NO;
        self.switchButton.hidden = NO;
        self.keyboardButton.hidden = NO;
        self.rotateButton.hidden = NO;
        self.statsButton.hidden = NO;
        self.shortcutsButton.hidden = YES;
        self.scrollStripButton.hidden = YES;
        self.clipboardSyncButton.hidden = YES;
        self.disconnectButton.hidden = NO;

        [self hideVNCScrollStrip];
        [self removePinchGesture];
        [self removeDragGesture];
        [self removeTapGesture];

        LOG_POSITION(@"Configured menu for ADB device - uniform icon toolbar ready");
    } else if (deviceType == ScrcpyDeviceTypeVNC || deviceType == ScrcpyDeviceTypeRDP) {
        self.backButton.hidden = YES;
        self.homeButton.hidden = YES;
        self.switchButton.hidden = YES;
        self.keyboardButton.hidden = NO;
        self.rotateButton.hidden = NO;
        self.statsButton.hidden = NO;
        self.shortcutsButton.hidden = NO;
        self.scrollStripButton.hidden = NO;
        self.clipboardSyncButton.hidden = NO;
        self.disconnectButton.hidden = NO;

        LOG_POSITION(@"🐆 [ScrcpyMenuView] Scheduling desktop gestures setup with 0.3s delay");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LOG_POSITION(@"🐆 [ScrcpyMenuView] Adding desktop gestures now");
            [self addPinchGesture];
            [self addDragGesture];
            [self addTapGesture];
            [self setupGesturePriorities];
            LOG_POSITION(@"🐆 [ScrcpyMenuView] Desktop gestures setup completed");
        });

        LOG_POSITION(@"Configured menu for desktop device (%ld) - pinch and pointer gestures enabled", (long)deviceType);
    }

    [self updateButtonLayout];
}

- (NSArray<UIButton *> *)getVisibleButtons {
    NSMutableArray *visibleButtons = [NSMutableArray array];

    if (!self.backButton.hidden) [visibleButtons addObject:self.backButton];
    if (!self.homeButton.hidden) [visibleButtons addObject:self.homeButton];
    if (!self.switchButton.hidden) [visibleButtons addObject:self.switchButton];
    if (!self.keyboardButton.hidden) [visibleButtons addObject:self.keyboardButton];
    if (!self.rotateButton.hidden) [visibleButtons addObject:self.rotateButton];
    if (!self.statsButton.hidden) [visibleButtons addObject:self.statsButton];
    if (!self.shortcutsButton.hidden) [visibleButtons addObject:self.shortcutsButton];
    if (!self.scrollStripButton.hidden) [visibleButtons addObject:self.scrollStripButton];
    if (!self.clipboardSyncButton.hidden) [visibleButtons addObject:self.clipboardSyncButton];
    if (!self.disconnectButton.hidden) [visibleButtons addObject:self.disconnectButton];

    return [visibleButtons copy];
}

- (void)updateButtonLayout {
    if (!self.menuView) return;

    if (self.isUpdatingButtonLayout) {
        LOG_POSITION(@"🔧 updateButtonLayout skipped - already updating");
        return;
    }
    self.isUpdatingButtonLayout = YES;

    NSArray<UIButton *> *visibleButtons = [self getVisibleButtons];

    if (visibleButtons.count == 0) {
        LOG_POSITION(@"No visible buttons to layout");
        self.isUpdatingButtonLayout = NO;
        return;
    }

    LOG_POSITION(@"🔧 Starting updateButtonLayout - Device type: %ld", (long)self.currentDeviceType);
    LOG_POSITION(@"🔧 Visible buttons count: %ld", (long)visibleButtons.count);

    CGFloat buttonWidth = kButtonWidth;
    CGFloat buttonHeight = kButtonHeight;
    CGFloat spacing = kButtonSpacing;

    CGFloat totalButtonsWidth = visibleButtons.count * buttonWidth + (visibleButtons.count - 1) * spacing;
    CGFloat idealMenuWidth = totalButtonsWidth + kMenuHorizontalPadding * 2;

    CGRect currentFrame = self.menuView.frame;
    CGFloat menuHeight = currentFrame.size.height;

    self.menuView.frame = CGRectMake(currentFrame.origin.x, currentFrame.origin.y, idealMenuWidth, menuHeight);

    CGFloat containerStartX = kMenuHorizontalPadding;
    CGFloat containerY = (menuHeight - buttonHeight) / 2.0;

    for (NSInteger i = 0; i < (NSInteger)visibleButtons.count; i++) {
        UIButton *button = visibleButtons[i];
        CGFloat xPosition = containerStartX + i * (buttonWidth + spacing);

        button.translatesAutoresizingMaskIntoConstraints = YES;
        button.frame = CGRectMake(xPosition, containerY, buttonWidth, buttonHeight);

        [button setNeedsLayout];
        [button layoutIfNeeded];
    }

    UIView *menuGlassBg = [self.menuView viewWithTag:kMenuGlassBgTag];
    if (menuGlassBg) {
        menuGlassBg.frame = CGRectMake(0, 0, idealMenuWidth, menuHeight);
        [self layoutLiquidGlassChromeForContainer:menuGlassBg cornerRadius:kMenuCornerRadius];
    }

    [self.menuView setNeedsLayout];
    [self.menuView layoutIfNeeded];

    LOG_POSITION(@"Updated button layout: %ld visible buttons, menu width: %.1f, total buttons width: %.1f",
                 (long)visibleButtons.count, idealMenuWidth, totalButtonsWidth);

    self.isUpdatingButtonLayout = NO;
}

#pragma mark - Dynamic Island Avoidance

- (CGRect)getDynamicIslandRect:(UIWindow *)window {
    if (!window) return CGRectZero;

    CGRect screenBounds = window.bounds;
    CGFloat screenWidth = screenBounds.size.width;

    UIEdgeInsets safeAreaInsets = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safeAreaInsets = window.safeAreaInsets;
    }

    CGFloat dynamicIslandHeight = safeAreaInsets.top;
    CGFloat dynamicIslandX = (screenWidth - kDynamicIslandWidth) / 2.0;
    CGFloat dynamicIslandY = 0;

    CGRect dynamicIslandRect = CGRectMake(dynamicIslandX, dynamicIslandY, kDynamicIslandWidth, dynamicIslandHeight);

    LOG_POSITION(@"Dynamic Island rect: (%.1f, %.1f, %.1f, %.1f)",
                 dynamicIslandRect.origin.x, dynamicIslandRect.origin.y,
                 dynamicIslandRect.size.width, dynamicIslandRect.size.height);

    return dynamicIslandRect;
}

- (BOOL)doesCapsuleOverlapDynamicIsland:(UIWindow *)window {
    CGRect dynamicIslandRect = [self getDynamicIslandRect:window];

    if (dynamicIslandRect.size.height <= 0) {
        return NO;
    }

    CGRect capsuleRect = self.frame;
    BOOL overlap = CGRectIntersectsRect(capsuleRect, dynamicIslandRect);

    if (overlap) {
        LOG_POSITION(@"Capsule overlaps with Dynamic Island - Capsule: (%.1f, %.1f, %.1f, %.1f), Island: (%.1f, %.1f, %.1f, %.1f)",
                     capsuleRect.origin.x, capsuleRect.origin.y, capsuleRect.size.width, capsuleRect.size.height,
                     dynamicIslandRect.origin.x, dynamicIslandRect.origin.y, dynamicIslandRect.size.width, dynamicIslandRect.size.height);
    }

    return overlap;
}

- (CGPoint)adjustPositionToAvoidDynamicIsland:(UIWindow *)window {
    CGRect dynamicIslandRect = [self getDynamicIslandRect:window];

    if (dynamicIslandRect.size.height <= 0) {
        return self.frame.origin;
    }

    CGRect capsuleRect = self.frame;
    CGRect screenBounds = window.bounds;

    CGFloat moveLeft = dynamicIslandRect.origin.x - (capsuleRect.origin.x + capsuleRect.size.width);
    CGFloat moveRight = (dynamicIslandRect.origin.x + dynamicIslandRect.size.width) - capsuleRect.origin.x;
    CGFloat moveDown = (dynamicIslandRect.origin.y + dynamicIslandRect.size.height) - capsuleRect.origin.y;

    CGFloat newX = capsuleRect.origin.x;
    CGFloat newY = capsuleRect.origin.y;

    if (fabs(moveLeft) <= fabs(moveRight)) {
        newX = capsuleRect.origin.x + moveLeft;
        LOG_POSITION(@"Avoiding Dynamic Island by moving left by %.1f", fabs(moveLeft));
    } else {
        newX = capsuleRect.origin.x + moveRight;
        LOG_POSITION(@"Avoiding Dynamic Island by moving right by %.1f", moveRight);
    }

    if (newX < 0 || newX + capsuleRect.size.width > screenBounds.size.width) {
        newX = capsuleRect.origin.x;
        newY = capsuleRect.origin.y + moveDown;
        LOG_POSITION(@"Horizontal movement out of bounds, moving down by %.1f instead", moveDown);
    }

    newX = MAX(0, MIN(screenBounds.size.width - capsuleRect.size.width, newX));
    newY = MAX(0, MIN(screenBounds.size.height - capsuleRect.size.height, newY));

    LOG_POSITION(@"Adjusted position to avoid Dynamic Island: (%.1f, %.1f) -> (%.1f, %.1f)",
                 capsuleRect.origin.x, capsuleRect.origin.y, newX, newY);

    return CGPointMake(newX, newY);
}

#pragma mark - Button Touch Event Handlers

- (void)buttonTouchDown:(UIButton *)sender {
    [self animateButton:sender pressed:YES];
}

- (void)buttonTouchUpInside:(UIButton *)sender {
    [self animateButton:sender pressed:NO];
    NSString *buttonType = sender.accessibilityIdentifier;
    [self handleButtonAction:buttonType];
}

- (void)buttonTouchUpOutside:(UIButton *)sender {
    [self animateButton:sender pressed:NO];
}

- (void)buttonTouchCancel:(UIButton *)sender {
    [self animateButton:sender pressed:NO];
}

- (void)animateButton:(UIButton *)button pressed:(BOOL)pressed {
    [UIView animateWithDuration:0.1 animations:^{
        button.alpha = pressed ? 0.5 : 1.0;
        button.transform = pressed ? CGAffineTransformMakeScale(0.9, 0.9) : CGAffineTransformIdentity;
    }];
}

- (void)handleButtonAction:(NSString *)buttonType {
    if ([buttonType isEqualToString:kIconBackButton]) {
        [self backButtonTapped:nil];
    } else if ([buttonType isEqualToString:kIconHomeButton]) {
        [self homeButtonTapped:nil];
    } else if ([buttonType isEqualToString:kIconSwitchButton]) {
        [self switchButtonTapped:nil];
    } else if ([buttonType isEqualToString:kIconKeyboardButton]) {
        [self keyboardButtonTapped:nil];
    } else if ([buttonType isEqualToString:kIconRotateButton]) {
        [self rotateButtonTapped:nil];
    } else if ([buttonType isEqualToString:kIconStatsButton]) {
        [self statsButtonTapped:nil];
    } else if ([buttonType isEqualToString:kIconShortcutsButton]) {
        [self shortcutsButtonTapped:nil];
    } else if ([buttonType isEqualToString:kIconScrollStripButton]) {
        [self scrollStripButtonTapped:nil];
    } else if ([buttonType isEqualToString:kIconClipboardSyncButton]) {
        if (self.isExpanded) {
            [self toggleMenuExpansion];
        }
        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCSyncClipboardRequest object:nil];
    } else if ([buttonType isEqualToString:kIconDisconnectButton]) {
        [self disconnectButtonTapped:nil];
    }
}

@end
