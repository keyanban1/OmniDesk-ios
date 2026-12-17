//
//  ScrcpyRDPRuntime.m
//  RDPClient
//
//  Objective-C runtime coordinator bridging ScrcpyFreeRDPBridge (pure C)
//  with SDL3 Metal rendering, UIPasteboard bidirectional UTF-16LE clipboard,
//  AVAudioSession, and ScrcpyRDPClient viewport/gesture state.
//
//  NOTE: This file intentionally does NOT include <freerdp/...> or <winpr/...>
//  headers to keep Apple's 1-byte Objective-C `BOOL` completely isolated from
//  WinPR's 4-byte C `int BOOL`.
//

#import "ScrcpyRDPRuntime.h"
#import "ScrcpyFreeRDPBridge.h"
#import "ScrcpyRDPClient.h"
#import "ScrcpyCommon.h"
#import "ScrcpyConstants.h"
#import "ScrcpyClientWrapper.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>

// Shared user preference getters from VNC runtime / UserDefaults
extern float VNCRuntimeGetMouseSensitivity(void);
extern float VNCRuntimeGetScrollSpeed(void);

// ============================================================================
// Global Atomic Stats & Viewport State (for HUD & Gesture Bridge)
// ============================================================================

static _Atomic uint64_t g_rdpPresentedFrames = 0;
static _Atomic uint64_t g_rdpLastTcpRxBytes = 0;
static os_unfair_lock g_rdpActiveBridgeLock = OS_UNFAIR_LOCK_INIT;
static ScrcpyFreeRDPBridge *g_rdpActiveBridge = NULL;
static __weak ScrcpyRDPClient *g_rdpActiveClient = nil;
static _Atomic int g_rdpKeyboardCoveredRatioX10000 = 0;
static _Atomic int g_rdpCurrentZoomScaleX1000 = 1000;
static _Atomic int g_rdpMaxZoomScaleX1000 = 6000;
static _Atomic int g_rdpMouseMovedFlag = 0;

// High-contrast 128x128 CoreGraphics arrow cursor constants (matches VNC)
static const int kRDPCursorTextureSize = 128;
static const float kRDPCursorRenderSize = 30.0f;
static const float kRDPCursorHotspotX = 16.0f;
static const float kRDPCursorHotspotY = 12.0f;

// ============================================================================
// ARC-Safe Objective-C Companion Object (owned by ScrcpyRDPSession via CFBridgingRetain)
// ============================================================================

@interface ScrcpyRDPState : NSObject
@property (nonatomic, weak, nullable) ScrcpyRDPClient *rdpClient;
@property (nonatomic, strong, nullable) dispatch_queue_t renderQueue;
@property (nonatomic, assign) void * _Nullable sessionPtr;
@property (nonatomic, copy, nullable) NSString *lastLocalSentClipboard;
@property (nonatomic, assign) CFAbsoluteTime lastLocalSentTime;
@property (nonatomic, copy, nullable) NSString *lastRemoteReceivedClipboard;
@property (nonatomic, assign) CFAbsoluteTime lastRemoteReceivedTime;
@end

@implementation ScrcpyRDPState
@end

// ============================================================================
// Runtime Session Container (Owns Pure-C FreeRDP Bridge + SDL3 Render State)
// ============================================================================

typedef struct scrcpy_rdp_session {
    ScrcpyFreeRDPBridge *bridge;

    // Retained ScrcpyRDPState* via CFBridgingRetain / CFBridgingRelease
    void *objcState;

    // Thread synchronization
    os_unfair_lock dirtyLock;
    os_unfair_lock clipLock;
    os_unfair_lock cursorLock;

    // Remote Windows cursor bitmap (BGRA32, guarded by cursorLock)
    uint8_t *remoteCursorPixels;
    int remoteCursorWidth;
    int remoteCursorHeight;
    int remoteCursorHotX;
    int remoteCursorHotY;
    int remoteCursorMode; // 0 = custom texture, 1 = default arrow, 2 = hidden
    int remoteCursorDirty;

    // Dirty rectangle accumulator (coalesced per frame)
    int hasDirtyRect;
    int dirtyMinX;
    int dirtyMinY;
    int dirtyMaxX;
    int dirtyMaxY;
    int deferredPresentScheduled;
    CFAbsoluteTime lastPresentTime;

    // SDL3 rendering resources (owned on renderQueue / main thread)
    SDL_Window *sdlWindow;
    SDL_Renderer *sdlRenderer;
    SDL_Texture *sdlTexture;
    SDL_Texture *cursorTexture;
    SDL_Texture *remoteCursorTexture;
    int remoteCursorTexW;
    int remoteCursorTexH;
    int remoteCursorRenderHotX;
    int remoteCursorRenderHotY;
    int remoteCursorRenderMode;
    int textureWidth;
    int textureHeight;

    _Atomic int stopping;
    _Atomic int firstFrameLogged;
    _Atomic int hasRealFrame;
    _Atomic int windowPresented;
    char setupError[256];
} ScrcpyRDPSession;

static inline ScrcpyRDPState *RDPGetState(ScrcpyRDPSession *sess) {
    if (!sess || !sess->objcState) return nil;
    return (__bridge ScrcpyRDPState *)sess->objcState;
}

// ============================================================================
// Public C Bridge Helpers
// ============================================================================

void RDPRuntimeGetStreamStats(uint64_t *framesOut, uint64_t *bytesOut) {
    if (framesOut) {
        *framesOut = atomic_load_explicit(&g_rdpPresentedFrames, memory_order_relaxed);
    }
    if (bytesOut) {
        uint64_t rx = 0;
        int ok = 0;
        os_unfair_lock_lock(&g_rdpActiveBridgeLock);
        if (g_rdpActiveBridge) {
            ok = ScrcpyFreeRDPBridgeGetTCPStats(g_rdpActiveBridge, &rx, NULL, NULL);
        }
        os_unfair_lock_unlock(&g_rdpActiveBridgeLock);

        if (ok) {
            uint64_t prev = atomic_load_explicit(&g_rdpLastTcpRxBytes, memory_order_relaxed);
            if (rx < prev) {
                rx = prev;
            } else {
                atomic_store_explicit(&g_rdpLastTcpRxBytes, rx, memory_order_relaxed);
            }
            *bytesOut = rx;
        } else {
            *bytesOut = atomic_load_explicit(&g_rdpLastTcpRxBytes, memory_order_relaxed);
        }
    }
}

int RDPRuntimeGetNetworkQualityTier(void) {
    uint32_t rttMs = 0;
    int isLoopback = 0;
    int ok = 0;
    os_unfair_lock_lock(&g_rdpActiveBridgeLock);
    if (g_rdpActiveBridge) {
        ok = ScrcpyFreeRDPBridgeGetTCPStats(g_rdpActiveBridge, NULL, &rttMs, &isLoopback);
    }
    os_unfair_lock_unlock(&g_rdpActiveBridgeLock);

    if (ok && !isLoopback && rttMs > 0) {
        if (rttMs >= 150) {
            return 2;
        }
        if (rttMs >= 60) {
            return 1;
        }
    }
    return 0;
}

void RDPRuntimeSetKeyboardCoveredRatio(float coveredRatio) {
    float clamped = fmaxf(0.0f, fminf(0.78f, coveredRatio));
    int newRaw = (int)lroundf(clamped * 10000.0f);
    int oldRaw = atomic_exchange_explicit(&g_rdpKeyboardCoveredRatioX10000, newRaw, memory_order_relaxed);
    if (newRaw == oldRaw && newRaw == 0) {
        return;
    }

    ScrcpyRDPClient *activeClient = nil;
    os_unfair_lock_lock(&g_rdpActiveBridgeLock);
    activeClient = g_rdpActiveClient;
    os_unfair_lock_unlock(&g_rdpActiveBridgeLock);

    if (activeClient) {
        RDPRuntimeForceRender(activeClient);
    }
}

float RDPRuntimeGetCurrentZoomScale(void) {
    return (float)atomic_load_explicit(&g_rdpCurrentZoomScaleX1000, memory_order_relaxed) / 1000.0f;
}

float RDPRuntimeGetMaxZoomScale(void) {
    return (float)atomic_load_explicit(&g_rdpMaxZoomScaleX1000, memory_order_relaxed) / 1000.0f;
}

void RDPRuntimeSetMouseMoved(void) {
    atomic_store_explicit(&g_rdpMouseMovedFlag, 1, memory_order_relaxed);
}

void RDPRuntimeResetStatsAndState(void) {
    atomic_store_explicit(&g_rdpPresentedFrames, 0, memory_order_relaxed);
    atomic_store_explicit(&g_rdpLastTcpRxBytes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_rdpKeyboardCoveredRatioX10000, 0, memory_order_relaxed);
    atomic_store_explicit(&g_rdpCurrentZoomScaleX1000, 1000, memory_order_relaxed);
    atomic_store_explicit(&g_rdpMaxZoomScaleX1000, 6000, memory_order_relaxed);
    atomic_store_explicit(&g_rdpMouseMovedFlag, 0, memory_order_relaxed);
}

