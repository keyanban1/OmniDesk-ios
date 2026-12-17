//
//  ScrcpyMenuView+VNCGestures.h
//  Scrcpy Remote
//
//  VNC gesture handling category for ScrcpyMenuView
//

#import "ScrcpyMenuView.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, ScrcpyDesktopPointerMode) {
    ScrcpyDesktopPointerModeResponsive = 0, // 跟手（默认）：日常 1:1 跟手，极慢挪动轻度降速
    ScrcpyDesktopPointerModeLinear     = 1, // 匀速：全程 1.0x 纯线性，无速度曲线
    ScrcpyDesktopPointerModePrecision  = 2  // 精细：低速高阻尼，便于精准拖边框
};

extern ScrcpyDesktopPointerMode ScrcpyGetDesktopPointerMode(void);
extern void ScrcpySetDesktopPointerMode(ScrcpyDesktopPointerMode mode);
extern void ScrcpyReloadDesktopPointerModeCache(void);

@interface ScrcpyMenuView (VNCGestures) <UIGestureRecognizerDelegate>

// VNC Gesture Management
- (void)addPinchGesture;
- (void)removePinchGesture;
- (void)addDragGesture;
- (void)removeDragGesture;
- (void)resetDragOffset;
- (void)addTapGesture;
- (void)removeTapGesture;
- (void)setupGesturePriorities;

// VNC Gesture Handlers
- (void)handleVNCPinch:(UIPinchGestureRecognizer *)gesture;
- (void)handleDrag:(UIPanGestureRecognizer *)gesture;
- (void)handleScroll:(UIPanGestureRecognizer *)gesture;
- (void)handleVNCTap:(UITapGestureRecognizer *)gesture;
- (void)handleVNCTwoFingerTap:(UITapGestureRecognizer *)gesture;

// Helper Methods
- (UIWindow *)getSDLWindow;
- (BOOL)isVNCGesture:(UIGestureRecognizer *)gestureRecognizer;
- (NSString *)gestureNameForRecognizer:(UIGestureRecognizer *)gestureRecognizer;
- (CGPoint)normalizedOffsetForTranslation:(CGPoint)translation viewSize:(CGSize)viewSize;

// Delegate Notification Helpers
- (void)notifyDelegateWithDragState:(NSString *)state location:(CGPoint)location viewSize:(CGSize)viewSize offset:(CGPoint)offset;
- (void)notifyDelegateWithNormalizedOffset:(CGPoint)normalizedOffset viewSize:(CGSize)viewSize isEnd:(BOOL)isEnd;

// VNC Touch Event Forwarding
- (void)forwardTouchAsMouseMoveToVNC:(CGPoint)location;
- (void)forwardTouchAsMouseDragToVNC:(CGPoint)location;
- (void)forwardTouchEndAsMouseEventToVNC:(CGPoint)location withTouch:(UITouch *)touch;
- (void)forwardTouchCancelToVNC:(CGPoint)location;

@end

NS_ASSUME_NONNULL_END
