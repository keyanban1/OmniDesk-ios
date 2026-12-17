//
//  ScrcpyVNCRuntime.m
//  VNCClient
//
//  Created by Ethan on 6/28/25.
//

#import "ScrcpyVNCRuntime.h"
#import "ScrcpyCommon.h"
#import "ScrcpyConstants.h"
#import <SDL3/SDL.h>
#import <rfb/rfbclient.h>
#if defined(__LITTLE_ENDIAN__) && defined(LIBVNCSERVER_WORDS_BIGENDIAN)
#error "LIBVNCSERVER_WORDS_BIGENDIAN must not be defined on little-endian iOS (causes yellow screen in Tight decoder)"
#endif
#import <arpa/inet.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <sys/socket.h>
#import <objc/runtime.h>
#import <math.h>
#import <stdatomic.h>
#import <unistd.h>
#import "ScrcpyVNCClient.h"
#import <stdarg.h>
#import <os/lock.h>
#import <CoreGraphics/CoreGraphics.h>

// ============================================================================
// libvncclient 失败原因捕获
// ============================================================================
// libvncclient 通过全局函数指针 rfbClientLog / rfbClientErr 输出诊断信息，
// 其中包含连接/认证失败的具体原因（例如 "VNC connection failed: password
// check failed!" 或 "VNC authentication failed - too many tries"）。默认实现
// 只写到 stderr，上层看不到。这里安装一个捕获钩子，保留最近一条原因字符串，
// 供 rfbInitClient 失败后归类成面向用户的提示。

static char g_lastFailureReason[512] = {0};
static os_unfair_lock g_reasonLock = OS_UNFAIR_LOCK_INIT;
static rfbClientLogProc g_originalClientLog = NULL;
static rfbClientLogProc g_originalClientErr = NULL;

static void VNCRuntimeCaptureLog(const char *format, va_list args) {
    char line[512];
    vsnprintf(line, sizeof(line), format, args);

    // 跳过明确成功的认证/连接日志（如 "VNC authentication succeeded"），避免误报为认证失败
    if (strstr(line, "succeeded") || strstr(line, "Succeeded")) {
        return;
    }

    // 只保留看起来像失败或服务端断连原因的行，避免被后续正常日志覆盖。
    if (strstr(line, "failed") || strstr(line, "Failed") ||
        strstr(line, "rejected") || strstr(line, "refused") ||
        strstr(line, "too many") || strstr(line, "closed connection") ||
        strstr(line, "server closed") || strstr(line, "Connection reset") ||
        strstr(line, "authentication")) {
        os_unfair_lock_lock(&g_reasonLock);
        strlcpy(g_lastFailureReason, line, sizeof(g_lastFailureReason));
        os_unfair_lock_unlock(&g_reasonLock);
    }
}

static void VNCRuntimeClientLogHook(const char *format, ...) {
    va_list args;
    va_start(args, format);
    VNCRuntimeCaptureLog(format, args);
    va_end(args);
    if (g_originalClientLog) {
        va_start(args, format);
        // 转发到原始实现以保留控制台日志。
        char buf[1024];
        vsnprintf(buf, sizeof(buf), format, args);
        va_end(args);
        g_originalClientLog("%s", buf);
    }
}

static void VNCRuntimeClientErrHook(const char *format, ...) {
    va_list args;
    va_start(args, format);
    VNCRuntimeCaptureLog(format, args);
    va_end(args);
    if (g_originalClientErr) {
        va_start(args, format);
        char buf[1024];
        vsnprintf(buf, sizeof(buf), format, args);
        va_end(args);
        g_originalClientErr("%s", buf);
    }
}

void VNCRuntimeInstallLogCapture(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        g_originalClientLog = rfbClientLog;
        g_originalClientErr = rfbClientErr;
        rfbClientLog = VNCRuntimeClientLogHook;
        rfbClientErr = VNCRuntimeClientErrHook;
    });
}

void VNCRuntimeResetLastFailureReason(void) {
    os_unfair_lock_lock(&g_reasonLock);
    g_lastFailureReason[0] = 0;
    os_unfair_lock_unlock(&g_reasonLock);
}

NSString *VNCRuntimeLocalizedFailureReason(void) {
    char reason[512];
    os_unfair_lock_lock(&g_reasonLock);
    strlcpy(reason, g_lastFailureReason, sizeof(reason));
    os_unfair_lock_unlock(&g_reasonLock);

    if (reason[0] == 0) {
        return nil;
    }

    // 归类到面向用户的提示。匹配 libvncclient 的原文（rfbproto.c）。
    if (strstr(reason, "closed connection") || strstr(reason, "server closed")) {
        return NSLocalizedString(@"VNC server closed connection", nil);
    }
    if (strstr(reason, "password check failed")) {
        return NSLocalizedString(@"Authentication failed: incorrect VNC password", nil);
    }
    if (strstr(reason, "too many tries") || strstr(reason, "Too many security failures")) {
        return NSLocalizedString(@"Authentication failed: too many attempts, please retry later", nil);
    }
    if ((strstr(reason, "authentication failed") || strstr(reason, "authentication")) &&
        !strstr(reason, "succeeded") && !strstr(reason, "Succeeded")) {
        return NSLocalizedString(@"VNC authentication failed", nil);
    }
    if (strstr(reason, "refused") || strstr(reason, "rejected")) {
        return NSLocalizedString(@"Connection refused by the VNC server", nil);
    }
    // 服务器回传了具体原因（"VNC connection failed: <reason>"），原样附带。
    char *sep = strstr(reason, "failed: ");
    if (sep) {
        NSString *detail = [[NSString stringWithUTF8String:sep + strlen("failed: ")]
                            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (detail.length > 0) {
            return [NSString stringWithFormat:NSLocalizedString(@"Connection failed: %@", nil), detail];
        }
    }
    return nil;
}

// 光标边缘跟随常量定义
static const int CURSOR_EDGE_THRESHOLD = 20;     // 边缘阈值（像素）- 光标距离屏幕边缘多近时触发跟随
static const int CURSOR_FOLLOW_DISTANCE = 60;    // 边缘跟随移动距离 - 增加以更快追赶快速移动的光标
static const int CURSOR_FOLLOW_COOLDOWN = 1;     // 冷却时间（帧数）- 降低为1帧以实现更快响应

// 快速移动时的追赶常量
static const int CURSOR_FAST_FOLLOW_MULTIPLIER = 3;  // 光标超出边界时的追赶倍数
static const int CURSOR_MAX_FOLLOW_DISTANCE = 200;   // 单次最大追赶距离

// 旧版本的常量定义（用于旧函数，后续将移除）
static const int CURSOR_FOLLOW_SPEED = 8;        // 每帧移动速度（像素）- 平滑连续移动
static const float CURSOR_FOLLOW_ACCELERATION = 1.5f; // 加速系数 - 距离边缘越近移动越快

// 光标位置跟踪变量 - 用于检测移动方向和防振荡
static int g_lastScreenMouseX = -1;
static int g_lastScreenMouseY = -1;
static int g_lastRemoteMouseX = -1;   // 上次的远程鼠标X坐标
static int g_lastRemoteMouseY = -1;   // 上次的远程鼠标Y坐标
static int g_lastViewOffsetX = 0;
static int g_lastViewOffsetY = 0;
static int g_edgeFollowCooldown = 0;  // 防振荡冷却计数器
static BOOL g_mouseMovedThisFrame = NO;  // 标记本帧是否由于鼠标移动产生位置变化
static BOOL g_mouseIsMoving = NO;     // 标记鼠标是否正在移动
static BOOL g_mouseJustStopped = NO;  // 标记鼠标是否刚刚停止移动（用于边界情况）
static int g_mouseStopCounter = 0;    // 鼠标停止移动计数器
static const int MOUSE_STOP_THRESHOLD = 3;  // 鼠标停止移动阈值（帧数）
static _Atomic int64_t g_lastLocalPointerInputMs = 0; // 最近一次本地指针操作时间戳（毫秒）

static inline int64_t VNCRuntimeNowMs(void) {
    return (int64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
}

void VNCRuntimeNoteLocalPointerActivity(void) {
    atomic_store_explicit(&g_lastLocalPointerInputMs, VNCRuntimeNowMs(), memory_order_relaxed);
}

// ============================================================================
// VNC渲染优化 - 基于libVNC SDLvncviewer示例和Metal/iOS最佳实践
// ============================================================================
//
// 关键优化策略：
// 1. 参考libVNC官方示例：update()回调应该简单直接，立即更新纹理并渲染
// 2. SDL_UpdateTexture在已有像素数据时比SDL_LockTexture更快（减少一次拷贝）
// 3. 使用dispatch_async避免阻塞VNC消息循环，但需要拷贝像素数据到缓冲区
// 4. 帧合并：多个小矩形更新合并为一次RenderPresent调用
//
// 参考资料：
// - https://libvnc.github.io/doc/html/_s_d_lvncviewer_8c-example.html
// - https://developer.apple.com/library/archive/documentation/3DDrawing/Conceptual/MTLBestPracticesGuide/
// ============================================================================

// ============================================================================
// 渲染策略 - 主线程纹理更新 + 同步呈现
// ============================================================================
//
// Metal/SDL要求：
// - SDL_UpdateTexture必须在主线程调用（Metal命令缓冲区不是线程安全的）
// - SDL_RenderPresent也必须在主线程调用
//
// 新策略：
// 1. GotFrameBufferUpdate复制像素数据，然后dispatch到主线程更新纹理
// 2. 使用dispatch_sync确保所有纹理更新在FinishedFrameBufferUpdate前完成
// 3. FinishedFrameBufferUpdate在主线程触发呈现
//
// 关键：使用信号量确保所有纹理更新完成后才呈现
// ============================================================================

// 帧更新计数器与单帧脏区域合并状态（消除逐矩形 dispatch_sync 乒乓）
static _Atomic int g_frameUpdateCount = 0;
static _Atomic int g_pendingUploadRects = 0;
static os_unfair_lock g_dirtyRectLock = OS_UNFAIR_LOCK_INIT;
static BOOL g_hasDirtyRect = NO;
static int g_dirtyMinX = 0;
static int g_dirtyMinY = 0;
static int g_dirtyMaxX = 0;
static int g_dirtyMaxY = 0;
static BOOL g_deferredPresentScheduled = NO;
static _Atomic int g_vncAdaptiveTier = 0;
// 画质模式偏好：-1 = 自动, 0 = 高清, 1 = 均衡, 2 = 省流
static _Atomic int g_vncQualityModePref = -1;
// 当前活跃 VNC TCP socket fd 及是否为回环地址（Tailscale 本地转发代理）
static _Atomic int g_vncActiveSocketFd = -1;
static _Atomic int g_vncSocketIsLoopback = 0;
static _Atomic uint64_t g_vncLastTcpRxBytes = 0;
// 远程鼠标在屏幕上的归一化 Y 比例（x10000 整数存储，-1 表示暂无）
static _Atomic int g_vncCursorScreenYRatioX10000 = -1;
// 底部被系统键盘 + VNC 快捷工具栏遮挡的高度占比（x10000 整数存储，0 表示键盘关闭）
static _Atomic int g_vncKeyboardCoveredRatioX10000 = 0;
// 鼠标灵敏度与滚动速度（x100 整数存储，实时热生效）
static _Atomic int g_vncMouseSensitivityX100 = 100;
static _Atomic int g_vncScrollSpeedX100 = 100;
// 当前缩放倍数与最大缩放倍数（x1000 整数存储，供手势层同步 Fill 初始缩放）
static _Atomic int g_vncCurrentZoomScaleX1000 = 1000;
static _Atomic int g_vncMaxZoomScaleX1000 = 6000;

NSString * const ScrcpyVNCQualityModeDidChangeNotification = @"ScrcpyVNCQualityModeDidChangeNotification";

static NSString * const kVNCDisplayModeDefaultsKey = @"settings.vnc.display_mode";
static NSString * const kVNCMouseSensitivityDefaultsKey = @"settings.vnc.mouse_sensitivity";
static NSString * const kVNCScrollSpeedDefaultsKey = @"settings.vnc.scroll_speed";
static NSString * const kVNCQualityModeDefaultsKey = @"settings.vnc.quality_mode";

static void VNCRuntimeEnsureInputPrefsLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if ([defaults objectForKey:kVNCMouseSensitivityDefaultsKey] != nil) {
            float s = [defaults floatForKey:kVNCMouseSensitivityDefaultsKey];
            s = fmaxf(0.4f, fminf(3.0f, s));
            atomic_store_explicit(&g_vncMouseSensitivityX100, (int)lroundf(s * 100.0f), memory_order_relaxed);
        }
        if ([defaults objectForKey:kVNCScrollSpeedDefaultsKey] != nil) {
            float v = [defaults floatForKey:kVNCScrollSpeedDefaultsKey];
            v = fmaxf(0.4f, fminf(3.0f, v));
            atomic_store_explicit(&g_vncScrollSpeedX100, (int)lroundf(v * 100.0f), memory_order_relaxed);
        }
        if ([defaults objectForKey:kVNCQualityModeDefaultsKey] != nil) {
            NSInteger rawMode = [defaults integerForKey:kVNCQualityModeDefaultsKey];
            int clampedMode = (rawMode < -1) ? -1 : ((rawMode > 2) ? 2 : (int)rawMode);
            atomic_store_explicit(&g_vncQualityModePref, clampedMode, memory_order_relaxed);
            if (clampedMode >= 0) {
                atomic_store_explicit(&g_vncAdaptiveTier, clampedMode, memory_order_relaxed);
            }
        }
    });
}

static BOOL VNCRuntimeIsLoopbackPeerSocket(int fd) {
    if (fd < 0) { return NO; }
    struct sockaddr_storage peer;
    socklen_t len = sizeof(peer);
    if (getpeername(fd, (struct sockaddr *)&peer, &len) != 0) {
        return NO;
    }
    if (peer.ss_family == AF_INET) {
        const struct sockaddr_in *in4 = (const struct sockaddr_in *)&peer;
        uint32_t addr = ntohl(in4->sin_addr.s_addr);
        return ((addr >> 24) == 127);
    } else if (peer.ss_family == AF_INET6) {
        const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)&peer;
        return IN6_IS_ADDR_LOOPBACK(&in6->sin6_addr) ? YES : NO;
    }
    return NO;
}

void VNCRuntimeSetActiveSocketFd(int fd) {
    if (fd < 0) {
        atomic_store_explicit(&g_vncActiveSocketFd, -1, memory_order_release);
        atomic_store_explicit(&g_vncSocketIsLoopback, 0, memory_order_relaxed);
        return;
    }
    BOOL loopback = VNCRuntimeIsLoopbackPeerSocket(fd);
    atomic_store_explicit(&g_vncSocketIsLoopback, loopback ? 1 : 0, memory_order_relaxed);
    atomic_store_explicit(&g_vncLastTcpRxBytes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vncActiveSocketFd, fd, memory_order_release);
}

BOOL VNCRuntimeQueryTCPStats(uint64_t *rxBytesOut, uint32_t *rttMsOut, BOOL *isLoopbackOut) {
    int fd = atomic_load_explicit(&g_vncActiveSocketFd, memory_order_acquire);
    BOOL loopback = atomic_load_explicit(&g_vncSocketIsLoopback, memory_order_relaxed) != 0;
    if (isLoopbackOut) {
        *isLoopbackOut = loopback;
    }
    if (fd < 0) {
        return NO;
    }
#ifdef TCP_CONNECTION_INFO
    struct tcp_connection_info info;
    socklen_t len = sizeof(info);
    if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &info, &len) == 0) {
        uint64_t rx = (uint64_t)info.tcpi_rxbytes;
        uint64_t prev = atomic_load_explicit(&g_vncLastTcpRxBytes, memory_order_relaxed);
        if (rx < prev) {
            rx = prev;
        } else {
            atomic_store_explicit(&g_vncLastTcpRxBytes, rx, memory_order_relaxed);
        }
        if (rxBytesOut) {
            *rxBytesOut = rx;
        }
        if (rttMsOut) {
            *rttMsOut = (uint32_t)info.tcpi_srtt;
        }
        return YES;
    }
#endif
    return NO;
}

int VNCRuntimeGetQualityModePreference(void) {
    VNCRuntimeEnsureInputPrefsLoaded();
    return atomic_load_explicit(&g_vncQualityModePref, memory_order_relaxed);
}

