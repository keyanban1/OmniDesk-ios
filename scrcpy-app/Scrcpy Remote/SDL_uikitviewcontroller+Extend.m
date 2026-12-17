//
//  SDL_uikitviewcontroller+Extend.m
//  Scrcpy Remote
//
//  Created by Ethan on 1/4/25.
//

#import "SDL_uikitviewcontroller+Extend.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <SDL3/SDL.h>
#import <SDL3/SDL_events.h>
#import <SDL3/SDL_system.h>
#import "ScrcpyClientWrapper.h"
#import "ADBClient.h"
#import "ScrcpyADBClient.h"
#import "ScrcpyRuntime.h"
#import "ScrcpyMenuView.h"
#import "ScrcpyInputMaskView.h"
#import "ScrcpyCommon.h"
#import "Scrcpy_Remote-Swift.h"
#import "ScrcpyConstants.h"
#import "scrcpy-porting.h"

// External notification name from ScrcpyRuntime
extern NSString * const ScrcpyRemoteOrientationChangedNotification;
// VNC real-time frame/byte stats, adaptive quality tier & keyboard viewport sync from VNCClient.framework
extern void VNCRuntimeGetStreamStats(uint64_t *framesOut, uint64_t *bytesOut);
extern int VNCRuntimeGetAdaptiveQualityTier(void);
extern int VNCRuntimeGetQualityModePreference(void);
extern void VNCRuntimeSetQualityModePreference(int mode);
extern NSString * const ScrcpyVNCQualityModeDidChangeNotification;
extern void VNCRuntimeSetKeyboardCoveredRatio(float coveredRatio);
extern void RDPRuntimeGetStreamStats(uint64_t *framesOut, uint64_t *bytesOut);
extern int RDPRuntimeGetNetworkQualityTier(void);
extern void RDPRuntimeSetKeyboardCoveredRatio(float coveredRatio);

// Track last known window size for Stage Manager detection
static CGSize g_lastKnownViewSize = {0, 0};

static NSString * const kStatsHUDEnabledDefaultsKey = @"scrcpy.stats_hud.enabled";
static NSString * const kStatsHUDPosXRatioDefaultsKey = @"scrcpy.stats_hud.pos_x_ratio";
static NSString * const kStatsHUDPosYRatioDefaultsKey = @"scrcpy.stats_hud.pos_y_ratio";
static NSString * const kStatsHUDOpacityDefaultsKey = @"settings.overlay.stats_opacity";

static inline CGFloat ScrcpyStatsHUDOpacity(void) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:kStatsHUDOpacityDefaultsKey] == nil) {
        return 0.88;
    }
    double val = [defaults doubleForKey:kStatsHUDOpacityDefaultsKey];
    return (CGFloat)MAX(0.15, MIN(1.0, val));
}

@interface ScrcpyStatsHUDView : UIView
@property (nonatomic, assign) BOOL isADBDevice;
- (void)showInWindow:(UIWindow *)window;
- (void)hideAndStop;
- (void)snapToSavedCornerInWindow:(UIWindow *)window animated:(BOOL)animated;
@end

@interface ScrcpyStatsHUDView ()
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *statusDot;
@property (nonatomic, strong) UILabel *fpsLabel;
@property (nonatomic, strong) UIView *dividerView;
@property (nonatomic, strong) UILabel *rateLabel;
@property (nonatomic, strong, nullable) UILabel *modeToastLabel;
@property (nonatomic, assign) NSUInteger modeToastGeneration;
@property (nonatomic, strong, nullable) NSTimer *refreshTimer;
@property (nonatomic, assign) uint64_t lastFrames;
@property (nonatomic, assign) uint64_t lastBytes;
@property (nonatomic, assign) CFTimeInterval lastSampleTime;
@property (nonatomic, assign) CGFloat posXRatio;
@property (nonatomic, assign) CGFloat posYRatio;
@property (nonatomic, assign) BOOL isDraggingHUD;
@end

@implementation ScrcpyStatsHUDView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:CGRectMake(0, 0, 162.0, 28.0)];
    if (self) {
        self.clipsToBounds = NO;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.26;
        self.layer.shadowRadius = 8.0;
        self.layer.shadowOffset = CGSizeMake(0, 3.0);
        self.layer.zPosition = 945.0;
        self.userInteractionEnabled = YES;

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if ([defaults objectForKey:kStatsHUDPosXRatioDefaultsKey] != nil) {
            _posXRatio = (CGFloat)MAX(0.0, MIN(1.0, [defaults doubleForKey:kStatsHUDPosXRatioDefaultsKey]));
        } else {
            _posXRatio = 1.0; // 默认右上角
        }
        if ([defaults objectForKey:kStatsHUDPosYRatioDefaultsKey] != nil) {
            _posYRatio = (CGFloat)MAX(0.0, MIN(1.0, [defaults doubleForKey:kStatsHUDPosYRatioDefaultsKey]));
        } else {
            _posYRatio = 0.0;
        }

        UIView *glassContainer = [[UIView alloc] initWithFrame:self.bounds];
        glassContainer.layer.cornerRadius = 14.0;
        glassContainer.clipsToBounds = YES;
        glassContainer.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        glassContainer.userInteractionEnabled = NO;
        [self addSubview:glassContainer];

        UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
        _blurView = [[UIVisualEffectView alloc] initWithEffect:blur];
        _blurView.frame = glassContainer.bounds;
        _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _blurView.userInteractionEnabled = NO;
        [glassContainer addSubview:_blurView];

        // Curved Liquid Glass lens sheen
        CAGradientLayer *sheenLayer = [CAGradientLayer layer];
        sheenLayer.frame = glassContainer.bounds;
        sheenLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.32].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.06].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.00].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor
        ];
        sheenLayer.locations = @[@0.0, @0.4, @0.7, @1.0];
        sheenLayer.startPoint = CGPointMake(0.2, 0.0);
        sheenLayer.endPoint = CGPointMake(0.8, 1.0);
        [glassContainer.layer addSublayer:sheenLayer];

        // Diagonal refractive specular rim
        CAGradientLayer *rimLayer = [CAGradientLayer layer];
        rimLayer.frame = glassContainer.bounds;
        rimLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.75].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.14].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.44].CGColor
        ];
        rimLayer.locations = @[@0.0, @0.5, @1.0];
        rimLayer.startPoint = CGPointMake(0.0, 0.0);
        rimLayer.endPoint = CGPointMake(1.0, 1.0);
        CAShapeLayer *rimMask = [CAShapeLayer layer];
        rimMask.frame = glassContainer.bounds;
        rimMask.fillColor = [UIColor clearColor].CGColor;
        rimMask.strokeColor = [UIColor whiteColor].CGColor;
        rimMask.lineWidth = 1.15;
        rimMask.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(glassContainer.bounds, 0.575, 0.575) cornerRadius:13.425].CGPath;
        rimLayer.mask = rimMask;
        [glassContainer.layer addSublayer:rimLayer];

        _statusDot = [[UIView alloc] initWithFrame:CGRectMake(10.0, 10.5, 7.0, 7.0)];
        _statusDot.layer.cornerRadius = 3.5;
        _statusDot.backgroundColor = [UIColor systemGreenColor];
        [_blurView.contentView addSubview:_statusDot];

        _fpsLabel = [[UILabel alloc] initWithFrame:CGRectMake(22.0, 0, 48.0, 28.0)];
        _fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
        _fpsLabel.textColor = [UIColor whiteColor];
        _fpsLabel.textAlignment = NSTextAlignmentLeft;
        _fpsLabel.text = @"-- FPS";
        [_blurView.contentView addSubview:_fpsLabel];

        _dividerView = [[UIView alloc] initWithFrame:CGRectMake(73.0, 7.0, 1.0, 14.0)];
        _dividerView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.25];
        [_blurView.contentView addSubview:_dividerView];

        _rateLabel = [[UILabel alloc] initWithFrame:CGRectMake(79.0, 0, 73.0, 28.0)];
        _rateLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightSemibold];
        _rateLabel.textColor = [UIColor colorWithRed:0.42 green:0.96 blue:0.62 alpha:1.0];
        _rateLabel.textAlignment = NSTextAlignmentRight;
        _rateLabel.text = @"0 KB/s";
        [_blurView.contentView addSubview:_rateLabel];

        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleHUDPan:)];
        pan.cancelsTouchesInView = YES;
        [self addGestureRecognizer:pan];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleHUDTap:)];
        tap.numberOfTapsRequired = 1;
        [tap requireGestureRecognizerToFail:pan];
        [self addGestureRecognizer:tap];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleOrientationChange:)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleDefaultsChanged:)
                                                     name:NSUserDefaultsDidChangeNotification
                                                   object:nil];

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleVNCQualityModeChanged:)
                                                     name:ScrcpyVNCQualityModeDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_refreshTimer invalidate];
    _refreshTimer = nil;
    [_modeToastLabel removeFromSuperview];
    _modeToastLabel = nil;
}

- (void)handleDefaultsChanged:(NSNotification *)note {
    if (!self.isDraggingHUD && !self.hidden) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.isDraggingHUD && !self.hidden) {
                self.alpha = ScrcpyStatsHUDOpacity();
            }
        });
    }
}

- (void)showInWindow:(UIWindow *)window {
    if (!window) { return; }
    if (self.superview != window) {
        [self removeFromSuperview];
        [window addSubview:self];
    }
    [window bringSubviewToFront:self];
    self.hidden = NO;
    self.alpha = ScrcpyStatsHUDOpacity();
    [self snapToSavedCornerInWindow:window animated:NO];
    [self resetSamplingBaseline];
    [self startTimer];
}

- (void)hideAndStop {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
    self.modeToastGeneration++;
    [self.modeToastLabel removeFromSuperview];
    self.modeToastLabel = nil;
    self.hidden = YES;
    [self removeFromSuperview];
}

- (void)resetSamplingBaseline {
    uint64_t frames = 0, bytes = 0;
    [self readCurrentFrames:&frames bytes:&bytes];
    self.lastFrames = frames;
    self.lastBytes = bytes;
    self.lastSampleTime = CACurrentMediaTime();
}

