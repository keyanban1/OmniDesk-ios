#import "ScrcpyInputMaskView.h"
#import <SDL3/SDL.h>
#import <SDL3/SDL_system.h>
#import <SDL3/SDL_events.h>
#import "ScrcpyConstants.h"

static NSString * const kBackspaceSentinel = @"\u200B";

@interface ScrcpyBackspaceTextField : UITextField
@property (nonatomic, copy, nullable) void (^onEmptyBackspace)(void);
@property (nonatomic, copy, nullable) void (^onSuppressEditingDiff)(BOOL suppress);
@property (nonatomic, strong, nullable) NSTimer *sentinelCleanupTimer;
- (void)cancelBackspaceSentinel;
@end

@implementation ScrcpyBackspaceTextField

- (void)dealloc {
    [_sentinelCleanupTimer invalidate];
    _sentinelCleanupTimer = nil;
}

- (BOOL)hasText {
    if ([super hasText]) {
        return YES;
    }
    // Keep iOS software keyboard Backspace key-repeat active even when the field is empty
    return (self.onEmptyBackspace != nil && self.isFirstResponder);
}

- (void)cancelBackspaceSentinel {
    [self.sentinelCleanupTimer invalidate];
    self.sentinelCleanupTimer = nil;
}

- (void)armBackspaceSentinel {
    [self cancelBackspaceSentinel];

    if (self.onSuppressEditingDiff) {
        self.onSuppressEditingDiff(YES);
    }
    self.text = kBackspaceSentinel;
    UITextPosition *end = self.endOfDocument;
    if (end) {
        self.selectedTextRange = [self textRangeFromPosition:end toPosition:end];
    }
    if (self.onSuppressEditingDiff) {
        self.onSuppressEditingDiff(NO);
    }

    // After key-repeat stops (longer than iOS ~400ms initial repeat delay), clear the invisible
    // sentinel back to empty so the placeholder cleanly reappears.
    __weak typeof(self) weakSelf = self;
    self.sentinelCleanupTimer = [NSTimer scheduledTimerWithTimeInterval:0.65 repeats:NO block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) { return; }
        strongSelf.sentinelCleanupTimer = nil;
        if (strongSelf.markedTextRange == nil && [strongSelf.text isEqualToString:kBackspaceSentinel]) {
            if (strongSelf.onSuppressEditingDiff) {
                strongSelf.onSuppressEditingDiff(YES);
            }
            strongSelf.text = @"";
            if (strongSelf.onSuppressEditingDiff) {
                strongSelf.onSuppressEditingDiff(NO);
            }
        }
    }];
}

- (void)deleteBackward {
    NSString *raw = self.text ?: @"";
    BOOL hasMarked = (self.markedTextRange != nil);
    BOOL effectivelyEmpty = (!hasMarked && (raw.length == 0 || [raw isEqualToString:kBackspaceSentinel]));

    if (effectivelyEmpty) {
        // Suppress EditingChanged diff while deleting & re-arming the zero-width sentinel so iOS
        // 16/17/18 UIKeyboardImpl sees a non-empty text mutation and continues hold-to-repeat.
        if (self.onSuppressEditingDiff) {
            self.onSuppressEditingDiff(YES);
        }
        [super deleteBackward];
        if (self.onSuppressEditingDiff) {
            self.onSuppressEditingDiff(NO);
        }
        [self armBackspaceSentinel];
        if (self.onEmptyBackspace) {
            self.onEmptyBackspace();
        }
        return;
    }

    [super deleteBackward];

    // If deleting the last local character emptied the field, arm the sentinel immediately so
    // continuing to hold Backspace seamlessly keeps deleting on the remote device without pausing.
    if (self.markedTextRange == nil && (self.text.length == 0 || [self.text isEqualToString:kBackspaceSentinel])) {
        [self armBackspaceSentinel];
    }
}

@end

@interface ScrcpyInputMaskView () <UITextFieldDelegate>
// Toolbar UI
@property (nonatomic, strong) UIVisualEffectView *toolbarView;
@property (nonatomic, strong) UIScrollView *keysScrollView;
@property (nonatomic, strong) UIButton *hideKeyboardButton;
// Native VNC live-sync Pinyin/letter preview field
@property (nonatomic, strong) ScrcpyBackspaceTextField *vncInputField;
@property (nonatomic, copy) NSString *vncLastCommittedText;
@property (nonatomic, assign) BOOL vncHadMarkedText;
@property (nonatomic, assign) BOOL vncSuppressEditingDiff;
// Native ADB Chinese/English input bar controls
@property (nonatomic, strong) ScrcpyBackspaceTextField *adbInputField;
@property (nonatomic, strong) UIButton *adbBackspaceButton;
@property (nonatomic, strong, nullable) NSTimer *adbBackspaceRepeatTimer;
@property (nonatomic, strong) UIButton *adbSendButton;
@property (nonatomic, strong) NSArray<UIButton *> *keyButtons;
@property (nonatomic, strong) UIButton *btnMeta;
@property (nonatomic, strong) UIButton *btnCtrl;
@property (nonatomic, strong) UIButton *btnAlt;
@property (nonatomic, strong) UIButton *btnShift;
@property (nonatomic, strong) UIButton *btnTab;
@property (nonatomic, strong) UIButton *btnEsc;
@property (nonatomic, strong) UIButton *btnArrowLeft;
@property (nonatomic, strong) UIButton *btnArrowUp;
@property (nonatomic, strong) UIButton *btnArrowDown;
@property (nonatomic, strong) UIButton *btnArrowRight;
@property (nonatomic, assign) BOOL toolbarVisible;
@property (nonatomic, copy) NSString *currentDeviceType; // "adb" or "vnc"

// Modifier states
@property (nonatomic, assign) BOOL candMeta;
@property (nonatomic, assign) BOOL lockMeta;
@property (nonatomic, assign) BOOL candCtrl;
@property (nonatomic, assign) BOOL lockCtrl;
@property (nonatomic, assign) BOOL candAlt;
@property (nonatomic, assign) BOOL lockAlt;
@property (nonatomic, assign) BOOL candShift;
@property (nonatomic, assign) BOOL lockShift;
@property (nonatomic, assign) CFTimeInterval lastTapMeta;
@property (nonatomic, assign) CFTimeInterval lastTapCtrl;
@property (nonatomic, assign) CFTimeInterval lastTapAlt;
@property (nonatomic, assign) CFTimeInterval lastTapShift;
@end

