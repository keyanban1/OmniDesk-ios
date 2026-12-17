//
//  ScrcpyFreeRDPBridge.c
//  RDPClient
//
//  Pure-C FreeRDP 3.x client implementation for iOS ARM64.
//  NEVER include Apple Objective-C / Foundation / UIKit headers in this file so
//  WinPR's `BOOL` remains 4-byte `int`, matching libfreerdp-ios.a byte-for-byte.
//

#include "ScrcpyFreeRDPBridge.h"

#include <arpa/inet.h>
#include <execinfo.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <os/lock.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include <freerdp/freerdp.h>
#include <freerdp/addin.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/drdynvc.h>
#include <freerdp/channels/rdpsnd.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/disp.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/codec/color.h>
#include <freerdp/constants.h>
#include <freerdp/error.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/graphics.h>
#include <freerdp/input.h>
#include <freerdp/settings.h>
#include <freerdp/settings_keys.h>
#include <winpr/clipboard.h>
#include <winpr/synch.h>
#include <winpr/wlog.h>

#ifdef __APPLE__
_Static_assert(sizeof(BOOL) == sizeof(signed char),
               "WinPR BOOL on Apple must be 1-byte signed char to match libfreerdp-ios.a ABI");
#else
_Static_assert(sizeof(BOOL) == sizeof(int),
               "WinPR BOOL must be 4-byte int to match libfreerdp ABI");
#endif

#define RDP_LOG(fmt, ...)                                                 \
    do {                                                                  \
        fprintf(stderr, "[ScrcpyFreeRDPBridge] " fmt "\n", ##__VA_ARGS__); \
        fflush(stderr);                                                   \
    } while (0)

typedef struct scrcpy_freerdp_context {
    rdpContext context; // MUST be first member for FreeRDP 3.x

    ScrcpyFreeRDPCallbacks callbacks;
    void *userData;

    // Configuration flags
    int verifyCertificate;
    int enableClipboardSync;
    int enableAudio;
    int enableH264;
    int useTailscale;
    int targetScaleFactor;

    // Virtual channel contexts
    CliprdrClientContext *cliprdr;
    DispClientContext *disp;
    int cliprdrReady;
    int dispReady;
    int pendingResizeWidth;
    int pendingResizeHeight;
    int pendingResizeScale;
    UINT32 lastRequestedClipFormat;

    // Local clipboard payloads (owned, malloc'd, guarded by clipLock)
    uint8_t *pendingUTF16;
    size_t pendingUTF16Len;
    uint8_t *pendingUTF8;
    size_t pendingUTF8Len;

    // Thread synchronization
    os_unfair_lock stateLock;
    os_unfair_lock gdiLock;
    os_unfair_lock inputLock;
    os_unfair_lock clipLock;
    os_unfair_lock dispLock;

    // Lifecycle & error reporting
    _Atomic int stopping;
    _Atomic int firstPaintLogged;
    _Atomic int postDisconnectHandled;
    _Atomic int tcpSocketFd;
    _Atomic int tcpIsLoopback;
    _Atomic uint64_t lastTcpRxBytes;
    char lastErrorReason[512];
} ScrcpyFreeRDPContext;

struct ScrcpyFreeRDPBridge {
    freerdp *instance;
    ScrcpyFreeRDPContext *ctx;
};

static pthread_once_t g_addinOnce = PTHREAD_ONCE_INIT;

static void scrcpy_write_str_fd(int fd, const char *s) {
    if (!s) return;
    size_t len = 0;
    while (s[len] != '\0') len++;
    if (len > 0) {
        (void)write(fd, s, len);
    }
}

static void scrcpy_write_dec_fd(int fd, int val) {
    char buf[24];
    int idx = 0;
    unsigned int u = 0;
    if (val < 0) {
        buf[idx++] = '-';
        u = (unsigned int)(-(val + 1)) + 1U;
    } else {
        u = (unsigned int)val;
    }
    char rev[16];
    int rlen = 0;
    do {
        rev[rlen++] = (char)('0' + (u % 10U));
        u /= 10U;
    } while (u > 0 && rlen < (int)sizeof(rev));
    while (rlen > 0) {
        buf[idx++] = rev[--rlen];
    }
    (void)write(fd, buf, (size_t)idx);
}

static void scrcpy_write_hex_fd(int fd, uintptr_t val) {
    static const char kHex[] = "0123456789abcdef";
    char buf[2 + sizeof(uintptr_t) * 2];
    buf[0] = '0';
    buf[1] = 'x';
    for (int i = (int)(sizeof(uintptr_t) * 2) - 1; i >= 0; i--) {
        buf[2 + i] = kHex[val & 0xFU];
        val >>= 4;
    }
    (void)write(fd, buf, sizeof(buf));
}

static void scrcpy_rdp_crash_handler(int sig, siginfo_t *info, void *ucontext) {
    (void)ucontext;
    scrcpy_write_str_fd(STDERR_FILENO, "\n=== [ScrcpyFreeRDPBridge] FATAL SIGNAL ");
    scrcpy_write_dec_fd(STDERR_FILENO, sig);
    scrcpy_write_str_fd(STDERR_FILENO, " code=");
    scrcpy_write_dec_fd(STDERR_FILENO, info ? info->si_code : 0);
    scrcpy_write_str_fd(STDERR_FILENO, " addr=");
    scrcpy_write_hex_fd(STDERR_FILENO, info ? (uintptr_t)info->si_addr : 0);
    scrcpy_write_str_fd(STDERR_FILENO, " ===\n");

    void *frames[64];
    int nframes = backtrace(frames, 64);
    if (nframes > 0) {
        backtrace_symbols_fd(frames, nframes, STDERR_FILENO);
    }
    scrcpy_write_str_fd(STDERR_FILENO, "=== [ScrcpyFreeRDPBridge] END BACKTRACE ===\n");
    (void)fsync(STDERR_FILENO);

    // Re-raise with default disposition (SA_RESETHAND already restored SIG_DFL)
    raise(sig);
}

static void scrcpy_install_signal_handlers(void) {
    // Ignore SIGPIPE so closed RDP sockets return EPIPE instead of killing the iOS app
    signal(SIGPIPE, SIG_IGN);

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = scrcpy_rdp_crash_handler;
    sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
    sigemptyset(&sa.sa_mask);

    const int sigs[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP };
    for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        sigaction(sigs[i], &sa, NULL);
    }
}

static void scrcpy_register_static_addins_once(void) {
    scrcpy_install_signal_handlers();
    freerdp_register_addin_provider(freerdp_channels_load_static_addin_entry, 0);
}

static void scrcpy_set_error(ScrcpyFreeRDPContext *ctx, const char *msg) {
    if (!ctx || !msg) return;
    os_unfair_lock_lock(&ctx->stateLock);
    strlcpy(ctx->lastErrorReason, msg, sizeof(ctx->lastErrorReason));
    os_unfair_lock_unlock(&ctx->stateLock);
}

static BOOL scrcpy_has_dynamic_channel(const rdpSettings *settings, const char *addinName) {
    if (!settings || !addinName || addinName[0] == '\0') return FALSE;

    const UINT32 count = freerdp_settings_get_uint32(settings, FreeRDP_DynamicChannelCount);
    for (UINT32 index = 0; index < count; index++) {
        const ADDIN_ARGV *args =
            freerdp_settings_get_pointer_array(settings, FreeRDP_DynamicChannelArray, index);
        if (args && args->argv && args->argv[0] && strcmp(args->argv[0], addinName) == 0) {
            return TRUE;
        }
    }
    return FALSE;
}

static BOOL scrcpy_register_dynamic_channel(rdpSettings *settings, const char *addinName) {
    if (!settings || !addinName || addinName[0] == '\0') return FALSE;
    if (scrcpy_has_dynamic_channel(settings, addinName)) {
        return TRUE;
    }

    const char *params[] = { addinName };
    if (!freerdp_client_add_dynamic_channel(settings, 1, params)) {
        RDP_LOG("ERROR: unable to register DVC addin '%s'", addinName);
        return FALSE;
    }

    RDP_LOG("DVC addin registered: %s (dynamic count=%u)",
            addinName,
            (unsigned)freerdp_settings_get_uint32(settings, FreeRDP_DynamicChannelCount));
    return TRUE;
}