- (void)readCurrentFrames:(uint64_t *)framesOut bytes:(uint64_t *)bytesOut {
    if (self.isADBDevice) {
        scrcpy_get_stream_stats(framesOut, bytesOut);
    } else {
        NSString *dt = [[SessionConnectionManager shared] getCurrentDeviceType];
        if ([dt.lowercaseString isEqualToString:@"rdp"]) {
            RDPRuntimeGetStreamStats(framesOut, bytesOut);
        } else {
            VNCRuntimeGetStreamStats(framesOut, bytesOut);
        }
    }
}

- (void)startTimer {
    [self.refreshTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        [weakSelf sampleAndUpdateLabels];
    }];
}

- (void)sampleAndUpdateLabels {
    uint64_t curFrames = 0, curBytes = 0;
    [self readCurrentFrames:&curFrames bytes:&curBytes];
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval dt = now - self.lastSampleTime;
    if (dt <= 0.1) { dt = 1.0; }

    uint64_t dFrames = (curFrames >= self.lastFrames) ? (curFrames - self.lastFrames) : curFrames;
    uint64_t dBytes = (curBytes >= self.lastBytes) ? (curBytes - self.lastBytes) : curBytes;

    self.lastFrames = curFrames;
    self.lastBytes = curBytes;
    self.lastSampleTime = now;

    double fps = (double)dFrames / dt;
    double bytesPerSec = (double)dBytes / dt;

    NSInteger roundedFPS = (NSInteger)llround(fps);
    self.fpsLabel.text = [NSString stringWithFormat:@"%ld FPS", (long)roundedFPS];

    NSString *currentType = [[SessionConnectionManager shared] getCurrentDeviceType];
    BOOL isRDP = [currentType.lowercaseString isEqualToString:@"rdp"];
    int qualityTier = self.isADBDevice
        ? scrcpy_get_network_quality_tier()
        : (isRDP ? RDPRuntimeGetNetworkQualityTier() : VNCRuntimeGetAdaptiveQualityTier());

    if (roundedFPS <= 0) {
        self.statusDot.backgroundColor = [UIColor systemGrayColor];
    } else if (self.isADBDevice) {
        if (roundedFPS >= 40) {
            self.statusDot.backgroundColor = [UIColor systemGreenColor];
        } else if (roundedFPS >= 18) {
            self.statusDot.backgroundColor = [UIColor systemOrangeColor];
        } else {
            self.statusDot.backgroundColor = (qualityTier >= 2)
                ? [UIColor systemRedColor]
                : [UIColor colorWithWhite:0.72 alpha:0.9];
        }
    } else {
        // VNC / RDP 均有省电帧率上限（RDP 30fps，VNC 依档位 30/20/12fps），按比例判定圆点颜色
        NSInteger targetFPS = isRDP ? 30 : ((qualityTier <= 0) ? 30 : ((qualityTier == 1) ? 20 : 12));
        NSInteger greenMin = MAX(8, (NSInteger)lround((double)targetFPS * 0.7));
        NSInteger orangeMin = MAX(4, (NSInteger)lround((double)targetFPS * 0.3));
        if (roundedFPS >= greenMin) {
            self.statusDot.backgroundColor = [UIColor systemGreenColor];
        } else if (roundedFPS >= orangeMin) {
            self.statusDot.backgroundColor = [UIColor systemOrangeColor];
        } else {
            // 桌面静止偶发刷光标/时钟（1~3fps）在正常网络下显示柔和灰，仅弱网时亮红
            self.statusDot.backgroundColor = (qualityTier >= 2)
                ? [UIColor systemRedColor]
                : [UIColor colorWithWhite:0.72 alpha:0.9];
        }
    }

    if (bytesPerSec >= 1024.0 * 1024.0) {
        self.rateLabel.text = [NSString stringWithFormat:@"%.1f MB/s", bytesPerSec / (1024.0 * 1024.0)];
    } else {
        self.rateLabel.text = [NSString stringWithFormat:@"%.0f KB/s", bytesPerSec / 1024.0];
    }

    [self applyRateColorForQualityTier:qualityTier];
}

- (UIColor *)colorForQualityTier:(int)qualityTier {
    if (qualityTier <= 0) {
        return [UIColor colorWithRed:0.42 green:0.96 blue:0.62 alpha:1.0];
    } else if (qualityTier == 1) {
        return [UIColor colorWithRed:1.0 green:0.78 blue:0.32 alpha:1.0];
    } else {
        return [UIColor colorWithRed:1.0 green:0.46 blue:0.46 alpha:1.0];
    }
}

- (void)applyRateColorForQualityTier:(int)qualityTier {
    self.rateLabel.textColor = [self colorForQualityTier:qualityTier];
}

- (void)handleVNCQualityModeChanged:(NSNotification *)note {
    (void)note;
    if (self.hidden || self.isADBDevice) { return; }
    NSString *currentType = [[SessionConnectionManager shared] getCurrentDeviceType];
    if ([currentType.lowercaseString isEqualToString:@"rdp"]) { return; }
    [self applyRateColorForQualityTier:VNCRuntimeGetAdaptiveQualityTier()];
}

- (void)handleHUDTap:(UITapGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateEnded) { return; }
    if (self.isADBDevice) { return; }
    NSString *currentType = [[SessionConnectionManager shared] getCurrentDeviceType];
    if ([currentType.lowercaseString isEqualToString:@"rdp"]) { return; }

    int curMode = VNCRuntimeGetQualityModePreference();
    int nextMode = (curMode < 0) ? 0 : ((curMode == 0) ? 1 : ((curMode == 1) ? 2 : -1));
    VNCRuntimeSetQualityModePreference(nextMode);

    UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic impactOccurred];

    int effectiveTier = VNCRuntimeGetAdaptiveQualityTier();
    [self applyRateColorForQualityTier:effectiveTier];

    NSString *toastText = nil;
    if (nextMode < 0) {
        NSString *sub = (effectiveTier <= 0) ? @"高清" : ((effectiveTier == 1) ? @"均衡" : @"省流");
        toastText = [NSString stringWithFormat:@"画质：自动（%@）", sub];
    } else if (nextMode == 0) {
        toastText = @"画质：高清";
    } else if (nextMode == 1) {
        toastText = @"画质：均衡";
    } else {
        toastText = @"画质：省流";
    }
    [self showModeToastText:toastText accentColor:[self colorForQualityTier:effectiveTier]];
}

- (void)showModeToastText:(NSString *)text accentColor:(UIColor *)accentColor {
    UIWindow *window = self.window ?: (UIWindow *)self.superview;
    if (!window || text.length == 0) { return; }

    if (!self.modeToastLabel) {
        UILabel *toast = [[UILabel alloc] initWithFrame:CGRectZero];
        toast.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        toast.textAlignment = NSTextAlignmentCenter;
        toast.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.84];
        toast.layer.cornerRadius = 11.0;
        toast.layer.borderWidth = 0.8;
        toast.clipsToBounds = YES;
        toast.userInteractionEnabled = NO;
        toast.layer.zPosition = 946.0;
        self.modeToastLabel = toast;
    }

    UILabel *toast = self.modeToastLabel;
    toast.text = text;
    toast.textColor = accentColor ?: [UIColor whiteColor];
    toast.layer.borderColor = [(accentColor ?: [UIColor whiteColor]) colorWithAlphaComponent:0.45].CGColor;
    [toast sizeToFit];
    CGFloat toastW = ceil(toast.bounds.size.width) + 18.0;
    CGFloat toastH = 22.0;

    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat minX = MAX(8.0, safe.left + 8.0);
    CGFloat maxX = MAX(minX, window.bounds.size.width - MAX(8.0, safe.right + 8.0) - toastW);
    CGFloat x = MAX(minX, MIN(maxX, CGRectGetMidX(self.frame) - toastW / 2.0));

    CGFloat belowY = CGRectGetMaxY(self.frame) + 6.0;
    CGFloat maxY = window.bounds.size.height - MAX(8.0, safe.bottom + 8.0) - toastH;
    CGFloat y = (belowY <= maxY) ? belowY : MAX(safe.top + 8.0, CGRectGetMinY(self.frame) - toastH - 6.0);
    toast.frame = CGRectMake(x, y, toastW, toastH);

    if (toast.superview != window) {
        [toast removeFromSuperview];
        [window addSubview:toast];
    }
    [window bringSubviewToFront:toast];

    NSUInteger gen = ++self.modeToastGeneration;
    toast.alpha = 0.0;
    toast.transform = CGAffineTransformMakeScale(0.92, 0.92);
    [UIView animateWithDuration:0.16 animations:^{
        toast.alpha = 1.0;
        toast.transform = CGAffineTransformIdentity;
    }];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.modeToastGeneration != gen) { return; }
        [UIView animateWithDuration:0.22 animations:^{
            strongSelf.modeToastLabel.alpha = 0.0;
        } completion:^(BOOL finished) {
            if (strongSelf.modeToastGeneration == gen) {
                [strongSelf.modeToastLabel removeFromSuperview];
            }
        }];
    });
}

- (CGRect)safeDraggableOriginBoundsInWindow:(UIWindow *)window {
    CGRect bounds = window.bounds;
    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat margin = 8.0;
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;

    CGFloat minX = MAX(margin, safe.left + margin);
    CGFloat maxX = MAX(minX, bounds.size.width - MAX(margin, safe.right + margin) - w);
    CGFloat minY = MAX(margin, safe.top + margin);
    CGFloat maxY = MAX(minY, bounds.size.height - MAX(margin, safe.bottom + margin) - h);
    return CGRectMake(minX, minY, maxX - minX, maxY - minY);
}

- (void)snapToSavedCornerInWindow:(UIWindow *)window animated:(BOOL)animated {
    if (!window || self.isDraggingHUD) { return; }
    CGRect span = [self safeDraggableOriginBoundsInWindow:window];
    CGFloat x = span.origin.x + span.size.width * MAX(0.0, MIN(1.0, self.posXRatio));
    CGFloat y = span.origin.y + span.size.height * MAX(0.0, MIN(1.0, self.posYRatio));
    CGRect target = CGRectMake(x, y, self.bounds.size.width, self.bounds.size.height);
    if (animated) {
        [UIView animateWithDuration:0.26
                              delay:0
             usingSpringWithDamping:0.82
              initialSpringVelocity:0.4
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self.transform = CGAffineTransformIdentity;
            self.frame = target;
            self.alpha = ScrcpyStatsHUDOpacity();
        } completion:nil];
    } else {
        self.transform = CGAffineTransformIdentity;
        self.frame = target;
        self.alpha = ScrcpyStatsHUDOpacity();
    }
}

