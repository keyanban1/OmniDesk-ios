//
//  ScrcpyVNCRuntime.h
//  VNCClient
//
//  Created by Ethan on 6/28/25.
//

#ifndef ScrcpyVNCRuntime_h
#define ScrcpyVNCRuntime_h

#import <Foundation/Foundation.h>
#import <SDL3/SDL.h>
#import <rfb/rfbclient.h>
#import "ScrcpyBlockWrapper.h"

@class ScrcpyVNCClient;

// VNC runtime callback setup functions

rfbBool VNCRuntimeMallocFrameBuffer(rfbClient* client, ScrcpyVNCClient *vncClient, SDL_Window **sdlWindow, SDL_Renderer **sdlRenderer, SDL_Texture **sdlTexture);

/**
 * 设置帧缓冲区更新回调
 */
void VNCRuntimeSetupGotFrameBufferUpdateCallback(rfbClient* client, SDL_Texture* sdlTexture, SDL_Renderer* sdlRenderer, SDL_Window* sdlWindow);

/**
 * 设置鼠标位置处理回调
 */
void VNCRuntimeSetupHandleCursorPosCallback(rfbClient* client, int* currentMouseX, int* currentMouseY);

/**
 * 设置密码获取回调
 */
void VNCRuntimeSetupGetPasswordCallback(rfbClient* client, NSString* password);

/**
 * 设置凭据获取回调
 */
void VNCRuntimeSetupGetCredentialCallback(rfbClient* client, NSString* user, NSString* password);

/**
 * 设置远程主机剪贴板回调（支持将远程主机复制的内容实时同步到 iOS 系统剪贴板）
 */
void VNCRuntimeSetupGotXCutTextCallback(rfbClient* client);

/**
 * 记录本端刚发往远程主机的剪贴板内容，用于过滤服务端回传自回显
 */
void VNCRuntimeNoteLocalClipboardSent(NSString *text);

/**
 * 清理所有VNC回调
 */
void VNCRuntimeCleanupCallbacks(rfbClient* client);

/**
 * 绘制macOS风格的鼠标光标
 */
void VNCRuntimeDrawMacOSCursor(SDL_Renderer* renderer, int x, int y, float scale);

/**
 * 设置鼠标移动标记（由拖拽处理函数调用）
 */
void VNCRuntimeSetMouseMoved(void);

/**
 * 强制重新渲染当前帧（用于光标位置更新时无VNC更新的情况）
 * @param vncClient VNC客户端实例
 */
void VNCRuntimeForceRender(ScrcpyVNCClient* vncClient);

/**
 * 本地 Metal GPU 即时焦点锚定缩放渲染（不走网络请求，流畅 60/120fps）
 */
void VNCRuntimeApplyZoomAndRender(ScrcpyVNCClient* vncClient, CGFloat newScale, CGFloat normCenterX, CGFloat normCenterY, BOOL isFinal);

/**
 * 获取当前 VNC 会话累计渲染帧数与真实接收字节数（内核 TCP_CONNECTION_INFO，供状态悬浮窗）
 */
void VNCRuntimeGetStreamStats(uint64_t *framesOut, uint64_t *bytesOut);

/**
 * 注册 / 清除当前活跃的 VNC TCP socket fd，用于零开销查询内核真实网速与 RTT
 */
void VNCRuntimeSetActiveSocketFd(int fd);

/**
 * 查询当前 VNC 连接的内核 TCP 统计信息（真实接收字节数、平滑 RTT ms、是否为回环代理）
 */
BOOL VNCRuntimeQueryTCPStats(uint64_t * _Nullable rxBytesOut, uint32_t * _Nullable rttMsOut, BOOL * _Nullable isLoopbackOut);

/**
 * VNC 画质模式偏好变更通知（用于同步 ScrcpyVNCClient、状态栏 HUD 与悬浮工具栏）
 */
extern NSString * _Nonnull const ScrcpyVNCQualityModeDidChangeNotification;

/**
 * 获取 / 设置 VNC 画质模式偏好（持久化保存）：
 * -1 = 自动 (Auto), 0 = 高清 (HD), 1 = 均衡 (Balanced), 2 = 省流 (LowBW)
 */