static void scrcpy_log_dynamic_channel_configuration(const rdpSettings *settings) {
    if (!settings) return;

    const UINT32 count = freerdp_settings_get_uint32(settings, FreeRDP_DynamicChannelCount);
    RDP_LOG("DVC configuration: count=%u, displayControl=%d, dynamicResolution=%d, synchronous=%d",
            (unsigned)count,
            freerdp_settings_get_bool(settings, FreeRDP_SupportDisplayControl) ? 1 : 0,
            freerdp_settings_get_bool(settings, FreeRDP_DynamicResolutionUpdate) ? 1 : 0,
            freerdp_settings_get_bool(settings, FreeRDP_SynchronousDynamicChannels) ? 1 : 0);

    for (UINT32 index = 0; index < count; index++) {
        const ADDIN_ARGV *args =
            freerdp_settings_get_pointer_array(settings, FreeRDP_DynamicChannelArray, index);
        const char *name = (args && args->argv && args->argv[0]) ? args->argv[0] : "(invalid)";
        RDP_LOG("DVC configuration[%u]: %s", (unsigned)index, name);
    }
}

static ADDIN_ARGV *scrcpy_find_static_channel_args(rdpSettings *settings, const char *addinName) {
    if (!settings || !addinName || addinName[0] == '\0') return NULL;

    const UINT32 count = freerdp_settings_get_uint32(settings, FreeRDP_StaticChannelCount);
    for (UINT32 index = 0; index < count; index++) {
        ADDIN_ARGV *args =
            (ADDIN_ARGV *)freerdp_settings_get_pointer_array(settings, FreeRDP_StaticChannelArray, index);
        if (args && args->argv && args->argv[0] && strcmp(args->argv[0], addinName) == 0) {
            return args;
        }
    }
    return NULL;
}

static ADDIN_ARGV *scrcpy_ensure_static_channel_args(rdpSettings *settings, const char *addinName) {
    if (!settings || !addinName || addinName[0] == '\0') return NULL;

    ADDIN_ARGV *existing = scrcpy_find_static_channel_args(settings, addinName);
    if (existing) {
        return existing;
    }

    const char *params[] = { addinName };
    if (!freerdp_client_add_static_channel(settings, 1, params)) {
        RDP_LOG("ERROR: unable to register static channel args for '%s'", addinName);
        return NULL;
    }
    return scrcpy_find_static_channel_args(settings, addinName);
}

static BOOL scrcpy_load_static_channel(rdpChannels *channels,
                                       rdpSettings *settings,
                                       const char *name,
                                       void *data) {
    if (!channels || !settings || !name) return FALSE;

    PVIRTUALCHANNELENTRYEX entryEx = (PVIRTUALCHANNELENTRYEX)(void *)freerdp_load_channel_addin_entry(
        name, NULL, NULL, FREERDP_ADDIN_CHANNEL_STATIC | FREERDP_ADDIN_CHANNEL_ENTRYEX);
    if (entryEx) {
        if (freerdp_channels_client_load_ex(channels, settings, entryEx, data) == CHANNEL_RC_OK) {
            return TRUE;
        }
        RDP_LOG("WARNING: freerdp_channels_client_load_ex(%s) failed", name);
        return FALSE;
    }

    PVIRTUALCHANNELENTRY entry = (PVIRTUALCHANNELENTRY)(void *)freerdp_load_channel_addin_entry(
        name, NULL, NULL, FREERDP_ADDIN_CHANNEL_STATIC);
    if (entry) {
        if (freerdp_channels_client_load(channels, settings, entry, data) == CHANNEL_RC_OK) {
            return TRUE;
        }
        RDP_LOG("WARNING: freerdp_channels_client_load(%s) failed", name);
        return FALSE;
    }

    RDP_LOG("WARNING: static channel addin '%s' not found", name);
    return FALSE;
}

// ============================================================================
// CLIPRDR Bidirectional UTF-16LE (CF_UNICODETEXT) Clipboard Channel
// ============================================================================

static UINT scrcpy_cliprdr_send_caps(CliprdrClientContext *cliprdr) {
    if (!cliprdr || !cliprdr->ClientCapabilities) return CHANNEL_RC_OK;

    CLIPRDR_GENERAL_CAPABILITY_SET generalCap;
    memset(&generalCap, 0, sizeof(generalCap));
    generalCap.capabilitySetType = CB_CAPSTYPE_GENERAL;
    generalCap.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
    generalCap.version = CB_CAPS_VERSION_2;
    generalCap.generalFlags = CB_USE_LONG_FORMAT_NAMES;

    CLIPRDR_CAPABILITIES caps;
    memset(&caps, 0, sizeof(caps));
    caps.cCapabilitiesSets = 1;
    caps.capabilitySets = (CLIPRDR_CAPABILITY_SET *)&generalCap;
    return cliprdr->ClientCapabilities(cliprdr, &caps);
}

static UINT scrcpy_cliprdr_monitor_ready(CliprdrClientContext *cliprdr,
                                         const CLIPRDR_MONITOR_READY *monitorReady) {
    (void)monitorReady;
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)cliprdr->custom;
    if (!ctx) return CHANNEL_RC_OK;

    os_unfair_lock_lock(&ctx->clipLock);
    ctx->cliprdrReady = 1;
    os_unfair_lock_unlock(&ctx->clipLock);

    scrcpy_cliprdr_send_caps(cliprdr);

    CLIPRDR_FORMAT_LIST list;
    memset(&list, 0, sizeof(list));
    list.common.msgType = CB_FORMAT_LIST;
    list.numFormats = 0;
    list.formats = NULL;
    if (cliprdr->ClientFormatList) {
        cliprdr->ClientFormatList(cliprdr, &list);
    }
    RDP_LOG("CLIPRDR channel ready (UTF-16LE bidirectional clipboard active)");
    return CHANNEL_RC_OK;
}

static UINT scrcpy_cliprdr_server_caps(CliprdrClientContext *cliprdr,
                                       const CLIPRDR_CAPABILITIES *capabilities) {
    (void)cliprdr;
    (void)capabilities;
    return CHANNEL_RC_OK;
}

static UINT scrcpy_cliprdr_server_format_list(CliprdrClientContext *cliprdr,
                                              const CLIPRDR_FORMAT_LIST *formatList) {
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)cliprdr->custom;
    if (!ctx || !formatList) return CHANNEL_RC_OK;

    CLIPRDR_FORMAT_LIST_RESPONSE resp;
    memset(&resp, 0, sizeof(resp));
    resp.common.msgType = CB_FORMAT_LIST_RESPONSE;
    resp.common.msgFlags = CB_RESPONSE_OK;
    if (cliprdr->ClientFormatListResponse) {
        cliprdr->ClientFormatListResponse(cliprdr, &resp);
    }

    if (!ctx->enableClipboardSync) return CHANNEL_RC_OK;
    if (ctx->callbacks.isClipboardSyncEnabled &&
        !ctx->callbacks.isClipboardSyncEnabled(ctx->userData)) {
        return CHANNEL_RC_OK;
    }

    int hasUnicodeText = 0;
    int hasAnsiText = 0;
    for (UINT32 i = 0; i < formatList->numFormats; i++) {
        UINT32 fid = formatList->formats[i].formatId;
        if (fid == CF_UNICODETEXT) {
            hasUnicodeText = 1;
            break;
        } else if (fid == CF_TEXT) {
            hasAnsiText = 1;
        }
    }

    if ((hasUnicodeText || hasAnsiText) && cliprdr->ClientFormatDataRequest) {
        UINT32 reqFmt = hasUnicodeText ? CF_UNICODETEXT : CF_TEXT;
        os_unfair_lock_lock(&ctx->clipLock);
        ctx->lastRequestedClipFormat = reqFmt;
        os_unfair_lock_unlock(&ctx->clipLock);

        CLIPRDR_FORMAT_DATA_REQUEST req;
        memset(&req, 0, sizeof(req));
        req.common.msgType = CB_FORMAT_DATA_REQUEST;
        req.requestedFormatId = reqFmt;
        return cliprdr->ClientFormatDataRequest(cliprdr, &req);
    }
    return CHANNEL_RC_OK;
}

static UINT scrcpy_cliprdr_server_format_list_response(CliprdrClientContext *cliprdr,
                                                       const CLIPRDR_FORMAT_LIST_RESPONSE *response) {
    (void)cliprdr;
    (void)response;
    return CHANNEL_RC_OK;
}