// ============================================================================
// High-Contrast CoreGraphics Cursor Texture
// ============================================================================

static SDL_Texture *RDPCreateCursorTexture(SDL_Renderer *renderer) {
    if (!renderer) return NULL;
    const int size = kRDPCursorTextureSize;
    uint8_t *cgData = calloc((size_t)size * (size_t)size * 4, 1);
    if (!cgData) return NULL;

    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bi = (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextRef ctx = CGBitmapContextCreate(cgData, size, size, 8, size * 4, cs, bi);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        free(cgData);
        return NULL;
    }

    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);
    CGContextTranslateCTM(ctx, 0.0, (CGFloat)size);
    CGContextScaleCTM(ctx, 1.0, -1.0);

    CGMutablePathRef arrowPath = CGPathCreateMutable();
    CGPathMoveToPoint(arrowPath, NULL, 16.0, 12.0);
    CGPathAddLineToPoint(arrowPath, NULL, 16.0, 98.0);
    CGPathAddLineToPoint(arrowPath, NULL, 37.0, 78.0);
    CGPathAddLineToPoint(arrowPath, NULL, 52.0, 112.0);
    CGPathAddLineToPoint(arrowPath, NULL, 66.0, 106.0);
    CGPathAddLineToPoint(arrowPath, NULL, 51.0, 72.0);
    CGPathAddLineToPoint(arrowPath, NULL, 82.0, 72.0);
    CGPathCloseSubpath(arrowPath);

    // Subtle dark outer shadow for light backgrounds
    CGContextSaveGState(ctx);
    CGFloat shadowRGBA[4] = {0.0, 0.0, 0.0, 0.68};
    CGColorSpaceRef shadowCS = CGColorSpaceCreateDeviceRGB();
    CGColorRef shadowColor = CGColorCreate(shadowCS, shadowRGBA);
    CGColorSpaceRelease(shadowCS);
    CGContextSetShadowWithColor(ctx, CGSizeMake(1.5, -2.5), 5.5, shadowColor);
    CGColorRelease(shadowColor);
    CGContextAddPath(ctx, arrowPath);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextSetLineWidth(ctx, 12.0);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextStrokePath(ctx);
    CGContextRestoreGState(ctx);

    // Crisp white outline for dark backgrounds
    CGContextAddPath(ctx, arrowPath);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextSetLineWidth(ctx, 11.0);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextStrokePath(ctx);

    // Deep black arrow fill
    CGContextAddPath(ctx, arrowPath);
    CGContextSetRGBFillColor(ctx, 0.04, 0.05, 0.07, 1.0);
    CGContextFillPath(ctx);

    CGPathRelease(arrowPath);
    CGContextRelease(ctx);

    SDL_Surface *surface = SDL_CreateSurface(size, size, SDL_PIXELFORMAT_ARGB8888);
    if (!surface) {
        free(cgData);
        return NULL;
    }

    uint32_t *dstPixels = (uint32_t *)surface->pixels;
    int dstPitchPixels = surface->pitch / 4;
    for (int y = 0; y < size; y++) {
        uint8_t *srcRow = cgData + y * size * 4;
        uint32_t *dstRow = dstPixels + y * dstPitchPixels;
        for (int x = 0; x < size; x++) {
            uint8_t r = srcRow[x * 4 + 0];
            uint8_t g = srcRow[x * 4 + 1];
            uint8_t b = srcRow[x * 4 + 2];
            uint8_t a = srcRow[x * 4 + 3];
            if (a > 0 && a < 255) {
                r = (uint8_t)MIN(255, ((int)r * 255) / a);
                g = (uint8_t)MIN(255, ((int)g * 255) / a);
                b = (uint8_t)MIN(255, ((int)b * 255) / a);
            }
            dstRow[x] = ((uint32_t)a << 24) | ((uint32_t)r << 16) | ((uint32_t)g << 8) | (uint32_t)b;
        }
    }
    free(cgData);

    SDL_Texture *tex = SDL_CreateTextureFromSurface(renderer, surface);
    SDL_DestroySurface(surface);
    if (tex) {
        SDL_SetTextureBlendMode(tex, SDL_BLENDMODE_BLEND);
        SDL_SetTextureScaleMode(tex, SDL_SCALEMODE_LINEAR);
    }
    return tex;
}

// ============================================================================
// Viewport Math & Coordinate Mapping (Shared by Render + Direct Touch)
// ============================================================================

typedef struct {
    SDL_FRect srcRect;
    SDL_FRect dstRect;
    float effectiveZoom;
    float baseScale;
    int renderWidth;
    int renderHeight;
} RDPViewportGeometry;

static RDPViewportGeometry RDPComputeViewportGeometry(ScrcpyRDPClient *rdpClient,
                                                      int renderW,
                                                      int renderH,
                                                      int texW,
                                                      int texH) {
    RDPViewportGeometry geo = {0};
    geo.renderWidth = renderW;
    geo.renderHeight = renderH;
    if (renderW <= 0 || renderH <= 0 || texW <= 0 || texH <= 0) {
        return geo;
    }

    float scaleX = (float)renderW / (float)texW;
    float scaleY = (float)renderH / (float)texH;
    float fitScale = fminf(scaleX, scaleY);
    float fillScale = fmaxf(scaleX, scaleY);
    float fillZoom = (fitScale > 0.0001f) ? (fillScale / fitScale) : 1.0f;

    // Honor desktop display mode setting (0 = Fit, 1 = Fill)
    NSInteger displayMode = [[NSUserDefaults standardUserDefaults] integerForKey:@"settings.vnc.display_mode"];
    if (!rdpClient.hasAppliedInitialDisplayMode) {
        rdpClient.hasAppliedInitialDisplayMode = YES;
        if (displayMode == 1 && fillZoom > 1.01f) {
            rdpClient.currentZoomScale = fillZoom;
        } else {
            rdpClient.currentZoomScale = 1.0;
        }
    }

    float maxZoom = fmaxf(6.0f, fillZoom * 3.0f);
    atomic_store_explicit(&g_rdpMaxZoomScaleX1000, (int)lroundf(maxZoom * 1000.0f), memory_order_relaxed);

    float zoom = (float)rdpClient.currentZoomScale;
    if (zoom < 1.0f) zoom = 1.0f;
    if (zoom > maxZoom) zoom = maxZoom;
    rdpClient.currentZoomScale = zoom;
    atomic_store_explicit(&g_rdpCurrentZoomScaleX1000, (int)lroundf(zoom * 1000.0f), memory_order_relaxed);

    float totalScale = fitScale * zoom;
    geo.effectiveZoom = zoom;
    geo.baseScale = fitScale;

    float fullScaledW = (float)texW * totalScale;
    float fullScaledH = (float)texH * totalScale;

    float visibleTexW = fminf((float)texW, (float)renderW / totalScale);
    float visibleTexH = fminf((float)texH, (float)renderH / totalScale);

    float maxOriginX = fmaxf(0.0f, (float)texW - visibleTexW);
    float maxOriginY = fmaxf(0.0f, (float)texH - visibleTexH);

    float originX = rdpClient.hasSmoothOrigin ? (float)rdpClient.smoothOriginX : (maxOriginX * 0.5f);
    float originY = rdpClient.hasSmoothOrigin ? (float)rdpClient.smoothOriginY : (maxOriginY * 0.5f);

    // Edge-follow cursor when zoomed in and mouse is moving
    if (zoom > 1.01f &&
        atomic_exchange_explicit(&g_rdpMouseMovedFlag, 0, memory_order_relaxed) != 0) {
        float marginX = visibleTexW * 0.14f;
        float marginY = visibleTexH * 0.14f;
        float mx = (float)rdpClient.currentMouseX;
        float my = (float)rdpClient.currentMouseY;
        if (mx < originX + marginX) originX = mx - marginX;
        if (mx > originX + visibleTexW - marginX) originX = mx - (visibleTexW - marginX);
        if (my < originY + marginY) originY = my - marginY;
        if (my > originY + visibleTexH - marginY) originY = my - (visibleTexH - marginY);
    }

    // Keyboard avoidance lift (keeps cursor & active input box clearly above software keyboard + toolbar)
    float kbCovered = (float)atomic_load_explicit(&g_rdpKeyboardCoveredRatioX10000, memory_order_relaxed) / 10000.0f;
    float topSafe = (renderH > renderW) ? fminf(56.0f, (float)renderH * 0.065f) : 12.0f;
    float visibleBottom = fmaxf(topSafe + 80.0f, (float)renderH * (1.0f - kbCovered));
    float usableH = fmaxf(80.0f, visibleBottom - topSafe);

    // Step 1: When zoomed in, first pan texture originY down (within [0, maxOriginY]) to bring cursor into view
    if (kbCovered > 0.02f && zoom > 1.01f) {
        float safeVisibleTexH = visibleTexH * fmaxf(0.18f, 1.0f - kbCovered);
        float my = (float)rdpClient.currentMouseY;
        if (my > originY + safeVisibleTexH * 0.80f) {
            originY = my - safeVisibleTexH * 0.76f;
        }
    }

    originX = fmaxf(0.0f, fminf(maxOriginX, originX));
    originY = fmaxf(0.0f, fminf(maxOriginY, originY));
    rdpClient.smoothOriginX = originX;
    rdpClient.smoothOriginY = originY;
    rdpClient.hasSmoothOrigin = YES;
    rdpClient.viewOffsetX = (int)lroundf(originX);
    rdpClient.viewOffsetY = (int)lroundf(originY);

    geo.srcRect = (SDL_FRect){ originX, originY, visibleTexW, visibleTexH };

    float dstW = fminf((float)renderW, fullScaledW);
    float dstH = fminf((float)renderH, fullScaledH);
    float dstX = ((float)renderW - dstW) * 0.5f;
    float dstY = ((float)renderH - dstH) * 0.5f;

    // Step 2: Whenever keyboard is visible (both unzoomed AND zoomed-near-bottom), lift dstY smoothly
    // so the remote cursor / input box sits comfortably above the keyboard toolbar (clamped only so
    // the desktop bottom edge never rises above the top of the keyboard toolbar).
    if (kbCovered > 0.02f && dstH > 1.0f && visibleTexH > 1.0f) {
        float cursorNormInSrcY = ((float)rdpClient.currentMouseY - originY) / visibleTexH;
        cursorNormInSrcY = fmaxf(0.0f, fminf(1.0f, cursorNormInSrcY));
        float cursorScreenY = dstY + cursorNormInSrcY * dstH;
        float comfortMargin = fminf(38.0f, usableH * 0.24f);
        float targetBottom = fmaxf(topSafe + 24.0f, visibleBottom - comfortMargin);
        if (cursorScreenY > targetBottom) {
            float shift = cursorScreenY - targetBottom;
            float minDstY = visibleBottom - dstH;
            dstY = fmaxf(minDstY, dstY - shift);
        }
    }

    geo.dstRect = (SDL_FRect){ dstX, dstY, dstW, dstH };
    rdpClient.renderWidth = renderW;
    rdpClient.renderHeight = renderH;
    rdpClient.remoteDesktopWidth = texW;
    rdpClient.remoteDesktopHeight = texH;
    return geo;
}