- (void)handleHUDPan:(UIPanGestureRecognizer *)gesture {
    UIWindow *window = self.window ?: (UIWindow *)self.superview;
    if (!window) { return; }

    CGPoint translation = [gesture translationInView:window];
    if (gesture.state == UIGestureRecognizerStateBegan) {
        self.isDraggingHUD = YES;
        [window bringSubviewToFront:self];
        [UIView animateWithDuration:0.12 animations:^{
            self.transform = CGAffineTransformMakeScale(1.04, 1.04);
            self.alpha = MAX(ScrcpyStatsHUDOpacity(), 0.92);
        }];
    } else if (gesture.state == UIGestureRecognizerStateChanged) {
        CGPoint c = self.center;
        CGFloat halfW = self.bounds.size.width / 2.0;
        CGFloat halfH = self.bounds.size.height / 2.0;
        c.x = MAX(halfW + 4.0, MIN(window.bounds.size.width - halfW - 4.0, c.x + translation.x));
        c.y = MAX(halfH + 4.0, MIN(window.bounds.size.height - halfH - 4.0, c.y + translation.y));
        self.center = c;
        [gesture setTranslation:CGPointZero inView:window];
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        self.isDraggingHUD = NO;
        // 自由停留在屏幕任意位置（仅做安全区边缘防裁切，不再强制吸附四角）
        CGRect span = [self safeDraggableOriginBoundsInWindow:window];
        CGFloat rawX = self.center.x - self.bounds.size.width / 2.0;
        CGFloat rawY = self.center.y - self.bounds.size.height / 2.0;
        CGFloat clampedX = MAX(span.origin.x, MIN(span.origin.x + span.size.width, rawX));
        CGFloat clampedY = MAX(span.origin.y, MIN(span.origin.y + span.size.height, rawY));

        self.posXRatio = (span.size.width > 1.0) ? ((clampedX - span.origin.x) / span.size.width) : 0.5;
        self.posYRatio = (span.size.height > 1.0) ? ((clampedY - span.origin.y) / span.size.height) : 0.0;

        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        [defaults setDouble:(double)self.posXRatio forKey:kStatsHUDPosXRatioDefaultsKey];
        [defaults setDouble:(double)self.posYRatio forKey:kStatsHUDPosYRatioDefaultsKey];

        [self snapToSavedCornerInWindow:window animated:YES];
    }
}

- (void)handleOrientationChange:(NSNotification *)note {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (weakSelf.window && !weakSelf.hidden) {
            [weakSelf snapToSavedCornerInWindow:weakSelf.window animated:YES];
        }
    });
}

@end

@interface SDL_uikitviewcontroller () <ScrcpyMenuViewDelegate, UIGestureRecognizerDelegate>
// NOTE: homeIndicatorHidden is SDL3's own ivar; we drive it through
// SDL_HINT_IOS_HIDE_HOME_INDICATOR rather than redeclaring it here.
- (void)showStatsHUDIfPossible;
- (void)notifySDLWindowSizeChangeForced:(BOOL)force;
- (void)notifySDLWindowSizeChangeForced:(BOOL)force rdpViewportSize:(CGSize)rdpViewportSize;
@end

// Sentinel associated with SDL_uikitviewcontroller so we clean up observers
// when the VC deallocates WITHOUT overriding SDL3's own -dealloc in a category.
@interface ScrcpyVCDeallocSentinel : NSObject
@property (nonatomic, assign) __unsafe_unretained id target;
@property (nonatomic, weak) ScrcpyStatsHUDView *statsHUDView;
@end

@implementation ScrcpyVCDeallocSentinel
- (void)dealloc {
    if (self.target) {
        [[NSNotificationCenter defaultCenter] removeObserver:self.target];
    }
    ScrcpyStatsHUDView *hud = self.statsHUDView;
    if (hud) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [hud hideAndStop];
        });
    }
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "0");
}
@end

@implementation SDL_uikitviewcontroller (Extend)

// Key for menuView associated object
static char menuViewKey;
static char inputMaskViewKey;
static char lockedOrientationMaskKey;
static char orientationLockEnabledKey;
static char manualOrientationOverrideKey;
static char lastTapYRatioKey;
static char currentKeyboardShiftYKey;
static char lastKeyboardFrameKey;
static char tapTrackerGestureKey;
static char statsHUDViewKey;
static char imeCheckGenerationKey;
static char imeCheckInFlightKey;
static char lastKeyboardDismissTimeKey;
static char lastKnownAndroidIMEVisibleKey;

static SDL_Window *ScrcpyActiveSDLWindow(void) {
    SDL_Window *win = SDL_GetKeyboardFocus();
    if (!win) {
        win = SDL_GetMouseFocus();
    }
    if (!win) {
        int count = 0;
        SDL_Window **wins = SDL_GetWindows(&count);
        if (wins) {
            if (count > 0) {
                win = wins[0];
            }
            SDL_free(wins);
        }
    }
    return win;
}

#pragma mark - Method Swizzling for Orientation Control

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class class = [self class];

        // Swizzle supportedInterfaceOrientations
        SEL originalSelector = @selector(supportedInterfaceOrientations);
        SEL swizzledSelector = @selector(scrcpy_supportedInterfaceOrientations);

        Method originalMethod = class_getInstanceMethod(class, originalSelector);
        Method swizzledMethod = class_getInstanceMethod(class, swizzledSelector);

        // If the original method doesn't exist, add it first
        BOOL didAddMethod = class_addMethod(class,
                                            originalSelector,
                                            method_getImplementation(swizzledMethod),
                                            method_getTypeEncoding(swizzledMethod));

        if (didAddMethod) {
            class_replaceMethod(class,
                               swizzledSelector,
                               method_getImplementation(originalMethod),
                               method_getTypeEncoding(originalMethod));
        } else {
            method_exchangeImplementations(originalMethod, swizzledMethod);
        }

        NSLog(@"📱 [SDL_uikitviewcontroller] Method swizzling completed for supportedInterfaceOrientations");

        // Preserve SDL/UIKit's original transition handling while observing the
        // completed size change for RDP's adaptive desktop resize.
        SEL transitionSelector = @selector(viewWillTransitionToSize:withTransitionCoordinator:);
        SEL scrcpyTransitionSelector = @selector(scrcpy_viewWillTransitionToSize:withTransitionCoordinator:);
        Method transitionMethod = class_getInstanceMethod(class, transitionSelector);
        Method scrcpyTransitionMethod = class_getInstanceMethod(class, scrcpyTransitionSelector);
        BOOL didAddTransitionMethod = class_addMethod(class,
                                                      transitionSelector,
                                                      method_getImplementation(scrcpyTransitionMethod),
                                                      method_getTypeEncoding(scrcpyTransitionMethod));
        if (didAddTransitionMethod) {
            class_replaceMethod(class,
                                scrcpyTransitionSelector,
                                method_getImplementation(transitionMethod),
                                method_getTypeEncoding(transitionMethod));
        } else {
            method_exchangeImplementations(transitionMethod, scrcpyTransitionMethod);
        }
        NSLog(@"📐 [SDL_uikitviewcontroller] Method swizzling completed for size transitions");
    });
}

- (UIInterfaceOrientationMask)scrcpy_supportedInterfaceOrientations {
    // If orientation lock is enabled, return only the locked orientation
    if ([self isOrientationLockEnabled]) {
        UIInterfaceOrientationMask lockedMask = [self lockedOrientationMask];
        NSLog(@"📱 [SDL_uikitviewcontroller] Returning locked orientation mask: %lu", (unsigned long)lockedMask);
        return lockedMask;
    }

    // Otherwise, call original implementation (which allows all orientations)
    return [self scrcpy_supportedInterfaceOrientations];
}

// Getter for menuView
- (ScrcpyMenuView *)menuView {
    return objc_getAssociatedObject(self, &menuViewKey);
}