// Layout constants (compact)
static const CGFloat kVNCToolbarHeight = 82.0; // Top live Chinese/English preview bar + bottom shortcut keys row
static const CGFloat kADBToolbarHeight = 48.0;
static const CGFloat kToolbarHorizontalPadding = 8.0;
static const CGFloat kKeyButtonHeight = 28.0;
static const CGFloat kADBButtonSize = 34.0;
static const CGFloat kKeyButtonMinWidth = 36.0;
static const CGFloat kKeyButtonSpacing = 5.0;
// Hide button will display an icon only

@implementation ScrcpyInputMaskView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        // Setup view (touches outside toolbarView always pass through to the remote screen)
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = YES;
        self.vncLastCommittedText = @"";
        
        // Register for orientation change notifications
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(orientationDidChange:)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];

        // Observe VNC notification to clear candidate modifier state after a non-modifier key is used
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(onClearCandidateModifiers:)
                                                     name:kNotificationVNCClearCandidateModifiers
                                                   object:nil];

        // Prepare Liquid Glass toolbar (added later to hierarchy)
        UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial];
        self.toolbarView = [[UIVisualEffectView alloc] initWithEffect:blur];
        self.toolbarView.clipsToBounds = YES;
        self.toolbarView.layer.cornerRadius = 14.0;
        self.toolbarView.layer.borderWidth = 0.75;
        self.toolbarView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
        self.toolbarView.alpha = 0.0;
        self.toolbarView.hidden = YES;

        self.keysScrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
        self.keysScrollView.showsHorizontalScrollIndicator = NO;
        self.keysScrollView.showsVerticalScrollIndicator = NO;
        [self.toolbarView.contentView addSubview:self.keysScrollView];

        self.hideKeyboardButton = [UIButton buttonWithType:UIButtonTypeSystem];
        UIImage *hideIcon = [UIImage systemImageNamed:@"keyboard.chevron.compact.down"] ?: [UIImage systemImageNamed:@"keyboard"]; // fallback
        [self.hideKeyboardButton setImage:hideIcon forState:UIControlStateNormal];
        self.hideKeyboardButton.tintColor = [UIColor labelColor];
        self.hideKeyboardButton.accessibilityLabel = NSLocalizedString(@"Hide Keyboard", nil);
        self.hideKeyboardButton.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:0.08];
        self.hideKeyboardButton.layer.cornerRadius = 9.0;
        self.hideKeyboardButton.contentEdgeInsets = UIEdgeInsetsMake(4, 4, 4, 4);
        [self.hideKeyboardButton addTarget:self action:@selector(handleHideKeyboardTapped) forControlEvents:UIControlEventTouchUpInside];
        [self.toolbarView.contentView addSubview:self.hideKeyboardButton];

        // Pre-create key buttons for VNC shortcut bar:
        // Esc, Tab, Ctrl, Alt, Shift, Win, and arrow keys (← ↑ ↓ →)
        self.btnEsc        = [self createKeyButtonWithTitle:@"Esc"   action:@selector(handleEsc)];
        self.btnTab        = [self createKeyButtonWithTitle:@"Tab"   action:@selector(handleTab)];
        self.btnCtrl       = [self createKeyButtonWithTitle:@"Ctrl"  action:@selector(handleCtrl)];
        self.btnAlt        = [self createKeyButtonWithTitle:@"Alt"   action:@selector(handleAlt)];
        self.btnShift      = [self createKeyButtonWithTitle:@"Shift" action:@selector(handleShift)];
        self.btnMeta       = [self createKeyButtonWithTitle:@"Win"   action:@selector(handleMeta)];
        self.btnArrowLeft  = [self createKeyButtonWithTitle:@"←"     action:@selector(handleArrowLeft)];
        self.btnArrowUp    = [self createKeyButtonWithTitle:@"↑"     action:@selector(handleArrowUp)];
        self.btnArrowDown  = [self createKeyButtonWithTitle:@"↓"     action:@selector(handleArrowDown)];
        self.btnArrowRight = [self createKeyButtonWithTitle:@"→"     action:@selector(handleArrowRight)];
        self.keyButtons = @[
            self.btnEsc, self.btnTab,
            self.btnCtrl, self.btnAlt, self.btnShift, self.btnMeta,
            self.btnArrowLeft, self.btnArrowUp, self.btnArrowDown, self.btnArrowRight
        ];

        // Native iOS live-sync Chinese/English preview input bar for VNC
        __weak typeof(self) weakSelf = self;
        self.vncInputField = [[ScrcpyBackspaceTextField alloc] initWithFrame:CGRectZero];
        self.vncInputField.onEmptyBackspace = ^{
            [weakSelf sendVNCTextPayload:@"\x08"];
        };
        self.vncInputField.onSuppressEditingDiff = ^(BOOL suppress) {
            weakSelf.vncSuppressEditingDiff = suppress;
        };
        self.vncInputField.delegate = self;
        self.vncInputField.font = [UIFont systemFontOfSize:14.5];
        self.vncInputField.textColor = [UIColor labelColor];
        self.vncInputField.backgroundColor = [UIColor tertiarySystemFillColor];
        self.vncInputField.layer.cornerRadius = 9.0;
        self.vncInputField.clipsToBounds = YES;
        self.vncInputField.placeholder = NSLocalizedString(@"Pinyin / letter preview...", nil);
        self.vncInputField.returnKeyType = UIReturnKeySend;
        self.vncInputField.enablesReturnKeyAutomatically = NO;
        self.vncInputField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        self.vncInputField.clearButtonMode = UITextFieldViewModeWhileEditing;
        self.vncInputField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 1)];
        self.vncInputField.leftViewMode = UITextFieldViewModeAlways;
        self.vncInputField.hidden = YES;
        [self.vncInputField addTarget:self action:@selector(handleVNCInputEditingChanged:) forControlEvents:UIControlEventEditingChanged];
        [self.toolbarView.contentView addSubview:self.vncInputField];

        // Native iOS text input bar for ADB (supports full Chinese Pinyin IME + ASCII + Emoji)
        self.adbInputField = [[ScrcpyBackspaceTextField alloc] initWithFrame:CGRectZero];
        self.adbInputField.onEmptyBackspace = ^{
            [weakSelf pushSDLKeyDownWithScancode:SDL_SCANCODE_BACKSPACE keycode:SDLK_BACKSPACE];
            [weakSelf pushSDLKeyUpWithScancode:SDL_SCANCODE_BACKSPACE keycode:SDLK_BACKSPACE];
        };
        self.adbInputField.delegate = self;
        self.adbInputField.font = [UIFont systemFontOfSize:15.0];
        self.adbInputField.textColor = [UIColor labelColor];
        self.adbInputField.backgroundColor = [UIColor tertiarySystemFillColor];
        self.adbInputField.layer.cornerRadius = 10.0;
        self.adbInputField.clipsToBounds = YES;
        self.adbInputField.placeholder = NSLocalizedString(@"Type text (English / Chinese)...", nil);
        self.adbInputField.returnKeyType = UIReturnKeySend;
        self.adbInputField.enablesReturnKeyAutomatically = NO;
        self.adbInputField.clearButtonMode = UITextFieldViewModeWhileEditing;
        self.adbInputField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 1)];
        self.adbInputField.leftViewMode = UITextFieldViewModeAlways;
        self.adbInputField.hidden = YES;
        [self.adbInputField addTarget:self action:@selector(handleADBInputEditingChanged:) forControlEvents:UIControlEventEditingChanged];
        [self.toolbarView.contentView addSubview:self.adbInputField];

        UIImageSymbolConfiguration *adbBtnCfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightMedium];
        self.adbBackspaceButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [self.adbBackspaceButton setImage:[UIImage systemImageNamed:@"delete.left" withConfiguration:adbBtnCfg] forState:UIControlStateNormal];
        self.adbBackspaceButton.tintColor = [UIColor labelColor];
        self.adbBackspaceButton.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
        self.adbBackspaceButton.layer.cornerRadius = 8.0;
        self.adbBackspaceButton.hidden = YES;
        [self.adbBackspaceButton addTarget:self action:@selector(handleADBBackspaceTouchDown) forControlEvents:UIControlEventTouchDown];
        [self.adbBackspaceButton addTarget:self action:@selector(stopADBBackspaceRepeat) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
        [self.toolbarView.contentView addSubview:self.adbBackspaceButton];

        UIImageSymbolConfiguration *sendBtnCfg = [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightSemibold];
        self.adbSendButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [self.adbSendButton setImage:[UIImage systemImageNamed:@"arrow.up.circle.fill" withConfiguration:sendBtnCfg] forState:UIControlStateNormal];
        self.adbSendButton.tintColor = [UIColor systemBlueColor];
        self.adbSendButton.hidden = YES;
        [self.adbSendButton addTarget:self action:@selector(handleADBSendTapped) forControlEvents:UIControlEventTouchUpInside];
        [self.toolbarView.contentView addSubview:self.adbSendButton];
    }
    return self;
}