BOOL RDPRuntimeMapScreenPointToRemote(ScrcpyRDPClient *rdpClient,
                                      CGPoint screenLocation,
                                      CGSize viewSize,
                                      int *remoteXOut,
                                      int *remoteYOut) {
    if (!rdpClient || viewSize.width <= 0 || viewSize.height <= 0) {
        return NO;
    }
    int texW = rdpClient.remoteDesktopWidth;
    int texH = rdpClient.remoteDesktopHeight;
    if (texW <= 0 || texH <= 0) {
        return NO;
    }

    int renderW = (rdpClient.renderWidth > 0) ? rdpClient.renderWidth : (int)lround(viewSize.width);
    int renderH = (rdpClient.renderHeight > 0) ? rdpClient.renderHeight : (int)lround(viewSize.height);
    RDPViewportGeometry geo = RDPComputeViewportGeometry(rdpClient, renderW, renderH, texW, texH);
    if (geo.dstRect.w <= 0.5f || geo.dstRect.h <= 0.5f) {
        return NO;
    }

    float ptX = (float)(screenLocation.x * ((CGFloat)renderW / viewSize.width));
    float ptY = (float)(screenLocation.y * ((CGFloat)renderH / viewSize.height));

    float normX = (ptX - geo.dstRect.x) / geo.dstRect.w;
    float normY = (ptY - geo.dstRect.y) / geo.dstRect.h;
    normX = fmaxf(0.0f, fminf(1.0f, normX));
    normY = fmaxf(0.0f, fminf(1.0f, normY));

    int rx = (int)lroundf(geo.srcRect.x + normX * geo.srcRect.w);
    int ry = (int)lroundf(geo.srcRect.y + normY * geo.srcRect.h);
    rx = MAX(0, MIN(texW - 1, rx));
    ry = MAX(0, MIN(texH - 1, ry));

    if (remoteXOut) *remoteXOut = rx;
    if (remoteYOut) *remoteYOut = ry;
    return YES;
}

// ============================================================================
// SDL3 Present Pipeline (Dirty-Rect Coalesced, GDI-Lock Protected)
// ============================================================================

typedef struct {
    ScrcpyRDPSession *sess;
    __unsafe_unretained ScrcpyRDPClient *rdpClient;
    int minX;
    int minY;
    int maxX;
    int maxY;
} RDPTextureUploadCtx;

static void RDPFramebufferUploadVisitor(void *visitorCtx,
                                        const uint8_t *pixels,
                                        int width,
                                        int height,
                                        int stride) {
    RDPTextureUploadCtx *u = (RDPTextureUploadCtx *)visitorCtx;
    if (!u || !u->sess || !u->sess->sdlRenderer || !pixels || width <= 0 || height <= 0) return;

    ScrcpyRDPSession *sess = u->sess;
    ScrcpyRDPClient *rdpClient = u->rdpClient;
    BOOL resizedTexture = NO;

    // Auto-recreate SDL texture if RDPGFX (gdi_ResetGraphics) resized GDI framebuffer directly
    if (!sess->sdlTexture || width != sess->textureWidth || height != sess->textureHeight) {
        if (sess->sdlTexture) {
            SDL_DestroyTexture(sess->sdlTexture);
            sess->sdlTexture = NULL;
        }
        sess->sdlTexture = SDL_CreateTexture(sess->sdlRenderer,
                                             SDL_PIXELFORMAT_XRGB8888,
                                             SDL_TEXTUREACCESS_STREAMING,
                                             width,
                                             height);
        if (!sess->sdlTexture) {
            NSLog(@"❌ [ScrcpyRDPRuntime] Auto-resize SDL_CreateTexture(%dx%d) failed: %s",
                  width, height, SDL_GetError());
            return;
        }
        SDL_SetTextureBlendMode(sess->sdlTexture, SDL_BLENDMODE_NONE);
        SDL_SetTextureScaleMode(sess->sdlTexture, SDL_SCALEMODE_LINEAR);

        sess->textureWidth = width;
        sess->textureHeight = height;
        if (rdpClient) {
            rdpClient.remoteDesktopWidth = width;
            rdpClient.remoteDesktopHeight = height;
            rdpClient.imagePixelsSize = CGSizeMake(width, height);
            rdpClient.currentTexture = sess->sdlTexture;
            rdpClient.hasSmoothOrigin = NO;
            rdpClient.hasAppliedInitialDisplayMode = NO;
            rdpClient.currentZoomScale = 1.0;
            rdpClient.currentMouseX = MAX(0, MIN(width - 1, rdpClient.currentMouseX));
            rdpClient.currentMouseY = MAX(0, MIN(height - 1, rdpClient.currentMouseY));
        }
        NSLog(@"🖥️ [ScrcpyRDPRuntime] Synced SDL texture to resized GDI framebuffer %dx%d", width, height);
        resizedTexture = YES;
    }

    int minX = resizedTexture ? 0 : MAX(0, MIN(u->minX, width - 1));
    int minY = resizedTexture ? 0 : MAX(0, MIN(u->minY, height - 1));
    int maxX = resizedTexture ? width : MAX(minX + 1, MIN(u->maxX, width));
    int maxY = resizedTexture ? height : MAX(minY + 1, MIN(u->maxY, height));

    SDL_Rect updateRect = { minX, minY, maxX - minX, maxY - minY };
    const uint8_t *srcPtr = pixels + (size_t)minY * (size_t)stride + (size_t)minX * 4;
    SDL_UpdateTexture(sess->sdlTexture, &updateRect, srcPtr, stride);
}