void VNCRuntimeSetQualityModePreference(int mode) {
    VNCRuntimeEnsureInputPrefsLoaded();
    int clamped = (mode < -1) ? -1 : ((mode > 2) ? 2 : mode);
    atomic_store_explicit(&g_vncQualityModePref, clamped, memory_order_relaxed);
    [[NSUserDefaults standardUserDefaults] setInteger:clamped forKey:kVNCQualityModeDefaultsKey];
    if (clamped >= 0) {
        atomic_store_explicit(&g_vncAdaptiveTier, clamped, memory_order_relaxed);
    } else {
        atomic_store_explicit(&g_vncAdaptiveTier, 0, memory_order_relaxed);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:ScrcpyVNCQualityModeDidChangeNotification
                                                            object:nil
                                                          userInfo:@{@"mode": @(clamped)}];
    });
}

BOOL VNCRuntimeIsFillDisplayMode(void) {
    NSString *mode = [[NSUserDefaults standardUserDefaults] stringForKey:kVNCDisplayModeDefaultsKey];
    if (mode.length == 0) {
        return YES; // 默认填满屏幕
    }
    return ![mode isEqualToString:@"fit"];
}

static inline float VNCRuntimeComputeFitScale(float renderW, float renderH, float texW, float texH) {
    if (texW <= 0.0f || texH <= 0.0f) { return 1.0f; }
    return fminf(renderW / texW, renderH / texH);
}

static inline float VNCRuntimeComputeFillZoomMultiplier(float renderW, float renderH, float texW, float texH) {
    if (texW <= 0.0f || texH <= 0.0f) { return 1.0f; }
    float sx = renderW / texW;
    float sy = renderH / texH;
    float fitScale = fminf(sx, sy);
    float fillScale = fmaxf(sx, sy);
    if (fitScale <= 0.0001f) { return 1.0f; }
    return fmaxf(1.0f, fillScale / fitScale);
}

static inline void VNCRuntimeEnsureInitialZoomApplied(ScrcpyVNCClient *vncClient, float renderW, float renderH, float texW, float texH) {
    float fillZoom = VNCRuntimeComputeFillZoomMultiplier(renderW, renderH, texW, texH);
    float maxZoom = fmaxf(6.0f, fillZoom * 2.5f);
    atomic_store_explicit(&g_vncMaxZoomScaleX1000, (int)lroundf(maxZoom * 1000.0f), memory_order_relaxed);
    if (!vncClient.hasAppliedInitialDisplayMode) {
        vncClient.hasAppliedInitialDisplayMode = YES;
        float initZoom = VNCRuntimeIsFillDisplayMode() ? fillZoom : 1.0f;
        vncClient.currentZoomScale = initZoom;
        vncClient.zoomCenterX = 0.5;
        vncClient.zoomCenterY = 0.5;
        vncClient.hasSmoothOrigin = NO;
        vncClient.viewOffsetX = 0;
        vncClient.viewOffsetY = 0;
    }
    float curZoom = fmaxf(1.0f, (float)vncClient.currentZoomScale);
    atomic_store_explicit(&g_vncCurrentZoomScaleX1000, (int)lroundf(curZoom * 1000.0f), memory_order_relaxed);
}

float VNCRuntimeGetCurrentZoomScale(void) {
    int raw = atomic_load_explicit(&g_vncCurrentZoomScaleX1000, memory_order_relaxed);
    return fmaxf(1.0f, (float)raw / 1000.0f);
}

float VNCRuntimeGetMaxZoomScale(void) {
    int raw = atomic_load_explicit(&g_vncMaxZoomScaleX1000, memory_order_relaxed);
    return fmaxf(4.0f, (float)raw / 1000.0f);
}

static inline void VNCRuntimeRecordCursorScreenY(int cursorScreenY, float renderHeight) {
    if (renderHeight > 1.0f) {
        float ratio = fmaxf(0.0f, fminf(1.0f, (float)cursorScreenY / renderHeight));
        atomic_store_explicit(&g_vncCursorScreenYRatioX10000, (int)lroundf(ratio * 10000.0f), memory_order_relaxed);
    }
}

float VNCRuntimeGetCursorScreenYRatio(void) {
    int raw = atomic_load_explicit(&g_vncCursorScreenYRatioX10000, memory_order_relaxed);
    return (raw < 0) ? -1.0f : ((float)raw / 10000.0f);
}

static inline float VNCRuntimeKeyboardCoveredHeight(float renderHeight) {
    if (renderHeight <= 1.0f) {
        return 0.0f;
    }
    int raw = atomic_load_explicit(&g_vncKeyboardCoveredRatioX10000, memory_order_relaxed);
    if (raw <= 0) {
        return 0.0f;
    }
    float ratio = fmaxf(0.0f, fminf(0.78f, (float)raw / 10000.0f));
    return ratio * renderHeight;
}

float VNCRuntimeGetMouseSensitivity(void) {
    VNCRuntimeEnsureInputPrefsLoaded();
    int raw = atomic_load_explicit(&g_vncMouseSensitivityX100, memory_order_relaxed);
    return fmaxf(0.4f, fminf(3.0f, (float)raw / 100.0f));
}

void VNCRuntimeSetMouseSensitivity(float sensitivity) {
    VNCRuntimeEnsureInputPrefsLoaded();
    float clamped = fmaxf(0.4f, fminf(3.0f, sensitivity));
    atomic_store_explicit(&g_vncMouseSensitivityX100, (int)lroundf(clamped * 100.0f), memory_order_relaxed);
    [[NSUserDefaults standardUserDefaults] setFloat:clamped forKey:kVNCMouseSensitivityDefaultsKey];
}

float VNCRuntimeGetScrollSpeed(void) {
    VNCRuntimeEnsureInputPrefsLoaded();
    int raw = atomic_load_explicit(&g_vncScrollSpeedX100, memory_order_relaxed);
    return fmaxf(0.4f, fminf(3.0f, (float)raw / 100.0f));
}

void VNCRuntimeSetScrollSpeed(float speed) {
    VNCRuntimeEnsureInputPrefsLoaded();
    float clamped = fmaxf(0.4f, fminf(3.0f, speed));
    atomic_store_explicit(&g_vncScrollSpeedX100, (int)lroundf(clamped * 100.0f), memory_order_relaxed);
    [[NSUserDefaults standardUserDefaults] setFloat:clamped forKey:kVNCScrollSpeedDefaultsKey];
}

// 渲染呈现节流 - 限制SDL_RenderPresent与光标独立重绘频率以兼顾流畅与低发热
static CFAbsoluteTime g_lastPresentTime = 0;
static const CFAbsoluteTime kMinPresentInterval = 1.0 / 30.0;  // 30fps 桌面渲染上限
static CFAbsoluteTime g_lastCursorRenderTime = 0;
static const CFAbsoluteTime kMinCursorRenderInterval = 1.0 / 45.0;  // 光标重绘上限 45fps（避免触控滑动时 120Hz 全屏重绘）

// 渲染串行队列 - 仅用于呈现操作
static dispatch_queue_t g_renderQueue = NULL;

// 渲染锁 - 防止同时进行VNC帧渲染和光标渲染导致Metal阻塞
static _Atomic int g_presentInProgress = 0;

// 保存SDL渲染对象与当前活跃 VNC 客户端（弱引用，防循环引用）用于强制重渲染与键盘可视区域联动
static SDL_Renderer* g_savedRenderer = NULL;
static SDL_Texture* g_savedTexture = NULL;
static SDL_Window* g_savedWindow = NULL;
__weak static ScrcpyVNCClient* g_savedVNCClient = nil;

// 纹理尺寸
static int g_textureWidth = 0;
static int g_textureHeight = 0;

static dispatch_queue_t VNCGetRenderQueue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 创建目标为主线程的串行队列
        g_renderQueue = dispatch_queue_create("com.scrcpy.vnc.render", DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(g_renderQueue, dispatch_get_main_queue());
    });
    return g_renderQueue;
}


// 前向声明
void VNCRuntimeDrawMacOSCursor(SDL_Renderer* renderer, int x, int y, float scale);
void VNCRuntimeSetMouseMoved(void);
static void VNCRuntimeCheckCursorEdgeFollow(ScrcpyVNCClient* vncClient, int screenMouseX, int screenMouseY,
                                          int remoteMouseX, int remoteMouseY,
                                          int renderWidth, int renderHeight,
                                          int topSafeInset, int visibleBottom,
                                          int* offsetX, int* offsetY,
                                          int scaledWidth, int scaledHeight, int textureWidth, int textureHeight, float finalScale);

// 计算顶部灵动岛/刘海安全区高度（渲染逻辑坐标系，横屏或无刘海设备自动返回 0）
static inline float VNCRuntimeTopSafeInset(SDL_Window *sdlWindow, float renderHeight) {
    if (!sdlWindow || renderHeight <= 1.0f) {
        return 0.0f;
    }
    SDL_PropertiesID props = SDL_GetWindowProperties(sdlWindow);
    UIWindow *uiWindow = (__bridge UIWindow *)SDL_GetPointerProperty(props, SDL_PROP_WINDOW_UIKIT_WINDOW_POINTER, NULL);
    if (!uiWindow) {
        return 0.0f;
    }
    CGFloat topInset = uiWindow.safeAreaInsets.top;
    if (topInset < 24.0) {
        return 0.0f;
    }
    CGFloat winH = uiWindow.bounds.size.height;
    float scaleToRender = (winH > 1.0) ? (renderHeight / (float)winH) : 1.0f;
    // 额外预留 4pt 呼吸间距，确保网页标签/窗口标题栏完整露出在灵动岛下方
    return fminf(renderHeight * 0.18f, (float)(topInset + 4.0) * scaleToRender);
}

// 连续更新相关的前向声明
static rfbBool VNCRuntimeHandleServerMessage(rfbClient* client, rfbServerToClientMsg* message);
static rfbBool (*originalHandleRFBServerMessage)(rfbClient* client) = NULL;

/**
 * 按网络档位下发 RFB SetEncodings（不改变 PixelFormat，运行中切换零断连风险）
 * tier: 0 = 高清 (HD), 1 = 均衡 (Balanced), 2 = 省流/弱网 (LowBW)
 */
rfbBool VNCRuntimeSendAdaptiveEncodings(rfbClient* client, int tier, int baseCompressLevel) {
    if (!client || client->sock == RFB_INVALID_SOCKET) {
        return FALSE;
    }

    int clampedTier = (tier < 0) ? 0 : ((tier > 2) ? 2 : tier);
    // 重要：zlib 压缩等级 6~9 在服务端压缩整屏耗时是 level 1~2 的 5~10 倍（单帧可卡 1~2 秒），
    // 而压缩率提升微乎其微。默认统一控制在低延迟档 1~2（用户显式选 maximum 时封顶 4~5）。
    int effectiveCompress = 2;
    if (baseCompressLevel <= 0) {
        effectiveCompress = 0;
    } else if (baseCompressLevel <= 3) {
        effectiveCompress = baseCompressLevel;
    } else if (baseCompressLevel >= 9) {
        effectiveCompress = (clampedTier == 0) ? 4 : 5;
    } else {
        effectiveCompress = (clampedTier == 0) ? 1 : 2;
    }

    client->appData.compressLevel = effectiveCompress;

    uint32_t encodings[20];
    int numEncodings = 0;

    // CopyRect 永远排第一：滚屏/拖动窗口仅传输几十字节
    encodings[numEncodings++] = rfbEncodingCopyRect;

#ifdef LIBVNCSERVER_HAVE_LIBJPEG
    // 已启用 libjpeg-turbo：Tight + JPEG 对大面积网页/图片/切换窗口可压缩 10~20 倍，彻底解决大面积刷新卡顿
    client->appData.enableJPEG = TRUE;
    int userQuality = client->appData.qualityLevel;
    if (userQuality < 0 || userQuality > 9) {
        userQuality = 6;
    }
    int effectiveQuality = userQuality;
    if (clampedTier == 0) {
        effectiveQuality = (userQuality < 5) ? userQuality : MIN(8, MAX(6, userQuality));
    } else if (clampedTier == 1) {
        effectiveQuality = MIN(userQuality, 4);
    } else {
        effectiveQuality = MIN(userQuality, 2);
    }

    encodings[numEncodings++] = rfbEncodingTight;
    encodings[numEncodings++] = rfbEncodingZRLE;
    encodings[numEncodings++] = rfbEncodingZlib;
    if (clampedTier == 0) {
        encodings[numEncodings++] = rfbEncodingHextile;
    }
    encodings[numEncodings++] = rfbEncodingRaw;
    encodings[numEncodings++] = (uint32_t)(rfbEncodingCompressLevel0 + effectiveCompress);
    encodings[numEncodings++] = (uint32_t)(rfbEncodingQualityLevel0 + effectiveQuality);
#else
    // 无 JPEG 回退路径：始终把 24-bit CPIXEL 的 ZRLE 排在 32-bit Zlib 前面，避免浪费带宽与 CPU
    client->appData.enableJPEG = FALSE;
    encodings[numEncodings++] = rfbEncodingZRLE;
    encodings[numEncodings++] = rfbEncodingZlib;
    if (clampedTier == 0) {
        encodings[numEncodings++] = rfbEncodingHextile;
    }
    encodings[numEncodings++] = rfbEncodingRaw;
    encodings[numEncodings++] = (uint32_t)(rfbEncodingCompressLevel0 + effectiveCompress);
#endif

    encodings[numEncodings++] = rfbEncodingXCursor;
    encodings[numEncodings++] = rfbEncodingRichCursor;
    encodings[numEncodings++] = rfbEncodingPointerPos;
    encodings[numEncodings++] = rfbEncodingLastRect;
    encodings[numEncodings++] = rfbEncodingNewFBSize;
#ifdef rfbEncodingExtendedClipboard
    // LibVNCServer 0.9.15+ Extended Clipboard (UTF-8)：完整支持 Windows/macOS/Linux 双向中文/Emoji 剪贴板同步
    encodings[numEncodings++] = rfbEncodingExtendedClipboard;
#endif

    rfbSetEncodingsMsg msg;
    msg.type = rfbSetEncodings;
    msg.pad = 0;
    msg.nEncodings = htons((uint16_t)numEncodings);

    if (!WriteToRFBServer(client, (char *)&msg, sz_rfbSetEncodingsMsg)) {
        NSLog(@"❌ [ScrcpyVNCClient] Failed to send adaptive SetEncodings header (tier=%d)", clampedTier);
        return FALSE;
    }

    uint32_t wireEncodings[20];
    for (int i = 0; i < numEncodings; i++) {
        wireEncodings[i] = htonl(encodings[i]);
    }
    if (!WriteToRFBServer(client, (char *)wireEncodings, numEncodings * (int)sizeof(uint32_t))) {
        NSLog(@"❌ [ScrcpyVNCClient] Failed to send adaptive SetEncodings payload (tier=%d)", clampedTier);
        return FALSE;
    }

#ifdef LIBVNCSERVER_HAVE_LIBJPEG
    NSLog(@"🎛️ [ScrcpyVNCClient] Applied adaptive encodings (Tight+JPEG): tier=%d, compressLevel=%d, qualityLevel=%d",
          clampedTier, effectiveCompress, effectiveQuality);
#else
    NSLog(@"🎛️ [ScrcpyVNCClient] Applied adaptive encodings (ZRLE/Zlib): tier=%d, compressLevel=%d",
          clampedTier, effectiveCompress);
#endif
    return TRUE;
}

/**
 * 自定义的SetFormatAndEncodings函数，确保包含光标编码与正确的压缩等级
 */
static rfbBool CustomSetFormatAndEncodings(rfbClient* client) {
    // 首先调用原始的SetFormatAndEncodings函数同步 PixelFormat
    rfbBool result = SetFormatAndEncodings(client);
    if (!result) {
        NSLog(@"❌ [ScrcpyVNCClient] Failed to set format and encodings");
        return FALSE;
    }
    int baseCompress = client->appData.compressLevel;
    int currentTier = VNCRuntimeGetAdaptiveQualityTier();
    return VNCRuntimeSendAdaptiveEncodings(client, currentTier, baseCompress);
}


// VNC runtime callback implementations

