#import "ScrcpyMenuMaskView.h"

@interface ScrcpyMenuMaskView ()
@property (nonatomic, assign) BOOL maskVisible;
@end

@implementation ScrcpyMenuMaskView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        // Setup view (use alpha=1.0 with subtle translucent fill so UIKit hitTest always receives taps;
        // UIKit ignores views with alpha <= 0.01 during hitTest!)
        self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.06];
        self.userInteractionEnabled = YES;
        self.alpha = 0.0;
        self.hidden = YES;
        self.layer.zPosition = 950.0;
        
        // Add tap gesture recognizer
        UITapGestureRecognizer *tapGesture = [[UITapGestureRecognizer alloc] 
                                             initWithTarget:self 
                                             action:@selector(handleTap:)];
        [self addGestureRecognizer:tapGesture];
        
        // Register for orientation change notifications
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(orientationDidChange:)
                                                     name:UIDeviceOrientationDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    // Remove notification observer
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)orientationDidChange:(NSNotification *)notification {
    // Update frame when device orientation changes
    [self updateFrame];
}

- (void)showInView:(UIView *)parentView {
    if (!parentView) { return; }

    self.maskVisible = YES;

    // Ensure frame covers the entire parent window/view
    self.frame = parentView.bounds;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.layer.zPosition = 950.0;

    // Attach above the remote canvas (NOT at index 0 behind SDL's root view) so taps outside
    // the floating menu / secondary shortcuts panel reliably hit this mask and dismiss it.
    if (self.superview != parentView) {
        [self removeFromSuperview];
        [parentView addSubview:self];
    }
    [parentView bringSubviewToFront:self];

    // Show with animation (alpha=1.0 ensures UIKit hitTest always delivers taps)
    self.hidden = NO;
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.alpha = 1.0;
    } completion:nil];
}

- (void)hide {
    self.maskVisible = NO;
    // Hide with animation
    [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.alpha = 0.0;
    } completion:^(BOOL finished) {
        if (!self.maskVisible) {
            self.hidden = YES;
            [self removeFromSuperview];
        }
    }];
}

- (void)updateFrame {
    if (self.superview) {
        self.frame = self.superview.bounds;
    }
}

- (void)handleTap:(UITapGestureRecognizer *)gesture {
    // Notify delegate to close expanded floating menu / secondary shortcuts panel
    if ([self.delegate respondsToSelector:@selector(didTapMenuMask)]) {
        [self.delegate didTapMenuMask];
    }

    // Hide self
    [self hide];
}

@end 