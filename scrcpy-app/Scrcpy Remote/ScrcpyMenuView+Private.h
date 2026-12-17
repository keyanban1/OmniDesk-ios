//
//  ScrcpyMenuView+Private.h
//  Scrcpy Remote
//
//  Private interface for ScrcpyMenuView categories
//

#import "ScrcpyMenuView.h"
#import <SDL3/SDL.h>
#import <SDL3/SDL_system.h>

NS_ASSUME_NONNULL_BEGIN

// Logging macro
#define LOG_POSITION(fmt, ...) NSLog(@"[ScrcpyMenuView] " fmt, ##__VA_ARGS__)

// Zoom scale constants
#define kMinZoomScale   1.0
#define kMaxZoomScale   4.0

// Two-finger gesture intent lock (prevents pinch & scroll from interfering)
typedef NS_ENUM(NSInteger, ScrcpyTwoFingerMode) {
    ScrcpyTwoFingerModeUndecided = 0,
    ScrcpyTwoFingerModePinch = 1,
    ScrcpyTwoFingerModeScroll = 2
};

@interface ScrcpyMenuView ()

// UI Elements
@property (nonatomic, strong) UIView *capsuleView;
@property (nonatomic, strong) UIView *capsuleBackgroundView;
@property (nonatomic, strong) UIImageView *capsuleHandleIcon;
@property (nonatomic, strong) UIView *menuView;
@property (nonatomic, strong) UIButton *backButton;
@property (nonatomic, strong) UIButton *homeButton;
@property (nonatomic, strong) UIButton *switchButton;
@property (nonatomic, strong) UIButton *keyboardButton;
@property (nonatomic, strong) UIButton *rotateButton;
@property (nonatomic, strong) UIButton *statsButton;
@property (nonatomic, strong) UIButton *shortcutsButton;
@property (nonatomic, strong) UIButton *scrollStripButton;
@property (nonatomic, strong) UIButton *clipboardSyncButton;
@property (nonatomic, strong) UIButton *disconnectButton;

// VNC Liquid Glass Shortcuts Panel & Sticky Modifier State
@property (nonatomic, strong, nullable) UIView *vncShortcutsPanel;
@property (nonatomic, assign) BOOL isShortcutsPanelVisible;
// VNC Right-Edge Vertical Mouse Scroll Strip
@property (nonatomic, strong, nullable) UIView *vncScrollStripView;
@property (nonatomic, strong, nullable) UIView *vncScrollStripThumb;
@property (nonatomic, assign) BOOL isScrollStripVisible;
@property (nonatomic, assign) CGFloat scrollStripLastRawY;
@property (nonatomic, assign) CGFloat scrollStripAnchorY;
@property (nonatomic, assign) NSInteger scrollStripLastDir;
@property (nonatomic, assign) CGFloat scrollStripVirtualY;
// VNC Mouse Sensitivity & Scroll Speed Sliders (inside shortcuts panel)
@property (nonatomic, strong, nullable) UISlider *vncMouseSensSlider;
@property (nonatomic, strong, nullable) UILabel *vncMouseSensValueLabel;
@property (nonatomic, strong, nullable) UISlider *vncScrollSpeedSlider;
@property (nonatomic, strong, nullable) UILabel *vncScrollSpeedValueLabel;
@property (nonatomic, strong, nullable) UILabel *vncPointerModeLabel;
@property (nonatomic, strong, nullable) UISegmentedControl *vncPointerModeSegmentedControl;
@property (nonatomic, strong, nullable) UILabel *vncQualityModeLabel;
@property (nonatomic, strong, nullable) UISegmentedControl *vncQualitySegmentedControl;
@property (nonatomic, assign) BOOL vncHeldCtrl;
@property (nonatomic, assign) BOOL vncHeldAlt;
@property (nonatomic, assign) BOOL vncHeldWin;
@property (nonatomic, assign) BOOL vncHeldShift;
@property (nonatomic, strong, nullable) UIButton *vncModCtrlBtn;
@property (nonatomic, strong, nullable) UIButton *vncModAltBtn;
@property (nonatomic, strong, nullable) UIButton *vncModWinBtn;
@property (nonatomic, strong, nullable) UIButton *vncModShiftBtn;