- (BOOL)isADBKeyboardActive {
    return self.adbInputField.isFirstResponder;
}

- (BOOL)isVNCKeyboardActive {
    return self.vncInputField.isFirstResponder;
}

- (void)activateADBKeyboardInView:(UIView *)parentView {
    self.currentDeviceType = @"adb";
    [self showInView:parentView];
    [self ensureToolbarInHierarchy];
    self.vncInputField.hidden = YES;
    self.adbInputField.hidden = NO;
    self.adbBackspaceButton.hidden = NO;
    self.adbSendButton.hidden = NO;
    // Keep toolbar hidden/transparent until UIKeyboardWillShow positions it cleanly above keyboard
    self.toolbarView.hidden = NO;
    self.toolbarView.alpha = 0.0;
    if (CGRectIsEmpty(self.toolbarView.frame)) {
        UIEdgeInsets safe = self.window ? self.window.safeAreaInsets : self.safeAreaInsets;
        CGFloat leftInset = MAX(kToolbarHorizontalPadding, safe.left + 8.0);
        CGFloat rightInset = MAX(kToolbarHorizontalPadding, safe.right + 8.0);
        CGFloat w = MAX(180.0, self.bounds.size.width - leftInset - rightInset);
        self.toolbarView.frame = CGRectMake(leftInset, self.bounds.size.height - kADBToolbarHeight, w, kADBToolbarHeight);
        self.adbInputField.frame = CGRectMake(8, 7, MAX(80, w - 130), kADBButtonSize);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.adbInputField becomeFirstResponder];
    });
}

- (void)activateVNCKeyboardInView:(UIView *)parentView {
    self.currentDeviceType = @"vnc";
    self.vncSuppressEditingDiff = YES;
    self.vncInputField.text = @"";
    self.vncLastCommittedText = @"";
    self.vncHadMarkedText = NO;
    self.vncSuppressEditingDiff = NO;

    [self showInView:parentView];
    [self ensureToolbarInHierarchy];
    self.adbInputField.hidden = YES;
    self.adbBackspaceButton.hidden = YES;
    self.adbSendButton.hidden = YES;
    self.vncInputField.hidden = NO;
    self.toolbarView.hidden = NO;
    self.toolbarView.alpha = 0.0;
    if (CGRectIsEmpty(self.toolbarView.frame)) {
        UIEdgeInsets safe = self.window ? self.window.safeAreaInsets : self.safeAreaInsets;
        CGFloat leftInset = MAX(kToolbarHorizontalPadding, safe.left + 8.0);
        CGFloat rightInset = MAX(kToolbarHorizontalPadding, safe.right + 8.0);
        CGFloat w = MAX(180.0, self.bounds.size.width - leftInset - rightInset);
        self.toolbarView.frame = CGRectMake(leftInset, self.bounds.size.height - kVNCToolbarHeight, w, kVNCToolbarHeight);
        self.vncInputField.frame = CGRectMake(7, 6, MAX(80, w - 56), kADBButtonSize);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.vncInputField becomeFirstResponder];
    });
}

- (void)dismissKeyboardInternalImmediately:(BOOL)immediately {
    [self stopADBBackspaceRepeat];
    [self.vncInputField cancelBackspaceSentinel];
    [self.adbInputField cancelBackspaceSentinel];
    if (self.adbInputField.isFirstResponder) {
        [self.adbInputField resignFirstResponder];
    }
    if (self.vncInputField.isFirstResponder) {
        [self.vncInputField resignFirstResponder];
    }
    self.vncSuppressEditingDiff = YES;
    self.vncInputField.text = @"";
    self.vncLastCommittedText = @"";
    self.vncHadMarkedText = NO;
    self.vncSuppressEditingDiff = NO;

    if (SDL_WasInit(SDL_INIT_VIDEO) != 0) {
        SDL_Window *win = SDL_GetKeyboardFocus() ?: SDL_GetMouseFocus();
        if (win) {
            SDL_StopTextInput(win);
        }
    }

    if (immediately) {
        self.toolbarVisible = NO;
        self.alpha = 0.0;
        self.toolbarView.alpha = 0.0;
        self.toolbarView.hidden = YES;
        [self removeFromSuperview];
    } else {
        [self hide];
    }
}

- (void)dismissKeyboard {
    [self dismissKeyboardInternalImmediately:NO];
}

- (void)dismissKeyboardImmediately {
    [self dismissKeyboardInternalImmediately:YES];
}