static UINT scrcpy_cliprdr_server_format_data_request(CliprdrClientContext *cliprdr,
                                                      const CLIPRDR_FORMAT_DATA_REQUEST *request) {
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)cliprdr->custom;
    if (!ctx || !request || !cliprdr->ClientFormatDataResponse) return CHANNEL_RC_OK;

    uint8_t *copyBuf = NULL;
    size_t copyLen = 0;

    os_unfair_lock_lock(&ctx->clipLock);
    const uint8_t *src = NULL;
    size_t srcLen = 0;
    if (request->requestedFormatId == CF_UNICODETEXT && ctx->pendingUTF16 && ctx->pendingUTF16Len > 0) {
        src = ctx->pendingUTF16;
        srcLen = ctx->pendingUTF16Len;
    } else if (request->requestedFormatId == CF_TEXT && ctx->pendingUTF8 && ctx->pendingUTF8Len > 0) {
        src = ctx->pendingUTF8;
        srcLen = ctx->pendingUTF8Len;
    }
    if (src && srcLen > 0) {
        copyBuf = (uint8_t *)malloc(srcLen);
        if (copyBuf) {
            memcpy(copyBuf, src, srcLen);
            copyLen = srcLen;
        }
    }
    os_unfair_lock_unlock(&ctx->clipLock);

    CLIPRDR_FORMAT_DATA_RESPONSE resp;
    memset(&resp, 0, sizeof(resp));
    resp.common.msgType = CB_FORMAT_DATA_RESPONSE;
    if (copyBuf && copyLen > 0) {
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = (UINT32)copyLen;
        resp.requestedFormatData = (const BYTE *)copyBuf;
    } else {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
        resp.common.dataLen = 0;
        resp.requestedFormatData = NULL;
    }

    UINT rc = cliprdr->ClientFormatDataResponse(cliprdr, &resp);
    free(copyBuf);
    return rc;
}

static UINT scrcpy_cliprdr_server_format_data_response(CliprdrClientContext *cliprdr,
                                                       const CLIPRDR_FORMAT_DATA_RESPONSE *response) {
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)cliprdr->custom;
    if (!ctx || !response) return CHANNEL_RC_OK;

    if ((response->common.msgFlags & CB_RESPONSE_OK) == 0 ||
        !response->requestedFormatData ||
        response->common.dataLen == 0) {
        return CHANNEL_RC_OK;
    }

    os_unfair_lock_lock(&ctx->clipLock);
    UINT32 reqFmt = ctx->lastRequestedClipFormat;
    os_unfair_lock_unlock(&ctx->clipLock);

    int isUnicode = (reqFmt != CF_TEXT) ? 1 : 0;
    if (ctx->callbacks.onRemoteClipboard) {
        ctx->callbacks.onRemoteClipboard(ctx->userData,
                                         (const uint8_t *)response->requestedFormatData,
                                         (size_t)response->common.dataLen,
                                         isUnicode);
    }
    return CHANNEL_RC_OK;
}

// ============================================================================
// DISP Dynamic Display Control Channel
// ============================================================================

static UINT scrcpy_send_disp_layout(ScrcpyFreeRDPContext *ctx,
                                    DispClientContext *disp,
                                    int width,
                                    int height,
                                    int scaleFactor) {
    if (!ctx || !disp || !disp->SendMonitorLayout) return CHANNEL_RC_NOT_INITIALIZED;

    int clampedW = width & ~1;
    int clampedH = height & ~1;
    if (clampedW < 200) clampedW = 200;
    if (clampedW > 8192) clampedW = 8192;
    if (clampedH < 200) clampedH = 200;
    if (clampedH > 8192) clampedH = 8192;
    int clampedScale = scaleFactor;
    if (clampedScale < 100) clampedScale = 100;
    if (clampedScale > 500) clampedScale = 500;

    // MS-RDPEDISP: Width & Height already describe the final target dimensions, so Orientation
    // MUST remain ORIENTATION_LANDSCAPE (0 degrees) — passing 90 degrees would ask Windows to
    // rotate/swap the already-portrait dimensions!
    DISPLAY_CONTROL_MONITOR_LAYOUT layout;
    memset(&layout, 0, sizeof(layout));
    layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
    layout.Left = 0;
    layout.Top = 0;
    layout.Width = (UINT32)clampedW;
    layout.Height = (UINT32)clampedH;
    int physW = (clampedW * 26) / 100;
    int physH = (clampedH * 26) / 100;
    if (physW < 100) physW = 100;
    if (physW > 4000) physW = 4000;
    if (physH < 100) physH = 100;
    if (physH > 4000) physH = 4000;
    layout.PhysicalWidth = (UINT32)physW;
    layout.PhysicalHeight = (UINT32)physH;
    layout.Orientation = ORIENTATION_LANDSCAPE;
    layout.DesktopScaleFactor = (UINT32)clampedScale;
    layout.DeviceScaleFactor = (clampedScale >= 180) ? 180 : ((clampedScale >= 140) ? 140 : 100);

    os_unfair_lock_lock(&ctx->inputLock);
    UINT rc = disp->SendMonitorLayout(disp, 1, &layout);
    os_unfair_lock_unlock(&ctx->inputLock);

    RDP_LOG("DISP SendMonitorLayout %dx%d (phys=%dx%dmm, scale=%d%%) -> rc=%u",
            clampedW, clampedH, physW, physH, clampedScale, (unsigned)rc);
    return rc;
}

static UINT scrcpy_disp_caps(DispClientContext *disp,
                             UINT32 maxNumMonitors,
                             UINT32 maxMonitorAreaFactorA,
                             UINT32 maxMonitorAreaFactorB) {
    RDP_LOG("DISP caps: maxMonitors=%u, maxMonitorArea=%u/%u",
            (unsigned)maxNumMonitors,
            (unsigned)maxMonitorAreaFactorA,
            (unsigned)maxMonitorAreaFactorB);
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)disp->custom;
    if (!ctx) return CHANNEL_RC_OK;

    int pendingW = 0, pendingH = 0, pendingScale = 0;
    os_unfair_lock_lock(&ctx->dispLock);
    ctx->dispReady = 1;
    pendingW = ctx->pendingResizeWidth;
    pendingH = ctx->pendingResizeHeight;
    pendingScale = ctx->pendingResizeScale;
    ctx->pendingResizeWidth = 0;
    ctx->pendingResizeHeight = 0;
    ctx->pendingResizeScale = 0;
    os_unfair_lock_unlock(&ctx->dispLock);
    RDP_LOG("DISP dynamic resolution channel ready");

    if (pendingW >= 200 && pendingH >= 200) {
        scrcpy_send_disp_layout(ctx, disp, pendingW, pendingH, pendingScale > 0 ? pendingScale : ctx->targetScaleFactor);
    }
    return CHANNEL_RC_OK;
}

// ============================================================================
// Channel PubSub & GDI Paint Callbacks
// ============================================================================

static void scrcpy_on_channel_connected(void *context, const ChannelConnectedEventArgs *e) {
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)context;
    if (!ctx) {
        RDP_LOG("Channel connected event without bridge context");
        return;
    }

    RDP_LOG("Channel connected event: name=%s interface=%p",
            (e && e->name) ? e->name : "(null)",
            e ? e->pInterface : NULL);
    if (!e || !e->name) return;

    if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        RdpgfxClientContext *gfx = (RdpgfxClientContext *)e->pInterface;
        os_unfair_lock_lock(&ctx->gdiLock);
        if (ctx->context.gdi && gfx) {
            gdi_graphics_pipeline_init(ctx->context.gdi, gfx);
            os_unfair_lock_unlock(&ctx->gdiLock);
            RDP_LOG("RDPGFX (H.264/AVC) pipeline attached to GDI");
        } else {
            os_unfair_lock_unlock(&ctx->gdiLock);
        }
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        CliprdrClientContext *cliprdr = (CliprdrClientContext *)e->pInterface;
        if (cliprdr) {
            cliprdr->custom = ctx;
            cliprdr->MonitorReady = scrcpy_cliprdr_monitor_ready;
            cliprdr->ServerCapabilities = scrcpy_cliprdr_server_caps;
            cliprdr->ServerFormatList = scrcpy_cliprdr_server_format_list;
            cliprdr->ServerFormatListResponse = scrcpy_cliprdr_server_format_list_response;
            cliprdr->ServerFormatDataRequest = scrcpy_cliprdr_server_format_data_request;
            cliprdr->ServerFormatDataResponse = scrcpy_cliprdr_server_format_data_response;
            os_unfair_lock_lock(&ctx->clipLock);
            ctx->cliprdr = cliprdr;
            os_unfair_lock_unlock(&ctx->clipLock);
        }
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        DispClientContext *disp = (DispClientContext *)e->pInterface;
        if (disp) {
            disp->custom = ctx;
            disp->DisplayControlCaps = scrcpy_disp_caps;
            os_unfair_lock_lock(&ctx->dispLock);
            ctx->disp = disp;
            os_unfair_lock_unlock(&ctx->dispLock);
            RDP_LOG("DISP DVC context cached; waiting for DisplayControlCaps");
        }
    }
}

