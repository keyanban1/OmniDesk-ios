//
//  ScrcpyRDPClient.h
//  RDPClient
//
//  Objective-C RDP client conforming to ScrcpyClientProtocol.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <SDL3/SDL.h>
#import "ScrcpyClientWrapper.h"
#import "ScrcpyCommon.h"

NS_ASSUME_NONNULL_BEGIN

@interface ScrcpyRDPClient : NSObject <ScrcpyClientProtocol>

@property (nonatomic, strong, nullable) SDLUIKitDelegate *sdlDelegate;
@property (nonatomic, copy, nullable) void (^sessionCompletion)(enum ScrcpyStatus, NSString *);
@property (nonatomic, copy, nullable) NSDictionary *sessionArguments;

// RDP session state
@property (nonatomic, assign) BOOL connected;
@property (nonatomic, assign, nullable) void *rdpSessionHandle;
@property (nonatomic, assign) enum ScrcpyStatus scrcpyStatus;

// Display geometry & SDL objects
@property (nonatomic, assign) CGSize imagePixelsSize;
@property (nonatomic, assign, nullable) SDL_Renderer *currentRenderer;
@property (nonatomic, assign, nullable) SDL_Texture *currentTexture;

// Pointer, zoom & viewport state (mirrors ScrcpyVNCClient)
@property (nonatomic, assign) int currentMouseX;
@property (nonatomic, assign) int currentMouseY;
@property (nonatomic, assign) int dragStartMouseX;
@property (nonatomic, assign) int dragStartMouseY;
@property (nonatomic, assign) BOOL isLeftButtonHeld;

@property (nonatomic, assign) CGFloat scrollAccumulatorY;
@property (nonatomic, assign) CGPoint lastScrollOffset;

@property (nonatomic, assign) CGFloat currentZoomScale;
@property (nonatomic, assign) CGFloat smoothOriginX;
@property (nonatomic, assign) CGFloat smoothOriginY;
@property (nonatomic, assign) BOOL hasSmoothOrigin;
@property (nonatomic, assign) BOOL hasAppliedInitialDisplayMode;

@property (nonatomic, assign) int viewOffsetX;
@property (nonatomic, assign) int viewOffsetY;
@property (nonatomic, assign) int renderWidth;
@property (nonatomic, assign) int renderHeight;
@property (nonatomic, assign) int remoteDesktopWidth;
@property (nonatomic, assign) int remoteDesktopHeight;

- (nullable UIWindowScene *)currentScene;
- (void)syncPointerFromZoomToX:(int)x y:(int)y forceSend:(BOOL)forceSend;
- (void)executeRDPActions:(NSArray<NSNumber *> *)actions completion:(void (^ _Nullable)(BOOL success, NSString * _Nullable error))completion;

@end

NS_ASSUME_NONNULL_END
