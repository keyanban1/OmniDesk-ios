# OmniDesk (iOS / iPadOS)

**OmniDesk** 是一个面向自签侧载与个人 HomeLab 运维场景的**可扩展多工作区 iOS 套件**（默认 Bundle ID：`fun.isong.omnidesk`，最低系统：`iOS 16.0`），基于单一合并 Go 内核与共享内置 Tailscale（`tsnet`）节点构建。

## 当前内置工作区

1. **LinkDesk（远程控制）**：一站式支持 Android ADB (scrcpy)、VNC、Windows RDP、原生 SwiftTerm SSH 终端与内置内网 Web 浏览器。
2. **NodePilot（Proxmox VE 集群管理）**：纯原生 SwiftUI PVE 客户端，支持三网自动路由（内网 / Tailscale / 公网）、VM/LXC 监控与电源管理、快照备份、存储/任务日志以及离线 noVNC / xterm.js 控制台。

## 核心架构特性

- **单一共享 Tailscale (`tsnet`) 节点**：
  - LinkDesk 与 NodePilot 共用同一个进程内 `tsnet.Server`（编译为单份 `libtsnet-forwarder.a`，彻底避免多 Go Runtime 符号冲突并显著减小包体积）；
  - 全功能统一 Tailscale 管理中心：同时支持 **Safari 网页交互登录**、**Auth Key**、**Tailscale OAuth Client 自动续期**、**自定义 Headscale ControlURL**、子网路由接收（`--accept-routes`）与 Tailnet 在线设备自动发现；
  - 登录一次即可在 LinkDesk（端口转发 / SOCKS5 / SSH）与 NodePilot（三网路由 / PVE HTTP & WS 代理）及未来新工作区之间无缝共享隧道。
- **顶部工作区切换器 + 懒加载保活**：
  - 点击顶部导航栏的工作区胶囊即可在所有已注册工作区之间一键切换，各工作区完整保留自身的底部 Tab 与导航栈结构（无双层 TabBar）；
  - 工作区按需首次加载，切换后保持视图与连接状态不销毁；
  - 支持 URL Scheme 直达：`omnidesk://workspace/linkdesk`、`omnidesk://workspace/nodepilot` 以及向后兼容 `linkdesk://...`。
- **宿主公共底座**：统一外观主题（跟随系统 / 浅色 / 深色）、统一默认启动工作区设置、启动动画开关与前后台生命周期调度。

## 如何扩展第 3 / 第 4 个工作区

得益于 Xcode 16 的文件系统同步组（`PBXFileSystemSynchronizedRootGroup`）与 `WorkspaceDescriptor` 插件协议，后续新增一个软件工作区只需 3 步：

1. 在 `scrcpy-app/Scrcpy Remote/Workspaces/<NewApp>/` 下放入新工作区的 SwiftUI 源码（Xcode 会自动将其纳入主 Target 编译）；
2. 在 [WorkspaceModule.swift](scrcpy-app/Scrcpy%20Remote/Host/WorkspaceModule.swift) 的 `WorkspaceID` 追加新 `case`，实现一个 `WorkspaceDescriptor` 并在 `WorkspaceRegistry.defaultWorkspaces()` 中注册；
3. 在新工作区的一级导航视图上添加一行 `.workspaceSwitcherToolbar()`，即可自动接入顶部切换菜单、全局设置、共享 Tailscale 节点与统一主题。

## 构建与侧载安装

### GitHub Actions 云构建（推荐，无需本地 macOS）

1. 将 `OmniDesk-ios` 目录作为独立仓库推送至 GitHub；
2. 在仓库 **Actions → Build iOS IPA** 触发构建（已内置 `adb-mobile` / `openssl` / `libsdl` / `ffmpeg` / `vncclient` / `freerdp` 6 个原生库缓存，并自动拉取离线 noVNC/xterm.js 资源与执行全量 Go 单元测试）；
3. 下载 Artifact 中的 `OmniDesk-Release-unsigned.ipa`，使用 **AltStore / SideStore / Sideloadly / 个人证书** 签名安装到 iPhone / iPad 即可。

### 本地 Go 内核单测（Windows / macOS / Linux）

```powershell
cd porting/libtsnet
go vet ./lib/... ./pve/...
go test -v ./lib/... ./pve/...
```

## ProxyWeb

ProxyWeb is an isolated in-app browser and download workspace for an existing
SOCKS5, HTTP CONNECT, or HTTPS CONNECT proxy inside your Tailnet. It reuses the
same embedded Tailscale node as the other OmniDesk workspaces and never changes
the system proxy.

1. Start the shared Tailscale node in OmniDesk settings and wait until it is
   connected.
2. Open **ProxyWeb → 代理配置 → 新建代理配置**.
3. Select SOCKS5, HTTP, or HTTPS. Enter the Tailnet IP or MagicDNS hostname and
   port; enter credentials only when the upstream proxy requires them.
4. Run **测试连接**, then select **保存并应用**. Passwords are stored in the
   iOS Keychain and are not included in profile JSON or logs.
5. On iOS 17 or later, browse and download in ProxyWeb. Downloads appear in
   the **下载** tab and can be previewed or shared to Files. iOS 16 keeps proxy
   profile management and testing available, but deliberately blocks proxied
   WebKit navigation instead of silently falling back to direct traffic.
