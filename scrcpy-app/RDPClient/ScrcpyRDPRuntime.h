//
//  ScrcpyRDPRuntime.h
//  RDPClient
//
//  FreeRDP 3.x runtime, SDL3 Metal rendering, CLIPRDR UTF-16LE clipboard,
//  DISP dynamic resolution, RDPGFX H.264 pipeline, and RDPSND audio bridge.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <SDL3/SDL.h>

NS_ASSUME_NONNULL_BEGIN

@class ScrcpyRDPClient;

// Runtime stream/viewport helpers (mirrored with VNCRuntime for HUD & gestures)
void RDPRuntimeGetStreamStats(uint64_t * _Nullable framesOut, uint64_t * _Nullable bytesOut);
int RDPRuntimeGetNetworkQualityTier(void);
void RDPRuntimeSetKeyboardCoveredRatio(float coveredRatio);
float RDPRuntimeGetCurrentZoomScale(void);
float RDPRuntimeGetMaxZoomScale(void);
void RDPRuntimeResetStatsAndState(void);

// SDL3 rendering & viewport helpers for ScrcpyRDPClient
void RDPRuntimeForceRender(ScrcpyRDPClient *rdpClient);
void RDPRuntimeRevealWindowIfNeeded(void *sessionHandle);
void RDPRuntimeApplyZoomAndRender(ScrcpyRDPClient *rdpClient,
                                  CGFloat newScale,
                                  CGFloat normCenterX,
                                  CGFloat normCenterY,
                                  BOOL isFinal);
void RDPRuntimeSetMouseMoved(void);
BOOL RDPRuntimeMapScreenPointToRemote(ScrcpyRDPClient *rdpClient,
                                      CGPoint screenLocation,
                                      CGSize viewSize,
                                      int *remoteXOut,
                                      int *remoteYOut);

// FreeRDP 3.x lifecycle entrypoints (opaque handle to avoid leaking FreeRDP headers to callers)
void * _Nullable RDPRuntimeCreateSession(ScrcpyRDPClient *rdpClient,
                                         NSString *host,
                                         int port,
                                         NSString *originalHost,
                                         NSString *username,
                                         NSString *password,
                                         NSString *domain,
                                         int desktopWidth,
                                         int desktopHeight,
                                         int scaleFactor,
                                         BOOL enableAudio,
                                         BOOL enableH264,
                                         BOOL enableClipboardSync,
                                         BOOL verifyCertificate,
                                         BOOL useTailscale);

BOOL RDPRuntimeConnect(void *sessionHandle, NSString * _Nullable * _Nullable errorOut);
int RDPRuntimePollOnce(void *sessionHandle, uint32_t timeoutMs);
void RDPRuntimeRequestStop(void *sessionHandle);
void RDPRuntimeDisconnectAndDestroy(void *sessionHandle);

// Input injection (thread-safe via internal FreeRDP input lock)
BOOL RDPRuntimeSendMouseEvent(void *sessionHandle, uint16_t flags, uint16_t x, uint16_t y);
BOOL RDPRuntimeSendExtendedMouseEvent(void *sessionHandle, uint16_t flags, uint16_t x, uint16_t y);
BOOL RDPRuntimeSendKeyboardScancode(void *sessionHandle, BOOL isPressed, uint32_t rdpScancode);
BOOL RDPRuntimeSendUnicodeCodeUnit(void *sessionHandle, BOOL isPressed, uint16_t utf16Unit);

// Virtual channel operations
BOOL RDPRuntimeSendClipboardText(void *sessionHandle, NSString *text);
BOOL RDPRuntimeRequestDynamicResize(void *sessionHandle, int width, int height, int scaleFactor);
BOOL RDPRuntimeIsClipboardReady(void *sessionHandle);
BOOL RDPRuntimeIsDisplayControlReady(void *sessionHandle);
void RDPRuntimeGetDesktopSize(void *sessionHandle, int *widthOut, int *heightOut);
NSString * _Nullable RDPRuntimeLocalizedLastError(void *sessionHandle);

NS_ASSUME_NONNULL_END