rfbBool VNCRuntimeMallocFrameBuffer(rfbClient* client, ScrcpyVNCClient *vncClient, SDL_Window **sdlWindow, SDL_Renderer **sdlRenderer, SDL_Texture **sdlTexture) {
    // Defensive: the caller runs this from rfbInitClient's MallocFrameBuffer
    // callback and the ScrcpyVNCClient can be torn down concurrently. A nil
    // vncClient here means messaging it returns 0/NULL, and a later
    // `vncClient.rfbClient->field = ...` would write through a bogus pointer.
    if (client == NULL || vncClient == nil) {
        NSLog(@"❌ [ScrcpyVNCClient] MallocFrameBuffer: nil client=%p vncClient=%p", client, vncClient);
        return FALSE;
    }

    int width = client->width, height = client->height, depth = client->format.bitsPerPixel;
    BOOL isResize = (*sdlWindow != NULL && *sdlRenderer != NULL);
    BOOL dimensionsChanged = ((int)vncClient.imagePixelsSize.width != width ||
                              (int)vncClient.imagePixelsSize.height != height);

    // 保存VNC客户端实例引用，以便在回调中访问
    rfbClientSetClientData(client, (void*)0x1234, (__bridge void*)vncClient);

    // 更新远端桌面尺寸（首次及后续 NewFBSize 均同步）
    vncClient.imagePixelsSize = CGSizeMake(width, height);
    vncClient.remoteDesktopWidth = width;
    vncClient.remoteDesktopHeight = height;
    if (!isResize) {
        NSLog(@"🔍 [ScrcpyVNCClient] VNC remote screen size: %.0fx%.0f", (double)width, (double)height);
    } else {
        NSLog(@"🔄 [ScrcpyVNCClient] Remote framebuffer resize/reinit: %dx%d (changed=%d, reusing SDL window/renderer)",
              width, height, dimensionsChanged ? 1 : 0);
    }

    // 使用不透明的 XRGB8888：VNC Tight (Solid/Palette/Basic) 解码 24-bit TPIXEL 时高 8 位写 0x00，
    // 若使用 ARGB8888，SDL3 会默认启用 SDL_BLENDMODE_BLEND，把所有 alpha=0 的像素混合成全黑！
    SDL_PixelFormat pf = (depth == 32) ? SDL_PIXELFORMAT_XRGB8888
                                       : (depth == 24) ? SDL_PIXELFORMAT_RGB24
                                                       : SDL_PIXELFORMAT_RGB565;

    SDL_Surface *existingSurface = rfbClientGetClientData(client, SDL_Init);
    BOOL canReuseSurfaceAndTexture = (isResize &&
                                      !dimensionsChanged &&
                                      existingSurface != NULL &&
                                      existingSurface->w == width &&
                                      existingSurface->h == height &&
                                      existingSurface->format == pf &&
                                      *sdlTexture != NULL &&
                                      g_textureWidth == width &&
                                      g_textureHeight == height);

    SDL_Surface *sdl = existingSurface;
    if (!canReuseSurfaceAndTexture) {
        // 清理旧的脏区域，防止旧尺寸坐标越界访问新 surface
        os_unfair_lock_lock(&g_dirtyRectLock);
        g_hasDirtyRect = NO;
        g_dirtyMinX = 0;
        g_dirtyMinY = 0;
        g_dirtyMaxX = 0;
        g_dirtyMaxY = 0;
        os_unfair_lock_unlock(&g_dirtyRectLock);
        atomic_store(&g_frameUpdateCount, 0);

        // 释放旧surface并创建新的
        // SDL3: SDL_CreateRGBSurface(flags, w, h, depth, Rmask, Gmask, Bmask, Amask)
        // is gone; use SDL_CreateSurface(w, h, format). Pick a packed pixel format
        // matching the requested depth.
        SDL_DestroySurface(existingSurface);
        sdl = SDL_CreateSurface(width, height, pf);
        if (!sdl) {
            rfbClientErr("resize: error creating surface: %s\n", SDL_GetError());
            return FALSE;
        }
        rfbClientSetClientData(client, SDL_Init, sdl);
    }

    client->width = sdl->pitch / (depth / 8);
    client->frameBuffer = sdl->pixels;

    // 设置像素格式
    // SDL3: surface->format is now an SDL_PixelFormat enum, not a pointer to
    // SDL_PixelFormatDetails. Get the shift/mask info via
    // SDL_GetPixelFormatDetails().
    const SDL_PixelFormatDetails *pfd = SDL_GetPixelFormatDetails(sdl->format);
    client->format.bitsPerPixel = depth;
    client->format.depth = (depth == 32) ? 24 : depth;
    client->format.bigEndian = FALSE;
    client->format.trueColour = TRUE;
    client->format.redShift = pfd ? pfd->Rshift : 0;
    client->format.greenShift = pfd ? pfd->Gshift : 0;
    client->format.blueShift = pfd ? pfd->Bshift : 0;
    client->format.redMax = pfd ? (pfd->Rmask >> client->format.redShift) : 0;
    client->format.greenMax = pfd ? (pfd->Gmask >> client->format.greenShift) : 0;
    client->format.blueMax = pfd ? (pfd->Bmask >> client->format.blueShift) : 0;

    // 仅在首次建连阶段发送像素格式与编码协商；NewFBSize 重入时格式未变，
    // 在主线程中途无锁写 socket 既存在写竞争，也会重置 UltraVNC 编码器状态。
    if (!isResize) {
        CustomSetFormatAndEncodings(client);

        // 获取设备屏幕尺寸（考虑Retina缩放）
        // SDL3: SDL_GetCurrentDisplayMode(displayID) returns a pointer.
        int screenWidth = 0, screenHeight = 0;
        SDL_DisplayID primary = SDL_GetPrimaryDisplay();
        const SDL_DisplayMode *dm = SDL_GetCurrentDisplayMode(primary);
        if (dm) {
            NSLog(@"[VNCScreenDebug] SDL DisplayMode: %dx%d", dm->w, dm->h);
            screenWidth = dm->w;
            screenHeight = dm->h;
        }
        
        NSLog(@"[VNCScreenDebug] Final screen size: %dx%d", screenWidth, screenHeight);
        NSLog(@"[VNCScreenDebug] Remote screen size: %dx%d", width, height);
        
        // 计算缩放比例，保持宽高比
        float scaleX = (float)screenWidth / width;
        float scaleY = (float)screenHeight / height;
        float scale = fminf(scaleX, scaleY);
        
        NSLog(@"[VNCScreenDebug] Scale calculation: scaleX=%.3f, scaleY=%.3f, final scale=%.3f", scaleX, scaleY, scale);
        
        int scaledWidth = (int)(width * scale);
        int scaledHeight = (int)(height * scale);
        
        NSLog(@"[VNCScreenDebug] Scaled remote size: %dx%d", scaledWidth, scaledHeight);

        // 创建全屏窗口（使用设备屏幕尺寸）
        // SDL3: SDL_CreateWindow signature dropped the x/y args.
        int sdlFlags = SDL_WINDOW_HIGH_PIXEL_DENSITY | SDL_WINDOW_FULLSCREEN;
        *sdlWindow = SDL_CreateWindow(client->desktopName,
                                      screenWidth,
                                      screenHeight,
                                      sdlFlags);
                                     
        NSLog(@"[VNCScreenDebug] Created SDL window with size: %dx%d", screenWidth, screenHeight);
        if (!*sdlWindow) {
            rfbClientErr("resize: error creating window: %s\n", SDL_GetError());
            return FALSE;
        }
        
        // 检查实际创建的窗口尺寸
        int actualWidth, actualHeight;
        SDL_GetWindowSize(*sdlWindow, &actualWidth, &actualHeight);
        NSLog(@"[VNCScreenDebug] Actual SDL window size: %dx%d", actualWidth, actualHeight);
        
        // 检查窗口标志
        Uint32 windowFlags = SDL_GetWindowFlags(*sdlWindow);
        NSLog(@"[VNCScreenDebug] Window flags: 0x%x (fullscreen: %s)",
              windowFlags, (windowFlags & SDL_WINDOW_FULLSCREEN) ? "YES" : "NO");

        // 更新状态
        vncClient.scrcpyStatus = ScrcpyStatusSDLWindowCreated;
        ScrcpyUpdateStatus(ScrcpyStatusSDLWindowCreated, "SDL window created successfully");

        // 允许 Metal 优先节能调度，避免远程桌面场景强制拉高 GPU 功耗
        SDL_SetHint(SDL_HINT_RENDER_METAL_PREFER_LOW_POWER_DEVICE, "1");

        // 创建渲染器，启用VSync以避免撕裂
        *sdlRenderer = SDL_CreateRenderer(*sdlWindow, NULL);
        if (!*sdlRenderer) {
            rfbClientErr("resize: error creating renderer: %s\n", SDL_GetError());
            return FALSE;
        }
        SDL_SetRenderVSync(*sdlRenderer, 1);
        
        // 获取设备缩放因子并设置SDL渲染器缩放
        float deviceScale = UIScreen.mainScreen.nativeScale;
        NSLog(@"[VNCScreenDebug] Device scale factor: %.2f", deviceScale);
        SDL_SetRenderScale(*sdlRenderer, deviceScale, deviceScale);
        
        // 保存渲染器
        vncClient.currentRenderer = *sdlRenderer;
        
        // 设置SDL窗口
        vncClient.sdlDelegate.window.windowScene = vncClient.currentScene;
        [vncClient.sdlDelegate.window makeKeyWindow];
    }

    if (!canReuseSurfaceAndTexture) {
        if (*sdlTexture) {
            SDL_DestroyTexture(*sdlTexture);
            *sdlTexture = NULL;
            vncClient.currentTexture = NULL;
        }

        // 创建不透明桌面纹理（XRGB8888 + SDL_BLENDMODE_NONE），避免 Tight 解码高字节为 0x00 时被当作透明黑屏
        *sdlTexture = SDL_CreateTexture(*sdlRenderer, SDL_PIXELFORMAT_XRGB8888, SDL_TEXTUREACCESS_STREAMING, width, height);
        if (!*sdlTexture) {
            rfbClientErr("resize: error creating texture: %s\n", SDL_GetError());
            return FALSE;
        }
        SDL_SetTextureBlendMode(*sdlTexture, SDL_BLENDMODE_NONE);
        SDL_SetTextureScaleMode(*sdlTexture, SDL_SCALEMODE_LINEAR);
        // 初始化整张 GPU 纹理为清零内容，避免首帧仅上传局部脏区域时露出未初始化的 Metal 显存马赛克块
        if (sdl && sdl->pixels && sdl->pitch > 0) {
            SDL_UpdateTexture(*sdlTexture, NULL, sdl->pixels, sdl->pitch);
        }

        // 保存纹理尺寸
        g_textureWidth = width;
        g_textureHeight = height;

        // 保存纹理与活跃客户端引用
        vncClient.currentTexture = *sdlTexture;
        g_savedVNCClient = vncClient;

        if (isResize && dimensionsChanged) {
            vncClient.hasAppliedInitialDisplayMode = NO;
            vncClient.hasSmoothOrigin = NO;
            vncClient.currentZoomScale = 1.0;
        }

        // 设置帧缓冲区更新回调（在SDL对象创建后）
        client->GotFrameBufferUpdate = GotFrameBufferUpdateBlock;
        VNCRuntimeSetupGotFrameBufferUpdateCallback(client, *sdlTexture, *sdlRenderer, *sdlWindow);

        // 设置帧缓冲区更新完成回调（在所有矩形更新完成后调用，触发呈现）
        VNCRuntimeSetupFinishedFrameBufferUpdateCallback(client, *sdlTexture, *sdlRenderer, *sdlWindow);
    }

    // RFC 6143 §7.8.2: 服务端发送 DesktopSize / NewFBSize 后，帧缓冲内容未定义，
    // 客户端必须请求一次非增量（全量）帧缓冲更新，否则静态桌面会一直保持黑屏。
    if (isResize) {
        [vncClient requestFullFramebufferRefreshAfterResize];
    }

    return TRUE;
}

// 统计 VNC 累计渲染帧数（网速由内核 TCP_CONNECTION_INFO 真实统计）
static _Atomic uint64_t g_vncPresentedFrames = 0;

void VNCRuntimeGetStreamStats(uint64_t *framesOut, uint64_t *bytesOut) {
    if (framesOut) {
        *framesOut = atomic_load_explicit(&g_vncPresentedFrames, memory_order_relaxed);
    }
    if (bytesOut) {
        uint64_t tcpRx = 0;
        if (VNCRuntimeQueryTCPStats(&tcpRx, NULL, NULL)) {
            *bytesOut = tcpRx;
        } else {
            *bytesOut = atomic_load_explicit(&g_vncLastTcpRxBytes, memory_order_relaxed);
        }
    }
}

int VNCRuntimeGetAdaptiveQualityTier(void) {
    VNCRuntimeEnsureInputPrefsLoaded();
    int pref = atomic_load_explicit(&g_vncQualityModePref, memory_order_relaxed);
    if (pref >= 0) {
        return pref;
    }
    return atomic_load_explicit(&g_vncAdaptiveTier, memory_order_relaxed);
}

void VNCRuntimeSetAdaptiveQualityTier(int tier) {
    int clamped = (tier < 0) ? 0 : ((tier > 2) ? 2 : tier);
    atomic_store_explicit(&g_vncAdaptiveTier, clamped, memory_order_relaxed);
}

// 日志前缀定义
#define VNC_RENDER_LOG_PREFIX @"[VNCRender]"

static inline void VNCRuntimeGotFrameBufferUpdate(rfbClient* cl, int x, int y, int w, int h, SDL_Texture* sdlTexture, SDL_Renderer* sdlRenderer, SDL_Window* sdlWindow) {
    if (!sdlTexture || !sdlRenderer || !sdlWindow) {
        return;
    }

    SDL_Surface *sdl = rfbClientGetClientData(cl, SDL_Init);
    if (!sdl || !sdl->pixels || sdl->w <= 0 || sdl->h <= 0) {
        return;
    }

    // libvncclient 已把本矩形解码写入 sdl->pixels，这里只做 O(1) 脏区域包围盒合并：
    // 彻底消除大面积刷新时几百次 malloc + dispatch_sync(主线程) 乒乓阻塞，
    // 统一在 FinishedFrameBufferUpdate 中整帧 1 次上传 + 1 次呈现！
    int rx = MAX(0, x);
    int ry = MAX(0, y);
    int rx2 = MIN(sdl->w, x + w);
    int ry2 = MIN(sdl->h, y + h);
    if (rx2 <= rx || ry2 <= ry) {
        return;
    }

    os_unfair_lock_lock(&g_dirtyRectLock);
    if (!g_hasDirtyRect) {
        g_dirtyMinX = rx;
        g_dirtyMinY = ry;
        g_dirtyMaxX = rx2;
        g_dirtyMaxY = ry2;
        g_hasDirtyRect = YES;
    } else {
        if (rx < g_dirtyMinX) g_dirtyMinX = rx;
        if (ry < g_dirtyMinY) g_dirtyMinY = ry;
        if (rx2 > g_dirtyMaxX) g_dirtyMaxX = rx2;
        if (ry2 > g_dirtyMaxY) g_dirtyMaxY = ry2;
    }
    os_unfair_lock_unlock(&g_dirtyRectLock);

    atomic_fetch_add(&g_frameUpdateCount, 1);
}