static void scrcpy_on_channel_disconnected(void *context, const ChannelDisconnectedEventArgs *e) {
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)context;
    if (!ctx) return;

    RDP_LOG("Channel disconnected event: name=%s interface=%p",
            (e && e->name) ? e->name : "(null)",
            e ? e->pInterface : NULL);
    if (!e || !e->name) return;

    if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0) {
        RdpgfxClientContext *gfx = (RdpgfxClientContext *)e->pInterface;
        os_unfair_lock_lock(&ctx->gdiLock);
        if (ctx->context.gdi && gfx) {
            gdi_graphics_pipeline_uninit(ctx->context.gdi, gfx);
        }
        os_unfair_lock_unlock(&ctx->gdiLock);
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        os_unfair_lock_lock(&ctx->clipLock);
        ctx->cliprdr = NULL;
        ctx->cliprdrReady = 0;
        os_unfair_lock_unlock(&ctx->clipLock);
    } else if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        os_unfair_lock_lock(&ctx->dispLock);
        ctx->disp = NULL;
        ctx->dispReady = 0;
        os_unfair_lock_unlock(&ctx->dispLock);
    }
}

static BOOL scrcpy_begin_paint(rdpContext *context) {
    if (!context || !context->gdi || !context->gdi->primary || !context->gdi->primary->hdc) {
        return TRUE;
    }
    HGDI_WND hwnd = context->gdi->primary->hdc->hwnd;
    if (hwnd && hwnd->invalid) {
        hwnd->invalid->null = TRUE;
        hwnd->ninvalid = 0;
    }
    return TRUE;
}

static BOOL scrcpy_end_paint(rdpContext *context) {
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)context;
    if (!ctx || atomic_load(&ctx->stopping) || !context->gdi || !context->gdi->primary || !context->gdi->primary->hdc) {
        return TRUE;
    }

    HGDI_WND hwnd = context->gdi->primary->hdc->hwnd;
    if (!hwnd || !hwnd->invalid || hwnd->invalid->null) {
        return TRUE;
    }

    int x = hwnd->invalid->x;
    int y = hwnd->invalid->y;
    int w = hwnd->invalid->w;
    int h = hwnd->invalid->h;
    if (w <= 0 || h <= 0) {
        return TRUE;
    }

    if (atomic_exchange(&ctx->firstPaintLogged, 1) == 0) {
        RDP_LOG("First GDI paint rect (%d,%d %dx%d)", x, y, w, h);
    }

    if (ctx->callbacks.onDirtyRect) {
        ctx->callbacks.onDirtyRect(ctx->userData, x, y, w, h);
    }
    return TRUE;
}

static BOOL scrcpy_desktop_resize(rdpContext *context) {
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)context;
    if (!ctx || !context->gdi || !context->settings) return FALSE;

    UINT32 newW = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth);
    UINT32 newH = freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight);
    if (newW == 0 || newH == 0) return FALSE;

    RDP_LOG("Remote desktop resized to %ux%u", newW, newH);

    os_unfair_lock_lock(&ctx->gdiLock);
    BOOL resized = TRUE;
    if (context->gdi->width != (INT32)newW || context->gdi->height != (INT32)newH) {
        resized = gdi_resize(context->gdi, newW, newH);
    }
    os_unfair_lock_unlock(&ctx->gdiLock);

    if (!resized) {
        RDP_LOG("ERROR: gdi_resize(%u, %u) failed", newW, newH);
        return FALSE;
    }

    if (ctx->callbacks.onDesktopResize) {
        return ctx->callbacks.onDesktopResize(ctx->userData, (int)newW, (int)newH) ? TRUE : FALSE;
    }
    return TRUE;
}

// ============================================================================
// FreeRDP PreConnect / PostConnect / PostDisconnect / Cert / Auth Callbacks
// ============================================================================

static BOOL scrcpy_pre_connect(freerdp *instance) {
    if (!instance || !instance->context || !instance->context->settings) return FALSE;
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)instance->context;
    rdpSettings *settings = instance->context->settings;

    RDP_LOG("PreConnect enter (sizeof(BOOL)=%zu, audio=%d, h264=%d, clip=%d)",
            sizeof(BOOL), ctx->enableAudio, ctx->enableH264, ctx->enableClipboardSync);

    PubSub_SubscribeChannelConnected(instance->context->pubSub, scrcpy_on_channel_connected);
    PubSub_SubscribeChannelDisconnected(instance->context->pubSub, scrcpy_on_channel_disconnected);

    // Explicitly disable all rdpdr device redirection flags (libfreerdp-ios.a builds with CHANNEL_RDPDR=OFF)
    freerdp_settings_set_bool(settings, FreeRDP_DeviceRedirection, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectDrives, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectHomeDrive, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectPrinters, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectSmartCards, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectSerialPorts, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectParallelPorts, FALSE);

    // Enable supported channels & codecs
    freerdp_settings_set_bool(settings, FreeRDP_SupportDynamicChannels, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportDisplayControl, TRUE);
    // FreeRDP's standard /dynamic-resolution path sets both flags. SupportDisplayControl
    // alone advertises DISP support but does not request runtime desktop-layout updates.
    freerdp_settings_set_bool(settings, FreeRDP_DynamicResolutionUpdate, TRUE);
    // Keep DVC callbacks on this client's PollOnce thread. This avoids an iOS worker-thread
    // lifecycle race and makes channel setup observable through the existing event loop.
    freerdp_settings_set_bool(settings, FreeRDP_SynchronousDynamicChannels, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, ctx->enableClipboardSync ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxH264, ctx->enableH264 ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, ctx->enableH264 ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, ctx->enableH264 ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_FastPathOutput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_FastPathInput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_UnicodeInput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_RefreshRect, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SuppressOutput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, ctx->enableAudio ? TRUE : FALSE);

    // Register each DVC addin separately into settings before FreeRDP 3.x invokes
    // utils_reload_channels() -> instance->LoadChannels(). An ADDIN_ARGV is one
    // addin plus its options, so combining rdpgfx and disp into one array would be incorrect.
    // Addin names are used here, not their wire-level DVC names.
    if (!scrcpy_register_dynamic_channel(settings, "rdpgfx") ||
        !scrcpy_register_dynamic_channel(settings, "disp")) {
        scrcpy_set_error(ctx, "Failed to register required RDP dynamic channels");
        return FALSE;
    }
    scrcpy_log_dynamic_channel_configuration(settings);

    RDP_LOG("PreConnect done");
    return TRUE;
}

// FreeRDP 3.x invokes utils_reload_channels() right after PreConnect (and again on
// server redirection), which resets instance->context->channels and delegates static
// channel loading to instance->LoadChannels before MCS negotiation.
static BOOL scrcpy_load_channels(freerdp *instance) {
    if (!instance || !instance->context || !instance->context->settings || !instance->context->channels) {
        return FALSE;
    }

    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)instance->context;
    rdpSettings *settings = instance->context->settings;
    rdpChannels *channels = instance->context->channels;

    RDP_LOG("LoadChannels enter");

    // Ensure DVC addins are registered in settings (idempotent across redirections).
    if (!scrcpy_register_dynamic_channel(settings, "rdpgfx") ||
        !scrcpy_register_dynamic_channel(settings, "disp")) {
        scrcpy_set_error(ctx, "Failed to register required RDP dynamic channels");
        return FALSE;
    }

    // Load ONLY the statically-compiled client channels directly (avoids freerdp_client_load_addins
    // attempting to dlopen disabled channels like librdpdr-client.dylib on iOS).
    if (ctx->enableClipboardSync) {
        if (scrcpy_load_static_channel(channels, settings, CLIPRDR_SVC_CHANNEL_NAME, NULL)) {
            RDP_LOG("Static channel cliprdr loaded");
        } else {
            RDP_LOG("WARNING: cliprdr channel failed to load");
        }
    }

    if (scrcpy_load_static_channel(channels, settings, DRDYNVC_SVC_CHANNEL_NAME, settings)) {
        RDP_LOG("Static channel drdynvc loaded (rdpgfx + disp addins registered)");
    } else {
        RDP_LOG("WARNING: drdynvc channel failed to load");
    }

    if (ctx->enableAudio) {
        // rdpsnd subsystems (including the fake fallback backend) dereference
        // pEntryPoints->args->argc during PostConnect; passing NULL causes SIGSEGV.
        ADDIN_ARGV *rdpsndArgs = scrcpy_ensure_static_channel_args(settings, RDPSND_CHANNEL_NAME);
        if (rdpsndArgs && scrcpy_load_static_channel(channels, settings, RDPSND_CHANNEL_NAME, rdpsndArgs)) {
            RDP_LOG("Static channel rdpsnd loaded");
            if (ctx->callbacks.onActivateAudio) {
                ctx->callbacks.onActivateAudio(ctx->userData);
            }
        } else {
            RDP_LOG("WARNING: rdpsnd channel unavailable; continuing without remote audio");
            freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, FALSE);
        }
    }

    RDP_LOG("LoadChannels done");
    return TRUE;
}