// Pass touches outside the keyboard toolbar straight through to the remote screen
// in BOTH ADB and VNC modes so tapping/dragging/zooming the screen never closes the keyboard.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.toolbarView && self.toolbarView.superview && !self.toolbarView.hidden && self.toolbarView.alpha > 0.01) {
        CGPoint ptInToolbar = [self convertPoint:point toView:self.toolbarView];
        if ([self.toolbarView pointInside:ptInToolbar withEvent:event]) {
            return [self.toolbarView hitTest:ptInToolbar withEvent:event];
        }
    }
    return nil;
}

- (void)dealloc {
    [_adbBackspaceRepeatTimer invalidate];
    _adbBackspaceRepeatTimer = nil;
    // Remove notification observer
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)orientationDidChange:(NSNotification *)notification {
    // Update frame when device orientation changes without revealing a hidden toolbar
    if (self.superview) {
        self.frame = self.superview.bounds;
        if (!self.toolbarVisible && !self.adbInputField.isFirstResponder && !self.vncInputField.isFirstResponder) {
            self.toolbarView.alpha = 0.0;
            self.toolbarView.hidden = YES;
        }
    }
}

- (void)showInView:(UIView *)parentView {
    // Prefer attaching to the window so we are above overlays added to window
    UIWindow *window = parentView.window ?: [UIApplication sharedApplication].keyWindow;
    if (!window) { window = UIApplication.sharedApplication.windows.firstObject; }
    if (!window) { return; }

    // Set frame to match window bounds
    self.frame = window.bounds;
    // Ensure we render and hit-test above other window subviews
    self.layer.zPosition = 1000.0;

    // Avoid detaching from window when already attached (detaching resigns firstResponder
    // on adbInputField and immediately collapses the keyboard during UIKeyboardWillShow).
    if (self.superview != window) {
        [self removeFromSuperview];
        [window addSubview:self];
    }
    [window bringSubviewToFront:self];

    // Ensure toolbar (if created) is at front inside self
    if (self.toolbarView) {
        self.toolbarView.layer.zPosition = 1001.0;
        [self bringSubviewToFront:self.toolbarView];
    }

    // Make sure it's initially visible
    self.alpha = 1.0;
}

- (void)hide {
    self.toolbarVisible = NO;
    if (!self.window || !self.superview) {
        self.toolbarView.alpha = 0.0;
        self.toolbarView.hidden = YES;
        [self removeFromSuperview];
        return;
    }
    [UIView animateWithDuration:0.1 animations:^{
        self.alpha = 0.0;
        self.toolbarView.alpha = 0.0;
    } completion:^(BOOL finished) {
        if (!self.toolbarVisible && !self.adbInputField.isFirstResponder && !self.vncInputField.isFirstResponder) {
            self.toolbarView.hidden = YES;
            [self removeFromSuperview];
        }
    }];
}

- (void)onClearCandidateModifiers:(NSNotification *)note {
    BOOL changed = self.candMeta || self.candCtrl || self.candAlt || self.candShift;
    if (!changed) { return; }
    self.candMeta = NO; self.candCtrl = NO; self.candAlt  = NO; self.candShift= NO;
    [self postModifierStateUpdate];
    [self refreshModifierButtonsAppearance];
}

// MARK: - Toolbar helpers

- (UIButton *)createKeyButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:title forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    btn.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:0.08];
    btn.layer.cornerRadius = 7.0;
    btn.clipsToBounds = YES;
    btn.contentEdgeInsets = UIEdgeInsetsMake(2, 7, 2, 7);
    [btn setTitleColor:[[UIColor labelColor] colorWithAlphaComponent:0.88] forState:UIControlStateNormal];
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)ensureToolbarInHierarchy {
    if (!self.toolbarView.superview) {
        [self addSubview:self.toolbarView];
    }
}

- (void)layoutToolbarWithinBounds:(CGRect)bounds keyboardFrame:(CGRect)kbFrameInSelf {
    CGFloat width = bounds.size.width;
    UIEdgeInsets safe = self.window ? self.window.safeAreaInsets : self.safeAreaInsets;
    CGFloat leftInset = MAX(kToolbarHorizontalPadding, safe.left + 8.0);
    CGFloat rightInset = MAX(kToolbarHorizontalPadding, safe.right + 8.0);
    CGFloat usableWidth = MAX(180.0, width - leftInset - rightInset);

    CGFloat minTopY = MAX(bounds.origin.y + 8.0, safe.top + 8.0);

    // Configure keys based on device type first
    BOOL isADB = [self.currentDeviceType.lowercaseString isEqualToString:@"adb"];

    if (isADB) {
        CGFloat adbHeight = kADBToolbarHeight;
        CGFloat adbY = CGRectGetMinY(kbFrameInSelf) - adbHeight - 6.0;
        if (adbY < minTopY) {
            adbY = minTopY;
        }
        CGFloat barW = usableWidth;
        self.toolbarView.frame = CGRectMake(leftInset, adbY, barW, adbHeight);
        self.toolbarView.layer.cornerRadius = 14.0;

        CGFloat pad = 7.0;
        CGFloat btnSize = kADBButtonSize;
        CGFloat btnY = (adbHeight - btnSize) / 2.0;

        // Right-to-left: Hide -> Backspace -> Send, Left: TextField
        CGFloat hideX = barW - pad - btnSize;
        CGFloat bsX = hideX - 6.0 - btnSize;
        CGFloat sendX = bsX - 6.0 - btnSize;
        CGFloat fieldW = MAX(60.0, sendX - pad - 6.0);

        self.vncInputField.hidden = YES;
        self.adbInputField.hidden = NO;
        self.adbBackspaceButton.hidden = NO;
        self.adbSendButton.hidden = NO;

        self.adbInputField.frame = CGRectMake(pad, btnY, fieldW, btnSize);
        self.adbSendButton.frame = CGRectMake(sendX, btnY, btnSize, btnSize);
        self.adbBackspaceButton.frame = CGRectMake(bsX, btnY, btnSize, btnSize);
        self.hideKeyboardButton.frame = CGRectMake(hideX, btnY, btnSize, btnSize);

        // Hide VNC modifier keys scroll area
        self.keysScrollView.frame = CGRectZero;
        self.keysScrollView.contentSize = CGSizeZero;
        for (UIView *v in self.keysScrollView.subviews) { [v removeFromSuperview]; }
        self.keysScrollView.hidden = YES;
        self.keysScrollView.userInteractionEnabled = NO;
        return;
    }

    // Non-ADB (VNC): 2-row Liquid Glass bar
    // Top row: live Chinese/English character preview field + Hide Keyboard button
    // Bottom row: scrollable shortcut keys (Esc, Tab, Ctrl, Alt, Shift, Win, ← ↑ ↓ →)
    self.adbInputField.hidden = YES;
    self.adbBackspaceButton.hidden = YES;
    self.adbSendButton.hidden = YES;
    self.vncInputField.hidden = NO;

    CGFloat vncHeight = kVNCToolbarHeight;
    CGFloat vncY = CGRectGetMinY(kbFrameInSelf) - vncHeight - 6.0;
    if (vncY < minTopY) {
        vncY = minTopY;
    }
    self.toolbarView.frame = CGRectMake(leftInset, vncY, usableWidth, vncHeight);
    self.toolbarView.layer.cornerRadius = 14.0;

    CGFloat pad = 7.0;
    CGFloat row1H = kADBButtonSize;
    CGFloat row1Y = 6.0;
    CGFloat hideX = usableWidth - pad - row1H;
    CGFloat fieldW = MAX(80.0, hideX - pad - 6.0);
    self.vncInputField.frame = CGRectMake(pad, row1Y, fieldW, row1H);
    self.hideKeyboardButton.frame = CGRectMake(hideX, row1Y, row1H, row1H);

    // Bottom shortcut row
    CGFloat row2Y = row1Y + row1H + 5.0;
    CGFloat row2H = MAX(kKeyButtonHeight, vncHeight - row2Y - 5.0);
    CGFloat scrollW = MAX(0, usableWidth - pad * 2.0);
    self.keysScrollView.frame = CGRectMake(pad, row2Y, scrollW, row2H);

    // Add keys to scroll area
    self.keysScrollView.hidden = NO;
    self.keysScrollView.userInteractionEnabled = YES;
    for (UIView *v in self.keysScrollView.subviews) { [v removeFromSuperview]; }
    CGFloat x = 0;
    NSArray<UIButton *> *buttons = self.keyButtons;
    for (UIButton *btn in buttons) {
        CGSize s = [btn sizeThatFits:CGSizeMake(CGFLOAT_MAX, kKeyButtonHeight)];
        CGFloat w = MAX(kKeyButtonMinWidth, s.width + 6.0);
        btn.frame = CGRectMake(x, (row2H - kKeyButtonHeight) / 2.0, w, kKeyButtonHeight);
        [self.keysScrollView addSubview:btn];
        x += w + kKeyButtonSpacing;
    }
    self.keysScrollView.contentSize = CGSizeMake(MAX(scrollW, x), row2H);
}