// Setter for menuView
- (void)setMenuView:(ScrcpyMenuView *)menuView {
    objc_setAssociatedObject(self, &menuViewKey, menuView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Getter for inputMaskView
- (ScrcpyInputMaskView *)inputMaskView {
    return objc_getAssociatedObject(self, &inputMaskViewKey);
}

// Setter for inputMaskView
- (void)setInputMaskView:(ScrcpyInputMaskView *)inputMaskView {
    objc_setAssociatedObject(self, &inputMaskViewKey, inputMaskView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Getter for lockedOrientationMask
- (UIInterfaceOrientationMask)lockedOrientationMask {
    NSNumber *value = objc_getAssociatedObject(self, &lockedOrientationMaskKey);
    return value ? [value unsignedIntegerValue] : UIInterfaceOrientationMaskAll;
}

// Setter for lockedOrientationMask
- (void)setLockedOrientationMask:(UIInterfaceOrientationMask)mask {
    objc_setAssociatedObject(self, &lockedOrientationMaskKey, @(mask), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// Getter for orientationLockEnabled
- (BOOL)isOrientationLockEnabled {
    NSNumber *value = objc_getAssociatedObject(self, &orientationLockEnabledKey);
    return value ? [value boolValue] : NO;
}

// Setter for orientationLockEnabled
- (void)setOrientationLockEnabled:(BOOL)enabled {
    objc_setAssociatedObject(self, &orientationLockEnabledKey, @(enabled), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (BOOL)isManualOrientationOverride {
    NSNumber *value = objc_getAssociatedObject(self, &manualOrientationOverrideKey);
    return value ? [value boolValue] : NO;
}

- (void)setManualOrientationOverride:(BOOL)overrideEnabled {
    objc_setAssociatedObject(self, &manualOrientationOverrideKey, @(overrideEnabled), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (CGFloat)lastTapYRatio {
    NSNumber *value = objc_getAssociatedObject(self, &lastTapYRatioKey);
    // Default to lower area (0.82) when no tap has been recorded yet so bottom chat inputs lift cleanly
    return value ? [value doubleValue] : 0.82;
}

- (void)setLastTapYRatio:(CGFloat)ratio {
    CGFloat clamped = MAX(0.0, MIN(1.0, ratio));
    objc_setAssociatedObject(self, &lastTapYRatioKey, @(clamped), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (CGFloat)currentKeyboardShiftY {
    NSNumber *value = objc_getAssociatedObject(self, &currentKeyboardShiftYKey);
    return value ? [value doubleValue] : 0.0;
}

- (void)setCurrentKeyboardShiftY:(CGFloat)shiftY {
    objc_setAssociatedObject(self, &currentKeyboardShiftYKey, @(shiftY), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (CGRect)lastKeyboardFrameInWindow {
    NSValue *value = objc_getAssociatedObject(self, &lastKeyboardFrameKey);
    return value ? [value CGRectValue] : CGRectZero;
}

- (void)setLastKeyboardFrameInWindow:(CGRect)frame {
    objc_setAssociatedObject(self, &lastKeyboardFrameKey, [NSValue valueWithCGRect:frame], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (UITapGestureRecognizer *)tapTrackerGesture {
    return objc_getAssociatedObject(self, &tapTrackerGestureKey);
}

- (void)setTapTrackerGesture:(UITapGestureRecognizer *)gesture {
    objc_setAssociatedObject(self, &tapTrackerGestureKey, gesture, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (ScrcpyStatsHUDView *)statsHUDView {
    return objc_getAssociatedObject(self, &statsHUDViewKey);
}

- (void)setStatsHUDView:(ScrcpyStatsHUDView *)hudView {
    objc_setAssociatedObject(self, &statsHUDViewKey, hudView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (NSUInteger)imeCheckGeneration {
    NSNumber *val = objc_getAssociatedObject(self, &imeCheckGenerationKey);
    return val ? [val unsignedIntegerValue] : 0;
}

- (void)setImeCheckGeneration:(NSUInteger)gen {
    objc_setAssociatedObject(self, &imeCheckGenerationKey, @(gen), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (BOOL)isIMECheckInFlight {
    NSNumber *val = objc_getAssociatedObject(self, &imeCheckInFlightKey);
    return val ? [val boolValue] : NO;
}

- (void)setImeCheckInFlight:(BOOL)inFlight {
    objc_setAssociatedObject(self, &imeCheckInFlightKey, @(inFlight), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (CFTimeInterval)lastKeyboardDismissTime {
    NSNumber *val = objc_getAssociatedObject(self, &lastKeyboardDismissTimeKey);
    return val ? [val doubleValue] : 0.0;
}

- (void)setLastKeyboardDismissTime:(CFTimeInterval)ts {
    objc_setAssociatedObject(self, &lastKeyboardDismissTimeKey, @(ts), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (BOOL)lastKnownAndroidIMEVisible {
    NSNumber *val = objc_getAssociatedObject(self, &lastKnownAndroidIMEVisibleKey);
    return val ? [val boolValue] : NO;
}

- (void)setLastKnownAndroidIMEVisible:(BOOL)visible {
    objc_setAssociatedObject(self, &lastKnownAndroidIMEVisibleKey, @(visible), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)ensureADBInputMaskReady {
    if (!self.inputMaskView) {
        self.inputMaskView = [[ScrcpyInputMaskView alloc] initWithFrame:self.view.bounds];
    }
    if (!self.inputMaskView.onInjectText) {
        self.inputMaskView.onInjectText = ^(NSString *text) {
            const char *utf8 = [text UTF8String];
            if (utf8 && utf8[0] != '\0') {
                scrcpy_inject_utf8_text(utf8);
            }
        };
    }
}

- (void)checkAndroidInputFocusForGeneration:(NSUInteger)generation {
    if (generation != [self imeCheckGeneration]) { return; }
    if (!self.view.window) { return; }
    if (self.inputMaskView && self.inputMaskView.isADBKeyboardActive) { return; }
    if ([self isIMECheckInFlight]) { return; }
    if (CACurrentMediaTime() - [self lastKeyboardDismissTime] < 0.8) { return; }

    SessionConnectionManager *connectionManager = [SessionConnectionManager shared];
    NSString *deviceTypeString = [connectionManager getCurrentDeviceType];
    BOOL isADB = !deviceTypeString || [deviceTypeString.lowercaseString isEqualToString:@"adb"];
    if (!isADB) { return; }

    NSString *serial = [connectionManager getCurrentADBDeviceSerial];
    if (!serial || serial.length == 0) { return; }

    [self setImeCheckInFlight:YES];
    __weak typeof(self) weakSelf = self;
    // Query ONLY the live WindowState of Android's InputMethod window (no historical
    // event logs like `dumpsys input_method`, which previously caused false positives).
    NSArray<NSString *> *cmd = @[
        @"-s", serial, @"shell",
        @"dumpsys window InputMethod | grep -E 'mHasSurface=|isOnScreen=|isVisible=' || true"
    ];
    [[ADBClient shared] executeADBCommandAsync:cmd callback:^(NSString * _Nullable output, int returnCode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) { return; }
            [strongSelf setImeCheckInFlight:NO];

            if (generation != [strongSelf imeCheckGeneration]) { return; }
            if (!strongSelf.view.window) { return; }

            BOOL hasSurface = (output && [output containsString:@"mHasSurface=true"]);
            BOOL isVisible = (output && ([output containsString:@"isOnScreen=true"] ||
                                         [output containsString:@"isVisible=true"]));
            BOOL imeNowVisible = (hasSurface && isVisible);
            BOOL wasImeVisible = [strongSelf lastKnownAndroidIMEVisible];
            [strongSelf setLastKnownAndroidIMEVisible:imeNowVisible];

            if (strongSelf.inputMaskView && strongSelf.inputMaskView.isADBKeyboardActive) { return; }
            if (CACurrentMediaTime() - [strongSelf lastKeyboardDismissTime] < 0.8) { return; }

            // Strictly rising-edge trigger: only pop up when Android's IME window
            // actually transitions from hidden -> visible on this tap.
            if (imeNowVisible && !wasImeVisible) {
                [strongSelf ensureADBInputMaskReady];
                [strongSelf.inputMaskView activateADBKeyboardInView:strongSelf.view];
            }
        });
    }];
}

- (void)handleRemoteScreenTapTracker:(UITapGestureRecognizer *)gesture {
    if (!self.view || self.view.bounds.size.height <= 0) {
        return;
    }
    CGPoint loc = [gesture locationInView:self.view];
    CGFloat ratio = loc.y / self.view.bounds.size.height;
    [self setLastTapYRatio:ratio];

    // If keyboard is already open, smoothly re-center screen lift around the newly tapped input box
    CGRect activeKb = [self lastKeyboardFrameInWindow];
    if (!CGRectIsEmpty(activeKb) && self.inputMaskView && self.inputMaskView.isADBKeyboardActive) {
        [self applyKeyboardShiftForKeyboardFrameInWindow:activeKb
                                             isADBDevice:YES
                                                duration:0.22
                                                   curve:UIViewAnimationCurveEaseOut];
        return;
    }

    // In ADB mode, detect whether the tap focused an Android input field and auto-show iOS keyboard
    SessionConnectionManager *connectionManager = [SessionConnectionManager shared];
    NSString *deviceTypeString = [connectionManager getCurrentDeviceType];
    BOOL isADB = !deviceTypeString || [deviceTypeString.lowercaseString isEqualToString:@"adb"];
    if (isADB && (CACurrentMediaTime() - [self lastKeyboardDismissTime] >= 0.8)) {
        NSUInteger nextGen = [self imeCheckGeneration] + 1;
        [self setImeCheckGeneration:nextGen];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.26 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf checkAndroidInputFocusForGeneration:nextGen];
        });
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    if (gestureRecognizer == [self tapTrackerGesture]) {
        return YES;
    }
    return NO;
}

- (void)scrcpy_viewWillTransitionToSize:(CGSize)size
               withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator
{
    // The swizzled alias invokes SDL/UIKit's original implementation.
    [self scrcpy_viewWillTransitionToSize:size withTransitionCoordinator:coordinator];

    NSString *activeType = [[SessionConnectionManager shared] getCurrentDeviceType];
    if (![activeType.lowercaseString isEqualToString:@"rdp"]) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    void (^notifyFinalViewport)(CGSize) = ^(CGSize rdpViewportSize) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf.view setNeedsLayout];
            [strongSelf.view layoutIfNeeded];
            CGSize finalSize = strongSelf.view.bounds.size;
            NSLog(@"📐 [RDP viewport] UIKit transition completed; final view bounds %.1fx%.1f (RDP target %.1fx%.1f)",
                  finalSize.width, finalSize.height, rdpViewportSize.width, rdpViewportSize.height);
            // UIKit's transition target is authoritative even if SDL's root view
            // still reports its pre-rotation bounds during this completion pass.
            [strongSelf notifySDLWindowSizeChangeForced:YES rdpViewportSize:rdpViewportSize];
        });
    };

    if (coordinator) {
        [coordinator animateAlongsideTransition:nil
                                     completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
            // If UIKit cancels the transition, do not resize the remote desktop
            // to a target orientation that the local viewport never reached.
            notifyFinalViewport(context.isCancelled ? CGSizeZero : size);
        }];
    } else {
        notifyFinalViewport(size);
    }
}

- (void)viewWillLayoutSubviews
{
    [super viewWillLayoutSubviews];

    // Update video layer frame
    for (CALayer *layer in self.view.layer.sublayers) {
        if ([layer isKindOfClass:AVSampleBufferDisplayLayer.class]) {
            layer.frame = self.view.bounds;
        }
    }

    // Update menu view layout if it exists
    if (self.menuView) {
        [self.menuView updateLayout];
    }

    // Re-anchor draggable 4-corner stats HUD if visible
    ScrcpyStatsHUDView *hud = [self statsHUDView];
    if (hud && !hud.hidden && self.view.window) {
        [hud snapToSavedCornerInWindow:self.view.window animated:NO];
    }

    // Stage Manager fix: Notify SDL of window size changes
    // This is critical for correct touch coordinate mapping in floating windows
    [self notifySDLWindowSizeChangeIfNeeded];
}

#pragma mark - Stage Manager Window Size Fix

- (void)notifySDLWindowSizeChangeIfNeeded {
    [self notifySDLWindowSizeChangeForced:NO];
}

- (void)notifySDLWindowSizeChangeForced:(BOOL)force {
    [self notifySDLWindowSizeChangeForced:force rdpViewportSize:CGSizeZero];
}

- (void)notifySDLWindowSizeChangeForced:(BOOL)force rdpViewportSize:(CGSize)rdpViewportSize {
    CGSize currentViewSize = self.view.bounds.size;

    // Skip invalid sizes
    if (currentViewSize.width <= 0 || currentViewSize.height <= 0) {
        return;
    }

    // Window coordinates (points), NOT pixels.
    //
    // This comparison must be made in the same unit SDL_GetWindowSize() below
    // reports, and SDL3 documents that as "the client area's size in window
    // coordinates" — points on a Retina display; SDL_GetWindowSizeInPixels()
    // is the pixel variant. SDL2 returned pixels here on iOS, which is why the
    // original SDL2-era code multiplied by nativeScale; carrying that multiply
    // across the SDL3 migration compared points against pixels, so the sizes
    // never matched, the mismatch branch fired on every single layout pass,
    // and each pass pushed a resize event carrying a pixel-sized geometry.
    //
    // Points are also the right unit to *push*: upstream's whole geometry and
    // input chain works in them (sc_sdl_get_window_size() -> SDL_GetWindowSize(),
    // and SDL mouse/touch events are documented "relative to window"). Fixing
    // this by comparing in pixels instead would stop the loop but hand upstream
    // a pixel-sized window, moving the error rather than removing it.
    int newWidth = (int)currentViewSize.width;
    int newHeight = (int)currentViewSize.height;

    // Get SDL window to compare sizes
    SDL_Window *sdlWindow = SDL_GetKeyboardFocus();
    if (!sdlWindow) {
        sdlWindow = SDL_GetMouseFocus();
    }

    int sdlWidth = 0, sdlHeight = 0;
    if (sdlWindow) {
        SDL_GetWindowSize(sdlWindow, &sdlWidth, &sdlHeight);
    }

    // Skip only when nothing has changed: view size matches cache AND SDL's
    // own cached size already matches the actual view size. We must re-check
    // SDL even if view bounds equal the cached value, because Slide Over
    // hide/restore can leave SDL's coordinate-mapping rect stale without ever
    // changing self.view.bounds.
    BOOL sdlMatches = (sdlWindow && sdlWidth == newWidth && sdlHeight == newHeight);
    if (!force && CGSizeEqualToSize(currentViewSize, g_lastKnownViewSize) && sdlMatches) {
        return;
    }

    if (sdlWindow) {
        if (sdlWidth != newWidth || sdlHeight != newHeight) {
            NSLog(@"📐 [StageManager] Window size mismatch detected - SDL: %dx%d, Actual: %dx%d",
                  sdlWidth, sdlHeight, newWidth, newHeight);

            // Push SDL window resize event to trigger scrcpy's coordinate recalculation.
            // This makes sc_screen_update_content_rect() recalculate the touch mapping rect.
            // SDL3 flattened window events: the type IS the specific window event
            // (no more separate event.window.event sub-discriminator).
            SDL_Event event;
            SDL_memset(&event, 0, sizeof(event));
            event.type = SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED;
            event.window.data1 = newWidth;
            event.window.data2 = newHeight;
            event.window.windowID = SDL_GetWindowID(sdlWindow);
            SDL_PushEvent(&event);

            // Also push RESIZED. Upstream treats the two differently:
            // PIXEL_SIZE_CHANGED ignores data1/data2 and just re-renders
            // (sc_screen_render re-queries the sizes itself), while RESIZED
            // reads the payload — under --flex-display it forwards it to
            // sc_screen_request_resize_display(). That consumer wants window
            // coordinates, which is what we now send.
            event.type = SDL_EVENT_WINDOW_RESIZED;
            SDL_PushEvent(&event);

            NSLog(@"📐 [StageManager] Pushed SDL window resize events: %dx%d", newWidth, newHeight);
        }
    }

    NSString *activeType = [[SessionConnectionManager shared] getCurrentDeviceType];
    if ([activeType.lowercaseString isEqualToString:@"rdp"]) {
        CGSize viewportSize = (rdpViewportSize.width >= 100.0 && rdpViewportSize.height >= 100.0)
            ? rdpViewportSize
            : currentViewSize;
        NSLog(@"📐 [RDP viewport] Notifying Auto Fit size %.1fx%.1f pt (view bounds %.1fx%.1f)",
              viewportSize.width, viewportSize.height, currentViewSize.width, currentViewSize.height);
        [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationRDPViewportChanged
                                                            object:nil
                                                          userInfo:@{ kKeyViewSize: [NSValue valueWithCGSize:viewportSize] }];
    }

    g_lastKnownViewSize = currentViewSize;
}

// MARK: - Home indicator + edge gesture handling
//
// IMPORTANT: do NOT override prefersHomeIndicatorAutoHidden /
// preferredScreenEdgesDeferringSystemGestures here. SDL3's own
// SDL_uikitviewcontroller already implements both, driven by its
// private `homeIndicatorHidden` ivar:
//
//   homeIndicatorHidden == 0  -> indicator shown,  edges = None
//   homeIndicatorHidden == 1  -> indicator hidden, edges = None
//   homeIndicatorHidden == 2  -> indicator hidden, edges = UIRectEdgeAll
//   homeIndicatorHidden <  0  -> indicator default, edges = All if fullscreen
//
// A category that re-implements the same selectors collides with SDL's
// implementation (undefined which one the runtime keeps) AND can't see
// SDL's ivar value anyway. In SDL2 a fullscreen window defaulted to
// deferring all screen edges; in SDL3 the ivar defaults to 0, so the
// edge-defer path returns None and a single bottom swipe drops straight
// to the iOS home screen mid-session.
//
// The supported way to drive SDL's ivar is the hint
// SDL_HINT_IOS_HIDE_HOME_INDICATOR, whose value is assigned verbatim to
// homeIndicatorHidden. We set it to "2" so the indicator hides AND the
// bottom/side edges are deferred — the user must swipe twice to leave.

static const void *kScrcpyExtendInitializedKey = &kScrcpyExtendInitializedKey;
static const void *kScrcpyDeallocSentinelKey = &kScrcpyDeallocSentinelKey;

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];

    // Hide the home indicator (value 1) AND defer the system screen-edge
    // gestures (value 2) so a single bottom swipe is captured by scrcpy
    // instead of bouncing to the iOS home screen. SDL's hint callback
    // updates its viewcontroller and calls the setNeedsUpdate methods.
    SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "2");

    // Guard against duplicate ScrcpyMenuView & duplicate NSNotificationCenter observers
    // whenever a modal (PHPicker, UIDocumentPicker, UIAlertController, etc.) dismisses.
    if ([objc_getAssociatedObject(self, kScrcpyExtendInitializedKey) boolValue]) {
        return;
    }
    objc_setAssociatedObject(self, kScrcpyExtendInitializedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    ScrcpyVCDeallocSentinel *sentinel = [[ScrcpyVCDeallocSentinel alloc] init];
    sentinel.target = self;
    objc_setAssociatedObject(self, kScrcpyDeallocSentinelKey, sentinel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // Initialize the ScrcpyMenuView with appropriate size
    __weak typeof(self) weakSelf = self;
    self.menuView = [[ScrcpyMenuView alloc] initWithFrame:CGRectZero]; // Frame will be set correctly during initialization
    self.menuView.delegate = weakSelf;
    
    // 根据当前连接的设备类型配置菜单
    [self configureMenuForCurrentDeviceType];
    
    [self.menuView addToActiveWindow];

    // Restore draggable FPS / network stats HUD if user left it enabled
    BOOL statsEnabled = [[NSUserDefaults standardUserDefaults] boolForKey:kStatsHUDEnabledDefaultsKey];
    [self.menuView setStatsOverlayEnabled:statsEnabled];
    if (statsEnabled) {
        [self showStatsHUDIfPossible];
    }
    
    // Track last tapped Y ratio on the remote screen without consuming touches,
    // so popping up the keyboard lifts the exact tapped input box above the bar.
    if (![self tapTrackerGesture]) {
        UITapGestureRecognizer *tracker = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleRemoteScreenTapTracker:)];
        tracker.cancelsTouchesInView = NO;
        tracker.delaysTouchesBegan = NO;
        tracker.delaysTouchesEnded = NO;
        tracker.delegate = self;
        [self.view addGestureRecognizer:tracker];
        [self setTapTrackerGesture:tracker];
    }

    // 监听键盘显示、隐藏及尺寸变化（含横竖屏切换）的通知
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillShow:)
                                                 name:UIKeyboardWillShowNotification
                                               object:nil];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillHide:)
                                                 name:UIKeyboardWillHideNotification
                                               object:nil];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillChangeFrame:)
                                                 name:UIKeyboardWillChangeFrameNotification
                                               object:nil];

    // 监听 VNC 提示（例如：剪贴板同步成功）
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleVNCTipNotification:)
                                                 name:kNotificationVNCClipboardSynced
                                               object:nil];

    // 监听远程设备方向变化通知
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleRemoteOrientationChanged:)
                                                 name:ScrcpyRemoteOrientationChangedNotification
                                               object:nil];

    // 监听断开连接通知，以便重置方向锁定
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleDisconnectForOrientationReset:)
                                                 name:ScrcpyRequestDisconnectNotification
                                               object:nil];

    // 监听状态更新通知，检测断开连接状态
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleStatusUpdateForOrientationReset:)
                                                 name:ScrcpyStatusUpdatedNotificationName
                                               object:nil];

    // Re-sync SDL window size when the app/scene returns to foreground.
    // On iPad floating windows (Slide Over / Stage Manager) the system may
    // resize the underlying SDL window while we are backgrounded (e.g. user
    // pulls down Notification Center or switches apps). When we resume, our
    // view bounds may equal the cached g_lastKnownViewSize so the normal
    // layout-driven path short-circuits, leaving SDL's cached touch-mapping
    // rect stale and producing drifted touch coordinates.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleAppDidBecomeActive:)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    if (@available(iOS 13.0, *)) {
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleSceneDidActivate:)
                                                     name:UISceneDidActivateNotification
                                                   object:nil];
        // Slide Over hide-by-edge / restore does not always cycle through
        // DidActivate; it may only emit WillEnterForeground on the scene.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleSceneDidActivate:)
                                                     name:UISceneWillEnterForegroundNotification
                                                   object:nil];
    }

    // Window-visibility transitions cover the case where Slide Over slides
    // the window off-screen and back without changing scene activation state.
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleAppDidBecomeActive:)
                                                 name:UIWindowDidBecomeVisibleNotification
                                               object:nil];

    // Check if there's already a known remote orientation (frame arrived before viewDidAppear)
    // Apply it now since we missed the notification
    [self applyPendingRemoteOrientation];
}