static void RDPPresentFrameOnRenderQueue(ScrcpyRDPSession *sess, BOOL forceRedraw) {
    if (!sess || atomic_load(&sess->stopping)) return;
    ScrcpyRDPState *state = RDPGetState(sess);
    ScrcpyRDPClient *rdpClient = state.rdpClient;
    if (!rdpClient || !sess->sdlRenderer || !sess->sdlTexture) return;

    int minX = 0, minY = 0, maxX = 0, maxY = 0;
    BOOL hasDirty = NO;

    os_unfair_lock_lock(&sess->dirtyLock);
    if (sess->hasDirtyRect) {
        minX = sess->dirtyMinX;
        minY = sess->dirtyMinY;
        maxX = sess->dirtyMaxX;
        maxY = sess->dirtyMaxY;
        sess->hasDirtyRect = 0;
        hasDirty = YES;
    }
    sess->deferredPresentScheduled = 0;
    os_unfair_lock_unlock(&sess->dirtyLock);

    if (!hasDirty && !forceRedraw) return;

    if (hasDirty && sess->bridge) {
        RDPTextureUploadCtx uploadCtx = {
            .sess = sess,
            .rdpClient = rdpClient,
            .minX = minX,
            .minY = minY,
            .maxX = maxX,
            .maxY = maxY
        };
        ScrcpyFreeRDPBridgeWithFramebuffer(sess->bridge, RDPFramebufferUploadVisitor, &uploadCtx);
    }

    int outW = 0, outH = 0;
    SDL_GetCurrentRenderOutputSize(sess->sdlRenderer, &outW, &outH);
    float scaleX = 1.0f, scaleY = 1.0f;
    SDL_GetRenderScale(sess->sdlRenderer, &scaleX, &scaleY);
    int renderW = (scaleX > 0.01f) ? (int)lroundf((float)outW / scaleX) : outW;
    int renderH = (scaleY > 0.01f) ? (int)lroundf((float)outH / scaleY) : outH;
    if (renderW <= 0 || renderH <= 0) return;

    RDPViewportGeometry geo = RDPComputeViewportGeometry(rdpClient, renderW, renderH, sess->textureWidth, sess->textureHeight);
    if (geo.dstRect.w <= 0.5f || geo.dstRect.h <= 0.5f) return;

    SDL_SetRenderDrawColor(sess->sdlRenderer, 10, 12, 16, 255);
    SDL_RenderClear(sess->sdlRenderer);
    SDL_RenderTexture(sess->sdlRenderer, sess->sdlTexture, &geo.srcRect, &geo.dstRect);

    // Sync any pending remote Windows cursor bitmap onto GPU texture (resize arrows, I-beam, hand, etc.)
    uint8_t *pendingCursorPixels = NULL;
    int pendingCursorW = 0, pendingCursorH = 0, pendingHotX = 0, pendingHotY = 0;
    int pendingMode = sess->remoteCursorRenderMode;
    BOOL cursorNeedsUpload = NO;
    os_unfair_lock_lock(&sess->cursorLock);
    if (sess->remoteCursorDirty) {
        sess->remoteCursorDirty = 0;
        pendingMode = sess->remoteCursorMode;
        if (pendingMode == 0 && sess->remoteCursorPixels && sess->remoteCursorWidth > 0 && sess->remoteCursorHeight > 0) {
            size_t sz = (size_t)sess->remoteCursorWidth * (size_t)sess->remoteCursorHeight * 4U;
            pendingCursorPixels = (uint8_t *)malloc(sz);
            if (pendingCursorPixels) {
                memcpy(pendingCursorPixels, sess->remoteCursorPixels, sz);
                pendingCursorW = sess->remoteCursorWidth;
                pendingCursorH = sess->remoteCursorHeight;
                pendingHotX = sess->remoteCursorHotX;
                pendingHotY = sess->remoteCursorHotY;
                cursorNeedsUpload = YES;
            }
        }
        sess->remoteCursorRenderMode = pendingMode;
    }
    os_unfair_lock_unlock(&sess->cursorLock);

    if (cursorNeedsUpload && pendingCursorPixels) {
        if (!sess->remoteCursorTexture || sess->remoteCursorTexW != pendingCursorW || sess->remoteCursorTexH != pendingCursorH) {
            if (sess->remoteCursorTexture) {
                SDL_DestroyTexture(sess->remoteCursorTexture);
                sess->remoteCursorTexture = NULL;
            }
            // FreeRDP PIXEL_FORMAT_BGRA32 memory layout [B,G,R,A] matches SDL_PIXELFORMAT_ARGB8888 on little-endian ARM64
            sess->remoteCursorTexture = SDL_CreateTexture(sess->sdlRenderer,
                                                          SDL_PIXELFORMAT_ARGB8888,
                                                          SDL_TEXTUREACCESS_STREAMING,
                                                          pendingCursorW,
                                                          pendingCursorH);
            if (sess->remoteCursorTexture) {
                SDL_SetTextureBlendMode(sess->remoteCursorTexture, SDL_BLENDMODE_BLEND);
                SDL_SetTextureScaleMode(sess->remoteCursorTexture, SDL_SCALEMODE_LINEAR);
                sess->remoteCursorTexW = pendingCursorW;
                sess->remoteCursorTexH = pendingCursorH;
            }
        }
        if (sess->remoteCursorTexture) {
            SDL_UpdateTexture(sess->remoteCursorTexture, NULL, pendingCursorPixels, pendingCursorW * 4);
            sess->remoteCursorRenderHotX = pendingHotX;
            sess->remoteCursorRenderHotY = pendingHotY;
        }
        free(pendingCursorPixels);
        pendingCursorPixels = NULL;
    } else if (pendingCursorPixels) {
        free(pendingCursorPixels);
    }

    // Draw remote Windows cursor (resize arrows, I-beam, hand) or fallback crisp default arrow
    if (sess->remoteCursorRenderMode != 2 && geo.srcRect.w > 0.5f && geo.srcRect.h > 0.5f) {
        float relX = ((float)rdpClient.currentMouseX - geo.srcRect.x) / geo.srcRect.w;
        float relY = ((float)rdpClient.currentMouseY - geo.srcRect.y) / geo.srcRect.h;
        if (relX >= -0.05f && relX <= 1.05f && relY >= -0.05f && relY <= 1.05f) {
            float screenX = geo.dstRect.x + relX * geo.dstRect.w;
            float screenY = geo.dstRect.y + relY * geo.dstRect.h;
            if (sess->remoteCursorRenderMode == 0 && sess->remoteCursorTexture && sess->remoteCursorTexW > 0 && sess->remoteCursorTexH > 0) {
                float desktopToScreen = geo.dstRect.w / geo.srcRect.w;
                float cursorScale = fmaxf(0.85f, fminf(1.45f, desktopToScreen * 2.4f));
                float drawW = (float)sess->remoteCursorTexW * cursorScale;
                float drawH = (float)sess->remoteCursorTexH * cursorScale;
                SDL_FRect cursorDst = {
                    screenX - (float)sess->remoteCursorRenderHotX * cursorScale,
                    screenY - (float)sess->remoteCursorRenderHotY * cursorScale,
                    drawW,
                    drawH
                };
                SDL_RenderTexture(sess->sdlRenderer, sess->remoteCursorTexture, NULL, &cursorDst);
            } else {
                if (!sess->cursorTexture) {
                    sess->cursorTexture = RDPCreateCursorTexture(sess->sdlRenderer);
                }
                if (sess->cursorTexture) {
                    float hotScale = kRDPCursorRenderSize / (float)kRDPCursorTextureSize;
                    SDL_FRect cursorDst = {
                        screenX - kRDPCursorHotspotX * hotScale,
                        screenY - kRDPCursorHotspotY * hotScale,
                        kRDPCursorRenderSize,
                        kRDPCursorRenderSize
                    };
                    SDL_RenderTexture(sess->sdlRenderer, sess->cursorTexture, NULL, &cursorDst);
                }
            }
        }
    }

    SDL_RenderPresent(sess->sdlRenderer);
    sess->lastPresentTime = CFAbsoluteTimeGetCurrent();
    uint64_t presented = atomic_fetch_add_explicit(&g_rdpPresentedFrames, 1, memory_order_relaxed) + 1;
    if (atomic_load(&sess->hasRealFrame) && atomic_exchange(&sess->windowPresented, 1) == 0) {
        if (rdpClient.sdlDelegate.window) {
            rdpClient.sdlDelegate.window.windowScene = rdpClient.currentScene;
            rdpClient.sdlDelegate.window.hidden = NO;
            [rdpClient.sdlDelegate.window makeKeyWindow];
        }
        rdpClient.scrcpyStatus = ScrcpyStatusSDLWindowAppeared;
        ScrcpyUpdateStatus(ScrcpyStatusSDLWindowAppeared, "First RDP frame rendered");
    }
    if (atomic_exchange(&sess->firstFrameLogged, 1) == 0) {
        NSLog(@"🖼️ [ScrcpyRDPRuntime] First RDP frame presented (%dx%d, frames=%llu)",
              sess->textureWidth, sess->textureHeight, (unsigned long long)presented);
    }
}

void RDPRuntimeRevealWindowIfNeeded(void *sessionHandle) {
    if (!sessionHandle) return;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (atomic_load(&sess->stopping)) return;
    ScrcpyRDPState *state = RDPGetState(sess);
    if (!state) return;

    dispatch_block_t revealBlock = ^{
        ScrcpyRDPSession *s = (ScrcpyRDPSession *)state.sessionPtr;
        ScrcpyRDPClient *rdpClient = state.rdpClient;
        if (!s || !rdpClient || atomic_load(&s->stopping)) return;
        if (atomic_exchange(&s->windowPresented, 1) == 0) {
            if (rdpClient.sdlDelegate.window) {
                rdpClient.sdlDelegate.window.windowScene = rdpClient.currentScene;
                rdpClient.sdlDelegate.window.hidden = NO;
                [rdpClient.sdlDelegate.window makeKeyWindow];
            }
            rdpClient.scrcpyStatus = ScrcpyStatusSDLWindowAppeared;
            ScrcpyUpdateStatus(ScrcpyStatusSDLWindowAppeared, "SDL window revealed for RDP");
            RDPPresentFrameOnRenderQueue(s, YES);
        }
    };
    if ([NSThread isMainThread]) {
        revealBlock();
    } else {
        dispatch_async(dispatch_get_main_queue(), revealBlock);
    }
}