// State
@property (nonatomic, assign) BOOL isExpanded;
@property (nonatomic, assign) CGPoint positionRatio;
@property (nonatomic, strong, nullable) NSTimer *fadeTimer;
@property (nonatomic, weak, nullable) UIWindow *activeWindow;
@property (nonatomic, strong, nullable) UITapGestureRecognizer *menuDismissTapGesture;
@property (nonatomic, assign) ScrcpyDeviceType currentDeviceType;
@property (nonatomic, assign) BOOL isUpdatingButtonLayout;

// VNC Pinch Gesture Properties
@property (nonatomic, assign) CGFloat currentZoomScale;
@property (nonatomic, assign) CGFloat gestureStartZoomScale;
@property (nonatomic, strong, nullable) UIPinchGestureRecognizer *pinchGesture;
@property (nonatomic, assign) CGFloat gestureStartCenterX;
@property (nonatomic, assign) CGFloat gestureStartCenterY;
@property (nonatomic, assign) BOOL isPinching;
@property (nonatomic, assign) ScrcpyTwoFingerMode twoFingerMode;
@property (nonatomic, assign) CGFloat pinchPendingScale;
@property (nonatomic, assign) CGPoint scrollBaselineTranslation;
@property (nonatomic, strong, nullable) CADisplayLink *zoomSnapDisplayLink;
@property (nonatomic, assign) CGFloat zoomSnapStartScale;
@property (nonatomic, assign) CGFloat zoomSnapTargetScale;
@property (nonatomic, assign) CGFloat zoomSnapCenterX;
@property (nonatomic, assign) CGFloat zoomSnapCenterY;
@property (nonatomic, assign) CFTimeInterval zoomSnapStartTime;

// VNC Drag Gesture Properties
@property (nonatomic, strong, nullable) UIPanGestureRecognizer *dragGesture;
@property (nonatomic, strong, nullable) UIPanGestureRecognizer *scrollGesture;
@property (nonatomic, assign) CGPoint dragStartLocation;
@property (nonatomic, assign) CGPoint currentDragOffset;
@property (nonatomic, assign) CGPoint totalDragOffset;
@property (nonatomic, assign) CGFloat smoothedDragSpeed;
@property (nonatomic, assign) BOOL isScrolling;

// VNC Tap Gesture Properties
@property (nonatomic, strong, nullable) UITapGestureRecognizer *vncTapGesture;
@property (nonatomic, strong, nullable) UITapGestureRecognizer *vncTwoFingerTapGesture;

// VNC / RDP Double-Tap-and-Hold-Drag State (File/Window Drag & Text Selection)
@property (nonatomic, assign) CFTimeInterval lastSingleTapTime;
@property (nonatomic, assign) CGPoint lastSingleTapLocation;
@property (nonatomic, assign) CFTimeInterval lastDoubleClickTime;
@property (nonatomic, assign) BOOL hasDeferredFirstTapClick;
@property (nonatomic, assign) CGPoint deferredFirstTapLocation;
@property (nonatomic, assign) CGSize deferredFirstTapViewSize;
@property (nonatomic, copy, nullable) dispatch_block_t pendingFirstTapClickWorkItem;
@property (nonatomic, weak, nullable) UITouch *armedDragSecondTouch;
@property (nonatomic, assign) BOOL armedForSelectionDrag;
@property (nonatomic, assign) BOOL isSelectionDragging;
@property (nonatomic, strong, nullable) UIView *vncSelectionIndicatorPill;
@property (nonatomic, strong, nullable) NSTimer *selectionEdgeGlideTimer;
@property (nonatomic, assign) CGPoint selectionDragLastLocation;
@property (nonatomic, assign) CGSize selectionDragLastViewSize;
@property (nonatomic, assign) CFTimeInterval selectionEdgeGlideLastTick;

// VNC Touch Event Tracking
@property (nonatomic, assign) NSTimeInterval touchStartTime;
@property (nonatomic, assign) CGPoint touchStartLocation;
@property (nonatomic, assign) BOOL isDragging;

// Helper Methods
- (UIWindow *)activeWindow;
- (void)updateMenuPosition;
- (void)updateButtonLayout;
- (void)toggleMenuExpansion;

@end

NS_ASSUME_NONNULL_END