typedef struct {
    rdpPointer pointer; // MUST be first member for FreeRDP graphics_register_pointer
    uint8_t *bgraPixels;
    int width;
    int height;
    int hotX;
    int hotY;
} ScrcpyRDPPointer;

static BOOL scrcpy_pointer_new(rdpContext *context, rdpPointer *pointer) {
    if (!context || !context->gdi || !pointer) return FALSE;
    ScrcpyRDPPointer *ptr = (ScrcpyRDPPointer *)pointer;
    ptr->bgraPixels = NULL;
    ptr->width = 0;
    ptr->height = 0;
    ptr->hotX = 0;
    ptr->hotY = 0;

    if (pointer->width == 0 || pointer->height == 0 || pointer->width > 512 || pointer->height > 512) {
        return TRUE;
    }

    size_t byteCount = (size_t)pointer->width * (size_t)pointer->height * 4U;
    uint8_t *buf = (uint8_t *)calloc(byteCount, 1);
    if (!buf) {
        return FALSE;
    }

    BOOL ok = freerdp_image_copy_from_pointer_data(
        buf,
        PIXEL_FORMAT_BGRA32,
        0,
        0,
        0,
        pointer->width,
        pointer->height,
        pointer->xorMaskData,
        pointer->lengthXorMask,
        pointer->andMaskData,
        pointer->lengthAndMask,
        pointer->xorBpp,
        &context->gdi->palette);

    if (!ok) {
        free(buf);
        return FALSE;
    }

    ptr->bgraPixels = buf;
    ptr->width = (int)pointer->width;
    ptr->height = (int)pointer->height;
    ptr->hotX = (pointer->xPos < pointer->width) ? (int)pointer->xPos : 0;
    ptr->hotY = (pointer->yPos < pointer->height) ? (int)pointer->yPos : 0;
    return TRUE;
}

static void scrcpy_pointer_free(rdpContext *context, rdpPointer *pointer) {
    (void)context;
    if (!pointer) return;
    ScrcpyRDPPointer *ptr = (ScrcpyRDPPointer *)pointer;
    if (ptr->bgraPixels) {
        free(ptr->bgraPixels);
        ptr->bgraPixels = NULL;
    }
    ptr->width = 0;
    ptr->height = 0;
}

static BOOL scrcpy_pointer_set(rdpContext *context, rdpPointer *pointer) {
    if (!context || !pointer) return TRUE;
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)context;
    if (atomic_load(&ctx->stopping) || !ctx->callbacks.onCursorShape) return TRUE;

    const ScrcpyRDPPointer *ptr = (const ScrcpyRDPPointer *)pointer;
    if (ptr->bgraPixels && ptr->width > 0 && ptr->height > 0) {
        ctx->callbacks.onCursorShape(ctx->userData, ptr->bgraPixels, ptr->width, ptr->height, ptr->hotX, ptr->hotY, 0);
    } else {
        ctx->callbacks.onCursorShape(ctx->userData, NULL, 0, 0, 0, 0, 1);
    }
    return TRUE;
}

static BOOL scrcpy_pointer_set_null(rdpContext *context) {
    if (!context) return TRUE;
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)context;
    if (atomic_load(&ctx->stopping) || !ctx->callbacks.onCursorShape) return TRUE;
    ctx->callbacks.onCursorShape(ctx->userData, NULL, 0, 0, 0, 0, 2);
    return TRUE;
}

static BOOL scrcpy_pointer_set_default(rdpContext *context) {
    if (!context) return TRUE;
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)context;
    if (atomic_load(&ctx->stopping) || !ctx->callbacks.onCursorShape) return TRUE;
    ctx->callbacks.onCursorShape(ctx->userData, NULL, 0, 0, 0, 0, 1);
    return TRUE;
}

static BOOL scrcpy_pointer_set_position(rdpContext *context, UINT32 x, UINT32 y) {
    (void)context;
    (void)x;
    (void)y;
    return TRUE;
}

static BOOL scrcpy_post_connect(freerdp *instance) {
    if (!instance || !instance->context || !instance->context->settings) return FALSE;
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)instance->context;

    RDP_LOG("PostConnect enter");

    os_unfair_lock_lock(&ctx->gdiLock);
    BOOL gdiOk = gdi_init(instance, PIXEL_FORMAT_BGRA32);
    os_unfair_lock_unlock(&ctx->gdiLock);

    if (!gdiOk) {
        scrcpy_set_error(ctx, "Failed to initialize FreeRDP GDI renderer");
        return FALSE;
    }

    rdpUpdate *update = instance->context->update;
    if (update) {
        update->BeginPaint = scrcpy_begin_paint;
        update->EndPaint = scrcpy_end_paint;
        update->DesktopResize = scrcpy_desktop_resize;
    }

    if (instance->context->graphics) {
        rdpPointer pointer;
        memset(&pointer, 0, sizeof(pointer));
        pointer.size = sizeof(ScrcpyRDPPointer);
        pointer.New = scrcpy_pointer_new;
        pointer.Free = scrcpy_pointer_free;
        pointer.Set = scrcpy_pointer_set;
        pointer.SetNull = scrcpy_pointer_set_null;
        pointer.SetDefault = scrcpy_pointer_set_default;
        pointer.SetPosition = scrcpy_pointer_set_position;
        graphics_register_pointer(instance->context->graphics, &pointer);
    }

    UINT32 w = freerdp_settings_get_uint32(instance->context->settings, FreeRDP_DesktopWidth);
    UINT32 h = freerdp_settings_get_uint32(instance->context->settings, FreeRDP_DesktopHeight);

    if (ctx->callbacks.onPostConnect &&
        !ctx->callbacks.onPostConnect(ctx->userData, (int)w, (int)h)) {
        scrcpy_set_error(ctx, "Failed to create SDL3 Metal render target for RDP");
        return FALSE;
    }

    rdpChannels *channels = instance->context->channels;
    void *drdynvc = channels
        ? freerdp_channels_get_static_channel_interface(channels, DRDYNVC_SVC_CHANNEL_NAME)
        : NULL;
    RDP_LOG("PostConnect complete (%ux%u, BGRA32, H264=%d, Audio=%d, drdynvc=%p)",
            w, h, ctx->enableH264, ctx->enableAudio, drdynvc);

    // Restore normal log verbosity once connected so streaming stays quiet & fast
    wLog *rootLog = WLog_GetRoot();
    if (rootLog) WLog_SetLogLevel(rootLog, WLOG_INFO);
    return TRUE;
}

static void scrcpy_post_disconnect(freerdp *instance) {
    if (!instance || !instance->context) return;
    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)instance->context;

    if (atomic_exchange(&ctx->postDisconnectHandled, 1) != 0) {
        return;
    }

    RDP_LOG("PostDisconnect");

    PubSub_UnsubscribeChannelConnected(instance->context->pubSub, scrcpy_on_channel_connected);
    PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub, scrcpy_on_channel_disconnected);

    os_unfair_lock_lock(&ctx->gdiLock);
    if (instance->context->gdi) {
        gdi_free(instance);
    }
    os_unfair_lock_unlock(&ctx->gdiLock);

    if (ctx->callbacks.onPostDisconnect) {
        ctx->callbacks.onPostDisconnect(ctx->userData);
    }
}

static DWORD scrcpy_verify_certificate_ex(freerdp *instance,
                                          const char *host,
                                          UINT16 port,
                                          const char *common_name,
                                          const char *subject,
                                          const char *issuer,
                                          const char *fingerprint,
                                          DWORD flags) {
    (void)common_name;
    (void)subject;
    (void)issuer;
    (void)flags;
    ScrcpyFreeRDPContext *ctx = instance ? (ScrcpyFreeRDPContext *)instance->context : NULL;
    RDP_LOG("VerifyCertificateEx host=%s:%u fp=%s verify=%d",
            host ? host : "(null)",
            (unsigned)port,
            fingerprint ? fingerprint : "(null)",
            ctx ? ctx->verifyCertificate : -1);

    if (ctx && !ctx->verifyCertificate) {
        return 2; // Accept for this session
    }
    if (ctx) {
        scrcpy_set_error(ctx, "RDP server TLS certificate verification failed");
    }
    return 0;
}

