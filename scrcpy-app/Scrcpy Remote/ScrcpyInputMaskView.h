#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface ScrcpyInputMaskView : UIView

// Whether the native ADB text input bar is currently active
@property (nonatomic, readonly, getter=isADBKeyboardActive) BOOL adbKeyboardActive;

// Whether the native VNC live-sync text input bar is currently active
@property (nonatomic, readonly, getter=isVNCKeyboardActive) BOOL vncKeyboardActive;

// Callback invoked when the user submits UTF-8 text from the ADB input bar
@property (nonatomic, copy, nullable) void (^onInjectText)(NSString *text);

// Initialize with frame
- (instancetype)initWithFrame:(CGRect)frame;

// Show in a specific view
- (void)showInView:(UIView *)parentView;

// Hide and remove from superview
- (void)hide;

// Activate native iOS keyboard with Chinese/English input bar for ADB (scrcpy)
- (void)activateADBKeyboardInView:(UIView *)parentView;

// Activate native iOS keyboard with live-sync Chinese/English preview bar + shortcut keys for VNC
- (void)activateVNCKeyboardInView:(UIView *)parentView;

// Dismiss active keyboard (native ADB/VNC input fields and SDL text input)
- (void)dismissKeyboard;

// Synchronously dismiss active keyboard and detach immediately without animation (used on session teardown)
- (void)dismissKeyboardImmediately;

// Show a keyboard toolbar above given keyboard frame
// deviceTypeString: @"adb" or @"vnc" (others treated as vnc)
- (void)showKeyboardToolbarAboveKeyboardFrame:(CGRect)keyboardFrame
                             deviceTypeString:(nullable NSString *)deviceTypeString
                                     duration:(NSTimeInterval)duration
                                         curve:(UIViewAnimationCurve)curve;

// Hide keyboard toolbar with animation synced with keyboard hide (optional)
- (void)hideKeyboardToolbarWithNotification:(NSNotification *)notification;

@end

NS_ASSUME_NONNULL_END
