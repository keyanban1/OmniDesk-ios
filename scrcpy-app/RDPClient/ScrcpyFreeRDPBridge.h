//
//  ScrcpyFreeRDPBridge.h
//  RDPClient
//
//  Pure-C FreeRDP 3.x ABI isolation layer.
//
//  CRITICAL (iOS ARM64):
//  Apple's <objc/objc.h> defines `typedef bool BOOL` (1 byte) and sets
//  OBJC_BOOL_DEFINED, whereas libfreerdp-ios.a is compiled as pure C where
//  WinPR defines `typedef int BOOL` (4 bytes). Including <freerdp/...> in any
//  Objective-C (.m/.mm) file causes struct-size, member-offset, and callback
//  ABI corruption at runtime.
//
//  This header intentionally contains ZERO FreeRDP/WinPR headers and ZERO
//  `BOOL` types so Objective-C callers interact with FreeRDP strictly across a
//  fixed-width C ABI boundary.
//

#ifndef SCRCPY_FREERDP_BRIDGE_H
#define SCRCPY_FREERDP_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(__GNUC__) || defined(__clang__)
#define SCRCPY_FREERDP_EXPORT __attribute__((visibility("default")))
#else
#define SCRCPY_FREERDP_EXPORT
#endif

typedef struct ScrcpyFreeRDPBridge ScrcpyFreeRDPBridge;

typedef enum {
    ScrcpyFreeRDPErrorNone = 0,
    ScrcpyFreeRDPErrorCustom = 1,
    ScrcpyFreeRDPErrorAuthFailed = 2,
    ScrcpyFreeRDPErrorAccountLocked = 3,
    ScrcpyFreeRDPErrorPasswordExpired = 4,
    ScrcpyFreeRDPErrorTransportFailed = 5,
    ScrcpyFreeRDPErrorDNSNotFound = 6,
    ScrcpyFreeRDPErrorSecurityNegoFailed = 7,
    ScrcpyFreeRDPErrorGeneric = 8
} ScrcpyFreeRDPErrorKind;

typedef struct {
    const char *host;
    int port;
    const char *username;
    const char *password;
    const char *domain;
    const char *configPath;
    int desktopWidth;
    int desktopHeight;
    int scaleFactor;
    int enableAudio;
    int enableH264;
    int enableClipboardSync;
    int verifyCertificate;
    int useTailscale;
} ScrcpyFreeRDPConfig;

typedef struct {
    int (*onPostConnect)(void *userData, int width, int height);
    int (*onDesktopResize)(void *userData, int width, int height);
    void (*onDirtyRect)(void *userData, int x, int y, int width, int height);
    void (*onPostDisconnect)(void *userData);
    void (*onRemoteClipboard)(void *userData, const uint8_t *data, size_t length, int isUnicode);
    void (*onActivateAudio)(void *userData);
    int (*isClipboardSyncEnabled)(void *userData);
    // Remote cursor shape updates: mode 0 = custom BGRA32 pixels, 1 = default arrow, 2 = hidden
    void (*onCursorShape)(void *userData,
                          const uint8_t *bgraPixels,
                          int width,
                          int height,
                          int hotX,
                          int hotY,
                          int mode);
} ScrcpyFreeRDPCallbacks;

typedef void (*ScrcpyFreeRDPFramebufferVisitor)(void *visitorCtx,
                                                const uint8_t *pixels,
                                                int width,
                                                int height,
                                                int stride);

SCRCPY_FREERDP_EXPORT ScrcpyFreeRDPBridge *ScrcpyFreeRDPBridgeCreate(const ScrcpyFreeRDPConfig *config,
                                                                     const ScrcpyFreeRDPCallbacks *callbacks,
                                                                     void *userData);

SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeConnect(ScrcpyFreeRDPBridge *bridge);
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgePollOnce(ScrcpyFreeRDPBridge *bridge, uint32_t timeoutMs);
SCRCPY_FREERDP_EXPORT void ScrcpyFreeRDPBridgeAbort(ScrcpyFreeRDPBridge *bridge);
SCRCPY_FREERDP_EXPORT void ScrcpyFreeRDPBridgeDisconnectAndDestroy(ScrcpyFreeRDPBridge *bridge);

// Thread-safe GDI primary BGRA32 framebuffer reader (locked against gdi_resize / gdi_free)
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeWithFramebuffer(ScrcpyFreeRDPBridge *bridge,
                                                             ScrcpyFreeRDPFramebufferVisitor visitor,
                                                             void *visitorCtx);

// Thread-safe input injection
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeSendMouseEvent(ScrcpyFreeRDPBridge *bridge, uint16_t flags, uint16_t x, uint16_t y);
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeSendExtendedMouseEvent(ScrcpyFreeRDPBridge *bridge, uint16_t flags, uint16_t x, uint16_t y);
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeSendKeyboardScancode(ScrcpyFreeRDPBridge *bridge, int isPressed, uint32_t rdpScancode);
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeSendUnicodeCodeUnit(ScrcpyFreeRDPBridge *bridge, int isPressed, uint16_t utf16Unit);

// Virtual channel operations
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeSendClipboardData(ScrcpyFreeRDPBridge *bridge,
                                                               const uint8_t *utf16leData,
                                                               size_t utf16leLen,
                                                               const uint8_t *utf8Data,
                                                               size_t utf8Len);
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeRequestDynamicResize(ScrcpyFreeRDPBridge *bridge, int width, int height, int scaleFactor);
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeIsClipboardReady(ScrcpyFreeRDPBridge *bridge);
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeIsDisplayControlReady(ScrcpyFreeRDPBridge *bridge);

// Real wire TCP stats via iOS TCP_CONNECTION_INFO (returns 1 on success, 0 if unavailable)
SCRCPY_FREERDP_EXPORT int ScrcpyFreeRDPBridgeGetTCPStats(ScrcpyFreeRDPBridge *bridge,
                                                         uint64_t *rxBytesOut,
                                                         uint32_t *rttMsOut,
                                                         int *isLoopbackOut);

SCRCPY_FREERDP_EXPORT ScrcpyFreeRDPErrorKind ScrcpyFreeRDPBridgeGetLastError(ScrcpyFreeRDPBridge *bridge,
                                                                             char *detailBuf,
                                                                             size_t detailBufSize);

#ifdef __cplusplus
}
#endif

#endif /* SCRCPY_FREERDP_BRIDGE_H */