static DWORD scrcpy_verify_changed_certificate_ex(freerdp *instance,
                                                  const char *host,
                                                  UINT16 port,
                                                  const char *common_name,
                                                  const char *subject,
                                                  const char *issuer,
                                                  const char *new_fingerprint,
                                                  const char *old_subject,
                                                  const char *old_issuer,
                                                  const char *old_fingerprint,
                                                  DWORD flags) {
    (void)common_name;
    (void)subject;
    (void)issuer;
    (void)new_fingerprint;
    (void)old_subject;
    (void)old_issuer;
    (void)old_fingerprint;
    (void)flags;
    ScrcpyFreeRDPContext *ctx = instance ? (ScrcpyFreeRDPContext *)instance->context : NULL;
    RDP_LOG("VerifyChangedCertificateEx host=%s:%u verify=%d",
            host ? host : "(null)",
            (unsigned)port,
            ctx ? ctx->verifyCertificate : -1);

    if (ctx && !ctx->verifyCertificate) {
        return 2; // Accept for this session
    }
    if (ctx) {
        scrcpy_set_error(ctx, "RDP server TLS certificate changed");
    }
    return 0;
}

static BOOL scrcpy_authenticate_ex(freerdp *instance,
                                   char **username,
                                   char **password,
                                   char **domain,
                                   rdp_auth_reason reason) {
    (void)domain;
    ScrcpyFreeRDPContext *ctx = instance ? (ScrcpyFreeRDPContext *)instance->context : NULL;
    int hasUser = (username && *username && (*username)[0] != '\0') ? 1 : 0;
    int hasPass = (password && *password && (*password)[0] != '\0') ? 1 : 0;
    RDP_LOG("AuthenticateEx requested (reason=%d, hasUser=%d, hasPass=%d)",
            (int)reason, hasUser, hasPass);

    if (ctx) {
        scrcpy_set_error(ctx, "RDP authentication failed: please check username, password, and domain");
    }
    return FALSE;
}

// ============================================================================
// Public Pure-C Lifecycle & Operations API
// ============================================================================

ScrcpyFreeRDPBridge *ScrcpyFreeRDPBridgeCreate(const ScrcpyFreeRDPConfig *config,
                                               const ScrcpyFreeRDPCallbacks *callbacks,
                                               void *userData) {
    if (!config || !config->host || config->host[0] == '\0') {
        return NULL;
    }

    pthread_once(&g_addinOnce, scrcpy_register_static_addins_once);

    freerdp *instance = freerdp_new();
    if (!instance) {
        RDP_LOG("ERROR: freerdp_new() failed");
        return NULL;
    }

    instance->ContextSize = sizeof(ScrcpyFreeRDPContext);
    instance->PreConnect = scrcpy_pre_connect;
    instance->LoadChannels = scrcpy_load_channels;
    instance->PostConnect = scrcpy_post_connect;
    instance->PostDisconnect = scrcpy_post_disconnect;
    instance->VerifyCertificateEx = scrcpy_verify_certificate_ex;
    instance->VerifyChangedCertificateEx = scrcpy_verify_changed_certificate_ex;
    instance->AuthenticateEx = scrcpy_authenticate_ex;

    if (!freerdp_context_new(instance)) {
        RDP_LOG("ERROR: freerdp_context_new() failed");
        freerdp_free(instance);
        return NULL;
    }

    ScrcpyFreeRDPBridge *bridge = (ScrcpyFreeRDPBridge *)calloc(1, sizeof(ScrcpyFreeRDPBridge));
    if (!bridge) {
        freerdp_context_free(instance);
        freerdp_free(instance);
        return NULL;
    }

    ScrcpyFreeRDPContext *ctx = (ScrcpyFreeRDPContext *)instance->context;
    bridge->instance = instance;
    bridge->ctx = ctx;

    if (callbacks) {
        ctx->callbacks = *callbacks;
    }
    ctx->userData = userData;
    ctx->verifyCertificate = config->verifyCertificate ? 1 : 0;
    ctx->enableClipboardSync = config->enableClipboardSync ? 1 : 0;
    ctx->enableAudio = config->enableAudio ? 1 : 0;
    ctx->enableH264 = config->enableH264 ? 1 : 0;
    ctx->useTailscale = config->useTailscale ? 1 : 0;
    int sf = config->scaleFactor;
    if (sf < 100) sf = 100;
    if (sf > 500) sf = 500;
    ctx->targetScaleFactor = sf;

    ctx->stateLock = OS_UNFAIR_LOCK_INIT;
    ctx->gdiLock = OS_UNFAIR_LOCK_INIT;
    ctx->inputLock = OS_UNFAIR_LOCK_INIT;
    ctx->clipLock = OS_UNFAIR_LOCK_INIT;
    ctx->dispLock = OS_UNFAIR_LOCK_INIT;
    atomic_store(&ctx->stopping, 0);
    atomic_store(&ctx->postDisconnectHandled, 0);
    atomic_store(&ctx->tcpSocketFd, -1);
    atomic_store(&ctx->tcpIsLoopback, 0);
    atomic_store(&ctx->lastTcpRxBytes, 0);

    rdpSettings *settings = instance->context->settings;

    freerdp_settings_set_string(settings, FreeRDP_ServerHostname, config->host);
    freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, (UINT32)(config->port > 0 ? config->port : 3389));
    // Always use a clean ASCII <=15-char NetBIOS client hostname (iOS gethostname() can contain Unicode)
    freerdp_settings_set_string(settings, FreeRDP_ClientHostname, "iOS-Screen");

    if (config->configPath && config->configPath[0] != '\0') {
        freerdp_settings_set_string(settings, FreeRDP_ConfigPath, config->configPath);
    }
    if (config->username && config->username[0] != '\0') {
        freerdp_settings_set_string(settings, FreeRDP_Username, config->username);
    }
    if (config->password && config->password[0] != '\0') {
        freerdp_settings_set_string(settings, FreeRDP_Password, config->password);
    }
    if (config->domain && config->domain[0] != '\0') {
        freerdp_settings_set_string(settings, FreeRDP_Domain, config->domain);
    }

    // Security negotiation: NLA (CredSSP) / TLS / standard RDP; disable unsupported AAD/RDSTLS/Ext
    freerdp_settings_set_bool(settings, FreeRDP_NegotiateSecurityLayer, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_TlsSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_RdpSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_ExtSecurity, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RdstlsSecurity, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_AadSecurity, FALSE);
    freerdp_settings_set_uint32(settings, FreeRDP_TlsSecLevel, 0);
    freerdp_settings_set_bool(settings, FreeRDP_IgnoreCertificate, config->verifyCertificate ? FALSE : TRUE);

    // Pure TCP transport (reliable over both LAN and Tailscale libtsnet; avoids iOS UDP/DTLS issues)
    freerdp_settings_set_bool(settings, FreeRDP_SupportMultitransport, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_TcpKeepAlive, TRUE);
    freerdp_settings_set_uint32(settings, FreeRDP_TcpConnectTimeout, 15000);

    // Desktop geometry & DPI scaling (even dimensions required by MS-RDPBCGR / H.264)
    int w = config->desktopWidth & ~1;
    int h = config->desktopHeight & ~1;
    if (w < 640) w = 640;
    if (w > 4096) w = 4096;
    if (h < 480) h = 480;
    if (h > 4096) h = 4096;
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, (UINT32)w);
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, (UINT32)h);
    freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32);
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, (UINT32)ctx->targetScaleFactor);
    freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor,
                                (ctx->targetScaleFactor >= 180) ? 180 : ((ctx->targetScaleFactor >= 140) ? 140 : 100));

    freerdp_settings_set_bool(settings, FreeRDP_DisableWallpaper, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_AllowFontSmoothing, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_AllowDesktopComposition, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, TRUE);

    RDP_LOG("Session created for %s:%d (%dx%d @ %d%%, verifyCert=%d)",
            config->host, config->port > 0 ? config->port : 3389,
            w, h, ctx->targetScaleFactor, ctx->verifyCertificate);
    return bridge;
}

int ScrcpyFreeRDPBridgeConnect(ScrcpyFreeRDPBridge *bridge) {
    if (!bridge || !bridge->instance || !bridge->ctx) return 0;
    if (atomic_load(&bridge->ctx->stopping)) {
        RDP_LOG("Skipping freerdp_connect because session is already stopping");
        return 0;
    }
    wLog *rootLog = WLog_GetRoot();
    if (rootLog) WLog_SetLogLevel(rootLog, WLOG_DEBUG);
    RDP_LOG("Calling freerdp_connect...");
    BOOL ok = freerdp_connect(bridge->instance);
    if (!ok && rootLog) {
        WLog_SetLogLevel(rootLog, WLOG_INFO);
    }
    RDP_LOG("freerdp_connect returned %d (lastError=0x%08X)",
            ok ? 1 : 0,
            (unsigned)freerdp_get_last_error(&bridge->ctx->context));
    return ok ? 1 : 0;
}