- (void)showKeyboardToolbarAboveKeyboardFrame:(CGRect)keyboardFrame
                             deviceTypeString:(nullable NSString *)deviceTypeString
                                     duration:(NSTimeInterval)duration
                                         curve:(UIViewAnimationCurve)curve {
    self.currentDeviceType = deviceTypeString ?: @"vnc";
    [self ensureToolbarInHierarchy];
    // Refresh bounds to match current window orientation before computing positions
    if (self.superview) {
        self.frame = self.superview.bounds;
    }
    CGRect kbInSelf = keyboardFrame;
    if (self.superview) {
        kbInSelf = [self.superview convertRect:keyboardFrame toView:self];
    }

    // Ignore off-screen / collapsed keyboard frames (e.g. emitted during orientation transitions)
    if (kbInSelf.size.height <= 20.0 || CGRectGetMinY(kbInSelf) >= self.bounds.size.height - 20.0) {
        self.toolbarView.alpha = 0.0;
        self.toolbarView.hidden = YES;
        self.toolbarVisible = NO;
        return;
    }

    [self layoutToolbarWithinBounds:self.bounds keyboardFrame:kbInSelf];
    self.toolbarView.hidden = NO;

    UIViewAnimationOptions options = (UIViewAnimationOptions)(curve << 16) | UIViewAnimationOptionBeginFromCurrentState;
    [UIView animateWithDuration:MAX(0.0, duration)
                          delay:0
                        options:options
                     animations:^{
        self.toolbarView.alpha = 1.0;
    } completion:^(BOOL finished) {
        self.toolbarVisible = YES;
    }];
}

- (void)hideKeyboardToolbarWithNotification:(NSNotification *)notification {
    if (!self.window || !self.toolbarView) {
        self.toolbarVisible = NO;
        self.toolbarView.alpha = 0.0;
        self.toolbarView.hidden = YES;
        return;
    }
    NSDictionary *info = notification.userInfo ?: @{};
    NSTimeInterval duration = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationCurve curve = [info[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    UIViewAnimationOptions options = (UIViewAnimationOptions)(curve << 16) | UIViewAnimationOptionBeginFromCurrentState;
    [UIView animateWithDuration:MAX(0.0, duration)
                          delay:0
                        options:options
                     animations:^{
        self.toolbarView.alpha = 0.0;
    } completion:^(BOOL finished) {
        self.toolbarVisible = NO;
        self.toolbarView.hidden = YES;
    }];
}

// MARK: - Button Actions

- (void)handleHideKeyboardTapped {
    [self dismissKeyboard];
}

- (void)handleADBInputEditingChanged:(UITextField *)textField {
    if (textField != self.adbInputField || textField.markedTextRange != nil) {
        return;
    }
    NSString *raw = textField.text ?: @"";
    if ([raw containsString:kBackspaceSentinel] && ![raw isEqualToString:kBackspaceSentinel]) {
        [self.adbInputField cancelBackspaceSentinel];
        NSString *cleaned = [raw stringByReplacingOccurrencesOfString:kBackspaceSentinel withString:@""];
        textField.text = cleaned;
        UITextPosition *end = textField.endOfDocument;
        if (end) {
            textField.selectedTextRange = [textField textRangeFromPosition:end toPosition:end];
        }
    }
}

- (void)handleADBSendTapped {
    [self.adbInputField cancelBackspaceSentinel];
    NSString *raw = self.adbInputField.text ?: @"";
    NSString *text = [raw stringByReplacingOccurrencesOfString:kBackspaceSentinel withString:@""];
    if (text.length > 0) {
        if (self.onInjectText) {
            self.onInjectText(text);
        }
        self.adbInputField.text = @"";
    } else {
        self.adbInputField.text = @"";
        // Empty field + Send/Return sends Android Enter key
        [self pushSDLKeyDownWithScancode:SDL_SCANCODE_RETURN keycode:SDLK_RETURN];
        [self pushSDLKeyUpWithScancode:SDL_SCANCODE_RETURN keycode:SDLK_RETURN];
    }
}

- (void)handleADBBackspaceTouchDown {
    [self stopADBBackspaceRepeat];
    [self handleADBBackspaceTapped];

    // Hold-to-repeat: 380ms initial delay, then repeat every 65ms (~15 chars/sec)
    __weak typeof(self) weakSelf = self;
    self.adbBackspaceRepeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.38 repeats:NO block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.adbBackspaceButton.isHighlighted) {
            return;
        }
        strongSelf.adbBackspaceRepeatTimer = [NSTimer scheduledTimerWithTimeInterval:0.065 repeats:YES block:^(NSTimer * _Nonnull repeatTimer) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || !s.adbBackspaceButton.isHighlighted) {
                [repeatTimer invalidate];
                if (s && s.adbBackspaceRepeatTimer == repeatTimer) {
                    s.adbBackspaceRepeatTimer = nil;
                }
                return;
            }
            [s handleADBBackspaceTapped];
        }];
    }];
}