static void RDPSchedulePresent(ScrcpyRDPSession *sess, BOOL forceRedraw) {
    if (!sess || atomic_load(&sess->stopping)) return;
    ScrcpyRDPState *state = RDPGetState(sess);
    dispatch_queue_t q = state.renderQueue;
    if (!state || !q) return;

    BOOL shouldSchedule = NO;
    os_unfair_lock_lock(&sess->dirtyLock);
    if (!sess->deferredPresentScheduled) {
        sess->deferredPresentScheduled = 1;
        shouldSchedule = YES;
    }
    os_unfair_lock_unlock(&sess->dirtyLock);

    if (!shouldSchedule) return;

    // Throttle desktop updates to ~30fps (0.033s) and cursor/zoom redraws to ~45fps (0.022s)
    // to significantly reduce CPU BGRA upload and Metal GPU thermal load.
    CFAbsoluteTime minInterval = forceRedraw ? (1.0 / 45.0) : (1.0 / 30.0);
    CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - sess->lastPresentTime;
    int64_t delayNs = (elapsed < (minInterval - 0.001)) ? (int64_t)((minInterval - elapsed) * NSEC_PER_SEC) : 0;

    // Capture ARC-managed `state` (never raw `sess`) so delayed blocks never use-after-free on disconnect
    if (delayNs > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayNs), q, ^{
            ScrcpyRDPSession *s = (ScrcpyRDPSession *)state.sessionPtr;
            if (!s || atomic_load(&s->stopping)) return;
            RDPPresentFrameOnRenderQueue(s, forceRedraw);
        });
    } else {
        dispatch_async(q, ^{
            ScrcpyRDPSession *s = (ScrcpyRDPSession *)state.sessionPtr;
            if (!s || atomic_load(&s->stopping)) return;
            RDPPresentFrameOnRenderQueue(s, forceRedraw);
        });
    }
}

void RDPRuntimeForceRender(ScrcpyRDPClient *rdpClient) {
    if (!rdpClient || !rdpClient.rdpSessionHandle) return;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)rdpClient.rdpSessionHandle;
    RDPSchedulePresent(sess, YES);
}

void RDPRuntimeApplyZoomAndRender(ScrcpyRDPClient *rdpClient,
                                  CGFloat newScale,
                                  CGFloat normCenterX,
                                  CGFloat normCenterY,
                                  BOOL isFinal) {
    if (!rdpClient || !rdpClient.rdpSessionHandle) return;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)rdpClient.rdpSessionHandle;
    if (atomic_load(&sess->stopping)) return;
    ScrcpyRDPState *state = RDPGetState(sess);
    dispatch_queue_t q = state.renderQueue;
    if (!q) return;

    dispatch_async(q, ^{
        ScrcpyRDPSession *s = (ScrcpyRDPSession *)state.sessionPtr;
        if (!s || atomic_load(&s->stopping) || s->textureWidth <= 0 || s->textureHeight <= 0) return;

        int renderW = (rdpClient.renderWidth > 0) ? rdpClient.renderWidth : s->textureWidth;
        int renderH = (rdpClient.renderHeight > 0) ? rdpClient.renderHeight : s->textureHeight;
        RDPViewportGeometry oldGeo = RDPComputeViewportGeometry(rdpClient, renderW, renderH, s->textureWidth, s->textureHeight);

        float clampedCX = fmaxf(0.0f, fminf(1.0f, (float)normCenterX));
        float clampedCY = fmaxf(0.0f, fminf(1.0f, (float)normCenterY));
        float anchorTexX = oldGeo.srcRect.x + clampedCX * oldGeo.srcRect.w;
        float anchorTexY = oldGeo.srcRect.y + clampedCY * oldGeo.srcRect.h;

        float maxZoom = RDPRuntimeGetMaxZoomScale();
        float clampedScale = fmaxf(1.0f, fminf(maxZoom, (float)newScale));
        rdpClient.currentZoomScale = clampedScale;

        float newTotalScale = oldGeo.baseScale * clampedScale;
        float newVisW = fminf((float)s->textureWidth, (float)renderW / newTotalScale);
        float newVisH = fminf((float)s->textureHeight, (float)renderH / newTotalScale);
        rdpClient.smoothOriginX = anchorTexX - clampedCX * newVisW;
        rdpClient.smoothOriginY = anchorTexY - clampedCY * newVisH;
        rdpClient.hasSmoothOrigin = YES;

        if (isFinal) {
            int centerX = (int)lroundf(rdpClient.smoothOriginX + newVisW * 0.5f);
            int centerY = (int)lroundf(rdpClient.smoothOriginY + newVisH * 0.5f);
            centerX = MAX(0, MIN(s->textureWidth - 1, centerX));
            centerY = MAX(0, MIN(s->textureHeight - 1, centerY));
            [rdpClient syncPointerFromZoomToX:centerX y:centerY forceSend:YES];
        }

        RDPPresentFrameOnRenderQueue(s, YES);
    });
}

// ============================================================================
// SDL3 Surface / Window Initialization & Resize
// ============================================================================