static int scrcpy_is_loopback_peer_fd(int fd) {
    if (fd < 0) return 0;
    struct sockaddr_storage peer;
    socklen_t len = sizeof(peer);
    if (getpeername(fd, (struct sockaddr *)&peer, &len) != 0) {
        return 0;
    }
    if (peer.ss_family == AF_INET) {
        const struct sockaddr_in *in4 = (const struct sockaddr_in *)&peer;
        uint32_t addr = ntohl(in4->sin_addr.s_addr);
        return ((addr >> 24) == 127) ? 1 : 0;
    } else if (peer.ss_family == AF_INET6) {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)&peer;
        return IN6_IS_ADDR_LOOPBACK(&in6->sin6_addr) ? 1 : 0;
    }
    return 0;
}

static void scrcpy_detect_tcp_socket_from_handles(ScrcpyFreeRDPContext *ctx, HANDLE *handles, DWORD count) {
    if (!ctx || !handles || count == 0) return;
    if (atomic_load_explicit(&ctx->tcpSocketFd, memory_order_relaxed) >= 0) return;

#ifdef TCP_CONNECTION_INFO
    for (DWORD i = 0; i < count; i++) {
        int fd = GetEventFileDescriptor(handles[i]);
        if (fd < 0) continue;
        struct tcp_connection_info info;
        socklen_t len = sizeof(info);
        if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &len) == 0) {
            int loopback = scrcpy_is_loopback_peer_fd(fd);
            atomic_store_explicit(&ctx->tcpIsLoopback, loopback, memory_order_relaxed);
            atomic_store_explicit(&ctx->lastTcpRxBytes, (uint64_t)info.tcpi_rxbytes, memory_order_relaxed);
            atomic_store_explicit(&ctx->tcpSocketFd, fd, memory_order_release);
            RDP_LOG("Detected RDP TCP socket fd=%d (loopback=%d)", fd, loopback);
            return;
        }
    }
#else
    (void)scrcpy_is_loopback_peer_fd;
#endif
}

int ScrcpyFreeRDPBridgePollOnce(ScrcpyFreeRDPBridge *bridge, uint32_t timeoutMs) {
    if (!bridge || !bridge->ctx || !bridge->instance) return -1;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    if (atomic_load(&ctx->stopping)) return -1;
    if (freerdp_shall_disconnect_context(&ctx->context)) {
        return -1;
    }

    HANDLE handles[MAXIMUM_WAIT_OBJECTS];
    memset(handles, 0, sizeof(handles));
    DWORD count = freerdp_get_event_handles(&ctx->context, handles, MAXIMUM_WAIT_OBJECTS);
    if (count == 0) {
        return -1;
    }
    scrcpy_detect_tcp_socket_from_handles(ctx, handles, count);

    DWORD status = WaitForMultipleObjects(count, handles, FALSE, (DWORD)timeoutMs);
    if (status == WAIT_FAILED) {
        return -1;
    }
    if (atomic_load(&ctx->stopping)) {
        return -1;
    }
    if (status == WAIT_TIMEOUT) {
        return 0;
    }

    if (!freerdp_check_event_handles(&ctx->context)) {
        return -1;
    }
    if (freerdp_shall_disconnect_context(&ctx->context)) {
        return -1;
    }
    return 1;
}

void ScrcpyFreeRDPBridgeAbort(ScrcpyFreeRDPBridge *bridge) {
    if (!bridge || !bridge->ctx) return;
    atomic_store(&bridge->ctx->stopping, 1);
    atomic_store_explicit(&bridge->ctx->tcpSocketFd, -1, memory_order_release);
    freerdp_abort_connect_context(&bridge->ctx->context);
}

void ScrcpyFreeRDPBridgeDisconnectAndDestroy(ScrcpyFreeRDPBridge *bridge) {
    if (!bridge) return;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    freerdp *instance = bridge->instance;

    if (ctx) {
        atomic_store(&ctx->stopping, 1);
        atomic_store_explicit(&ctx->tcpSocketFd, -1, memory_order_release);
    }

    if (instance && ctx) {
        freerdp_abort_connect_context(&ctx->context);
        freerdp_disconnect(instance);
    }

    if (ctx) {
        os_unfair_lock_lock(&ctx->clipLock);
        free(ctx->pendingUTF16);
        ctx->pendingUTF16 = NULL;
        ctx->pendingUTF16Len = 0;
        free(ctx->pendingUTF8);
        ctx->pendingUTF8 = NULL;
        ctx->pendingUTF8Len = 0;
        os_unfair_lock_unlock(&ctx->clipLock);
    }

    if (instance) {
        freerdp_context_free(instance);
        freerdp_free(instance);
    }

    bridge->instance = NULL;
    bridge->ctx = NULL;
    free(bridge);
}

int ScrcpyFreeRDPBridgeWithFramebuffer(ScrcpyFreeRDPBridge *bridge,
                                       ScrcpyFreeRDPFramebufferVisitor visitor,
                                       void *visitorCtx) {
    if (!bridge || !bridge->ctx || !visitor) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    if (atomic_load(&ctx->stopping)) return 0;

    int called = 0;
    os_unfair_lock_lock(&ctx->gdiLock);
    rdpGdi *gdi = ctx->context.gdi;
    if (!atomic_load(&ctx->stopping) &&
        gdi && gdi->primary_buffer && gdi->width > 0 && gdi->height > 0 && gdi->stride > 0) {
        visitor(visitorCtx,
                (const uint8_t *)gdi->primary_buffer,
                (int)gdi->width,
                (int)gdi->height,
                (int)gdi->stride);
        called = 1;
    }
    os_unfair_lock_unlock(&ctx->gdiLock);
    return called;
}

int ScrcpyFreeRDPBridgeSendMouseEvent(ScrcpyFreeRDPBridge *bridge, uint16_t flags, uint16_t x, uint16_t y) {
    if (!bridge || !bridge->ctx) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    if (atomic_load(&ctx->stopping) || !ctx->context.input) return 0;

    os_unfair_lock_lock(&ctx->inputLock);
    BOOL ok = freerdp_input_send_mouse_event(ctx->context.input, flags, x, y);
    os_unfair_lock_unlock(&ctx->inputLock);
    return ok ? 1 : 0;
}

int ScrcpyFreeRDPBridgeSendExtendedMouseEvent(ScrcpyFreeRDPBridge *bridge, uint16_t flags, uint16_t x, uint16_t y) {
    if (!bridge || !bridge->ctx) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    if (atomic_load(&ctx->stopping) || !ctx->context.input) return 0;

    os_unfair_lock_lock(&ctx->inputLock);
    BOOL ok = freerdp_input_send_extended_mouse_event(ctx->context.input, flags, x, y);
    os_unfair_lock_unlock(&ctx->inputLock);
    return ok ? 1 : 0;
}

int ScrcpyFreeRDPBridgeSendKeyboardScancode(ScrcpyFreeRDPBridge *bridge, int isPressed, uint32_t rdpScancode) {
    if (!bridge || !bridge->ctx || rdpScancode == 0) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    if (atomic_load(&ctx->stopping) || !ctx->context.input) return 0;

    os_unfair_lock_lock(&ctx->inputLock);
    BOOL ok = freerdp_input_send_keyboard_event_ex(ctx->context.input,
                                                   isPressed ? TRUE : FALSE,
                                                   FALSE,
                                                   rdpScancode);
    os_unfair_lock_unlock(&ctx->inputLock);
    return ok ? 1 : 0;
}

int ScrcpyFreeRDPBridgeSendUnicodeCodeUnit(ScrcpyFreeRDPBridge *bridge, int isPressed, uint16_t utf16Unit) {
    if (!bridge || !bridge->ctx) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    if (atomic_load(&ctx->stopping) || !ctx->context.input) return 0;

    UINT16 flags = isPressed ? 0 : KBD_FLAGS_RELEASE;
    os_unfair_lock_lock(&ctx->inputLock);
    BOOL ok = freerdp_input_send_unicode_keyboard_event(ctx->context.input, flags, utf16Unit);
    os_unfair_lock_unlock(&ctx->inputLock);
    return ok ? 1 : 0;
}