#pragma mark - Foreground Re-activation

- (void)handleAppDidBecomeActive:(NSNotification *)notification {
    [self forceResyncSDLWindowSizeAfterForeground];
}

- (void)handleSceneDidActivate:(NSNotification *)notification {
    if (@available(iOS 13.0, *)) {
        UIScene *scene = notification.object;
        // Only react to the scene that owns this view controller's window
        if (scene && scene != self.view.window.windowScene) {
            return;
        }
    }
    [self forceResyncSDLWindowSizeAfterForeground];
}

- (void)forceResyncSDLWindowSizeAfterForeground {
    // Trigger a layout pass so self.view.bounds reflects any size adjustment
    // iOS may have applied while backgrounded, then force the SDL resync even
    // if the cached size compares equal.
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self notifySDLWindowSizeChangeForced:YES];
    [self updateDisplayLayerFrame];
}

-(void)applyPendingRemoteOrientation {
    // Check if remote orientation is already known (frames arrived before viewDidAppear)
    if (!IsRemoteOrientationKnown()) {
        NSLog(@"📱 [SDL_uikitviewcontroller] No pending remote orientation to apply");
        return;
    }

    int width = 0, height = 0;
    BOOL isLandscape = GetCurrentRemoteOrientation(&width, &height);

    NSLog(@"📱 [SDL_uikitviewcontroller] Applying pending remote orientation: %@ (%dx%d)",
          isLandscape ? @"Landscape" : @"Portrait", width, height);

    // Respect user's manual portrait/landscape selection from the floating Rotate button
    if ([self isManualOrientationOverride]) {
        NSLog(@"📱 [SDL_uikitviewcontroller] Manual orientation override active; skipping auto-rotate");
        [self updateDisplayLayerFrame];
        return;
    }

    // Force orientation change
    [self forceOrientationToLandscape:isLandscape];

    // Schedule layout updates
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self updateDisplayLayerFrame];
    });

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self updateDisplayLayerFrame];
    });
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];

    // Only restore home indicator / orientation when actually dismissed, detached, or window hidden —
    // not when merely presenting a modal picker over the stream.
    if (self.presentedViewController == nil &&
        (self.isBeingDismissed || self.view.window == nil || self.view.window.isHidden)) {
        [self resetKeyboardViewShiftWithDuration:0.0 curve:UIViewAnimationCurveLinear];
        [self.inputMaskView dismissKeyboardImmediately];
        [[self statsHUDView] hideAndStop];
        [self unlockOrientation];
        SDL_SetHint(SDL_HINT_IOS_HIDE_HOME_INDICATOR, "0");
        [self setNeedsUpdateOfScreenEdgesDeferringSystemGestures];
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
        [self setNeedsStatusBarAppearanceUpdate];
        NSLog(@"Reset ViewController HomeIndicatorAutoHidden on disappear.");
    }
}