- (void)stopADBBackspaceRepeat {
    [self.adbBackspaceRepeatTimer invalidate];
    self.adbBackspaceRepeatTimer = nil;
}

- (void)handleADBBackspaceTapped {
    NSString *raw = self.adbInputField.text ?: @"";
    NSString *text = [raw stringByReplacingOccurrencesOfString:kBackspaceSentinel withString:@""];
    if (text.length > 0) {
        // Delete last composed character locally when text is staged
        NSRange lastRange = [text rangeOfComposedCharacterSequenceAtIndex:text.length - 1];
        self.adbInputField.text = [text substringToIndex:lastRange.location];
    } else {
        // Empty field -> send Android Backspace directly to remote device
        [self pushSDLKeyDownWithScancode:SDL_SCANCODE_BACKSPACE keycode:SDLK_BACKSPACE];
        [self pushSDLKeyUpWithScancode:SDL_SCANCODE_BACKSPACE keycode:SDLK_BACKSPACE];
    }
}

#pragma mark - VNC Live-Sync Text Input

- (void)sendVNCTextPayload:(NSString *)payload {
    if (payload.length == 0) {
        return;
    }
    NSDictionary *userInfo = @{
        kKeyType: kKeyboardEventTypeTextInput,
        kKeyText: payload
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCKeyboardEvent
                                                        object:nil
                                                      userInfo:userInfo];
}

- (BOOL)mapASCIIChar:(unichar)ch toScancode:(SDL_Scancode *)outScancode keycode:(SDL_Keycode *)outKeycode {
    unichar lower = (ch >= 'A' && ch <= 'Z') ? (ch - 'A' + 'a') : ch;
    if (lower >= 'a' && lower <= 'z') {
        *outScancode = (SDL_Scancode)(SDL_SCANCODE_A + (lower - 'a'));
        *outKeycode = (SDL_Keycode)(SDLK_A + (lower - 'a'));
        return YES;
    }
    if (lower >= '1' && lower <= '9') {
        *outScancode = (SDL_Scancode)(SDL_SCANCODE_1 + (lower - '1'));
        *outKeycode = (SDL_Keycode)(SDLK_1 + (lower - '1'));
        return YES;
    }
    if (lower == '0') { *outScancode = SDL_SCANCODE_0; *outKeycode = SDLK_0; return YES; }
    switch (lower) {
        case ' ':  *outScancode = SDL_SCANCODE_SPACE;        *outKeycode = SDLK_SPACE;        return YES;
        case '-':  *outScancode = SDL_SCANCODE_MINUS;        *outKeycode = SDLK_MINUS;        return YES;
        case '=':  *outScancode = SDL_SCANCODE_EQUALS;       *outKeycode = SDLK_EQUALS;       return YES;
        case '[':  *outScancode = SDL_SCANCODE_LEFTBRACKET;  *outKeycode = SDLK_LEFTBRACKET;  return YES;
        case ']':  *outScancode = SDL_SCANCODE_RIGHTBRACKET; *outKeycode = SDLK_RIGHTBRACKET; return YES;
        case '\\': *outScancode = SDL_SCANCODE_BACKSLASH;    *outKeycode = SDLK_BACKSLASH;    return YES;
        case ';':  *outScancode = SDL_SCANCODE_SEMICOLON;    *outKeycode = SDLK_SEMICOLON;    return YES;
        case '\'': *outScancode = SDL_SCANCODE_APOSTROPHE;   *outKeycode = SDLK_APOSTROPHE;   return YES;
        case '`':  *outScancode = SDL_SCANCODE_GRAVE;        *outKeycode = SDLK_GRAVE;        return YES;
        case ',':  *outScancode = SDL_SCANCODE_COMMA;        *outKeycode = SDLK_COMMA;        return YES;
        case '.':  *outScancode = SDL_SCANCODE_PERIOD;       *outKeycode = SDLK_PERIOD;       return YES;
        case '/':  *outScancode = SDL_SCANCODE_SLASH;        *outKeycode = SDLK_SLASH;        return YES;
        default: return NO;
    }
}