static BOOL RDPSetupOrResizeSDL(ScrcpyRDPSession *sess, int width, int height) {
    if (!sess || width <= 0 || height <= 0 || atomic_load(&sess->stopping)) return NO;
    ScrcpyRDPState *state = RDPGetState(sess);
    ScrcpyRDPClient *rdpClient = state.rdpClient;
    if (!rdpClient) return NO;

    __block BOOL ok = NO;
    dispatch_block_t setupBlock = ^{
        if (atomic_load(&sess->stopping)) return;

        if (!sess->sdlWindow || !sess->sdlRenderer) {
            if (!SDL_WasInit(SDL_INIT_VIDEO)) {
                if (!SDL_Init(SDL_INIT_VIDEO)) {
                    snprintf(sess->setupError, sizeof(sess->setupError), "SDL_Init failed: %s", SDL_GetError());
                    NSLog(@"❌ [ScrcpyRDPRuntime] %s", sess->setupError);
                    return;
                }
            }

            int screenW = (int)lround(UIScreen.mainScreen.bounds.size.width);
            int screenH = (int)lround(UIScreen.mainScreen.bounds.size.height);
            SDL_DisplayID primary = SDL_GetPrimaryDisplay();
            const SDL_DisplayMode *dm = SDL_GetCurrentDisplayMode(primary);
            if (dm && dm->w > 0 && dm->h > 0) {
                screenW = dm->w;
                screenH = dm->h;
            }
            if (screenW <= 0) screenW = 390;
            if (screenH <= 0) screenH = 844;

            int sdlFlags = SDL_WINDOW_HIGH_PIXEL_DENSITY | SDL_WINDOW_FULLSCREEN;
            sess->sdlWindow = SDL_CreateWindow("Windows RDP", screenW, screenH, sdlFlags);
            if (!sess->sdlWindow) {
                snprintf(sess->setupError, sizeof(sess->setupError), "SDL_CreateWindow(%dx%d) failed: %s", screenW, screenH, SDL_GetError());
                NSLog(@"❌ [ScrcpyRDPRuntime] %s", sess->setupError);
                return;
            }

            rdpClient.scrcpyStatus = ScrcpyStatusSDLWindowCreated;
            ScrcpyUpdateStatus(ScrcpyStatusSDLWindowCreated, "SDL window created for RDP");

            SDL_SetHint(SDL_HINT_RENDER_METAL_PREFER_LOW_POWER_DEVICE, "1");
            sess->sdlRenderer = SDL_CreateRenderer(sess->sdlWindow, NULL);
            if (!sess->sdlRenderer) {
                snprintf(sess->setupError, sizeof(sess->setupError), "SDL_CreateRenderer failed: %s", SDL_GetError());
                NSLog(@"❌ [ScrcpyRDPRuntime] %s", sess->setupError);
                return;
            }
            SDL_SetRenderVSync(sess->sdlRenderer, 1);

            float deviceScale = (float)UIScreen.mainScreen.nativeScale;
            SDL_SetRenderScale(sess->sdlRenderer, deviceScale, deviceScale);

            // Clear Metal target to dark background immediately so UIKit never flashes white
            SDL_SetRenderDrawColor(sess->sdlRenderer, 10, 12, 16, 255);
            SDL_RenderClear(sess->sdlRenderer);
            SDL_RenderPresent(sess->sdlRenderer);

            UIColor *darkBg = [UIColor colorWithRed:10.0/255.0 green:12.0/255.0 blue:16.0/255.0 alpha:1.0];
            if (rdpClient.sdlDelegate.window) {
                rdpClient.sdlDelegate.window.backgroundColor = darkBg;
                rdpClient.sdlDelegate.window.rootViewController.view.backgroundColor = darkBg;
                rdpClient.sdlDelegate.window.windowScene = rdpClient.currentScene;
                // Keep SDL window hidden until the first real Windows desktop frame arrives
                // so ConnectionStatusView remains smoothly visible instead of flashing blank.
                if (!atomic_load(&sess->windowPresented)) {
                    rdpClient.sdlDelegate.window.hidden = YES;
                    for (UIWindow *w in rdpClient.currentScene.windows) {
                        if (w != rdpClient.sdlDelegate.window && !w.hidden) {
                            [w makeKeyWindow];
                            break;
                        }
                    }
                } else {
                    rdpClient.sdlDelegate.window.hidden = NO;
                    [rdpClient.sdlDelegate.window makeKeyWindow];
                }
            } else {
                NSLog(@"⚠️ [ScrcpyRDPRuntime] sdlDelegate.window is nil; relying on SDL UIKit window");
            }
        }

        if (sess->sdlTexture) {
            SDL_DestroyTexture(sess->sdlTexture);
            sess->sdlTexture = NULL;
        }

        // XRGB8888 matches FreeRDP PIXEL_FORMAT_BGRA32 memory layout [B,G,R,X] on little-endian ARM64
        sess->sdlTexture = SDL_CreateTexture(sess->sdlRenderer,
                                             SDL_PIXELFORMAT_XRGB8888,
                                             SDL_TEXTUREACCESS_STREAMING,
                                             width,
                                             height);
        if (!sess->sdlTexture) {
            snprintf(sess->setupError, sizeof(sess->setupError), "SDL_CreateTexture(%dx%d) failed: %s", width, height, SDL_GetError());
            NSLog(@"❌ [ScrcpyRDPRuntime] %s", sess->setupError);
            return;
        }
        SDL_SetTextureBlendMode(sess->sdlTexture, SDL_BLENDMODE_NONE);
        SDL_SetTextureScaleMode(sess->sdlTexture, SDL_SCALEMODE_LINEAR);

        BOOL dimensionsChanged = (sess->textureWidth != width || sess->textureHeight != height);
        sess->textureWidth = width;
        sess->textureHeight = height;
        rdpClient.remoteDesktopWidth = width;
        rdpClient.remoteDesktopHeight = height;
        rdpClient.imagePixelsSize = CGSizeMake(width, height);
        rdpClient.currentRenderer = sess->sdlRenderer;
        rdpClient.currentTexture = sess->sdlTexture;
        if (dimensionsChanged) {
            rdpClient.hasSmoothOrigin = NO;
            rdpClient.hasAppliedInitialDisplayMode = NO;
            rdpClient.currentZoomScale = 1.0;
        }

        if (rdpClient.currentMouseX <= 0 && rdpClient.currentMouseY <= 0) {
            rdpClient.currentMouseX = width / 2;
            rdpClient.currentMouseY = height / 2;
        } else {
            rdpClient.currentMouseX = MAX(0, MIN(width - 1, rdpClient.currentMouseX));
            rdpClient.currentMouseY = MAX(0, MIN(height - 1, rdpClient.currentMouseY));
        }

        ok = YES;
    };

    if ([NSThread isMainThread]) {
        setupBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), setupBlock);
    }

    if (ok && atomic_load(&sess->windowPresented)) {
        os_unfair_lock_lock(&sess->dirtyLock);
        sess->hasDirtyRect = 1;
        sess->dirtyMinX = 0;
        sess->dirtyMinY = 0;
        sess->dirtyMaxX = width;
        sess->dirtyMaxY = height;
        os_unfair_lock_unlock(&sess->dirtyLock);
        RDPSchedulePresent(sess, YES);
    }
    return ok;
}

static void RDPTearDownSDL(ScrcpyRDPSession *sess) {
    if (!sess) return;
    // Fast-path: if connection was cancelled before PostConnect created any SDL resources,
    // skip the synchronous main-queue hop completely to prevent unnecessary stalls/deadlocks.
    if (!sess->cursorTexture && !sess->remoteCursorTexture && !sess->sdlTexture && !sess->sdlRenderer && !sess->sdlWindow) {
        return;
    }
    dispatch_block_t cleanupBlock = ^{
        if (sess->cursorTexture) {
            SDL_DestroyTexture(sess->cursorTexture);
            sess->cursorTexture = NULL;
        }
        if (sess->remoteCursorTexture) {
            SDL_DestroyTexture(sess->remoteCursorTexture);
            sess->remoteCursorTexture = NULL;
            sess->remoteCursorTexW = 0;
            sess->remoteCursorTexH = 0;
        }
        if (sess->sdlTexture) {
            SDL_DestroyTexture(sess->sdlTexture);
            sess->sdlTexture = NULL;
        }
        if (sess->sdlRenderer) {
            SDL_DestroyRenderer(sess->sdlRenderer);
            sess->sdlRenderer = NULL;
        }
        if (sess->sdlWindow) {
            SDL_DestroyWindow(sess->sdlWindow);
            sess->sdlWindow = NULL;
        }
        sess->textureWidth = 0;
        sess->textureHeight = 0;
    };
    if ([NSThread isMainThread]) {
        cleanupBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), cleanupBlock);
    }
}

// ============================================================================
// Pure-C Bridge -> Objective-C Callbacks
// ============================================================================

static int RDPBridgeOnPostConnect(void *userData, int width, int height) {
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)userData;
    return RDPSetupOrResizeSDL(sess, width, height) ? 1 : 0;
}

static int RDPBridgeOnDesktopResize(void *userData, int width, int height) {
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)userData;
    NSLog(@"[ScrcpyRDPRuntime] Server desktop resize received: %dx%d", width, height);
    return RDPSetupOrResizeSDL(sess, width, height) ? 1 : 0;
}

static void RDPBridgeOnDirtyRect(void *userData, int x, int y, int width, int height) {
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)userData;
    if (!sess || atomic_load(&sess->stopping) || width <= 0 || height <= 0) return;

    atomic_store(&sess->hasRealFrame, 1);

    os_unfair_lock_lock(&sess->dirtyLock);
    if (!sess->hasDirtyRect) {
        sess->dirtyMinX = x;
        sess->dirtyMinY = y;
        sess->dirtyMaxX = x + width;
        sess->dirtyMaxY = y + height;
        sess->hasDirtyRect = 1;
    } else {
        if (x < sess->dirtyMinX) sess->dirtyMinX = x;
        if (y < sess->dirtyMinY) sess->dirtyMinY = y;
        if (x + width > sess->dirtyMaxX) sess->dirtyMaxX = x + width;
        if (y + height > sess->dirtyMaxY) sess->dirtyMaxY = y + height;
    }
    os_unfair_lock_unlock(&sess->dirtyLock);

    RDPSchedulePresent(sess, NO);
}

static void RDPBridgeOnPostDisconnect(void *userData) {
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)userData;
    RDPTearDownSDL(sess);
}

static int RDPBridgeIsClipboardSyncEnabled(void *userData) {
    (void)userData;
    @autoreleasepool {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if ([defaults objectForKey:@"settings.clipboard_sync.enabled"] != nil &&
            ![defaults boolForKey:@"settings.clipboard_sync.enabled"]) {
            return 0;
        }
        return 1;
    }
}