// FinishedFrameBufferUpdate回调 - 在本帧所有矩形解码完成后调用，整帧合并为单次纹理上传 + 单次渲染呈现
static inline void VNCRuntimeFinishedFrameBufferUpdate(rfbClient* cl, SDL_Texture* sdlTexture, SDL_Renderer* sdlRenderer, SDL_Window* sdlWindow) {
    if (!sdlTexture || !sdlRenderer || !sdlWindow) {
        return;
    }

    // 获取并重置帧更新计数与脏区域包围盒
    int updateCount = atomic_exchange(&g_frameUpdateCount, 0);
    BOOL hasDirty = NO;
    int dx = 0, dy = 0, dw = 0, dh = 0;
    os_unfair_lock_lock(&g_dirtyRectLock);
    if (g_hasDirtyRect) {
        hasDirty = YES;
        dx = g_dirtyMinX;
        dy = g_dirtyMinY;
        dw = g_dirtyMaxX - g_dirtyMinX;
        dh = g_dirtyMaxY - g_dirtyMinY;
        g_hasDirtyRect = NO;
    }
    os_unfair_lock_unlock(&g_dirtyRectLock);

    // 获取VNC客户端实例
    ScrcpyVNCClient *vncClient = (__bridge ScrcpyVNCClient*)rfbClientGetClientData(cl, (void*)0x1234);
    if (!vncClient || !vncClient.connected) {
        return;
    }

    // 无论本帧是否有有效像素改动，都通知客户端本轮更新已到达（用于清空在途标记与统计网络 RTT）
    [vncClient recordFrameCompletedWithRectCount:updateCount];

    // 检查是否有有效脏区域
    if (!hasDirty || dw <= 0 || dh <= 0) {
        if (!vncClient.areContinuousUpdatesEnabled) {
            [vncClient sendSmartFramebufferUpdateRequest];
        }
        return;
    }

    SDL_Surface *sdl = rfbClientGetClientData(cl, SDL_Init);
    if (!sdl || !sdl->pixels || sdl->w <= 0 || sdl->h <= 0) {
        if (!vncClient.areContinuousUpdatesEnabled) {
            [vncClient sendSmartFramebufferUpdateRequest];
        }
        return;
    }

    // 单次拷贝合并后的脏区域快照，供主线程 GPU 异步上传（每帧仅 1 次 malloc + 1 次 SDL_UpdateTexture）
    int srcPitch = sdl->pitch;
    int bpp = (sdl->w > 0 && srcPitch >= sdl->w) ? (srcPitch / sdl->w) : 4;
    if (bpp <= 0) { bpp = 4; }

    // 仅当本次更新覆盖 >=75% 整屏时，用 12x8 稀疏采样（<2µs）检测是否为解锁切换过渡期的纯黑帧
    if (dw >= (sdl->w * 3) / 4 && dh >= (sdl->h * 3) / 4) {
        BOOL hasNonBlackPixel = NO;
        const int kCols = 12;
        const int kRows = 8;
        const uint8_t *basePixels = (const uint8_t *)sdl->pixels;
        for (int r = 0; r < kRows && !hasNonBlackPixel; r++) {
            int sy = (int)(((int64_t)(r + 1) * sdl->h) / (kRows + 1));
            const uint8_t *rowPtr = basePixels + (size_t)sy * (size_t)srcPitch;
            for (int c = 0; c < kCols; c++) {
                int sx = (int)(((int64_t)(c + 1) * sdl->w) / (kCols + 1));
                const uint8_t *px = rowPtr + (size_t)sx * (size_t)bpp;
                if (bpp == 4) {
                    uint32_t v = 0;
                    memcpy(&v, px, 4);
                    if ((v & 0x00FFFFFFu) != 0) {
                        hasNonBlackPixel = YES;
                        break;
                    }
                } else if (bpp == 3) {
                    if ((px[0] | px[1] | px[2]) != 0) {
                        hasNonBlackPixel = YES;
                        break;
                    }
                } else if (bpp == 2) {
                    uint16_t v = 0;
                    memcpy(&v, px, 2);
                    if (v != 0) {
                        hasNonBlackPixel = YES;
                        break;
                    }
                }
            }
        }
        if (hasNonBlackPixel) {
            [vncClient noteNonBlackFrameReceived];
        } else {
            [vncClient handleSuspectedBlackTransitionFrame];
        }
    }

    int bytesPerRow = dw * bpp;
    size_t bufferSize = (size_t)bytesPerRow * (size_t)dh;
    void *pixelData = malloc(bufferSize);
    if (!pixelData) {
        NSLog(@"%@ ❌ Failed to allocate merged frame buffer (%zu bytes)", VNC_RENDER_LOG_PREFIX, bufferSize);
        if (!vncClient.areContinuousUpdatesEnabled) {
            [vncClient sendSmartFramebufferUpdateRequest];
        }
        return;
    }

    uint8_t *src = (uint8_t *)sdl->pixels + (size_t)dy * (size_t)srcPitch + (size_t)dx * (size_t)bpp;
    uint8_t *dst = (uint8_t *)pixelData;
    if (dx == 0 && bytesPerRow == srcPitch) {
        memcpy(dst, src, bufferSize);
    } else {
        for (int row = 0; row < dh; row++) {
            memcpy(dst, src, (size_t)bytesPerRow);
            src += srcPitch;
            dst += bytesPerRow;
        }
    }

    SDL_Rect dirtyRect = {dx, dy, dw, dh};
    BOOL isFirstFrame = vncClient.scrcpyStatus <= ScrcpyStatusConnected;
    BOOL useRemoteCursor = cl->appData.useRemoteCursor ? YES : NO;

    int pendingFrames = atomic_fetch_add(&g_pendingUploadRects, 1) + 1;
    void (^uploadAndPresentBlock)(void) = ^{
        BOOL canRender = (vncClient.connected &&
                          g_savedRenderer == sdlRenderer &&
                          g_savedTexture == sdlTexture &&
                          g_savedWindow == sdlWindow &&
                          sdlRenderer && sdlTexture && sdlWindow);
        if (canRender) {
            if (!SDL_UpdateTexture(sdlTexture, &dirtyRect, pixelData, bytesPerRow)) {
                NSLog(@"%@ ❌ SDL_UpdateTexture failed: %s", VNC_RENDER_LOG_PREFIX, SDL_GetError());
            }
        }
        free(pixelData);
        atomic_fetch_sub(&g_pendingUploadRects, 1);

        if (!canRender) {
            return;
        }

        // 节流保护：如果在 16.6ms 间隔内，绝不直接丢弃最新帧，而是安排一次延迟补帧呈现！
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        CFAbsoluteTime elapsed = now - g_lastPresentTime;
        if (elapsed < kMinPresentInterval && !isFirstFrame) {
            if (!g_deferredPresentScheduled) {
                g_deferredPresentScheduled = YES;
                double delaySec = fmax(0.002, kMinPresentInterval - elapsed);
                __weak ScrcpyVNCClient *weakVnc = vncClient;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)), VNCGetRenderQueue(), ^{
                    g_deferredPresentScheduled = NO;
                    ScrcpyVNCClient *strongVnc = weakVnc;
                    if (strongVnc && strongVnc.connected && g_savedTexture == sdlTexture) {
                        g_lastCursorRenderTime = 0;
                        g_lastPresentTime = 0;
                        VNCRuntimeForceRender(strongVnc);
                    }
                });
            }
            return;
        }
        g_deferredPresentScheduled = NO;

        int expected = 0;
        if (!atomic_compare_exchange_strong(&g_presentInProgress, &expected, 1)) {
            NSLog(@"%@ ⚠️ Present already in progress, skipping", VNC_RENDER_LOG_PREFIX);
            return;
        }

        int windowWidth = 0, windowHeight = 0;
        SDL_GetWindowSize(sdlWindow, &windowWidth, &windowHeight);

        int textureWidth = sdlTexture->w;
        int textureHeight = sdlTexture->h;
        if (textureWidth <= 0 || textureHeight <= 0) {
            atomic_store(&g_presentInProgress, 0);
            return;
        }

        int logicalWidth = 0, logicalHeight = 0;
        SDL_RendererLogicalPresentation logicalMode = SDL_LOGICAL_PRESENTATION_DISABLED;
        SDL_GetRenderLogicalPresentation(sdlRenderer, &logicalWidth, &logicalHeight, &logicalMode);

        int renderWidth = logicalWidth > 0 ? logicalWidth : windowWidth;
        int renderHeight = logicalHeight > 0 ? logicalHeight : windowHeight;

        VNCRuntimeEnsureInitialZoomApplied(vncClient, (float)renderWidth, (float)renderHeight, (float)textureWidth, (float)textureHeight);
        float baseScale = VNCRuntimeComputeFitScale((float)renderWidth, (float)renderHeight, (float)textureWidth, (float)textureHeight);

        float userZoomScale = MAX(1.0f, (float)vncClient.currentZoomScale);
        float zoomCenterX = (float)vncClient.zoomCenterX;
        float zoomCenterY = (float)vncClient.zoomCenterY;

        float finalScale = baseScale * userZoomScale;
        float scaledWidthF = (float)textureWidth * finalScale;
        float scaledHeightF = (float)textureHeight * finalScale;

        float offsetXF = 0.0f;
        float offsetYF = 0.0f;
        if (vncClient.hasSmoothOrigin && userZoomScale > 1.001f) {
            offsetXF = (float)vncClient.smoothOriginX;
            offsetYF = (float)vncClient.smoothOriginY;
        } else {
            float centerX = (float)renderWidth * zoomCenterX;
            float centerY = (float)renderHeight * zoomCenterY;
            offsetXF = centerX - scaledWidthF * zoomCenterX + (float)vncClient.viewOffsetX;
            offsetYF = centerY - scaledHeightF * zoomCenterY + (float)vncClient.viewOffsetY;
        }

        g_savedVNCClient = vncClient;

        float topSafe = VNCRuntimeTopSafeInset(sdlWindow, (float)renderHeight);
        float kbCovered = VNCRuntimeKeyboardCoveredHeight((float)renderHeight);
        float visibleBottomF = fmaxf(topSafe + 80.0f, (float)renderHeight - kbCovered);
        int topSafeInt = (int)lroundf(topSafe);
        int visibleBottomInt = (int)lroundf(visibleBottomF);
        float usableHeightF = visibleBottomF - topSafe;

        if (scaledWidthF <= (float)renderWidth) {
            offsetXF = ((float)renderWidth - scaledWidthF) * 0.5f;
        } else {
            if (offsetXF > 0.0f) offsetXF = 0.0f;
            if (offsetXF + scaledWidthF < (float)renderWidth) offsetXF = (float)renderWidth - scaledWidthF;
        }
        if (scaledHeightF <= usableHeightF) {
            offsetYF = topSafe + (usableHeightF - scaledHeightF) * 0.5f;
        } else {
            if (offsetYF > topSafe) offsetYF = topSafe;
            if (offsetYF + scaledHeightF < visibleBottomF) offsetYF = visibleBottomF - scaledHeightF;
        }

        int scaledWidth = (int)lroundf(scaledWidthF);
        int scaledHeight = (int)lroundf(scaledHeightF);
        int offsetX = (int)lroundf(offsetXF);
        int offsetY = (int)lroundf(offsetYF);

        // VNC 刚连接成功的首帧：自动将鼠标默认移动到手机屏幕正中间对应的远端坐标
        if (isFirstFrame && scaledWidthF > 1.0f && scaledHeightF > 1.0f) {
            float centerNormU = fmaxf(0.0f, fminf(1.0f, ((float)renderWidth * 0.5f - offsetXF) / scaledWidthF));
            float centerNormV = fmaxf(0.0f, fminf(1.0f, ((float)renderHeight * 0.5f - offsetYF) / scaledHeightF));
            int initRemoteX = (int)lroundf(centerNormU * (float)(textureWidth - 1));
            int initRemoteY = (int)lroundf(centerNormV * (float)(textureHeight - 1));
            vncClient.currentMouseX = initRemoteX;
            vncClient.currentMouseY = initRemoteY;
            [vncClient syncPointerFromZoomToX:initRemoteX y:initRemoteY forceSend:YES];

            // 250ms 后兜底补发一次（仅当用户尚未手动滑动鼠标时），避免服务端延迟推送旧光标位置覆盖居中结果
            __weak ScrcpyVNCClient *weakVnc = vncClient;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ScrcpyVNCClient *strongVnc = weakVnc;
                if (strongVnc && strongVnc.connected && !g_mouseIsMoving) {
                    [strongVnc syncPointerFromZoomToX:initRemoteX y:initRemoteY forceSend:YES];
                    VNCRuntimeForceRender(strongVnc);
                }
            });
        }

        int cursorScreenX = 0, cursorScreenY = 0;
        float cursorScale = finalScale;

        if (useRemoteCursor) {
            int remoteMouseX = vncClient.currentMouseX;
            int remoteMouseY = vncClient.currentMouseY;

            int tempCursorScreenX = offsetX + (remoteMouseX * scaledWidth) / textureWidth;
            int tempCursorScreenY = offsetY + (remoteMouseY * scaledHeight) / textureHeight;

            if (g_mouseMovedThisFrame) {
                int oldOffX = offsetX;
                int oldOffY = offsetY;
                VNCRuntimeCheckCursorEdgeFollow(vncClient, tempCursorScreenX, tempCursorScreenY,
                                                remoteMouseX, remoteMouseY,
                                                renderWidth, renderHeight, topSafeInt, visibleBottomInt, &offsetX, &offsetY,
                                                scaledWidth, scaledHeight, textureWidth, textureHeight, finalScale);

                if (offsetX != oldOffX || offsetY != oldOffY) {
                    offsetXF = (float)offsetX;
                    offsetYF = (float)offsetY;
                    vncClient.smoothOriginX = offsetXF;
                    vncClient.smoothOriginY = offsetYF;
                    vncClient.hasSmoothOrigin = (userZoomScale > 1.001f);
                }
                int centerXInt = (int)(renderWidth * zoomCenterX);
                int centerYInt = (int)(renderHeight * zoomCenterY);
                vncClient.viewOffsetX = offsetX - (centerXInt - (int)(scaledWidth * zoomCenterX));
                vncClient.viewOffsetY = offsetY - (centerYInt - (int)(scaledHeight * zoomCenterY));
                g_mouseMovedThisFrame = NO;
            }

            cursorScreenX = (int)lroundf(offsetXF + ((float)remoteMouseX * scaledWidthF) / (float)textureWidth);
            cursorScreenY = (int)lroundf(offsetYF + ((float)remoteMouseY * scaledHeightF) / (float)textureHeight);

            const int CURSOR_EDGE_MARGIN = 5;
            if (cursorScreenX < CURSOR_EDGE_MARGIN) cursorScreenX = CURSOR_EDGE_MARGIN;
            else if (cursorScreenX > renderWidth - CURSOR_EDGE_MARGIN) cursorScreenX = renderWidth - CURSOR_EDGE_MARGIN;
            if (cursorScreenY < CURSOR_EDGE_MARGIN) cursorScreenY = CURSOR_EDGE_MARGIN;
            else if (cursorScreenY > renderHeight - CURSOR_EDGE_MARGIN) cursorScreenY = renderHeight - CURSOR_EDGE_MARGIN;
            VNCRuntimeRecordCursorScreenY(cursorScreenY, (float)renderHeight);
        }

        SDL_FRect dstRect = {offsetXF, offsetYF, scaledWidthF, scaledHeightF};

        SDL_SetRenderDrawColor(sdlRenderer, 0, 0, 0, 255);
        SDL_RenderClear(sdlRenderer);
        SDL_RenderTexture(sdlRenderer, sdlTexture, NULL, &dstRect);

        if (useRemoteCursor) {
            VNCRuntimeDrawMacOSCursor(sdlRenderer, cursorScreenX, cursorScreenY, cursorScale);
        }

        SDL_RenderPresent(sdlRenderer);
        atomic_fetch_add_explicit(&g_vncPresentedFrames, 1, memory_order_relaxed);
        g_lastPresentTime = CFAbsoluteTimeGetCurrent();
        atomic_store(&g_presentInProgress, 0);

        if (isFirstFrame) {
            NSLog(@"🖼️ [VNCRuntime] First VNC frame rendered (rect=%d,%d %dx%d, rects=%d)",
                  dirtyRect.x, dirtyRect.y, dirtyRect.w, dirtyRect.h, updateCount);
            vncClient.scrcpyStatus = ScrcpyStatusSDLWindowAppeared;
            ScrcpyUpdateStatus(ScrcpyStatusSDLWindowAppeared, "First frame rendered");
        }
    };

    // 整帧级背压保护（最多允许 3 整帧在途，绝不逐块同步阻塞）
    if (pendingFrames > 3) {
        dispatch_sync(VNCGetRenderQueue(), uploadAndPresentBlock);
    } else {
        dispatch_async(VNCGetRenderQueue(), uploadAndPresentBlock);
    }

    // 立即在 VNC 线程流水线式拉取下一帧（与主线程 GPU 上传/渲染并行，消除线程跳转延迟）
    if (vncClient && !vncClient.areContinuousUpdatesEnabled) {
        [vncClient sendSmartFramebufferUpdateRequest];
    }
}