- (BOOL)stringContainsNonASCII:(NSString *)str {
    for (NSUInteger i = 0; i < str.length; i++) {
        if ([str characterAtIndex:i] > 0x7F) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)stringContainsASCIILetter:(NSString *)str {
    for (NSUInteger i = 0; i < str.length; i++) {
        unichar c = [str characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)shouldClearVNCPreviewAfterCommit:(NSString *)addedSuffix
                             wasMarkedIME:(BOOL)wasMarkedIME
                                 previous:(NSString *)previous {
    if (addedSuffix.length == 0) {
        return NO;
    }
    // 1. iOS Chinese Pinyin / IME candidate committed (Chinese chars are already shown on remote PC)
    if (wasMarkedIME || [self stringContainsNonASCII:addedSuffix]) {
        return YES;
    }
    // 2. Whitespace / newline ends the current ASCII letter sequence
    unichar lastChar = [addedSuffix characterAtIndex:addedSuffix.length - 1];
    if (lastChar == ' ' || lastChar == '\n' || lastChar == '\t') {
        return YES;
    }
    // 3. Candidate selection digit (1-9) right after ASCII Pinyin letters (Windows remote IME)
    if (addedSuffix.length == 1 && lastChar >= '1' && lastChar <= '9' && [self stringContainsASCIILetter:previous]) {
        return YES;
    }
    return NO;
}

- (void)handleVNCInputEditingChanged:(UITextField *)textField {
    if (self.vncSuppressEditingDiff || textField != self.vncInputField) {
        return;
    }
    // While iOS Pinyin / IME is actively composing marked letters (e.g. "ni'hao"),
    // keep displaying those letters in vncInputField so backspacing letters is clearly visible.
    if (textField.markedTextRange != nil) {
        self.vncHadMarkedText = YES;
        return;
    }

    BOOL wasMarkedIME = self.vncHadMarkedText;
    self.vncHadMarkedText = NO;

    NSString *rawCurrent = textField.text ?: @"";
    NSString *current = [rawCurrent stringByReplacingOccurrencesOfString:kBackspaceSentinel withString:@""];
    if (current.length != rawCurrent.length) {
        [self.vncInputField cancelBackspaceSentinel];
        self.vncSuppressEditingDiff = YES;
        textField.text = current;
        UITextPosition *end = textField.endOfDocument;
        if (end) {
            textField.selectedTextRange = [textField textRangeFromPosition:end toPosition:end];
        }
        self.vncSuppressEditingDiff = NO;
    }
    NSString *previous = self.vncLastCommittedText ?: @"";
    if ([current isEqualToString:previous]) {
        return;
    }

    // Compute longest common prefix aligned strictly on composed-character (grapheme) boundaries
    NSUInteger commonLen = 0;
    NSUInteger pos = 0;
    while (pos < previous.length && pos < current.length) {
        NSRange prevSeq = [previous rangeOfComposedCharacterSequenceAtIndex:pos];
        NSRange currSeq = [current rangeOfComposedCharacterSequenceAtIndex:pos];
        if (prevSeq.length == currSeq.length &&
            [[previous substringWithRange:prevSeq] isEqualToString:[current substringWithRange:currSeq]]) {
            commonLen = NSMaxRange(prevSeq);
            pos = commonLen;
        } else {
            break;
        }
    }

    NSString *removedSuffix = (commonLen < previous.length) ? [previous substringFromIndex:commonLen] : @"";
    NSString *addedSuffix = (commonLen < current.length) ? [current substringFromIndex:commonLen] : @"";

    __block NSUInteger removedGraphemeCount = 0;
    if (removedSuffix.length > 0) {
        [removedSuffix enumerateSubstringsInRange:NSMakeRange(0, removedSuffix.length)
                                          options:NSStringEnumerationByComposedCharacterSequences
                                       usingBlock:^(NSString * _Nullable substring, NSRange substringRange, NSRange enclosingRange, BOOL * _Nonnull stop) {
            removedGraphemeCount++;
        }];
    }

    NSMutableString *payload = [NSMutableString stringWithCapacity:removedGraphemeCount + addedSuffix.length];
    for (NSUInteger i = 0; i < removedGraphemeCount; i++) {
        [payload appendString:@"\x08"];
    }
    if (addedSuffix.length > 0) {
        [payload appendString:addedSuffix];
    }

    if (payload.length > 0) {
        [self sendVNCTextPayload:payload];
    }

    // Once Chinese characters (or an IME/word boundary) are committed to the remote PC,
    // clear the local iOS input field immediately so only active Pinyin/ASCII letters stay visible.
    if ([self shouldClearVNCPreviewAfterCommit:addedSuffix wasMarkedIME:wasMarkedIME previous:previous]) {
        self.vncSuppressEditingDiff = YES;
        textField.text = @"";
        self.vncLastCommittedText = @"";
        self.vncSuppressEditingDiff = NO;
        return;
    }

    self.vncLastCommittedText = [current copy];

    // Keep raw ASCII letter preview bounded
    if (current.length > 48) {
        NSUInteger trimTarget = current.length - 32;
        NSRange boundary = [current rangeOfComposedCharacterSequenceAtIndex:trimTarget];
        NSString *trimmed = [current substringFromIndex:boundary.location];
        self.vncSuppressEditingDiff = YES;
        textField.text = trimmed;
        self.vncLastCommittedText = [trimmed copy];
        self.vncSuppressEditingDiff = NO;
    }
}

#pragma mark - UITextFieldDelegate

- (BOOL)textField:(UITextField *)textField shouldChangeCharactersInRange:(NSRange)range replacementString:(NSString *)string {
    if (textField == self.vncInputField && textField.markedTextRange == nil) {
        BOOL hasShortcutMod = self.candCtrl || self.lockCtrl || self.candAlt || self.lockAlt || self.candMeta || self.lockMeta;
        if (hasShortcutMod && string.length == 1) {
            SDL_Scancode scancode = SDL_SCANCODE_UNKNOWN;
            SDL_Keycode keycode = SDLK_UNKNOWN;
            if ([self mapASCIIChar:[string characterAtIndex:0] toScancode:&scancode keycode:&keycode]) {
                [self sendKeyWithActiveModifiers:scancode keycode:keycode];
                return NO;
            }
        }
    }
    return YES;
}

- (BOOL)textFieldShouldClear:(UITextField *)textField {
    if (textField == self.vncInputField) {
        [self.vncInputField cancelBackspaceSentinel];
        // Clear only local preview buffer without sending backspaces to the remote desktop
        self.vncSuppressEditingDiff = YES;
        self.vncLastCommittedText = @"";
        textField.text = @"";
        self.vncSuppressEditingDiff = NO;
        return NO;
    }
    return YES;
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    if (textField == self.adbInputField) {
        [self handleADBSendTapped];
        return NO;
    }
    if (textField == self.vncInputField) {
        if (textField.markedTextRange != nil) {
            return YES;
        }
        // Flush any pending diff first, then send Enter and clear local preview buffer for next line
        [self handleVNCInputEditingChanged:textField];
        [self sendVNCTextPayload:@"\n"];
        self.vncSuppressEditingDiff = YES;
        textField.text = @"";
        self.vncLastCommittedText = @"";
        self.vncSuppressEditingDiff = NO;
        return NO;
    }
    return YES;
}

- (void)pushSDLKeyDownWithScancode:(SDL_Scancode)scancode keycode:(SDL_Keycode)keycode {
    // SDL3: SDL_KeyboardEvent.keysym was flattened into the event itself
    // (key / scancode / mod), .state was replaced by .down (bool).
    SDL_Event evt;
    SDL_memset(&evt, 0, sizeof(evt));
    evt.type = SDL_EVENT_KEY_DOWN;
    evt.key.type = SDL_EVENT_KEY_DOWN;
    evt.key.scancode = scancode;
    evt.key.key = keycode;
    evt.key.mod = SDL_KMOD_NONE;
    evt.key.down = true;
    evt.key.repeat = false;
    SDL_PushEvent(&evt);
}

- (void)pushSDLKeyUpWithScancode:(SDL_Scancode)scancode keycode:(SDL_Keycode)keycode {
    SDL_Event evt;
    SDL_memset(&evt, 0, sizeof(evt));
    evt.type = SDL_EVENT_KEY_UP;
    evt.key.type = SDL_EVENT_KEY_UP;
    evt.key.scancode = scancode;
    evt.key.key = keycode;
    evt.key.mod = SDL_KMOD_NONE;
    evt.key.down = false;
    evt.key.repeat = false;
    SDL_PushEvent(&evt);
}

- (void)sendKeyWithActiveModifiers:(SDL_Scancode)scancode keycode:(SDL_Keycode)keycode {
    // Collect active modifiers from local state
    BOOL modsMeta = (self.lockMeta || self.candMeta);
    BOOL modsCtrl = (self.lockCtrl || self.candCtrl);
    BOOL modsAlt  = (self.lockAlt  || self.candAlt);
    BOOL modsShift= (self.lockShift|| self.candShift);

    // Notify VNC that this key is already combined (one-shot)
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCNextKeyAlreadyCombined object:nil];

    if (modsMeta) { [self pushSDLKeyDownWithScancode:SDL_SCANCODE_LGUI  keycode:SDLK_LGUI]; }
    if (modsCtrl) { [self pushSDLKeyDownWithScancode:SDL_SCANCODE_LCTRL keycode:SDLK_LCTRL]; }
    if (modsAlt)  { [self pushSDLKeyDownWithScancode:SDL_SCANCODE_LALT  keycode:SDLK_LALT]; }
    if (modsShift){ [self pushSDLKeyDownWithScancode:SDL_SCANCODE_LSHIFT keycode:SDLK_LSHIFT]; }

    [self pushSDLKeyDownWithScancode:scancode keycode:keycode];
    [self pushSDLKeyUpWithScancode:scancode keycode:keycode];

    if (modsShift){ [self pushSDLKeyUpWithScancode:SDL_SCANCODE_LSHIFT keycode:SDLK_LSHIFT]; }
    if (modsAlt)  { [self pushSDLKeyUpWithScancode:SDL_SCANCODE_LALT  keycode:SDLK_LALT]; }
    if (modsCtrl) { [self pushSDLKeyUpWithScancode:SDL_SCANCODE_LCTRL keycode:SDLK_LCTRL]; }
    if (modsMeta) { [self pushSDLKeyUpWithScancode:SDL_SCANCODE_LGUI  keycode:SDLK_LGUI]; }

    // Clear candidate modifiers after one use (both local and store)
    self.candMeta = NO; self.candCtrl = NO; self.candAlt = NO; self.candShift = NO;
    [self postModifierStateUpdate];
    [self refreshModifierButtonsAppearance];
}

- (void)toggleModifierCandidateOrLock:(NSString *)whichButton lastTap:(CFTimeInterval *)lastTap cand:(BOOL *)cand lock:(BOOL *)lock button:(UIButton *)button {
    CFTimeInterval now = CACurrentMediaTime();
    BOOL isDouble = (*lastTap > 0 && (now - *lastTap) < 0.35);
    *lastTap = now;
    if (isDouble) {
        // Toggle lock, clear candidate when locking on
        *lock = !*lock;
        if (*lock) { *cand = NO; }
    } else {
        // Single tap: if locked -> unlock; else toggle candidate
        if (*lock) {
            *lock = NO;
        } else {
            *cand = !*cand;
        }
    }
    // Notify VNC client of updated modifier state
    [self postModifierStateUpdate];
    [self refreshModifierButtonsAppearance];
}

- (void)refreshModifierButtonsAppearance {
    // Visuals: accent highlight for candidate (one-shot) and locked (double-tap)
    void (^style)(UIButton *, BOOL, BOOL) = ^(UIButton *btn, BOOL cand, BOOL lock){
        if (lock) {
            [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            btn.backgroundColor = [UIColor colorWithRed:0.12 green:0.56 blue:1.0 alpha:0.85];
        } else if (cand) {
            [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
            btn.backgroundColor = [UIColor colorWithRed:0.12 green:0.56 blue:1.0 alpha:0.45];
        } else {
            [btn setTitleColor:[[UIColor labelColor] colorWithAlphaComponent:0.88] forState:UIControlStateNormal];
            btn.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:0.08];
        }
    };
    style(self.btnMeta,  self.candMeta,  self.lockMeta);
    style(self.btnCtrl,  self.candCtrl,  self.lockCtrl);
    style(self.btnAlt,   self.candAlt,   self.lockAlt);
    style(self.btnShift, self.candShift, self.lockShift);
}

- (void)postModifierStateUpdate {
    NSDictionary *userInfo = @{ 
        @"lockMeta": @(self.lockMeta),
        @"lockCtrl": @(self.lockCtrl),
        @"lockAlt":  @(self.lockAlt),
        @"lockShift":@(self.lockShift),
        @"candMeta": @(self.candMeta),
        @"candCtrl": @(self.candCtrl),
        @"candAlt":  @(self.candAlt),
        @"candShift":@(self.candShift)
    };
    [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCModifierStateUpdated object:nil userInfo:userInfo];
}

- (void)handleMeta { [self toggleModifierCandidateOrLock:@"meta" lastTap:&_lastTapMeta cand:&_candMeta lock:&_lockMeta button:self.btnMeta]; }
- (void)handleCtrl { [self toggleModifierCandidateOrLock:@"ctrl" lastTap:&_lastTapCtrl cand:&_candCtrl lock:&_lockCtrl button:self.btnCtrl]; }
- (void)handleAlt  { [self toggleModifierCandidateOrLock:@"alt"  lastTap:&_lastTapAlt  cand:&_candAlt  lock:&_lockAlt  button:self.btnAlt]; }
- (void)handleShift{ [self toggleModifierCandidateOrLock:@"shift"lastTap:&_lastTapShift cand:&_candShift lock:&_lockShift button:self.btnShift]; }

- (void)handleTab        { [self sendKeyWithActiveModifiers:SDL_SCANCODE_TAB    keycode:SDLK_TAB]; }
- (void)handleEsc        { [self sendKeyWithActiveModifiers:SDL_SCANCODE_ESCAPE keycode:SDLK_ESCAPE]; }
- (void)handleArrowLeft  { [self sendKeyWithActiveModifiers:SDL_SCANCODE_LEFT   keycode:SDLK_LEFT]; }
- (void)handleArrowUp    { [self sendKeyWithActiveModifiers:SDL_SCANCODE_UP     keycode:SDLK_UP]; }
- (void)handleArrowDown  { [self sendKeyWithActiveModifiers:SDL_SCANCODE_DOWN   keycode:SDLK_DOWN]; }
- (void)handleArrowRight { [self sendKeyWithActiveModifiers:SDL_SCANCODE_RIGHT  keycode:SDLK_RIGHT]; }

@end 