static void RDPBridgeOnRemoteClipboard(void *userData, const uint8_t *data, size_t length, int isUnicode) {
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)userData;
    if (!sess || !data || length == 0) return;

    @autoreleasepool {
        ScrcpyRDPState *state = RDPGetState(sess);
        if (!state) return;

        static const size_t kMaxClipboardBytes = 512 * 1024;
        size_t len = MIN(length, kMaxClipboardBytes);

        NSString *decoded = nil;
        if (isUnicode && len >= 2 && (len % 2) == 0) {
            size_t effectiveLen = len;
            while (effectiveLen >= 2 && data[effectiveLen - 1] == 0 && data[effectiveLen - 2] == 0) {
                effectiveLen -= 2;
            }
            if (effectiveLen > 0) {
                decoded = [[NSString alloc] initWithBytes:data
                                                   length:effectiveLen
                                                 encoding:NSUTF16LittleEndianStringEncoding];
            }
        }
        if (!decoded) {
            size_t effectiveLen = len;
            while (effectiveLen > 0 && data[effectiveLen - 1] == 0) {
                effectiveLen -= 1;
            }
            if (effectiveLen > 0) {
                decoded = [[NSString alloc] initWithBytes:data length:effectiveLen encoding:NSUTF8StringEncoding];
                if (!decoded) {
                    decoded = [[NSString alloc] initWithBytes:data length:effectiveLen encoding:NSISOLatin1StringEncoding];
                }
            }
        }

        if (decoded.length == 0) return;

        NSString *normalized = [[decoded stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                                stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
        if (normalized.length == 0) return;

        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL skip = NO;
        os_unfair_lock_lock(&sess->clipLock);
        if (state.lastLocalSentClipboard &&
            (now - state.lastLocalSentTime) < 2.0 &&
            [state.lastLocalSentClipboard isEqualToString:normalized]) {
            skip = YES;
        } else if (state.lastRemoteReceivedClipboard &&
                   (now - state.lastRemoteReceivedTime) < 0.8 &&
                   [state.lastRemoteReceivedClipboard isEqualToString:normalized]) {
            skip = YES;
        } else {
            state.lastRemoteReceivedClipboard = [normalized copy];
            state.lastRemoteReceivedTime = now;
        }
        os_unfair_lock_unlock(&sess->clipLock);

        if (skip) return;

        NSLog(@"📋 [ScrcpyRDPRuntime] Received Windows CLIPRDR clipboard (%lu chars)",
              (unsigned long)normalized.length);

        dispatch_async(dispatch_get_main_queue(), ^{
            [UIPasteboard generalPasteboard].string = normalized;
            [[NSNotificationCenter defaultCenter] postNotificationName:kNotificationVNCClipboardSynced
                                                                object:nil
                                                              userInfo:@{
                                                                  kKeyIsEmpty: @NO,
                                                                  @"message": NSLocalizedString(@"Copied from Remote Host", nil)
                                                              }];
        });
    }
}

static void RDPBridgeOnActivateAudio(void *userData) {
    (void)userData;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVAudioSession *session = [AVAudioSession sharedInstance];
        NSError *err = nil;
        [session setCategory:AVAudioSessionCategoryPlayback
                 withOptions:AVAudioSessionCategoryOptionMixWithOthers
                       error:&err];
        [session setActive:YES error:&err];
        if (err) {
            NSLog(@"⚠️ [ScrcpyRDPRuntime] AVAudioSession activation warning: %@", err.localizedDescription);
        }
    });
}

static void RDPBridgeOnCursorShape(void *userData,
                                   const uint8_t *bgraPixels,
                                   int width,
                                   int height,
                                   int hotX,
                                   int hotY,
                                   int mode) {
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)userData;
    if (!sess || atomic_load(&sess->stopping)) return;

    uint8_t *copyBuf = NULL;
    int effectiveMode = mode;
    if (effectiveMode == 0 && bgraPixels && width > 0 && height > 0 && width <= 512 && height <= 512) {
        size_t sz = (size_t)width * (size_t)height * 4U;
        BOOL hasVisiblePixel = NO;
        for (size_t i = 3; i < sz; i += 4) {
            if (bgraPixels[i] > 0) {
                hasVisiblePixel = YES;
                break;
            }
        }
        if (hasVisiblePixel) {
            copyBuf = (uint8_t *)malloc(sz);
            if (copyBuf) {
                memcpy(copyBuf, bgraPixels, sz);
            } else {
                effectiveMode = 1;
            }
        } else {
            effectiveMode = 1;
        }
    } else if (effectiveMode == 0) {
        effectiveMode = 1;
    }

    os_unfair_lock_lock(&sess->cursorLock);
    free(sess->remoteCursorPixels);
    sess->remoteCursorPixels = copyBuf;
    sess->remoteCursorWidth = copyBuf ? width : 0;
    sess->remoteCursorHeight = copyBuf ? height : 0;
    sess->remoteCursorHotX = copyBuf ? MAX(0, MIN(width - 1, hotX)) : 0;
    sess->remoteCursorHotY = copyBuf ? MAX(0, MIN(height - 1, hotY)) : 0;
    sess->remoteCursorMode = effectiveMode;
    sess->remoteCursorDirty = 1;
    os_unfair_lock_unlock(&sess->cursorLock);

    RDPSchedulePresent(sess, YES);
}

// ============================================================================
// Session Creation, Connect, Event Poll & Teardown
// ============================================================================

static NSString *RDPEnsureWritableConfigPath(void) {
    NSArray<NSString *> *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *baseDir = caches.firstObject ?: NSTemporaryDirectory();
    NSString *configDir = [baseDir stringByAppendingPathComponent:@"freerdp"];
    [[NSFileManager defaultManager] createDirectoryAtPath:configDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return configDir;
}

void *RDPRuntimeCreateSession(ScrcpyRDPClient *rdpClient,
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
                              BOOL useTailscale) {
    (void)originalHost;
    if (!rdpClient || host.length == 0) return NULL;

    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)calloc(1, sizeof(ScrcpyRDPSession));
    if (!sess) return NULL;

    ScrcpyRDPState *state = [[ScrcpyRDPState alloc] init];
    state.rdpClient = rdpClient;
    state.sessionPtr = sess;
    // SDL3 Metal requires SDL_UpdateTexture / SDL_RenderTexture / SDL_RenderPresent on the main thread
    dispatch_queue_t renderQueue = dispatch_queue_create("com.scrcpy.rdp.render", DISPATCH_QUEUE_SERIAL);
    dispatch_set_target_queue(renderQueue, dispatch_get_main_queue());
    state.renderQueue = renderQueue;
    sess->objcState = (void *)CFBridgingRetain(state);
    sess->dirtyLock = OS_UNFAIR_LOCK_INIT;
    sess->clipLock = OS_UNFAIR_LOCK_INIT;
    sess->cursorLock = OS_UNFAIR_LOCK_INIT;
    sess->remoteCursorMode = 1;
    sess->remoteCursorRenderMode = 1;
    atomic_store(&sess->stopping, 0);

    NSString *configDir = RDPEnsureWritableConfigPath();

    ScrcpyFreeRDPConfig cfg = {
        .host = host.UTF8String,
        .port = (port > 0) ? port : 3389,
        .username = (username.length > 0) ? username.UTF8String : NULL,
        .password = (password.length > 0) ? password.UTF8String : NULL,
        .domain = (domain.length > 0) ? domain.UTF8String : NULL,
        .configPath = configDir.UTF8String,
        .desktopWidth = desktopWidth,
        .desktopHeight = desktopHeight,
        .scaleFactor = scaleFactor,
        .enableAudio = enableAudio ? 1 : 0,
        .enableH264 = enableH264 ? 1 : 0,
        .enableClipboardSync = enableClipboardSync ? 1 : 0,
        .verifyCertificate = verifyCertificate ? 1 : 0,
        .useTailscale = useTailscale ? 1 : 0
    };

    ScrcpyFreeRDPCallbacks cbs = {
        .onPostConnect = RDPBridgeOnPostConnect,
        .onDesktopResize = RDPBridgeOnDesktopResize,
        .onDirtyRect = RDPBridgeOnDirtyRect,
        .onPostDisconnect = RDPBridgeOnPostDisconnect,
        .onRemoteClipboard = RDPBridgeOnRemoteClipboard,
        .onActivateAudio = RDPBridgeOnActivateAudio,
        .isClipboardSyncEnabled = RDPBridgeIsClipboardSyncEnabled,
        .onCursorShape = RDPBridgeOnCursorShape
    };

    sess->bridge = ScrcpyFreeRDPBridgeCreate(&cfg, &cbs, sess);
    if (!sess->bridge) {
        if (sess->objcState) {
            CFBridgingRelease(sess->objcState);
            sess->objcState = NULL;
        }
        free(sess);
        return NULL;
    }

    return (void *)sess;
}

NSString *RDPRuntimeLocalizedLastError(void *sessionHandle) {
    if (!sessionHandle) return nil;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (!sess->bridge) return nil;

    char detail[512] = {0};
    ScrcpyFreeRDPErrorKind kind = ScrcpyFreeRDPBridgeGetLastError(sess->bridge, detail, sizeof(detail));
    switch (kind) {
        case ScrcpyFreeRDPErrorNone:
            return nil;
        case ScrcpyFreeRDPErrorCustom:
            if (sess->setupError[0] != '\0') {
                return [NSString stringWithFormat:@"%s (%s)",
                        detail[0] != '\0' ? detail : "SDL3 render target error",
                        sess->setupError];
            }
            return (detail[0] != '\0') ? [NSString stringWithUTF8String:detail] : nil;
        case ScrcpyFreeRDPErrorAuthFailed:
            return NSLocalizedString(@"RDP authentication failed: please check username, password, and domain", nil);
        case ScrcpyFreeRDPErrorAccountLocked:
            return NSLocalizedString(@"RDP account is locked out on the remote Windows host", nil);
        case ScrcpyFreeRDPErrorPasswordExpired:
            return NSLocalizedString(@"RDP password or account has expired on the remote host", nil);
        case ScrcpyFreeRDPErrorTransportFailed:
            return NSLocalizedString(@"Failed to connect to RDP server: verify Remote Desktop is enabled and port 3389 is reachable", nil);
        case ScrcpyFreeRDPErrorDNSNotFound:
            return NSLocalizedString(@"RDP host address could not be resolved", nil);
        case ScrcpyFreeRDPErrorSecurityNegoFailed:
            return NSLocalizedString(@"RDP security negotiation failed (NLA/TLS mismatch)", nil);
        case ScrcpyFreeRDPErrorGeneric:
            return (detail[0] != '\0') ? [NSString stringWithFormat:@"RDP error: %s", detail] : nil;
    }
    return nil;
}