#pragma mark - VNC Tips

-(void)handleVNCTipNotification:(NSNotification *)notification {
    BOOL isEmpty = [notification.userInfo[kKeyIsEmpty] boolValue];
    NSString *customMessage = notification.userInfo[@"message"];
    NSString *message = (customMessage.length > 0)
        ? customMessage
        : (isEmpty
            ? NSLocalizedString(@"No Local Clipboard Content", nil)
            : NSLocalizedString(@"Synced Local Clipboard Content", nil));

    // Non-modal Liquid Glass toast pill (never call presentViewController: over SDL3's
    // view controller, which disrupts window focus and can trigger spurious SDL_EVENT_QUIT).
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = self.view.window ?: [UIApplication sharedApplication].keyWindow;
        if (!window) { return; }

        static const NSInteger kToastTag = 9527;
        [[window viewWithTag:kToastTag] removeFromSuperview];

        UILabel *label = [[UILabel alloc] init];
        label.text = message;
        label.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
        label.textColor = [UIColor whiteColor];
        label.textAlignment = NSTextAlignmentCenter;
        [label sizeToFit];

        CGFloat pillW = MIN(window.bounds.size.width - 48.0, label.bounds.size.width + 32.0);
        CGFloat pillH = 38.0;
        UIEdgeInsets safe = window.safeAreaInsets;
        CGFloat topY = MAX(20.0, safe.top + 16.0);

        UIView *toast = [[UIView alloc] initWithFrame:CGRectMake((window.bounds.size.width - pillW) / 2.0, topY, pillW, pillH)];
        toast.tag = kToastTag;
        toast.userInteractionEnabled = NO;
        toast.layer.cornerRadius = pillH / 2.0;
        toast.layer.borderWidth = 0.85;
        toast.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.32].CGColor;
        toast.clipsToBounds = YES;
        toast.layer.zPosition = 1100.0;
        toast.alpha = 0.0;
        toast.transform = CGAffineTransformMakeTranslation(0, -10.0);

        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        blur.frame = toast.bounds;
        blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [toast addSubview:blur];

        label.frame = CGRectInset(toast.bounds, 14.0, 0.0);
        [blur.contentView addSubview:label];
        [window addSubview:toast];

        [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut animations:^{
            toast.alpha = 1.0;
            toast.transform = CGAffineTransformIdentity;
        } completion:nil];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [UIView animateWithDuration:0.22 animations:^{
                toast.alpha = 0.0;
                toast.transform = CGAffineTransformMakeTranslation(0, -8.0);
            } completion:^(BOOL finished) {
                [toast removeFromSuperview];
            }];
        });
    });
}

#pragma mark - Remote Orientation Change

-(void)handleRemoteOrientationChanged:(NSNotification *)notification {
    BOOL isLandscape = [notification.userInfo[@"isLandscape"] boolValue];
    int remoteWidth = [notification.userInfo[@"width"] intValue];
    int remoteHeight = [notification.userInfo[@"height"] intValue];
    BOOL isFirstFrame = [notification.userInfo[@"isFirstFrame"] boolValue];

    NSLog(@"📱 [SDL_uikitviewcontroller] Remote orientation %@: %@ (%dx%d)",
          isFirstFrame ? @"initial" : @"changed",
          isLandscape ? @"Landscape" : @"Portrait", remoteWidth, remoteHeight);

    // Respect user's manual portrait/landscape selection from the floating Rotate button
    if ([self isManualOrientationOverride]) {
        NSLog(@"📱 [SDL_uikitviewcontroller] Manual orientation override active; skipping auto-rotate");
        [self updateDisplayLayerFrame];
        return;
    }

    // Force orientation change
    [self forceOrientationToLandscape:isLandscape];

    // Schedule layout update after a short delay to ensure orientation change completes
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self updateDisplayLayerFrame];
    });

    // Also update after a longer delay for iOS animation completion
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self updateDisplayLayerFrame];
    });
}

-(void)updateDisplayLayerFrame {
    // Force layout update
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];

    // Explicitly update all AVSampleBufferDisplayLayer frames
    for (CALayer *layer in self.view.layer.sublayers) {
        if ([layer isKindOfClass:AVSampleBufferDisplayLayer.class]) {
            CGRect newFrame = self.view.bounds;
            if (!CGRectEqualToRect(layer.frame, newFrame)) {
                NSLog(@"📱 [SDL_uikitviewcontroller] Updating display layer frame: %@ -> %@",
                      NSStringFromCGRect(layer.frame), NSStringFromCGRect(newFrame));
                layer.frame = newFrame;
            }
        }
    }
}

-(void)forceOrientationToLandscape:(BOOL)landscape {
    UIWindowScene *windowScene = self.view.window.windowScene;
    if (!windowScene) {
        NSLog(@"⚠️ [SDL_uikitviewcontroller] No window scene available for orientation change");
        return;
    }

    // Set the locked orientation mask to prevent local device rotation
    UIInterfaceOrientationMask targetMask = landscape
        ? UIInterfaceOrientationMaskLandscape
        : UIInterfaceOrientationMaskPortrait;

    [self setLockedOrientationMask:targetMask];
    [self setOrientationLockEnabled:YES];

    NSLog(@"🔒 [SDL_uikitviewcontroller] Orientation locked to: %@", landscape ? @"Landscape" : @"Portrait");

    // Check if current orientation already matches target
    UIInterfaceOrientation currentOrientation = windowScene.interfaceOrientation;
    BOOL currentIsLandscape = UIInterfaceOrientationIsLandscape(currentOrientation);

    if (currentIsLandscape == landscape) {
        NSLog(@"📱 [SDL_uikitviewcontroller] Orientation already matches: %@, updating layer frame",
              landscape ? @"Landscape" : @"Portrait");
        // Still update the layer frame in case it's not correct
        [self updateDisplayLayerFrame];
        return;
    }

    // Inform UIKit of the updated supportedInterfaceOrientations BEFORE requesting
    // the scene geometry update, otherwise iOS 16+ rejects the request because the
    // view controller still reports the previous locked mask.
    [self setNeedsUpdateOfSupportedInterfaceOrientations];

    UIWindowSceneGeometryPreferencesIOS *preferences =
        [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:targetMask];

    __weak typeof(self) weakSelf = self;
    [windowScene requestGeometryUpdateWithPreferences:preferences
                                         errorHandler:^(NSError * _Nonnull error) {
        NSLog(@"❌ [SDL_uikitviewcontroller] Failed to update geometry: %@", error.localizedDescription);
        // Still try to update layer frame on error
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf updateDisplayLayerFrame];
        });
    }];

    NSLog(@"📱 [SDL_uikitviewcontroller] Requested orientation change to %@ (iOS 16+)",
          landscape ? @"Landscape" : @"Portrait");
}