static inline rfbBool VNCRuntimeHandleCursorPos(rfbClient* cl, int x, int y, int* currentMouseX, int* currentMouseY) {
    (void)currentMouseX;
    (void)currentMouseY;

    // 本地拖动/点击后 600ms 内直接忽略服务端回传的 PointerPos 回声，
    // 防止网络延迟的旧坐标把本地 60/120Hz 增量光标往回拽造成上下左右来回乱跳。
    static const int64_t kLocalPointerGuardMs = 600;
    int64_t nowMs = VNCRuntimeNowMs();
    int64_t lastLocalMs = atomic_load_explicit(&g_lastLocalPointerInputMs, memory_order_relaxed);
    if (lastLocalMs > 0 && (nowMs - lastLocalMs) < kLocalPointerGuardMs) {
        return TRUE;
    }

    // 仅在本地空闲时（例如远端电脑上有人移动物理鼠标）切回主线程原子同步更新 X/Y，
    // 彻底杜绝后台网络线程与主线程并发读写造成的 X/Y 撕裂与跳动。
    int clampedX = MAX(0, (cl && cl->width > 0) ? MIN(x, cl->width - 1) : x);
    int clampedY = MAX(0, (cl && cl->height > 0) ? MIN(y, cl->height - 1) : y);
    dispatch_async(dispatch_get_main_queue(), ^{
        int64_t curMs = VNCRuntimeNowMs();
        int64_t latestLocalMs = atomic_load_explicit(&g_lastLocalPointerInputMs, memory_order_relaxed);
        if (latestLocalMs > 0 && (curMs - latestLocalMs) < kLocalPointerGuardMs) {
            return;
        }
        ScrcpyVNCClient *vncClient = g_savedVNCClient;
        if (!vncClient || !vncClient.connected) {
            return;
        }
        if (vncClient.currentMouseX != clampedX || vncClient.currentMouseY != clampedY) {
            vncClient.currentMouseX = clampedX;
            vncClient.currentMouseY = clampedY;
            VNCRuntimeForceRender(vncClient);
        }
    });
    return TRUE;
}

static inline char* VNCRuntimeGetPassword(rfbClient* cl, NSString* password) {
    NSLog(@"🔐 [ScrcpyVNCClient] GetPassword callback invoked");
    
    if (!password || password.length == 0) {
        NSLog(@"❌ [ScrcpyVNCClient] Password is empty for VNC authentication");
        return NULL;
    }
    
    const char *utf8 = password.UTF8String;
    if (!utf8) {
        return NULL;
    }
    size_t passwordLength = strlen(utf8) + 1;
    char *passwordCStr = malloc(passwordLength);
    if (!passwordCStr) {
        NSLog(@"❌ [ScrcpyVNCClient] Failed to allocate memory for VNC password");
        return NULL;
    }

    memcpy(passwordCStr, utf8, passwordLength);
    passwordCStr[strcspn(passwordCStr, "\n")] = '\0';
    
    NSLog(@"🔐 [ScrcpyVNCClient] Password provided for VNC authentication");
    return passwordCStr;
}

static inline rfbCredential* VNCRuntimeGetCredential(rfbClient* cl, int credentialType, NSString* user, NSString* password) {
    NSLog(@"🔐 [ScrcpyVNCClient] GetCredential callback invoked, type: %d", credentialType);
    
    rfbCredential *c = malloc(sizeof(rfbCredential));
    if (!c) {
        NSLog(@"❌ [ScrcpyVNCClient] Failed to allocate memory for VNC credential");
        return NULL;
    }
    
    if (credentialType != rfbCredentialTypeUser) {
        NSLog(@"❌ [ScrcpyVNCClient] Unsupported credential type: %d", credentialType);
        free(c);
        return NULL;
    }
    
    // 分配并复制用户名
    c->userCredential.username = malloc(RFB_BUF_SIZE);
    if (!c->userCredential.username) {
        NSLog(@"❌ [ScrcpyVNCClient] Failed to allocate memory for VNC username");
        free(c);
        return NULL;
    }
    strncpy(c->userCredential.username, user ? user.UTF8String : "", RFB_BUF_SIZE - 1);
    c->userCredential.username[RFB_BUF_SIZE - 1] = '\0';
    
    // 分配并复制密码
    c->userCredential.password = malloc(RFB_BUF_SIZE);
    if (!c->userCredential.password) {
        NSLog(@"❌ [ScrcpyVNCClient] Failed to allocate memory for VNC password");
        free(c->userCredential.username);
        free(c);
        return NULL;
    }
    strncpy(c->userCredential.password, password ? password.UTF8String : "", RFB_BUF_SIZE - 1);
    c->userCredential.password[RFB_BUF_SIZE - 1] = '\0';

    NSLog(@"🔐 [ScrcpyVNCClient] VNC credentials prepared");

    // 移除尾随换行符
    c->userCredential.username[strcspn(c->userCredential.username, "\n")] = '\0';
    c->userCredential.password[strcspn(c->userCredential.password, "\n")] = '\0';

    return c;
}

// Public interface functions

void VNCRuntimeSetupGotFrameBufferUpdateCallback(rfbClient* client, SDL_Texture* sdlTexture, SDL_Renderer* sdlRenderer, SDL_Window* sdlWindow) {
    // 保存SDL对象用于强制重渲染
    g_savedRenderer = sdlRenderer;
    g_savedTexture = sdlTexture;
    g_savedWindow = sdlWindow;

    GetSet_GotFrameBufferUpdateBlockIMP(client, imp_implementationWithBlock(^void(rfbClient* cl, int x, int y, int w, int h){
        VNCRuntimeGotFrameBufferUpdate(cl, x, y, w, h, sdlTexture, sdlRenderer, sdlWindow);
    }));
}

void VNCRuntimeSetupFinishedFrameBufferUpdateCallback(rfbClient* client, SDL_Texture* sdlTexture, SDL_Renderer* sdlRenderer, SDL_Window* sdlWindow) {
    // 设置FinishedFrameBufferUpdate回调
    client->FinishedFrameBufferUpdate = FinishedFrameBufferUpdateBlock;

    GetSet_FinishedFrameBufferUpdateBlockIMP(client, imp_implementationWithBlock(^void(rfbClient* cl){
        VNCRuntimeFinishedFrameBufferUpdate(cl, sdlTexture, sdlRenderer, sdlWindow);
    }));
}

// 远程 VNC 服务端实时光标形状（RichCursor / XCursor，支持窗口缩放双向箭头、工字、手型等）
static os_unfair_lock g_remoteCursorLock = OS_UNFAIR_LOCK_INIT;
static uint32_t *g_remoteCursorPixels = NULL;
static int g_remoteCursorW = 0;
static int g_remoteCursorH = 0;
static int g_remoteCursorHotX = 0;
static int g_remoteCursorHotY = 0;
static BOOL g_hasRemoteCursor = NO;
static BOOL g_remoteCursorDirty = NO;
static SDL_Texture *g_remoteCursorTexture = NULL;
static SDL_Renderer *g_remoteCursorRenderer = NULL;
static int g_remoteCursorTexW = 0;
static int g_remoteCursorTexH = 0;
static int g_remoteCursorRenderHotX = 0;
static int g_remoteCursorRenderHotY = 0;
static BOOL g_remoteCursorRenderActive = NO;

static void VNCRuntimeGotCursorShape(rfbClient* cl, int xhot, int yhot, int width, int height, int bytesPerPixel) {
    if (!cl || width <= 0 || height <= 0 || width > 512 || height > 512 || !cl->rcSource || !cl->rcMask) {
        os_unfair_lock_lock(&g_remoteCursorLock);
        free(g_remoteCursorPixels);
        g_remoteCursorPixels = NULL;
        g_remoteCursorW = 0;
        g_remoteCursorH = 0;
        g_hasRemoteCursor = NO;
        g_remoteCursorDirty = YES;
        os_unfair_lock_unlock(&g_remoteCursorLock);
        return;
    }

    int count = width * height;
    uint32_t *argb = (uint32_t *)calloc((size_t)count, sizeof(uint32_t));
    if (!argb) {
        return;
    }

    uint32_t rMax = cl->format.redMax ? cl->format.redMax : 255;
    uint32_t gMax = cl->format.greenMax ? cl->format.greenMax : 255;
    uint32_t bMax = cl->format.blueMax ? cl->format.blueMax : 255;
    int rShift = cl->format.redShift;
    int gShift = cl->format.greenShift;
    int bShift = cl->format.blueShift;
    int bpp = (bytesPerPixel > 0) ? bytesPerPixel : (cl->format.bitsPerPixel / 8);

    BOOL hasVisible = NO;
    const uint8_t *src = cl->rcSource;
    const uint8_t *mask = cl->rcMask;

    for (int i = 0; i < count; i++) {
        if (mask[i] == 0) {
            argb[i] = 0;
            continue;
        }
        uint32_t px = 0;
        if (bpp == 4) {
            memcpy(&px, src + (size_t)i * 4U, 4);
        } else if (bpp == 2) {
            uint16_t p16 = 0;
            memcpy(&p16, src + (size_t)i * 2U, 2);
            px = p16;
        } else if (bpp == 1) {
            px = src[i];
        } else {
            memcpy(&px, src + (size_t)i * (size_t)bpp, (size_t)MIN(bpp, 4));
        }
        uint32_t r = (((px >> rShift) & rMax) * 255U) / rMax;
        uint32_t g = (((px >> gShift) & gMax) * 255U) / gMax;
        uint32_t b = (((px >> bShift) & bMax) * 255U) / bMax;
        argb[i] = (0xFFU << 24) | ((r & 0xFFU) << 16) | ((g & 0xFFU) << 8) | (b & 0xFFU);
        hasVisible = YES;
    }

    os_unfair_lock_lock(&g_remoteCursorLock);
    free(g_remoteCursorPixels);
    if (hasVisible) {
        g_remoteCursorPixels = argb;
        g_remoteCursorW = width;
        g_remoteCursorH = height;
        g_remoteCursorHotX = MAX(0, MIN(width - 1, xhot));
        g_remoteCursorHotY = MAX(0, MIN(height - 1, yhot));
        g_hasRemoteCursor = YES;
    } else {
        free(argb);
        g_remoteCursorPixels = NULL;
        g_remoteCursorW = 0;
        g_remoteCursorH = 0;
        g_hasRemoteCursor = NO;
    }
    g_remoteCursorDirty = YES;
    os_unfair_lock_unlock(&g_remoteCursorLock);

    ScrcpyVNCClient *vncClient = g_savedVNCClient;
    if (vncClient && vncClient.connected) {
        VNCRuntimeForceRender(vncClient);
    }
}

void VNCRuntimeSetupHandleCursorPosCallback(rfbClient* client, int* currentMouseX, int* currentMouseY) {
    GetSet_HandleCursorPosBlockIMP(client, imp_implementationWithBlock(^rfbBool(rfbClient* cl, int x, int y){
        return VNCRuntimeHandleCursorPos(cl, x, y, currentMouseX, currentMouseY);
    }));
    if (client) {
        client->GotCursorShape = VNCRuntimeGotCursorShape;
    }
}

void VNCRuntimeSetupGetPasswordCallback(rfbClient* client, NSString* password) {
    GetSet_GetPasswordBlockIMP(client, imp_implementationWithBlock(^char *(rfbClient* cl){
        return VNCRuntimeGetPassword(cl, password);
    }));
}

void VNCRuntimeSetupGetCredentialCallback(rfbClient* client, NSString* user, NSString* password) {
    GetSet_GetCredentialBlockIMP(client, imp_implementationWithBlock(^rfbCredential *(rfbClient* cl, int credentialType){
        return VNCRuntimeGetCredential(cl, credentialType, user, password);
    }));
}

// 远程主机 -> iOS 剪贴板同步防回显状态
static os_unfair_lock g_clipboardSyncLock = OS_UNFAIR_LOCK_INIT;
static NSString *g_lastLocalSentClipboard = nil;
static CFAbsoluteTime g_lastLocalSentClipboardTime = 0;
static NSString *g_lastRemoteReceivedClipboard = nil;
static CFAbsoluteTime g_lastRemoteReceivedClipboardTime = 0;

void VNCRuntimeNoteLocalClipboardSent(NSString *text) {
    if (!text) { return; }
    os_unfair_lock_lock(&g_clipboardSyncLock);
    g_lastLocalSentClipboard = [text copy];
    g_lastLocalSentClipboardTime = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_unlock(&g_clipboardSyncLock);
}