BOOL RDPRuntimeConnect(void *sessionHandle, NSString * _Nullable * _Nullable errorOut) {
    if (!sessionHandle) return NO;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (!sess->bridge || atomic_load(&sess->stopping)) return NO;

    BOOL connected = ScrcpyFreeRDPBridgeConnect(sess->bridge) ? YES : NO;
    if (connected) {
        ScrcpyRDPClient *activeClient = RDPGetState(sess).rdpClient;
        os_unfair_lock_lock(&g_rdpActiveBridgeLock);
        g_rdpActiveBridge = sess->bridge;
        g_rdpActiveClient = activeClient;
        os_unfair_lock_unlock(&g_rdpActiveBridgeLock);
        atomic_store_explicit(&g_rdpLastTcpRxBytes, 0, memory_order_relaxed);
    } else if (errorOut) {
        *errorOut = RDPRuntimeLocalizedLastError(sessionHandle)
            ?: NSLocalizedString(@"Failed to connect to RDP server", nil);
    }
    return connected;
}

int RDPRuntimePollOnce(void *sessionHandle, uint32_t timeoutMs) {
    if (!sessionHandle) return -1;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (atomic_load(&sess->stopping) || !sess->bridge) return -1;
    return ScrcpyFreeRDPBridgePollOnce(sess->bridge, timeoutMs);
}

void RDPRuntimeRequestStop(void *sessionHandle) {
    if (!sessionHandle) return;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    atomic_store(&sess->stopping, 1);
    os_unfair_lock_lock(&g_rdpActiveBridgeLock);
    if (g_rdpActiveBridge == sess->bridge) {
        g_rdpActiveBridge = NULL;
        g_rdpActiveClient = nil;
    }
    os_unfair_lock_unlock(&g_rdpActiveBridgeLock);
    if (sess->bridge) {
        ScrcpyFreeRDPBridgeAbort(sess->bridge);
    }
}

void RDPRuntimeDisconnectAndDestroy(void *sessionHandle) {
    if (!sessionHandle) return;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    atomic_store(&sess->stopping, 1);
    os_unfair_lock_lock(&g_rdpActiveBridgeLock);
    if (g_rdpActiveBridge == sess->bridge) {
        g_rdpActiveBridge = NULL;
        g_rdpActiveClient = nil;
    }
    os_unfair_lock_unlock(&g_rdpActiveBridgeLock);

    // Nullify state.sessionPtr on main thread FIRST so no queued or delayed renderQueue block
    // can ever dereference `sess` after free().
    ScrcpyRDPState *state = RDPGetState(sess);
    dispatch_block_t invalidateState = ^{
        if (state) {
            state.sessionPtr = NULL;
            state.renderQueue = nil;
        }
    };
    if ([NSThread isMainThread]) {
        invalidateState();
    } else {
        dispatch_sync(dispatch_get_main_queue(), invalidateState);
    }

    ScrcpyFreeRDPBridge *bridge = sess->bridge;
    sess->bridge = NULL;
    if (bridge) {
        ScrcpyFreeRDPBridgeDisconnectAndDestroy(bridge);
    }

    RDPTearDownSDL(sess);

    os_unfair_lock_lock(&sess->cursorLock);
    free(sess->remoteCursorPixels);
    sess->remoteCursorPixels = NULL;
    os_unfair_lock_unlock(&sess->cursorLock);

    if (sess->objcState) {
        ScrcpyRDPState *released = (ScrcpyRDPState *)CFBridgingRelease(sess->objcState);
        released.sessionPtr = NULL;
        released.lastLocalSentClipboard = nil;
        released.lastRemoteReceivedClipboard = nil;
        sess->objcState = NULL;
    }

    free(sess);
}

// ============================================================================
// Thread-Safe Input Injection & Virtual Channel Operations
// ============================================================================

BOOL RDPRuntimeSendMouseEvent(void *sessionHandle, uint16_t flags, uint16_t x, uint16_t y) {
    if (!sessionHandle) return NO;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (atomic_load(&sess->stopping) || !sess->bridge) return NO;
    return ScrcpyFreeRDPBridgeSendMouseEvent(sess->bridge, flags, x, y) ? YES : NO;
}

BOOL RDPRuntimeSendExtendedMouseEvent(void *sessionHandle, uint16_t flags, uint16_t x, uint16_t y) {
    if (!sessionHandle) return NO;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (atomic_load(&sess->stopping) || !sess->bridge) return NO;
    return ScrcpyFreeRDPBridgeSendExtendedMouseEvent(sess->bridge, flags, x, y) ? YES : NO;
}

BOOL RDPRuntimeSendKeyboardScancode(void *sessionHandle, BOOL isPressed, uint32_t rdpScancode) {
    if (!sessionHandle || rdpScancode == 0) return NO;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (atomic_load(&sess->stopping) || !sess->bridge) return NO;
    return ScrcpyFreeRDPBridgeSendKeyboardScancode(sess->bridge, isPressed ? 1 : 0, rdpScancode) ? YES : NO;
}

BOOL RDPRuntimeSendUnicodeCodeUnit(void *sessionHandle, BOOL isPressed, uint16_t utf16Unit) {
    if (!sessionHandle) return NO;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (atomic_load(&sess->stopping) || !sess->bridge) return NO;
    return ScrcpyFreeRDPBridgeSendUnicodeCodeUnit(sess->bridge, isPressed ? 1 : 0, utf16Unit) ? YES : NO;
}

BOOL RDPRuntimeSendClipboardText(void *sessionHandle, NSString *text) {
    if (!sessionHandle || !text) return NO;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (atomic_load(&sess->stopping) || !sess->bridge) return NO;
    ScrcpyRDPState *state = RDPGetState(sess);

    NSString *lf = [[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                    stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    NSString *crlf = [lf stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"];
    NSData *rawUTF16 = [crlf dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
    if (rawUTF16.length == 0) return NO;

    NSMutableData *nulTermUTF16 = [NSMutableData dataWithCapacity:rawUTF16.length + 2];
    [nulTermUTF16 appendData:rawUTF16];
    uint16_t nul16 = 0;
    [nulTermUTF16 appendBytes:&nul16 length:2];

    NSMutableData *nulTermUTF8 = nil;
    NSData *rawUTF8 = [crlf dataUsingEncoding:NSUTF8StringEncoding];
    if (rawUTF8.length > 0) {
        nulTermUTF8 = [NSMutableData dataWithCapacity:rawUTF8.length + 1];
        [nulTermUTF8 appendData:rawUTF8];
        uint8_t nul8 = 0;
        [nulTermUTF8 appendBytes:&nul8 length:1];
    }

    os_unfair_lock_lock(&sess->clipLock);
    state.lastLocalSentClipboard = [lf copy];
    state.lastLocalSentTime = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_unlock(&sess->clipLock);

    return ScrcpyFreeRDPBridgeSendClipboardData(sess->bridge,
                                                (const uint8_t *)nulTermUTF16.bytes,
                                                nulTermUTF16.length,
                                                nulTermUTF8 ? (const uint8_t *)nulTermUTF8.bytes : NULL,
                                                nulTermUTF8 ? nulTermUTF8.length : 0) ? YES : NO;
}

BOOL RDPRuntimeRequestDynamicResize(void *sessionHandle, int width, int height, int scaleFactor) {
    if (!sessionHandle) return NO;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (atomic_load(&sess->stopping) || !sess->bridge) return NO;
    return ScrcpyFreeRDPBridgeRequestDynamicResize(sess->bridge, width, height, scaleFactor) ? YES : NO;
}

BOOL RDPRuntimeIsClipboardReady(void *sessionHandle) {
    if (!sessionHandle) return NO;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (!sess->bridge) return NO;
    return ScrcpyFreeRDPBridgeIsClipboardReady(sess->bridge) ? YES : NO;
}

BOOL RDPRuntimeIsDisplayControlReady(void *sessionHandle) {
    if (!sessionHandle) return NO;
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (!sess->bridge) return NO;
    return ScrcpyFreeRDPBridgeIsDisplayControlReady(sess->bridge) ? YES : NO;
}

void RDPRuntimeGetDesktopSize(void *sessionHandle, int *widthOut, int *heightOut) {
    if (!sessionHandle) {
        if (widthOut) *widthOut = 0;
        if (heightOut) *heightOut = 0;
        return;
    }
    ScrcpyRDPSession *sess = (ScrcpyRDPSession *)sessionHandle;
    if (widthOut) *widthOut = sess->textureWidth;
    if (heightOut) *heightOut = sess->textureHeight;
}