-(void)unlockOrientation {
    // Disable orientation lock and clear manual override
    [self setOrientationLockEnabled:NO];
    [self setManualOrientationOverride:NO];
    [self setLockedOrientationMask:UIInterfaceOrientationMaskAll];

    // Reset orientation tracking state in runtime
    ResetScrcpyOrientationTracking();

    NSLog(@"🔓 [SDL_uikitviewcontroller] Orientation unlocked, following local device orientation");

    // Update supported orientations (iOS 16+ official API)
    [self setNeedsUpdateOfSupportedInterfaceOrientations];

    // Request geometry update to allow all orientations
    UIWindowScene *windowScene = self.view.window.windowScene;
    if (windowScene) {
        UIWindowSceneGeometryPreferencesIOS *preferences =
            [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskAll];

        [windowScene requestGeometryUpdateWithPreferences:preferences
                                             errorHandler:^(NSError * _Nonnull error) {
            NSLog(@"⚠️ [SDL_uikitviewcontroller] Failed to unlock geometry: %@", error.localizedDescription);
        }];
    }
}

-(void)handleDisconnectForOrientationReset:(NSNotification *)notification {
    NSLog(@"📱 [SDL_uikitviewcontroller] Disconnect requested, unlocking orientation");
    // Dispatch to main thread since this may be called from background
    if ([NSThread isMainThread]) {
        [self unlockOrientation];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self unlockOrientation];
        });
    }
}

-(void)handleStatusUpdateForOrientationReset:(NSNotification *)notification {
    NSNumber *statusNumber = notification.userInfo[@"status"];
    if (!statusNumber) return;

    int status = [statusNumber intValue];

    // Check if status is disconnected (ScrcpyStatusDisconnected = 0)
    if (status == 0) {
        NSLog(@"📱 [SDL_uikitviewcontroller] Status changed to disconnected, dismissing keyboard & unlocking orientation");
        void (^cleanupOnDisconnect)(void) = ^{
            [self resetKeyboardViewShiftWithDuration:0.0 curve:UIViewAnimationCurveLinear];
            [self.inputMaskView dismissKeyboardImmediately];
            [[self statsHUDView] hideAndStop];
            [self unlockOrientation];
        };
        // Dispatch to main thread since this notification comes from background thread
        if ([NSThread isMainThread]) {
            cleanupOnDisconnect();
        } else {
            dispatch_async(dispatch_get_main_queue(), cleanupOnDisconnect);
        }
    }
}

#pragma mark - Keyboard Notifications

- (void)applyKeyboardShiftForKeyboardFrameInWindow:(CGRect)kbFrameInWindow
                                      isADBDevice:(BOOL)isADB
                                         duration:(NSTimeInterval)duration
                                            curve:(UIViewAnimationCurve)curve {
    UIWindow *window = self.view.window;
    if (!window) {
        return;
    }

    CGFloat windowHeight = window.bounds.size.height;
    CGFloat barHeight = isADB ? 54.0 : 88.0; // input bar + gap (VNC uses 2-row live preview + shortcuts bar)
    CGFloat kbTopY = CGRectGetMinY(kbFrameInWindow);
    CGFloat visibleBottomY = kbTopY - barHeight;
    CGFloat coveredHeight = MAX(0.0, windowHeight - visibleBottomY);
    BOOL keyboardVisible = (kbFrameInWindow.size.height > 20.0 && kbTopY < windowHeight - 20.0 && coveredHeight > 0.0);

    // VNC 模式：绝不用 UIView.transform 把 SDL 视图推出屏幕顶部（否则向上滑鼠标会直接飞出屏幕外），
    // 而是把键盘 + 工具栏遮挡占比直接交给 VNC GPU 渲染与边缘跟随引擎，在 [灵动岛下方, 键盘上方] 实时平滑跟随鼠标。
    if (!isADB) {
        [self setLastKeyboardFrameInWindow:(keyboardVisible ? kbFrameInWindow : CGRectZero)];
        float coveredRatio = (keyboardVisible && windowHeight > 1.0)
            ? (float)MAX(0.0, MIN(0.78, coveredHeight / windowHeight))
            : 0.0f;
        VNCRuntimeSetKeyboardCoveredRatio(coveredRatio);
        RDPRuntimeSetKeyboardCoveredRatio(coveredRatio);
        if ([self currentKeyboardShiftY] != 0.0 || !CGAffineTransformIsIdentity(self.view.transform)) {
            [self setCurrentKeyboardShiftY:0.0];
            self.view.transform = CGAffineTransformIdentity;
        }
        return;
    }

    // ADB 模式：保留原有的视图上移逻辑，避免软键盘遮挡底部输入框
    CGFloat targetShiftY = 0.0;
    if (keyboardVisible) {
        [self setLastKeyboardFrameInWindow:kbFrameInWindow];
        CGFloat focusY = [self lastTapYRatio] * windowHeight;
        CGFloat marginAboveBar = 44.0;
        CGFloat maxLift = coveredHeight;
        if (focusY > visibleBottomY - marginAboveBar) {
            targetShiftY = focusY - (visibleBottomY - marginAboveBar);
            targetShiftY = MAX(0.0, MIN(maxLift, targetShiftY));
        }
    } else {
        [self setLastKeyboardFrameInWindow:CGRectZero];
    }

    if (fabs([self currentKeyboardShiftY] - targetShiftY) < 1.0) {
        return;
    }
    [self setCurrentKeyboardShiftY:targetShiftY];

    UIViewAnimationOptions options = (UIViewAnimationOptions)(curve << 16) | UIViewAnimationOptionBeginFromCurrentState;
    [UIView animateWithDuration:MAX(0.15, duration)
                          delay:0
                        options:options
                     animations:^{
        self.view.transform = (targetShiftY > 0.5)
            ? CGAffineTransformMakeTranslation(0, -targetShiftY)
            : CGAffineTransformIdentity;
    } completion:nil];
}