int ScrcpyFreeRDPBridgeSendClipboardData(ScrcpyFreeRDPBridge *bridge,
                                         const uint8_t *utf16leData,
                                         size_t utf16leLen,
                                         const uint8_t *utf8Data,
                                         size_t utf8Len) {
    if (!bridge || !bridge->ctx || !utf16leData || utf16leLen == 0) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    if (atomic_load(&ctx->stopping)) return 0;

    uint8_t *newUTF16 = (uint8_t *)malloc(utf16leLen);
    if (!newUTF16) return 0;
    memcpy(newUTF16, utf16leData, utf16leLen);

    uint8_t *newUTF8 = NULL;
    if (utf8Data && utf8Len > 0) {
        newUTF8 = (uint8_t *)malloc(utf8Len);
        if (newUTF8) {
            memcpy(newUTF8, utf8Data, utf8Len);
        }
    }

    CliprdrClientContext *cliprdr = NULL;
    int ready = 0;

    os_unfair_lock_lock(&ctx->clipLock);
    free(ctx->pendingUTF16);
    ctx->pendingUTF16 = newUTF16;
    ctx->pendingUTF16Len = utf16leLen;
    free(ctx->pendingUTF8);
    ctx->pendingUTF8 = newUTF8;
    ctx->pendingUTF8Len = newUTF8 ? utf8Len : 0;
    cliprdr = ctx->cliprdr;
    ready = ctx->cliprdrReady;
    os_unfair_lock_unlock(&ctx->clipLock);

    if (!cliprdr || !ready || !cliprdr->ClientFormatList) {
        return 0;
    }

    CLIPRDR_FORMAT formats[2];
    memset(formats, 0, sizeof(formats));
    formats[0].formatId = CF_UNICODETEXT;
    formats[0].formatName = NULL;
    formats[1].formatId = CF_TEXT;
    formats[1].formatName = NULL;

    CLIPRDR_FORMAT_LIST list;
    memset(&list, 0, sizeof(list));
    list.common.msgType = CB_FORMAT_LIST;
    list.numFormats = 2;
    list.formats = formats;

    UINT rc = cliprdr->ClientFormatList(cliprdr, &list);
    return (rc == CHANNEL_RC_OK) ? 1 : 0;
}

int ScrcpyFreeRDPBridgeRequestDynamicResize(ScrcpyFreeRDPBridge *bridge, int width, int height, int scaleFactor) {
    if (!bridge || !bridge->ctx) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    if (atomic_load(&ctx->stopping)) return 0;

    // Hold dispLock across SendMonitorLayout so scrcpy_on_channel_disconnected
    // cannot return to FreeRDP and free ctx->disp while a layout PDU is being sent.
    os_unfair_lock_lock(&ctx->dispLock);
    DispClientContext *disp = ctx->disp;
    int ready = ctx->dispReady;
    if (!disp || !ready || !disp->SendMonitorLayout) {
        ctx->pendingResizeWidth = width;
        ctx->pendingResizeHeight = height;
        ctx->pendingResizeScale = scaleFactor;
        os_unfair_lock_unlock(&ctx->dispLock);
        RDP_LOG("DISP not ready yet (disp=%p ready=%d); queued resize %dx%d",
                (void *)disp, ready, width, height);
        return 0;
    }

    UINT rc = scrcpy_send_disp_layout(ctx, disp, width, height, scaleFactor);
    os_unfair_lock_unlock(&ctx->dispLock);
    return (rc == CHANNEL_RC_OK) ? 1 : 0;
}

int ScrcpyFreeRDPBridgeIsClipboardReady(ScrcpyFreeRDPBridge *bridge) {
    if (!bridge || !bridge->ctx) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    os_unfair_lock_lock(&ctx->clipLock);
    int ready = (ctx->cliprdr != NULL && ctx->cliprdrReady != 0) ? 1 : 0;
    os_unfair_lock_unlock(&ctx->clipLock);
    return ready;
}

int ScrcpyFreeRDPBridgeIsDisplayControlReady(ScrcpyFreeRDPBridge *bridge) {
    if (!bridge || !bridge->ctx) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    os_unfair_lock_lock(&ctx->dispLock);
    int ready = (ctx->disp != NULL && ctx->dispReady != 0) ? 1 : 0;
    os_unfair_lock_unlock(&ctx->dispLock);
    return ready;
}

int ScrcpyFreeRDPBridgeGetTCPStats(ScrcpyFreeRDPBridge *bridge,
                                   uint64_t *rxBytesOut,
                                   uint32_t *rttMsOut,
                                   int *isLoopbackOut) {
    if (!bridge || !bridge->ctx) return 0;
    ScrcpyFreeRDPContext *ctx = bridge->ctx;
    if (atomic_load(&ctx->stopping)) return 0;

    int fd = atomic_load_explicit(&ctx->tcpSocketFd, memory_order_acquire);
    int loopback = atomic_load_explicit(&ctx->tcpIsLoopback, memory_order_relaxed);
    if (isLoopbackOut) {
        *isLoopbackOut = loopback;
    }
    if (fd < 0) {
        return 0;
    }

#ifdef TCP_CONNECTION_INFO
    struct tcp_connection_info info;
    socklen_t len = sizeof(info);
    if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &len) == 0) {
        uint64_t rx = (uint64_t)info.tcpi_rxbytes;
        uint64_t prev = atomic_load_explicit(&ctx->lastTcpRxBytes, memory_order_relaxed);
        if (rx < prev) {
            rx = prev;
        } else {
            atomic_store_explicit(&ctx->lastTcpRxBytes, rx, memory_order_relaxed);
        }
        if (rxBytesOut) {
            *rxBytesOut = rx;
        }
        if (rttMsOut) {
            *rttMsOut = (uint32_t)info.tcpi_srtt;
        }
        return 1;
    }
#endif
    return 0;
}

ScrcpyFreeRDPErrorKind ScrcpyFreeRDPBridgeGetLastError(ScrcpyFreeRDPBridge *bridge,
                                                       char *detailBuf,
                                                       size_t detailBufSize) {
    if (detailBuf && detailBufSize > 0) {
        detailBuf[0] = '\0';
    }
    if (!bridge || !bridge->ctx) {
        return ScrcpyFreeRDPErrorNone;
    }
    ScrcpyFreeRDPContext *ctx = bridge->ctx;

    os_unfair_lock_lock(&ctx->stateLock);
    if (ctx->lastErrorReason[0] != '\0') {
        if (detailBuf && detailBufSize > 0) {
            strlcpy(detailBuf, ctx->lastErrorReason, detailBufSize);
        }
        os_unfair_lock_unlock(&ctx->stateLock);
        return ScrcpyFreeRDPErrorCustom;
    }
    os_unfair_lock_unlock(&ctx->stateLock);

    UINT32 err = freerdp_get_last_error(&ctx->context);
    if (err == FREERDP_ERROR_NONE) {
        return ScrcpyFreeRDPErrorNone;
    }

    if (err == FREERDP_ERROR_AUTHENTICATION_FAILED
#ifdef FREERDP_ERROR_CONNECT_LOGON_FAILURE
        || err == FREERDP_ERROR_CONNECT_LOGON_FAILURE
#endif
#ifdef FREERDP_ERROR_CONNECT_WRONG_PASSWORD
        || err == FREERDP_ERROR_CONNECT_WRONG_PASSWORD
#endif
    ) {
        return ScrcpyFreeRDPErrorAuthFailed;
    }

#ifdef FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT
    if (err == FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT) {
        return ScrcpyFreeRDPErrorAccountLocked;
    }
#endif

#ifdef FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED
    if (err == FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED) {
        return ScrcpyFreeRDPErrorPasswordExpired;
    }
#endif

    if (err == FREERDP_ERROR_TLS_CONNECT_FAILED
#ifdef FREERDP_ERROR_CONNECT_TRANSPORT_FAILED
        || err == FREERDP_ERROR_CONNECT_TRANSPORT_FAILED
#endif
    ) {
        return ScrcpyFreeRDPErrorTransportFailed;
    }

    if (err == FREERDP_ERROR_DNS_NAME_NOT_FOUND) {
        return ScrcpyFreeRDPErrorDNSNotFound;
    }

    if (err == FREERDP_ERROR_SECURITY_NEGO_CONNECT_FAILED) {
        return ScrcpyFreeRDPErrorSecurityNegoFailed;
    }

    const char *desc = freerdp_get_last_error_string(err);
    if (desc && desc[0] != '\0' && detailBuf && detailBufSize > 0) {
        strlcpy(detailBuf, desc, detailBufSize);
        return ScrcpyFreeRDPErrorGeneric;
    }
    return ScrcpyFreeRDPErrorNone;
}