int VNCRuntimeGetQualityModePreference(void);
void VNCRuntimeSetQualityModePreference(int mode);

/**
 * 获取 / 更新当前 VNC 生效画质档位：
 * 0 = 高清 (HD), 1 = 均衡 (Balanced), 2 = 省流/弱网 (LowBW)
 */
int VNCRuntimeGetAdaptiveQualityTier(void);
void VNCRuntimeSetAdaptiveQualityTier(int tier);

/**
 * 按当前网络档位动态下发 RFB SetEncodings（仅变更编码优先级与压缩等级，
 * 不改变 PixelFormat，零断连风险；调用方需已持有 rfbWriteLock）。
 */
rfbBool VNCRuntimeSendAdaptiveEncodings(rfbClient* client, int tier, int baseCompressLevel);

/**
 * 读取 VNC 画面显示模式：YES = 填满屏幕 (Fill, 默认)，NO = 适应屏幕 (Fit)
 */
BOOL VNCRuntimeIsFillDisplayMode(void);

/**
 * 获取当前远程鼠标在本地渲染屏幕中的归一化 Y 坐标 (0.0~1.0，无效返回 -1.0)
 * 供键盘弹出时智能上移屏幕，防止输入法遮挡底部输入框。
 */
float VNCRuntimeGetCursorScreenYRatio(void);

/**
 * 通知 VNC 渲染与边缘跟随引擎当前底部被键盘 + 工具栏遮挡的高度占比（0.0 = 键盘关闭，0.0~0.78 = 键盘展开）。
 * VNC 画面始终在物理屏幕 [灵动岛安全区, 键盘上方] 的真实可视区间内平移，避免 UIView.transform 将鼠标推出屏幕顶部。
 */
void VNCRuntimeSetKeyboardCoveredRatio(float coveredRatio);

/**
 * VNC 鼠标灵敏度 (0.4~3.0，默认 1.0) 与滚轮速度 (0.4~3.0，默认 1.0) 读写接口
 */
float VNCRuntimeGetMouseSensitivity(void);
void VNCRuntimeSetMouseSensitivity(float sensitivity);
float VNCRuntimeGetScrollSpeed(void);
void VNCRuntimeSetScrollSpeed(float speed);

/**
 * 获取当前 VNC 实际缩放倍数与允许的最大缩放倍数（基准 1.0 = 完整适应屏幕 Fit，
 * 填满屏幕 Fill 模式下初始即自动处于 fillZoomScale，可自由捏合缩小回 1.0 查看整个桌面）
 */
float VNCRuntimeGetCurrentZoomScale(void);
float VNCRuntimeGetMaxZoomScale(void);

/**
 * 清理全局光标纹理资源
 */
void VNCRuntimeCleanupGlobalCursorTexture(void);

/**
 * 设置连续更新消息拦截
 */
void VNCRuntimeSetupContinuousUpdatesHook(rfbClient* client);

/**
 * 检查并处理可能的连续更新消息
 */
void VNCRuntimeCheckForContinuousUpdatesMessage(rfbClient* client);

/**
 * 设置帧缓冲区更新完成回调（在所有矩形更新完成后调用）
 */
void VNCRuntimeSetupFinishedFrameBufferUpdateCallback(rfbClient* client, SDL_Texture* sdlTexture, SDL_Renderer* sdlRenderer, SDL_Window* sdlWindow);

/**
 * 安装 libvncclient 的日志钩子，捕获连接/认证失败的具体原因。
 * 幂等；应在 rfbInitClient 之前调用一次。
 */
void VNCRuntimeInstallLogCapture(void);

/**
 * 清空已捕获的失败原因（在每次 rfbInitClient 之前调用）。
 */
void VNCRuntimeResetLastFailureReason(void);

/**
 * 返回一个面向用户的失败原因（已本地化归类：密码错误 / 尝试次数过多 /
 * 连接被拒绝等），若没有可识别的具体原因则返回 nil。
 */
NSString * _Nullable VNCRuntimeLocalizedFailureReason(void);

/**
 * 记录本地最近一次指针输入时间，用于在拖动/操作保护窗口内屏蔽服务端延迟回传的 PointerPos 覆写
 */
void VNCRuntimeNoteLocalPointerActivity(void);

#endif /* ScrcpyVNCRuntime_h */