static void VNCRuntimeHandleIncomingClipboard(const char *text, int textlen, BOOL isUTF8) {
    if (!text || textlen <= 0) {
        return;
    }

    // 遵循全局“剪贴板自动同步”开关（默认开启）
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([defaults objectForKey:@"settings.clipboard_sync.enabled"] != nil &&
        ![defaults boolForKey:@"settings.clipboard_sync.enabled"]) {
        return;
    }

    // 限制单次同步体积上限（256 KB），避免异常巨量内容阻塞主线程
    static const int kMaxIncomingCutTextBytes = 256 * 1024;
    int clampedLen = (textlen > kMaxIncomingCutTextBytes) ? kMaxIncomingCutTextBytes : textlen;

    // 多编码智能解码：
    // - Extended Clipboard UTF-8 回调直接使用 UTF-8 解码（完整保留中文/日文/Emoji）
    // - 传统 ServerCutText 回调按 UTF-8 -> GB18030 -> ISO-8859-1 依次回退
    NSString *decoded = [[NSString alloc] initWithBytes:text length:(NSUInteger)clampedLen encoding:NSUTF8StringEncoding];
    if (!decoded && !isUTF8) {
        NSStringEncoding gb18030 = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
        decoded = [[NSString alloc] initWithBytes:text length:(NSUInteger)clampedLen encoding:gb18030];
    }
    if (!decoded) {
        decoded = [[NSString alloc] initWithBytes:text length:(NSUInteger)clampedLen encoding:NSISOLatin1StringEncoding];
    }
    if (decoded.length == 0) {
        return;
    }

    // 统一 Windows CRLF 换行符为 iOS 标准 LF
    NSString *normalized = [[decoded stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"]
                            stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    if (normalized.length == 0) {
        return;
    }

    // 过滤刚从 iOS 发往远程主机后的自回显（2 秒内完全一致）以及短时间重复推送
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL shouldSkip = NO;
    os_unfair_lock_lock(&g_clipboardSyncLock);
    if (g_lastLocalSentClipboard &&
        (now - g_lastLocalSentClipboardTime) < 2.0 &&
        [g_lastLocalSentClipboard isEqualToString:normalized]) {
        shouldSkip = YES;
    } else if (g_lastRemoteReceivedClipboard &&
               (now - g_lastRemoteReceivedClipboardTime) < 0.8 &&
               [g_lastRemoteReceivedClipboard isEqualToString:normalized]) {
        shouldSkip = YES;
    } else {
        g_lastRemoteReceivedClipboard = [normalized copy];
        g_lastRemoteReceivedClipboardTime = now;
    }
    os_unfair_lock_unlock(&g_clipboardSyncLock);

    if (shouldSkip) {
        return;
    }

    NSLog(@"📋 [VNCRuntime] Received remote %@ clipboard text (%lu chars), syncing to iOS UIPasteboard",
          isUTF8 ? @"UTF-8" : @"legacy", (unsigned long)normalized.length);

    // 写入 iOS 系统剪贴板（写入操作不会触发 iOS 16+ “允许粘贴”系统弹窗，静默即时生效）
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

static void VNCRuntimeGotXCutText(rfbClient* cl, const char *text, int textlen) {
    if (!cl) { return; }
    VNCRuntimeHandleIncomingClipboard(text, textlen, NO);
}

static void VNCRuntimeGotXCutTextUTF8(rfbClient* cl, const char *text, int textlen) {
    if (!cl) { return; }
    VNCRuntimeHandleIncomingClipboard(text, textlen, YES);
}

void VNCRuntimeSetupGotXCutTextCallback(rfbClient* client) {
    if (!client) { return; }
    client->GotXCutText = VNCRuntimeGotXCutText;
    client->GotXCutTextUTF8 = VNCRuntimeGotXCutTextUTF8;
}

void VNCRuntimeCleanupCallbacks(rfbClient* client) {
    // Release all block IMP trampolines and captured credentials/objects for this client
    if (client) {
        client->GotXCutText = NULL;
        client->GotXCutTextUTF8 = NULL;
        client->GotCursorShape = NULL;
    }
    os_unfair_lock_lock(&g_remoteCursorLock);
    free(g_remoteCursorPixels);
    g_remoteCursorPixels = NULL;
    g_remoteCursorW = 0;
    g_remoteCursorH = 0;
    g_hasRemoteCursor = NO;
    g_remoteCursorDirty = YES;
    os_unfair_lock_unlock(&g_remoteCursorLock);
    Remove_AllScrcpyBlockIMPs(client);
    os_unfair_lock_lock(&g_clipboardSyncLock);
    g_lastLocalSentClipboard = nil;
    g_lastLocalSentClipboardTime = 0;
    g_lastRemoteReceivedClipboard = nil;
    g_lastRemoteReceivedClipboardTime = 0;
    os_unfair_lock_unlock(&g_clipboardSyncLock);

    // 清除保存的SDL对象（防止排队渲染 block 访问已销毁的 renderer/texture）
    g_savedRenderer = NULL;
    g_savedTexture = NULL;
    g_savedWindow = NULL;
    g_savedVNCClient = nil;

    // 重置纹理尺寸
    g_textureWidth = 0;
    g_textureHeight = 0;

    // 重置原子计数器与脏区域状态
    atomic_store(&g_frameUpdateCount, 0);
    atomic_store(&g_pendingUploadRects, 0);
    os_unfair_lock_lock(&g_dirtyRectLock);
    g_hasDirtyRect = NO;
    g_dirtyMinX = 0;
    g_dirtyMinY = 0;
    g_dirtyMaxX = 0;
    g_dirtyMaxY = 0;
    os_unfair_lock_unlock(&g_dirtyRectLock);
    g_deferredPresentScheduled = NO;
    g_lastPresentTime = 0;
    atomic_store(&g_presentInProgress, 0);
    VNCRuntimeSetActiveSocketFd(-1);
    atomic_store_explicit(&g_vncLastTcpRxBytes, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vncPresentedFrames, 0, memory_order_relaxed);
    int savedMode = VNCRuntimeGetQualityModePreference();
    atomic_store(&g_vncAdaptiveTier, savedMode >= 0 ? savedMode : 0);
    atomic_store(&g_vncCursorScreenYRatioX10000, -1);
    atomic_store(&g_vncKeyboardCoveredRatioX10000, 0);
    atomic_store(&g_vncCurrentZoomScaleX1000, 1000);
    atomic_store(&g_vncMaxZoomScaleX1000, 6000);
    g_lastScreenMouseX = -1;
    g_lastScreenMouseY = -1;
    g_lastRemoteMouseX = -1;
    g_lastRemoteMouseY = -1;
    g_mouseIsMoving = NO;
    g_mouseMovedThisFrame = NO;
    atomic_store_explicit(&g_lastLocalPointerInputMs, 0, memory_order_relaxed);
}

// 光标尺寸与热点常量定义 - 高对比度箭头光标（Retina 128x128 矢量抗锯齿纹理）
static const int CURSOR_TEXTURE_SIZE = 128;      // 光标纹理尺寸（Retina）
static const float CURSOR_RENDER_SIZE = 30.0f;   // 逻辑渲染尺寸（iOS points，箭头本体约 24pt 高，清晰醒目）
static const float CURSOR_HOTSPOT_X = 16.0f;     // 箭头尖端热点在 128x128 纹理中的 X 坐标
static const float CURSOR_HOTSPOT_Y = 12.0f;     // 箭头尖端热点在 128x128 纹理中的 Y 坐标


// 全局光标纹理变量
static SDL_Texture* g_cursorTexture = NULL;
static SDL_Renderer* g_cursorRenderer = NULL;



typedef struct {
    SDL_Texture* texture;
    int width, height;
    float alpha;
} CustomCursor;

static CustomCursor* createCustomCursor(SDL_Renderer* renderer) {
    CustomCursor* cursor = malloc(sizeof(CustomCursor));
    if (!cursor) return NULL;
    
    const int size = CURSOR_TEXTURE_SIZE;
    SDL_Surface* surface = SDL_CreateSurface(size, size, SDL_PIXELFORMAT_ARGB8888);
    if (!surface) {
        free(cursor);
        return NULL;
    }

    // 使用 CoreGraphics 在 128x128 位图上绘制高对比度经典桌面箭头：
    // 深色外阴影（白底醒目）+ 粗纯白描边（黑底醒目）+ 深黑箭身（全背景高对比度）
    uint8_t *cgData = calloc((size_t)size * (size_t)size * 4, 1);
    if (!cgData) {
        SDL_DestroySurface(surface);
        free(cursor);
        return NULL;
    }

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bitmapInfo = (CGBitmapInfo)(kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGContextRef ctx = CGBitmapContextCreate(cgData, size, size, 8, size * 4, colorSpace, bitmapInfo);
    CGColorSpaceRelease(colorSpace);

    if (!ctx) {
        free(cgData);
        SDL_DestroySurface(surface);
        free(cursor);
        return NULL;
    }

    CGContextSetAllowsAntialiasing(ctx, true);
    CGContextSetShouldAntialias(ctx, true);

    // 翻转 Y 轴，使坐标系与 SDL_Surface（左上角为原点）1:1 对齐
    CGContextTranslateCTM(ctx, 0.0, (CGFloat)size);
    CGContextScaleCTM(ctx, 1.0, -1.0);

    // 经典高辨识度箭头多边形（尖端精确落在 (16, 12)）
    CGMutablePathRef arrowPath = CGPathCreateMutable();
    CGPathMoveToPoint(arrowPath, NULL, 16.0, 12.0);     // 尖端热点
    CGPathAddLineToPoint(arrowPath, NULL, 16.0, 98.0);  // 左侧下角
    CGPathAddLineToPoint(arrowPath, NULL, 37.0, 78.0);  // 左侧凹口
    CGPathAddLineToPoint(arrowPath, NULL, 52.0, 112.0); // 箭尾左下
    CGPathAddLineToPoint(arrowPath, NULL, 66.0, 106.0); // 箭尾右下
    CGPathAddLineToPoint(arrowPath, NULL, 51.0, 72.0);  // 右侧凹口
    CGPathAddLineToPoint(arrowPath, NULL, 82.0, 72.0);  // 右翼尖端
    CGPathCloseSubpath(arrowPath);

    // 1. 外层柔和深色投影（让纯白描边在纯白文档/网页背景上也清晰分离）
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

    // 2. 锐利纯白外描边（确保在纯黑终端/深色模式下极高对比度）
    CGContextAddPath(ctx, arrowPath);
    CGContextSetRGBStrokeColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextSetLineWidth(ctx, 11.0);
    CGContextSetLineJoin(ctx, kCGLineJoinRound);
    CGContextSetLineCap(ctx, kCGLineCapRound);
    CGContextStrokePath(ctx);

    // 3. 深邃纯黑箭身填充
    CGContextAddPath(ctx, arrowPath);
    CGContextSetRGBFillColor(ctx, 0.04, 0.05, 0.07, 1.0);
    CGContextFillPath(ctx);

    CGPathRelease(arrowPath);
    CGContextRelease(ctx);

    // 将 CoreGraphics 预乘 RGBA 还原为直通 Alpha 并写入 SDL_Surface（杜绝白边发灰）
    const SDL_PixelFormatDetails *cursorPfd = SDL_GetPixelFormatDetails(surface->format);
    Uint32* pixels = (Uint32*)surface->pixels;
    for (int i = 0; i < size * size; i++) {
        uint8_t r = cgData[i * 4 + 0];
        uint8_t g = cgData[i * 4 + 1];
        uint8_t b = cgData[i * 4 + 2];
        uint8_t a = cgData[i * 4 + 3];
        if (a > 0 && a < 255) {
            r = (uint8_t)MIN(255, ((int)r * 255 + a / 2) / a);
            g = (uint8_t)MIN(255, ((int)g * 255 + a / 2) / a);
            b = (uint8_t)MIN(255, ((int)b * 255 + a / 2) / a);
        }
        pixels[i] = SDL_MapRGBA(cursorPfd, NULL, r, g, b, a);
    }
    free(cgData);

    cursor->texture = SDL_CreateTextureFromSurface(renderer, surface);
    SDL_SetTextureBlendMode(cursor->texture, SDL_BLENDMODE_BLEND);
    
    cursor->width = size;
    cursor->height = size;
    cursor->alpha = 1.0f;
    
    SDL_DestroySurface(surface);
    return cursor;
}

static void freeCustomCursor(CustomCursor* cursor) {
    if (cursor) {
        if (cursor->texture) {
            SDL_DestroyTexture(cursor->texture);
        }
        free(cursor);
    }
}

void VNCRuntimeDrawMacOSCursor(SDL_Renderer* renderer, int x, int y, float scale) {
    if (!renderer) return;

    // 优先同步并渲染 VNC 服务端发来的真实光标（缩放双向箭头、工字、手型等）
    uint32_t *pendingPixels = NULL;
    int pendingW = 0, pendingH = 0, pendingHotX = 0, pendingHotY = 0;
    BOOL needsUpload = NO;
    os_unfair_lock_lock(&g_remoteCursorLock);
    if (g_remoteCursorDirty) {
        g_remoteCursorDirty = NO;
        if (g_hasRemoteCursor && g_remoteCursorPixels && g_remoteCursorW > 0 && g_remoteCursorH > 0) {
            size_t sz = (size_t)g_remoteCursorW * (size_t)g_remoteCursorH * sizeof(uint32_t);
            pendingPixels = (uint32_t *)malloc(sz);
            if (pendingPixels) {
                memcpy(pendingPixels, g_remoteCursorPixels, sz);
                pendingW = g_remoteCursorW;
                pendingH = g_remoteCursorH;
                pendingHotX = g_remoteCursorHotX;
                pendingHotY = g_remoteCursorHotY;
                needsUpload = YES;
                g_remoteCursorRenderActive = YES;
            }
        } else {
            g_remoteCursorRenderActive = NO;
        }
    }
    os_unfair_lock_unlock(&g_remoteCursorLock);

    if (needsUpload && pendingPixels) {
        if (!g_remoteCursorTexture || g_remoteCursorRenderer != renderer || g_remoteCursorTexW != pendingW || g_remoteCursorTexH != pendingH) {
            if (g_remoteCursorTexture) {
                SDL_DestroyTexture(g_remoteCursorTexture);
                g_remoteCursorTexture = NULL;
            }
            g_remoteCursorTexture = SDL_CreateTexture(renderer,
                                                      SDL_PIXELFORMAT_ARGB8888,
                                                      SDL_TEXTUREACCESS_STREAMING,
                                                      pendingW,
                                                      pendingH);
            if (g_remoteCursorTexture) {
                SDL_SetTextureBlendMode(g_remoteCursorTexture, SDL_BLENDMODE_BLEND);
                SDL_SetTextureScaleMode(g_remoteCursorTexture, SDL_SCALEMODE_LINEAR);
                g_remoteCursorRenderer = renderer;
                g_remoteCursorTexW = pendingW;
                g_remoteCursorTexH = pendingH;
            }
        }
        if (g_remoteCursorTexture) {
            SDL_UpdateTexture(g_remoteCursorTexture, NULL, pendingPixels, pendingW * 4);
            g_remoteCursorRenderHotX = pendingHotX;
            g_remoteCursorRenderHotY = pendingHotY;
        }
        free(pendingPixels);
        pendingPixels = NULL;
    } else if (pendingPixels) {
        free(pendingPixels);
    }

    if (g_remoteCursorRenderActive && g_remoteCursorTexture && g_remoteCursorRenderer == renderer && g_remoteCursorTexW > 0 && g_remoteCursorTexH > 0) {
        float cursorScale = fmaxf(0.85f, fminf(1.45f, scale * 2.4f));
        float drawW = (float)g_remoteCursorTexW * cursorScale;
        float drawH = (float)g_remoteCursorTexH * cursorScale;
        SDL_FRect remoteDst = {
            (float)x - (float)g_remoteCursorRenderHotX * cursorScale,
            (float)y - (float)g_remoteCursorRenderHotY * cursorScale,
            drawW,
            drawH
        };
        SDL_RenderTexture(renderer, g_remoteCursorTexture, NULL, &remoteDst);
        return;
    }
    
    // 回退：确保高对比度默认箭头纹理已创建
    if (!g_cursorTexture || g_cursorRenderer != renderer) {
        if (g_cursorTexture) {
            SDL_DestroyTexture(g_cursorTexture);
            g_cursorTexture = NULL;
        }
        g_cursorRenderer = NULL;
        
        CustomCursor* cursor = createCustomCursor(renderer);
        if (cursor) {
            g_cursorTexture = cursor->texture;
            g_cursorRenderer = renderer;
            // 不释放纹理，只释放结构体
            free(cursor);
        }
    }
    
    if (!g_cursorTexture) return;
    
    // SDL 已设置 RenderScale = deviceScale，因此逻辑坐标直接对应 iOS points；
    // 保持固定逻辑尺寸，在所有缩放级别与 2x/3x Retina 屏幕上都呈现清晰一致的高对比度箭头。
    float cursorRenderSize = CURSOR_RENDER_SIZE;
    float hotspotOffsetX = (CURSOR_HOTSPOT_X / (float)CURSOR_TEXTURE_SIZE) * cursorRenderSize;
    float hotspotOffsetY = (CURSOR_HOTSPOT_Y / (float)CURSOR_TEXTURE_SIZE) * cursorRenderSize;
    
    // 设置透明度
    SDL_SetTextureAlphaMod(g_cursorTexture, (Uint8)(255));
    
    // 箭头尖端精确对准实际点击坐标 (x, y)
    SDL_FRect destRect = {
        (float)x - hotspotOffsetX,
        (float)y - hotspotOffsetY,
        cursorRenderSize,
        cursorRenderSize
    };

    SDL_SetTextureScaleMode(g_cursorTexture, SDL_SCALEMODE_LINEAR);
    SDL_RenderTexture(renderer, g_cursorTexture, NULL, &destRect);
    
    #ifdef DEBUG_CURSOR
    SDL_SetRenderDrawColor(renderer, 255, 0, 0, 128);
    SDL_Rect debugPoint = {x - 1, y - 1, 2, 2};
    SDL_RenderFillRect(renderer, &debugPoint);
    #endif
}

// 光标边缘跟随逻辑实现 - 支持连续平滑移动并检测移动方向（支持灵动岛顶部避让与键盘上方真实可视区跟随）
static void VNCRuntimeCheckCursorEdgeFollow(ScrcpyVNCClient* vncClient, int screenMouseX, int screenMouseY,
                                          int remoteMouseX, int remoteMouseY,
                                          int renderWidth, int renderHeight,
                                          int topSafeInset, int visibleBottom,
                                          int* offsetX, int* offsetY,
                                          int scaledWidth, int scaledHeight, int textureWidth, int textureHeight, float finalScale) {
    int clampedVisibleBottom = MAX(topSafeInset + 60, MIN(renderHeight, visibleBottom));
    int usableHeight = clampedVisibleBottom - topSafeInset;

    // 只有在内容超出当前可视区域（灵动岛下方 ~ 键盘上方）时才需要边缘跟随
    if (scaledWidth <= renderWidth && scaledHeight <= usableHeight) {
        // 重置上一帧位置
        g_lastScreenMouseX = screenMouseX;
        g_lastScreenMouseY = screenMouseY;
        g_lastRemoteMouseX = remoteMouseX;
        g_lastRemoteMouseY = remoteMouseY;
        return; // 内容完全可见，无需跟随
    }

    // 🔑 使用远程鼠标坐标计算移动方向（避免viewOffset变化影响）
    int mouseDeltaX = 0;
    int mouseDeltaY = 0;

    if (g_lastRemoteMouseX >= 0 && g_lastRemoteMouseY >= 0) {
        mouseDeltaX = remoteMouseX - g_lastRemoteMouseX;
        mouseDeltaY = remoteMouseY - g_lastRemoteMouseY;
    }

    // 标记是否需要更新视图
    BOOL needsUpdate = NO;
    int newOffsetX = *offsetX;
    int newOffsetY = *offsetY;
    
    // 检查水平边缘跟随 - 连续性移动且考虑移动方向
    if (scaledWidth > renderWidth) {
        // 详细分析左边缘条件
        BOOL leftEdgeInThreshold = (screenMouseX < CURSOR_EDGE_THRESHOLD);
        BOOL leftCanMoveRight = (newOffsetX < 0);
        BOOL leftMovingTowardEdge = (mouseDeltaX <= 0);

        if (leftEdgeInThreshold && leftCanMoveRight && leftMovingTowardEdge) {
            float edgeDistance = (screenMouseX < 0) ? (float)(-screenMouseX + CURSOR_EDGE_THRESHOLD) : (float)(CURSOR_EDGE_THRESHOLD - screenMouseX);
            float edgeRatio = MIN(1.0f, edgeDistance / CURSOR_EDGE_THRESHOLD);
            edgeRatio = powf(edgeRatio, CURSOR_FOLLOW_ACCELERATION);
            int needed = CURSOR_EDGE_THRESHOLD - screenMouseX;
            int moveDistance = MAX((int)(CURSOR_FOLLOW_SPEED * edgeRatio), needed);
            newOffsetX = MIN(0, newOffsetX + moveDistance);
            needsUpdate = YES;
        }
        
        // 详细分析右边缘条件
        BOOL rightEdgeInThreshold = (screenMouseX > (renderWidth - CURSOR_EDGE_THRESHOLD));
        BOOL rightCanMoveLeft = ((newOffsetX + scaledWidth) > renderWidth);
        BOOL rightMovingTowardEdge = (mouseDeltaX >= 0);
        
        if (rightEdgeInThreshold && rightCanMoveLeft && rightMovingTowardEdge) {
            float edgeDistance = (float)(screenMouseX - (renderWidth - CURSOR_EDGE_THRESHOLD));
            float edgeRatio = MIN(1.0f, edgeDistance / CURSOR_EDGE_THRESHOLD);
            edgeRatio = powf(edgeRatio, CURSOR_FOLLOW_ACCELERATION);
            int needed = screenMouseX - (renderWidth - CURSOR_EDGE_THRESHOLD);
            int moveDistance = MAX((int)(CURSOR_FOLLOW_SPEED * edgeRatio), needed);
            newOffsetX = MAX(renderWidth - scaledWidth, newOffsetX - moveDistance);
            needsUpdate = YES;
        }
    }
    
    // 检查垂直边缘跟随 - 连续性移动且考虑移动方向、灵动岛顶部避让与键盘上方可视区域
    if (scaledHeight > usableHeight) {
        BOOL keyboardOpen = (clampedVisibleBottom < renderHeight - 20);
        int baseVThreshold = keyboardOpen ? 36 : CURSOR_EDGE_THRESHOLD;
        int vThreshold = MIN(baseVThreshold, MAX(14, usableHeight / 5));

        int topTriggerY = topSafeInset + vThreshold;
        BOOL topEdgeInThreshold = (screenMouseY < topTriggerY);
        BOOL topCanMoveDown = (newOffsetY < topSafeInset);
        BOOL topMovingTowardEdge = (mouseDeltaY <= 0);
        
        if (topEdgeInThreshold && topCanMoveDown && topMovingTowardEdge) {
            float edgeDistance = (float)(topTriggerY - screenMouseY);
            float edgeRatio = MIN(1.0f, MAX(0.0f, edgeDistance / (float)vThreshold));
            edgeRatio = powf(edgeRatio, CURSOR_FOLLOW_ACCELERATION);
            int needed = topTriggerY - screenMouseY;
            int moveDistance = MAX((int)(CURSOR_FOLLOW_SPEED * edgeRatio), needed);
            newOffsetY = MIN(topSafeInset, newOffsetY + moveDistance);
            needsUpdate = YES;
        }
        
        int bottomTriggerY = clampedVisibleBottom - vThreshold;
        BOOL bottomEdgeInThreshold = (screenMouseY > bottomTriggerY);
        BOOL bottomCanMoveUp = ((newOffsetY + scaledHeight) > clampedVisibleBottom);
        BOOL bottomMovingTowardEdge = (mouseDeltaY >= 0);
        
        if (bottomEdgeInThreshold && bottomCanMoveUp && bottomMovingTowardEdge) {
            float edgeDistance = (float)(screenMouseY - bottomTriggerY);
            float edgeRatio = MIN(1.0f, MAX(0.0f, edgeDistance / (float)vThreshold));
            edgeRatio = powf(edgeRatio, CURSOR_FOLLOW_ACCELERATION);
            int needed = screenMouseY - bottomTriggerY;
            int moveDistance = MAX((int)(CURSOR_FOLLOW_SPEED * edgeRatio), needed);
            newOffsetY = MAX(clampedVisibleBottom - scaledHeight, newOffsetY - moveDistance);
            needsUpdate = YES;
        }
    }
    
    // 如果需要更新，应用新的偏移量
    if (needsUpdate) {
        *offsetX = newOffsetX;
        *offsetY = newOffsetY;
    }

    // 更新上一帧位置 - 移到函数末尾确保delta计算正确
    g_lastScreenMouseX = screenMouseX;
    g_lastScreenMouseY = screenMouseY;
    g_lastRemoteMouseX = remoteMouseX;
    g_lastRemoteMouseY = remoteMouseY;
}

// 设置鼠标移动标记的函数，供外部调用
void VNCRuntimeSetMouseMoved(void) {
    VNCRuntimeNoteLocalPointerActivity();
    g_mouseMovedThisFrame = YES;
    g_mouseIsMoving = YES;
    g_mouseStopCounter = 0;  // 重置停止计数器
    g_mouseJustStopped = NO; // 重置刚停止标记（鼠标重新开始移动）
}

// 通知 VNC 渲染与边缘跟随引擎当前底部被键盘 + 工具栏遮挡的高度占比，
// 并在键盘展开/调整高度/收起时即时调整视口偏移与重绘，使远端光标与输入区始终保持在灵动岛下方与键盘上方之间。
void VNCRuntimeSetKeyboardCoveredRatio(float coveredRatio) {
    float clamped = fmaxf(0.0f, fminf(0.78f, coveredRatio));
    int newRaw = (int)lroundf(clamped * 10000.0f);
    int oldRaw = atomic_exchange_explicit(&g_vncKeyboardCoveredRatioX10000, newRaw, memory_order_relaxed);
    if (newRaw == oldRaw && newRaw == 0) {
        return;
    }

    dispatch_async(VNCGetRenderQueue(), ^{
        ScrcpyVNCClient *vncClient = g_savedVNCClient;
        SDL_Renderer *sdlRenderer = g_savedRenderer;
        SDL_Texture *sdlTexture = g_savedTexture;
        SDL_Window *sdlWindow = g_savedWindow;

        if (!vncClient || !vncClient.connected || !sdlRenderer || !sdlTexture || !sdlWindow) {
            return;
        }

        int textureWidth = sdlTexture->w;
        int textureHeight = sdlTexture->h;
        if (textureWidth <= 0 || textureHeight <= 0) {
            return;
        }

        int windowWidth = 0, windowHeight = 0;
        SDL_GetWindowSize(sdlWindow, &windowWidth, &windowHeight);

        int logicalWidth = 0, logicalHeight = 0;
        SDL_RendererLogicalPresentation logicalMode = SDL_LOGICAL_PRESENTATION_DISABLED;
        SDL_GetRenderLogicalPresentation(sdlRenderer, &logicalWidth, &logicalHeight, &logicalMode);

        int renderWidth = logicalWidth > 0 ? logicalWidth : windowWidth;
        int renderHeight = logicalHeight > 0 ? logicalHeight : windowHeight;
        if (renderWidth <= 0 || renderHeight <= 0) {
            return;
        }

        VNCRuntimeEnsureInitialZoomApplied(vncClient, (float)renderWidth, (float)renderHeight, (float)textureWidth, (float)textureHeight);
        float baseScale = VNCRuntimeComputeFitScale((float)renderWidth, (float)renderHeight, (float)textureWidth, (float)textureHeight);
        float userZoomScale = MAX(1.0f, (float)vncClient.currentZoomScale);
        float zoomCenterX = (float)vncClient.zoomCenterX;
        float zoomCenterY = (float)vncClient.zoomCenterY;

        float finalScale = baseScale * userZoomScale;
        float scaledWidthF = (float)textureWidth * finalScale;
        float scaledHeightF = (float)textureHeight * finalScale;

        float offsetXF = 0.0f;
        float offsetYF = 0.0f;
        if (vncClient.hasSmoothOrigin && userZoomScale > 1.001f) {
            offsetXF = (float)vncClient.smoothOriginX;
            offsetYF = (float)vncClient.smoothOriginY;
        } else {
            offsetXF = (float)renderWidth * zoomCenterX - scaledWidthF * zoomCenterX + (float)vncClient.viewOffsetX;
            offsetYF = (float)renderHeight * zoomCenterY - scaledHeightF * zoomCenterY + (float)vncClient.viewOffsetY;
        }

        float topSafe = VNCRuntimeTopSafeInset(sdlWindow, (float)renderHeight);
        float kbCovered = VNCRuntimeKeyboardCoveredHeight((float)renderHeight);
        float visibleBottomF = fmaxf(topSafe + 80.0f, (float)renderHeight - kbCovered);
        float usableHeightF = visibleBottomF - topSafe;

        if (scaledWidthF <= (float)renderWidth) {
            offsetXF = ((float)renderWidth - scaledWidthF) * 0.5f;
        } else {
            if (offsetXF > 0.0f) offsetXF = 0.0f;
            if (offsetXF + scaledWidthF < (float)renderWidth) offsetXF = (float)renderWidth - scaledWidthF;
        }

        if (scaledHeightF <= usableHeightF) {
            offsetYF = topSafe + (usableHeightF - scaledHeightF) * 0.5f;
        } else {
            if (offsetYF > topSafe) offsetYF = topSafe;
            if (offsetYF + scaledHeightF < visibleBottomF) offsetYF = visibleBottomF - scaledHeightF;

            // 键盘展开或高度变化时，自动把当前远端光标（以及对应输入框）抬升到键盘工具栏上方可视区
            if (kbCovered > 1.0f) {
                float curCursorY = offsetYF + ((float)vncClient.currentMouseY * scaledHeightF) / (float)textureHeight;
                float comfortTop = topSafe + fminf(36.0f, usableHeightF * 0.25f);
                float comfortBottom = fmaxf(comfortTop, visibleBottomF - fminf(48.0f, usableHeightF * 0.28f));
                if (curCursorY > comfortBottom) {
                    offsetYF -= (curCursorY - comfortBottom);
                } else if (curCursorY < comfortTop) {
                    offsetYF += (comfortTop - curCursorY);
                }
                if (offsetYF > topSafe) offsetYF = topSafe;
                if (offsetYF + scaledHeightF < visibleBottomF) offsetYF = visibleBottomF - scaledHeightF;
            }
        }

        vncClient.smoothOriginX = offsetXF;
        vncClient.smoothOriginY = offsetYF;
        vncClient.hasSmoothOrigin = (userZoomScale > 1.001f);
        vncClient.viewOffsetX = (int)lroundf(offsetXF - ((float)renderWidth * zoomCenterX - scaledWidthF * zoomCenterX));
        vncClient.viewOffsetY = (int)lroundf(offsetYF - ((float)renderHeight * zoomCenterY - scaledHeightF * zoomCenterY));

        int expected = 0;
        if (!atomic_compare_exchange_strong(&g_presentInProgress, &expected, 1)) {
            return;
        }

        SDL_FRect dstRect = {offsetXF, offsetYF, scaledWidthF, scaledHeightF};
        int cursorScreenX = (int)lroundf(offsetXF + ((float)vncClient.currentMouseX * scaledWidthF) / (float)textureWidth);
        int cursorScreenY = (int)lroundf(offsetYF + ((float)vncClient.currentMouseY * scaledHeightF) / (float)textureHeight);
        cursorScreenX = MAX(5, MIN(renderWidth - 5, cursorScreenX));
        cursorScreenY = MAX(5, MIN(renderHeight - 5, cursorScreenY));
        VNCRuntimeRecordCursorScreenY(cursorScreenY, (float)renderHeight);

        SDL_SetRenderDrawColor(sdlRenderer, 0, 0, 0, 255);
        SDL_RenderClear(sdlRenderer);
        SDL_RenderTexture(sdlRenderer, sdlTexture, NULL, &dstRect);
        VNCRuntimeDrawMacOSCursor(sdlRenderer, cursorScreenX, cursorScreenY, finalScale);
        SDL_RenderPresent(sdlRenderer);

        g_lastPresentTime = CFAbsoluteTimeGetCurrent();
        atomic_store(&g_presentInProgress, 0);
    });
}

// 强制重新渲染当前帧（用于光标位置更新时无VNC更新的情况）
void VNCRuntimeForceRender(ScrcpyVNCClient* vncClient) {
    if (!vncClient || !g_savedRenderer || !g_savedTexture || !g_savedWindow) {
        return;
    }
    g_savedVNCClient = vncClient;

    // 光标独立节流：使用独立的时间戳，不受VNC帧更新影响
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime elapsed = now - g_lastCursorRenderTime;
    if (elapsed < kMinCursorRenderInterval) {
        return;  // 跳过过于频繁的光标渲染请求
    }
    g_lastCursorRenderTime = now;

    // 在渲染队列中执行（确保主线程）
    dispatch_async(VNCGetRenderQueue(), ^{
        SDL_Renderer* sdlRenderer = g_savedRenderer;
        SDL_Texture* sdlTexture = g_savedTexture;
        SDL_Window* sdlWindow = g_savedWindow;

        if (!sdlRenderer || !sdlTexture || !sdlWindow) {
            return;
        }

        // 获取窗口和纹理尺寸
        int windowWidth, windowHeight;
        SDL_GetWindowSize(sdlWindow, &windowWidth, &windowHeight);

        int textureWidth = sdlTexture ? sdlTexture->w : 0;
        int textureHeight = sdlTexture ? sdlTexture->h : 0;

        // 获取渲染器的逻辑尺寸
        int logicalWidth = 0, logicalHeight = 0;
        SDL_RendererLogicalPresentation logicalMode = SDL_LOGICAL_PRESENTATION_DISABLED;
        SDL_GetRenderLogicalPresentation(sdlRenderer, &logicalWidth, &logicalHeight, &logicalMode);

        int renderWidth = logicalWidth > 0 ? logicalWidth : windowWidth;
        int renderHeight = logicalHeight > 0 ? logicalHeight : windowHeight;

        // 计算缩放
        VNCRuntimeEnsureInitialZoomApplied(vncClient, (float)renderWidth, (float)renderHeight, (float)textureWidth, (float)textureHeight);
        float baseScale = VNCRuntimeComputeFitScale((float)renderWidth, (float)renderHeight, (float)textureWidth, (float)textureHeight);

        float userZoomScale = MAX(1.0f, (float)vncClient.currentZoomScale);
        float zoomCenterX = (float)vncClient.zoomCenterX;
        float zoomCenterY = (float)vncClient.zoomCenterY;

        float finalScale = baseScale * userZoomScale;
        float scaledWidthF = (float)textureWidth * finalScale;
        float scaledHeightF = (float)textureHeight * finalScale;

        float offsetXF = 0.0f;
        float offsetYF = 0.0f;
        if (vncClient.hasSmoothOrigin && userZoomScale > 1.001f) {
            offsetXF = (float)vncClient.smoothOriginX;
            offsetYF = (float)vncClient.smoothOriginY;
        } else {
            float centerX = (float)renderWidth * zoomCenterX;
            float centerY = (float)renderHeight * zoomCenterY;
            offsetXF = centerX - scaledWidthF * zoomCenterX + (float)vncClient.viewOffsetX;
            offsetYF = centerY - scaledHeightF * zoomCenterY + (float)vncClient.viewOffsetY;
        }

        // 边界检查（顶部允许下移至灵动岛下方 topSafe，底部在键盘展开时自动上移至键盘工具栏上方 visibleBottomF）
        float topSafe = VNCRuntimeTopSafeInset(sdlWindow, (float)renderHeight);
        float kbCovered = VNCRuntimeKeyboardCoveredHeight((float)renderHeight);
        float visibleBottomF = fmaxf(topSafe + 80.0f, (float)renderHeight - kbCovered);
        int topSafeInt = (int)lroundf(topSafe);
        int visibleBottomInt = (int)lroundf(visibleBottomF);
        float usableHeightF = visibleBottomF - topSafe;

        if (scaledWidthF <= (float)renderWidth) {
            offsetXF = ((float)renderWidth - scaledWidthF) * 0.5f;
        } else {
            if (offsetXF > 0.0f) offsetXF = 0.0f;
            if (offsetXF + scaledWidthF < (float)renderWidth) offsetXF = (float)renderWidth - scaledWidthF;
        }
        if (scaledHeightF <= usableHeightF) {
            offsetYF = topSafe + (usableHeightF - scaledHeightF) * 0.5f;
        } else {
            if (offsetYF > topSafe) offsetYF = topSafe;
            if (offsetYF + scaledHeightF < visibleBottomF) offsetYF = visibleBottomF - scaledHeightF;
        }

        int scaledWidth = (int)lroundf(scaledWidthF);
        int scaledHeight = (int)lroundf(scaledHeightF);
        int offsetX = (int)lroundf(offsetXF);
        int offsetY = (int)lroundf(offsetYF);

        // 计算光标位置（用于边缘跟随检测）
        int remoteMouseX = vncClient.currentMouseX;
        int remoteMouseY = vncClient.currentMouseY;

        // 先计算光标的屏幕位置（用于边缘跟随检测）
        int tempCursorScreenX = offsetX + (remoteMouseX * scaledWidth) / textureWidth;
        int tempCursorScreenY = offsetY + (remoteMouseY * scaledHeight) / textureHeight;

        // 🔄 边缘跟随检测和视图偏移调整
        BOOL viewportPanned = NO;
        if (g_mouseMovedThisFrame) {
            int oldOffX = offsetX;
            int oldOffY = offsetY;
            VNCRuntimeCheckCursorEdgeFollow(vncClient, tempCursorScreenX, tempCursorScreenY,
                                          remoteMouseX, remoteMouseY,
                                          renderWidth, renderHeight, topSafeInt, visibleBottomInt, &offsetX, &offsetY,
                                          scaledWidth, scaledHeight, textureWidth, textureHeight, finalScale);

            if (offsetX != oldOffX || offsetY != oldOffY) {
                viewportPanned = YES;
                offsetXF = (float)offsetX;
                offsetYF = (float)offsetY;
                vncClient.smoothOriginX = offsetXF;
                vncClient.smoothOriginY = offsetYF;
                vncClient.hasSmoothOrigin = (userZoomScale > 1.001f);
            }
            int centerXInt = (int)(renderWidth * zoomCenterX);
            int centerYInt = (int)(renderHeight * zoomCenterY);
            // 更新VNC客户端的视图偏移量
            vncClient.viewOffsetX = offsetX - (centerXInt - (int)(scaledWidth * zoomCenterX));
            vncClient.viewOffsetY = offsetY - (centerYInt - (int)(scaledHeight * zoomCenterY));

            // 重置鼠标移动标记
            g_mouseMovedThisFrame = NO;
        }

        SDL_FRect dstRect = {offsetXF, offsetYF, scaledWidthF, scaledHeightF};

        // 使用（可能已调整的）offsetXF/Y重新计算光标屏幕位置
        int cursorScreenX = (int)lroundf(offsetXF + ((float)remoteMouseX * scaledWidthF) / (float)textureWidth);
        int cursorScreenY = (int)lroundf(offsetYF + ((float)remoteMouseY * scaledHeightF) / (float)textureHeight);

        // 限制光标在屏幕边缘
        const int CURSOR_EDGE_MARGIN = 5;
        if (cursorScreenX < CURSOR_EDGE_MARGIN) {
            cursorScreenX = CURSOR_EDGE_MARGIN;
        } else if (cursorScreenX > renderWidth - CURSOR_EDGE_MARGIN) {
            cursorScreenX = renderWidth - CURSOR_EDGE_MARGIN;
        }
        if (cursorScreenY < CURSOR_EDGE_MARGIN) {
            cursorScreenY = CURSOR_EDGE_MARGIN;
        } else if (cursorScreenY > renderHeight - CURSOR_EDGE_MARGIN) {
            cursorScreenY = renderHeight - CURSOR_EDGE_MARGIN;
        }
        VNCRuntimeRecordCursorScreenY(cursorScreenY, (float)renderHeight);

        // 检查是否有正在进行的present（原子操作）
        if (atomic_load(&g_presentInProgress)) {
            return;  // 渲染正在进行，无需独立渲染
        }

        // 检查节流 - 边缘平移时提高至 120fps 以保持绝对跟手
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        CFAbsoluteTime elapsed = now - g_lastPresentTime;
        CFAbsoluteTime minInterval = viewportPanned ? (1.0 / 120.0) : kMinPresentInterval;
        if (elapsed < minInterval) {
            return;  // 距离上次渲染太近，跳过
        }

        // VNC空闲时，光标独立渲染（使用原子CAS确保只有一个渲染线程）
        int expected = 0;
        if (!atomic_compare_exchange_strong(&g_presentInProgress, &expected, 1)) {
            return;  // 另一个渲染正在进行
        }

        SDL_SetRenderDrawColor(sdlRenderer, 0, 0, 0, 255);
        SDL_RenderClear(sdlRenderer);
        SDL_RenderTexture(sdlRenderer, sdlTexture, NULL, &dstRect);
        VNCRuntimeDrawMacOSCursor(sdlRenderer, cursorScreenX, cursorScreenY, finalScale);
        SDL_RenderPresent(sdlRenderer);

        g_lastPresentTime = CFAbsoluteTimeGetCurrent();
        atomic_store(&g_presentInProgress, 0);
    });
}

// 本地 Metal GPU 即时焦点锚定缩放渲染（零网络等待，60/120fps 连贯流畅）
void VNCRuntimeApplyZoomAndRender(ScrcpyVNCClient* vncClient, CGFloat newScale, CGFloat normCenterX, CGFloat normCenterY, BOOL isFinal) {
    if (!vncClient || !vncClient.connected) {
        return;
    }

    void (^performZoomRender)(void) = ^{
        SDL_Renderer* sdlRenderer = g_savedRenderer;
        SDL_Texture* sdlTexture = g_savedTexture;
        SDL_Window* sdlWindow = g_savedWindow;

        if (!sdlRenderer || !sdlTexture || !sdlWindow || !vncClient.connected) {
            return;
        }

        int windowWidth = 0, windowHeight = 0;
        SDL_GetWindowSize(sdlWindow, &windowWidth, &windowHeight);

        int textureWidth = sdlTexture->w;
        int textureHeight = sdlTexture->h;
        if (textureWidth <= 0 || textureHeight <= 0) {
            return;
        }

        int logicalWidth = 0, logicalHeight = 0;
        SDL_RendererLogicalPresentation logicalMode = SDL_LOGICAL_PRESENTATION_DISABLED;
        SDL_GetRenderLogicalPresentation(sdlRenderer, &logicalWidth, &logicalHeight, &logicalMode);

        float renderWidth = (float)(logicalWidth > 0 ? logicalWidth : windowWidth);
        float renderHeight = (float)(logicalHeight > 0 ? logicalHeight : windowHeight);
        if (renderWidth <= 0.0f || renderHeight <= 0.0f) {
            return;
        }

        VNCRuntimeEnsureInitialZoomApplied(vncClient, renderWidth, renderHeight, (float)textureWidth, (float)textureHeight);
        float baseScale = VNCRuntimeComputeFitScale(renderWidth, renderHeight, (float)textureWidth, (float)textureHeight);
        float maxZoom = VNCRuntimeGetMaxZoomScale();
        float oldScale = fmaxf(1.0f, (float)vncClient.currentZoomScale);
        float clampedScale = fmaxf(1.0f, fminf(maxZoom, (float)newScale));

        float oldW = (float)textureWidth * baseScale * oldScale;
        float oldH = (float)textureHeight * baseScale * oldScale;
        float oldOx = (vncClient.hasSmoothOrigin && oldScale > 1.001f)
            ? (float)vncClient.smoothOriginX
            : (renderWidth - oldW) * 0.5f;
        float oldOy = (vncClient.hasSmoothOrigin && oldScale > 1.001f)
            ? (float)vncClient.smoothOriginY
            : (renderHeight - oldH) * 0.5f;

        float px = (float)MAX(0.0, MIN(1.0, normCenterX)) * renderWidth;
        float py = (float)MAX(0.0, MIN(1.0, normCenterY)) * renderHeight;

        float u = (oldW > 0.0f) ? ((px - oldOx) / oldW) : 0.5f;
        float v = (oldH > 0.0f) ? ((py - oldOy) / oldH) : 0.5f;

        float newW = (float)textureWidth * baseScale * clampedScale;
        float newH = (float)textureHeight * baseScale * clampedScale;

        float newOx = px - u * newW;
        float newOy = py - v * newH;

        float topSafe = VNCRuntimeTopSafeInset(sdlWindow, renderHeight);
        float kbCovered = VNCRuntimeKeyboardCoveredHeight(renderHeight);
        float visibleBottom = fmaxf(topSafe + 80.0f, renderHeight - kbCovered);
        float usableHeight = visibleBottom - topSafe;

        if (newW <= renderWidth) {
            newOx = (renderWidth - newW) * 0.5f;
        } else {
            if (newOx > 0.0f) newOx = 0.0f;
            if (newOx + newW < renderWidth) newOx = renderWidth - newW;
        }
        if (newH <= usableHeight) {
            newOy = topSafe + (usableHeight - newH) * 0.5f;
        } else {
            if (newOy > topSafe) newOy = topSafe;
            if (newOy + newH < visibleBottom) newOy = visibleBottom - newH;
        }

        vncClient.currentZoomScale = clampedScale;
        atomic_store_explicit(&g_vncCurrentZoomScaleX1000, (int)lroundf(clampedScale * 1000.0f), memory_order_relaxed);
        vncClient.zoomCenterX = normCenterX;
        vncClient.zoomCenterY = normCenterY;
        vncClient.smoothOriginX = newOx;
        vncClient.smoothOriginY = newOy;
        vncClient.hasSmoothOrigin = (clampedScale > 1.001f);
        if (clampedScale <= 1.001f && kbCovered < 1.0f) {
            vncClient.viewOffsetX = 0;
            vncClient.viewOffsetY = 0;
        } else {
            vncClient.viewOffsetX = (int)lroundf(newOx - (px - newW * (float)normCenterX));
            vncClient.viewOffsetY = (int)lroundf(newOy - (py - newH * (float)normCenterY));
        }

        // 缩放屏幕时自动将鼠标移动到当前可视区域正中间对应的远端桌面坐标
        if (newW > 1.0f && newH > 1.0f) {
            float targetScreenY = (kbCovered >= 1.0f) ? ((topSafe + visibleBottom) * 0.5f) : (renderHeight * 0.5f);
            float centerNormU = (renderWidth * 0.5f - newOx) / newW;
            float centerNormV = (targetScreenY - newOy) / newH;
            centerNormU = fmaxf(0.0f, fminf(1.0f, centerNormU));
            centerNormV = fmaxf(0.0f, fminf(1.0f, centerNormV));
            int targetRemoteX = (int)lroundf(centerNormU * (float)(textureWidth - 1));
            int targetRemoteY = (int)lroundf(centerNormV * (float)(textureHeight - 1));
            vncClient.currentMouseX = targetRemoteX;
            vncClient.currentMouseY = targetRemoteY;
            [vncClient syncPointerFromZoomToX:targetRemoteX y:targetRemoteY forceSend:isFinal];
        }

        // 节流保护（最终帧 isFinal 始终立即渲染，避免停在半途）
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (!isFinal && (now - g_lastPresentTime) < (1.0 / 120.0)) {
            return;
        }

        int expected = 0;
        if (!atomic_compare_exchange_strong(&g_presentInProgress, &expected, 1)) {
            return;
        }

        SDL_FRect dstRect = {newOx, newOy, newW, newH};
        float finalScale = baseScale * clampedScale;
        int cursorScreenX = (int)lroundf(newOx + ((float)vncClient.currentMouseX * newW) / (float)textureWidth);
        int cursorScreenY = (int)lroundf(newOy + ((float)vncClient.currentMouseY * newH) / (float)textureHeight);
        cursorScreenX = MAX(5, MIN((int)renderWidth - 5, cursorScreenX));
        cursorScreenY = MAX(5, MIN((int)renderHeight - 5, cursorScreenY));
        VNCRuntimeRecordCursorScreenY(cursorScreenY, renderHeight);

        SDL_SetRenderDrawColor(sdlRenderer, 0, 0, 0, 255);
        SDL_RenderClear(sdlRenderer);
        SDL_RenderTexture(sdlRenderer, sdlTexture, NULL, &dstRect);
        VNCRuntimeDrawMacOSCursor(sdlRenderer, cursorScreenX, cursorScreenY, finalScale);
        SDL_RenderPresent(sdlRenderer);

        g_lastPresentTime = CFAbsoluteTimeGetCurrent();
        atomic_store(&g_presentInProgress, 0);
    };

    if ([NSThread isMainThread]) {
        performZoomRender();
    } else {
        dispatch_async(VNCGetRenderQueue(), performZoomRender);
    }
}

// 清理全局光标纹理资源
void VNCRuntimeCleanupGlobalCursorTexture(void) {
    if (g_cursorTexture) {
        SDL_DestroyTexture(g_cursorTexture);
        g_cursorTexture = NULL;
        g_cursorRenderer = NULL;
        NSLog(@"🧹 [VNCRuntime] Global cursor texture cleaned up");
    }
    if (g_remoteCursorTexture) {
        SDL_DestroyTexture(g_remoteCursorTexture);
        g_remoteCursorTexture = NULL;
        g_remoteCursorRenderer = NULL;
        g_remoteCursorTexW = 0;
        g_remoteCursorTexH = 0;
        g_remoteCursorRenderActive = NO;
    }
}

#pragma mark - 连续更新消息处理支持

/**
 * 自定义的服务器消息处理函数，用于拦截EndOfContinuousUpdates消息
 */
static rfbBool VNCRuntimeHandleServerMessage(rfbClient* client, rfbServerToClientMsg* message) {
    // 检查是否是EndOfContinuousUpdates消息（类型150）
    if (message->type == 150) {
        NSLog(@"📡 [VNCRuntime] Received EndOfContinuousUpdates message from server");
        
        // 获取VNC客户端实例
        ScrcpyVNCClient *vncClient = (__bridge ScrcpyVNCClient*)rfbClientGetClientData(client, (void*)0x1234);
        if (vncClient) {
            // 在主线程处理连续更新状态
            dispatch_async(dispatch_get_main_queue(), ^{
                [vncClient handleEndOfContinuousUpdates];
            });
        }
        
        return TRUE; // 消息已处理
    }
    
    // 对于其他消息，调用原始处理函数
    // 注意：这里我们需要手动读取和处理消息，因为libvncclient的架构问题
    return TRUE;
}

/**
 * 设置连续更新消息拦截
 */
void VNCRuntimeSetupContinuousUpdatesHook(rfbClient* client) {
    if (!client) return;
    
    // 目前libvncclient不直接支持自定义服务器消息处理
    // 我们需要在HandleRFBServerMessage调用后检查是否有自定义消息
    NSLog(@"✅ [VNCRuntime] Continuous updates hook setup completed");
}

/**
 * 检查并处理可能的连续更新消息
 * 这个函数应该在每次接收到服务器消息后调用
 */
void VNCRuntimeCheckForContinuousUpdatesMessage(rfbClient* client) {
    if (!client) return;
    
    // 获取VNC客户端实例
    ScrcpyVNCClient *vncClient = (__bridge ScrcpyVNCClient*)rfbClientGetClientData(client, (void*)0x1234);
    if (!vncClient) return;
    
    // 这里我们可以添加更复杂的消息检测逻辑
    // 目前先使用简单的状态检查
    
    static BOOL hasCheckedForSupport = NO;
    if (!hasCheckedForSupport && vncClient.connected) {
        hasCheckedForSupport = YES;
        
        // 延迟检查服务器是否支持连续更新
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (vncClient.connected && !vncClient.areContinuousUpdatesSupported) {
                NSLog(@"🔍 [VNCRuntime] Server may not support continuous updates, using traditional mode");
            }
        });
    }
}