- (void)resetKeyboardViewShiftWithDuration:(NSTimeInterval)duration curve:(UIViewAnimationCurve)curve {
    [self setLastKeyboardFrameInWindow:CGRectZero];
    VNCRuntimeSetKeyboardCoveredRatio(0.0f);
    RDPRuntimeSetKeyboardCoveredRatio(0.0f);
    if ([self currentKeyboardShiftY] == 0.0 && CGAffineTransformIsIdentity(self.view.transform)) {
        return;
    }
    [self setCurrentKeyboardShiftY:0.0];
    if (!self.view.window || duration <= 0.0) {
        self.view.transform = CGAffineTransformIdentity;
        return;
    }
    UIViewAnimationOptions options = (UIViewAnimationOptions)(curve << 16) | UIViewAnimationOptionBeginFromCurrentState;
    [UIView animateWithDuration:duration
                          delay:0
                        options:options
                     animations:^{
        self.view.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)keyboardWillShow:(NSNotification *)notification {
    UIWindow *window = self.view.window;
    if (!window) {
        return;
    }

    NSDictionary *info = notification.userInfo;
    CGRect kbFrameScreen = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    NSTimeInterval duration = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationCurve curve = [info[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    CGRect kbFrameInView = [window convertRect:kbFrameScreen fromWindow:nil];

    // Guard against phantom/off-screen keyboard notifications emitted during rotation
    if (kbFrameInView.size.height <= 20.0 || CGRectGetMinY(kbFrameInView) >= window.bounds.size.height - 20.0) {
        return;
    }

    SessionConnectionManager *connectionManager = [SessionConnectionManager shared];
    NSString *deviceTypeString = [connectionManager getCurrentDeviceType];
    BOOL isADB = !deviceTypeString || [deviceTypeString.lowercaseString isEqualToString:@"adb"];

    // In ADB mode, never show the floating input bar unless the user explicitly activated it
    if (isADB && !(self.inputMaskView && self.inputMaskView.isADBKeyboardActive)) {
        return;
    }

    if (!self.inputMaskView) {
        self.inputMaskView = [[ScrcpyInputMaskView alloc] initWithFrame:self.view.bounds];
    }
    if (!self.inputMaskView.onInjectText) {
        self.inputMaskView.onInjectText = ^(NSString *text) {
            const char *utf8 = [text UTF8String];
            if (utf8 && utf8[0] != '\0') {
                scrcpy_inject_utf8_text(utf8);
            }
        };
    }
    [self.inputMaskView showInView:self.view];

    [self.inputMaskView showKeyboardToolbarAboveKeyboardFrame:kbFrameInView
                                              deviceTypeString:deviceTypeString
                                                     duration:duration
                                                         curve:curve];

    [self applyKeyboardShiftForKeyboardFrameInWindow:kbFrameInView
                                         isADBDevice:isADB
                                            duration:duration
                                               curve:curve];
}

- (void)keyboardWillChangeFrame:(NSNotification *)notification {
    UIWindow *window = self.view.window;
    if (!window) {
        return;
    }

    NSDictionary *info = notification.userInfo;
    CGRect kbFrameScreen = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    NSTimeInterval duration = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationCurve curve = [info[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    CGRect kbFrameInView = [window convertRect:kbFrameScreen fromWindow:nil];

    BOOL keyboardVisible = (kbFrameInView.size.height > 20.0 && CGRectGetMinY(kbFrameInView) < window.bounds.size.height - 20.0);
    if (!keyboardVisible) {
        [self resetKeyboardViewShiftWithDuration:duration curve:curve];
        if (self.inputMaskView && !self.inputMaskView.isADBKeyboardActive && !self.inputMaskView.isVNCKeyboardActive) {
            [self.inputMaskView hideKeyboardToolbarWithNotification:notification];
            [self.inputMaskView hide];
        }
        return;
    }

    SessionConnectionManager *connectionManager = [SessionConnectionManager shared];
    NSString *deviceTypeString = [connectionManager getCurrentDeviceType];
    BOOL isADB = !deviceTypeString || [deviceTypeString.lowercaseString isEqualToString:@"adb"];

    // Reposition toolbar & adjust upward screen lift when rotating while keyboard is open
    BOOL shouldShowToolbar = isADB
        ? (self.inputMaskView && self.inputMaskView.isADBKeyboardActive)
        : (self.inputMaskView && (self.inputMaskView.isVNCKeyboardActive || self.inputMaskView.superview != nil));
    if (shouldShowToolbar) {
        [self.inputMaskView showKeyboardToolbarAboveKeyboardFrame:kbFrameInView
                                                  deviceTypeString:deviceTypeString
                                                         duration:duration
                                                            curve:curve];
        [self applyKeyboardShiftForKeyboardFrameInWindow:kbFrameInView
                                             isADBDevice:isADB
                                                duration:duration
                                                   curve:curve];
    }
}

- (void)keyboardWillHide:(NSNotification *)notification {
    [self setLastKeyboardDismissTime:CACurrentMediaTime()];
    NSDictionary *info = notification.userInfo ?: @{};
    NSTimeInterval duration = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationCurve curve = [info[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    [self resetKeyboardViewShiftWithDuration:duration curve:curve];

    if (!self.view.window || !self.inputMaskView.window) {
        return;
    }
    [self.inputMaskView hideKeyboardToolbarWithNotification:notification];
    [self.inputMaskView hide];
}

#pragma mark - Menu Configuration

- (void)configureMenuForCurrentDeviceType {
    // 获取当前设备类型
    SessionConnectionManager *connectionManager = [SessionConnectionManager shared];
    NSString *deviceTypeString = [connectionManager getCurrentDeviceType];
    
    // 使用便利方法转换设备类型
    ScrcpyDeviceType deviceType = [ScrcpyMenuView deviceTypeFromString:deviceTypeString];
    
    // 记录日志
    if (deviceTypeString) {
        NSLog(@"🎛️ [SDL_uikitviewcontroller] Configuring menu for %@ device", deviceTypeString);
    } else {
        NSLog(@"⚠️ [SDL_uikitviewcontroller] No current device type found, using ADB default");
    }
    
    // 配置菜单视图
    [self.menuView configureForDeviceType:deviceType];
}

#pragma mark - ScrappyMenuViewDelegate

- (void)didTapBackButton {
    // 发送 Back 按键事件 (Ctrl+B)
    ScrcpySendKeycodeEvent(SDL_SCANCODE_B, SDLK_B, SDL_KMOD_LCTRL);
}

- (void)didTapHomeButton {
    // 发送 Home 按键事件 (Ctrl+H)
    ScrcpySendKeycodeEvent(SDL_SCANCODE_H, SDLK_H, SDL_KMOD_LCTRL);
}

- (void)didTapSwitchButton {
    // 发送 Switch 按键事件 (Ctrl+S)
    ScrcpySendKeycodeEvent(SDL_SCANCODE_S, SDLK_S, SDL_KMOD_LCTRL);
}

- (void)didTapKeyboardButton {
    SessionConnectionManager *connectionManager = [SessionConnectionManager shared];
    NSString *deviceTypeString = [connectionManager getCurrentDeviceType];
    BOOL isADB = !deviceTypeString || [deviceTypeString.lowercaseString isEqualToString:@"adb"];

    if (isADB) {
        [self ensureADBInputMaskReady];
        if (self.inputMaskView.isADBKeyboardActive) {
            [self setLastKeyboardDismissTime:CACurrentMediaTime()];
            [self.inputMaskView dismissKeyboard];
        } else {
            [self.inputMaskView activateADBKeyboardInView:self.view];
        }
    } else {
        [self ensureADBInputMaskReady];
        if (self.inputMaskView.isVNCKeyboardActive) {
            [self setLastKeyboardDismissTime:CACurrentMediaTime()];
            [self.inputMaskView dismissKeyboard];
        } else {
            [self.inputMaskView activateVNCKeyboardInView:self.view];
        }
    }
}

- (void)didTapRotateButton {
    // Dismiss any stale/hidden input mask cleanly before rotating so it never ghosts at bottom
    if (self.inputMaskView && !self.inputMaskView.isADBKeyboardActive && !self.inputMaskView.isVNCKeyboardActive) {
        [self.inputMaskView hide];
        [self resetKeyboardViewShiftWithDuration:0.0 curve:UIViewAnimationCurveLinear];
    }

    UIWindowScene *windowScene = self.view.window.windowScene;
    BOOL currentlyLandscape = NO;
    if (windowScene) {
        currentlyLandscape = UIInterfaceOrientationIsLandscape(windowScene.interfaceOrientation);
    } else {
        currentlyLandscape = (self.view.bounds.size.width > self.view.bounds.size.height);
    }

    BOOL targetLandscape = !currentlyLandscape;
    [self setManualOrientationOverride:YES];
    [self forceOrientationToLandscape:targetLandscape];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf forceResyncSDLWindowSizeAfterForeground];
        [weakSelf.menuView updateLayout];
        ScrcpyStatsHUDView *hud = [weakSelf statsHUDView];
        if (hud && !hud.hidden && weakSelf.view.window) {
            [hud snapToSavedCornerInWindow:weakSelf.view.window animated:YES];
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf forceResyncSDLWindowSizeAfterForeground];
        [weakSelf.menuView updateLayout];
        ScrcpyStatsHUDView *hud = [weakSelf statsHUDView];
        if (hud && !hud.hidden && weakSelf.view.window) {
            [hud snapToSavedCornerInWindow:weakSelf.view.window animated:YES];
        }
    });
}

- (void)showStatsHUDIfPossible {
    UIWindow *window = self.view.window ?: [UIApplication sharedApplication].keyWindow;
    if (!window) { return; }
    SessionConnectionManager *connectionManager = [SessionConnectionManager shared];
    NSString *deviceTypeString = [connectionManager getCurrentDeviceType];
    BOOL isADB = !deviceTypeString || [deviceTypeString.lowercaseString isEqualToString:@"adb"];

    ScrcpyStatsHUDView *hud = [self statsHUDView];
    if (!hud) {
        hud = [[ScrcpyStatsHUDView alloc] initWithFrame:CGRectZero];
        [self setStatsHUDView:hud];
        ScrcpyVCDeallocSentinel *sentinel = objc_getAssociatedObject(self, kScrcpyDeallocSentinelKey);
        if (sentinel) {
            sentinel.statsHUDView = hud;
        }
    }
    hud.isADBDevice = isADB;
    [hud showInWindow:window];
}

- (void)didTapStatsButton {
    ScrcpyStatsHUDView *hud = [self statsHUDView];
    BOOL currentlyVisible = (hud != nil && !hud.hidden && hud.superview != nil);
    BOOL nextEnabled = !currentlyVisible;

    [[NSUserDefaults standardUserDefaults] setBool:nextEnabled forKey:kStatsHUDEnabledDefaultsKey];
    [self.menuView setStatsOverlayEnabled:nextEnabled];

    if (nextEnabled) {
        [self showStatsHUDIfPossible];
    } else {
        [hud hideAndStop];
    }
}

- (void)didTapDisconnectButton {
    [self resetKeyboardViewShiftWithDuration:0.0 curve:UIViewAnimationCurveLinear];
    [self.inputMaskView dismissKeyboard];
    [[self statsHUDView] hideAndStop];
    // Post notification to disconnect
    [[NSNotificationCenter defaultCenter] postNotificationName:ScrcpyRequestDisconnectNotification object:nil];
}

#pragma mark - VNC Zoom Delegate Methods

- (void)didPinchWithScale:(CGFloat)scale {
    NSLog(@"🔍 [SDL_uikitviewcontroller] VNC pinch with scale: %.2f", scale);
    
    // 发送VNC缩放通知给VNCClient处理
    NSDictionary *userInfo = @{
        @"scale": @(scale),
        @"centerX": @(0.5), // 默认屏幕中心，后续可改为实际触摸中心
        @"centerY": @(0.5),
        @"isFinished": @(NO)
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:@"ScrcpyVNCZoomNotification" object:nil userInfo:userInfo];
}

- (void)didPinchWithScale:(CGFloat)scale centerX:(CGFloat)centerX centerY:(CGFloat)centerY {
    NSLog(@"🔍 [SDL_uikitviewcontroller] VNC pinch with scale: %.2f, center: (%.3f, %.3f)", scale, centerX, centerY);
    
    // 发送VNC缩放通知给VNCClient处理（包含实际触摸中心点）
    NSDictionary *userInfo = @{
        @"scale": @(scale),
        @"centerX": @(centerX),
        @"centerY": @(centerY),
        @"isFinished": @(NO)
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:@"ScrcpyVNCZoomNotification" object:nil userInfo:userInfo];
}

- (void)didPinchEndWithFinalScale:(CGFloat)finalScale {
    NSLog(@"🔍 [SDL_uikitviewcontroller] VNC pinch ended with final scale: %.2f", finalScale);
    
    // 发送VNC缩放结束通知给VNCClient处理
    NSDictionary *userInfo = @{
        @"scale": @(finalScale),
        @"centerX": @(0.5), // 默认屏幕中心，后续可改为实际触摸中心
        @"centerY": @(0.5),
        @"isFinished": @(YES)
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:@"ScrcpyVNCZoomNotification" object:nil userInfo:userInfo];
}

- (void)didPinchEndWithFinalScale:(CGFloat)finalScale centerX:(CGFloat)centerX centerY:(CGFloat)centerY {
    NSLog(@"🔍 [SDL_uikitviewcontroller] VNC pinch ended with final scale: %.2f, center: (%.3f, %.3f)", finalScale, centerX, centerY);
    
    // 发送VNC缩放结束通知给VNCClient处理（包含实际触摸中心点）
    NSDictionary *userInfo = @{
        @"scale": @(finalScale),
        @"centerX": @(centerX),
        @"centerY": @(centerY),
        @"isFinished": @(YES)
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:@"ScrcpyVNCZoomNotification" object:nil userInfo:userInfo];
}

#pragma mark - VNC Drag Gesture Delegate

- (void)didDragWithState:(NSString *)state location:(CGPoint)location viewSize:(CGSize)viewSize {
    NSLog(@"🎯 [SDL_uikitviewcontroller] VNC drag - state: %@, location: (%.1f, %.1f), viewSize: (%.1f, %.1f)", 
          state, location.x, location.y, viewSize.width, viewSize.height);
    
    // 发送VNC拖拽通知给VNCClient处理
    NSDictionary *userInfo = @{
        @"state": state,
        @"location": [NSValue valueWithCGPoint:location],
        @"viewSize": [NSValue valueWithCGSize:viewSize]
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:@"ScrcpyVNCDragNotification" object:nil userInfo:userInfo];
}

@end
