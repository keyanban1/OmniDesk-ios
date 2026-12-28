//
//  WorkspaceModule.swift
//  OmniDesk
//
//  Extensible plugin contract for OmniDesk multi-workspace architecture (2 -> 3 -> 4+ workspaces).
//

import SwiftUI

/// Stable identifiers for installed workspaces.
/// To add a 3rd or 4th workspace in the future, append a case here and register
/// its `WorkspaceDescriptor` inside `WorkspaceRegistry.defaultWorkspaces()`.
enum WorkspaceID: String, CaseIterable, Identifiable, Codable {
    case linkDesk = "linkdesk"
    case nodePilot = "nodepilot"
    case proxyWeb = "proxyweb"
    case dockerPilot = "dockerpilot"
    case shellPilot = "shellpilot"
    case vaultPilot = "vaultpilot"

    var id: String { rawValue }
}

/// Configurable startup target when OmniDesk launches.
enum WorkspaceLaunchBehavior: String, CaseIterable, Identifiable, Codable {
    case rememberLast = "remember_last"
    case linkDesk = "linkdesk"
    case nodePilot = "nodepilot"
    case proxyWeb = "proxyweb"
    case dockerPilot = "dockerpilot"
    case shellPilot = "shellpilot"
    case vaultPilot = "vaultpilot"

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .rememberLast:
            return "记住上次使用的工作区"
        case .linkDesk:
            return "始终启动到 LinkDesk（远程控制）"
        case .nodePilot:
            return "始终启动到 NodePilot（PVE 集群）"
        case .proxyWeb:
            return "始终启动到 ProxyWeb（代理网页）"
        case .dockerPilot:
            return "始终启动到 DockerPilot（容器监控）"
        case .shellPilot:
            return "始终启动到 ShellPilot（SSH 终端）"
        case .vaultPilot:
            return "始终启动到 VaultPilot（云盘与加密媒体）"
        }
    }
}

/// Standard plugin descriptor implemented by every workspace hosted in OmniDesk.
protocol WorkspaceDescriptor {
    var id: WorkspaceID { get }
    var name: String { get }
    var shortName: String { get }
    var subtitle: String { get }
    var systemImage: String { get }
    var accentColor: Color { get }
    @MainActor func makeRootView() -> AnyView
}

/// Canonical shared storage paths used across host & workspaces so all modules
/// share the exact same Tailscale node state on disk.
enum OmniDeskSharedPaths {
    static var tailscaleStateDirectory: String {
        let libraryPath = NSSearchPathForDirectoriesInDomains(.libraryDirectory, .userDomainMask, true).first
            ?? NSTemporaryDirectory()
        let dir = (libraryPath as NSString).appendingPathComponent("OmniDesk/TailscaleState")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }
}

// MARK: - Built-in Workspace Descriptors

struct LinkDeskWorkspaceDescriptor: WorkspaceDescriptor {
    let id: WorkspaceID = .linkDesk
    let name: String = "LinkDesk"
    let shortName: String = "远程控制"
    let subtitle: String = "ADB · VNC · RDP · 内网 Web"
    let systemImage: String = "display.2"
    let accentColor: Color = .blue

    @MainActor
    func makeRootView() -> AnyView {
        AnyView(MainContentView())
    }
}

struct NodePilotWorkspaceDescriptor: WorkspaceDescriptor {
    let id: WorkspaceID = .nodePilot
    let name: String = "NodePilot"
    let shortName: String = "PVE 集群"
    let subtitle: String = "Proxmox VE · 节点监控 · 控制台"
    let systemImage: String = "server.rack"
    let accentColor: Color = .indigo

    @MainActor
    func makeRootView() -> AnyView {
        AnyView(NodePilotRootView())
    }
}

struct ProxyWebWorkspaceDescriptor: WorkspaceDescriptor {
    let id: WorkspaceID = .proxyWeb
    let name: String = "ProxyWeb"
    let shortName: String = "代理网页"
    let subtitle: String = "SOCKS5 / HTTP(S) 代理 · 网页浏览 · 文件上传下载"
    let systemImage: String = "globe"
    let accentColor: Color = .teal

    @MainActor
    func makeRootView() -> AnyView {
        AnyView(ProxyWebRootView())
    }
}

struct DockerPilotWorkspaceDescriptor: WorkspaceDescriptor {
    let id: WorkspaceID = .dockerPilot
    let name: String = "DockerPilot"
    let shortName: String = "容器监控"
    let subtitle: String = "SSH 隧道 / Remote API · 容器监控 · 实时日志 · 终端"
    let systemImage: String = "shippingbox.fill"
    let accentColor: Color = .cyan

    @MainActor
    func makeRootView() -> AnyView {
        AnyView(DockerPilotRootView())
    }
}

struct ShellPilotWorkspaceDescriptor: WorkspaceDescriptor {
    let id: WorkspaceID = .shellPilot
    let name: String = "ShellPilot"
    let shortName: String = "SSH 终端"
    let subtitle: String = "多标签终端 · SFTP 文件 · 钥匙串 · 跳板机 · 端口转发"
    let systemImage: String = "terminal.fill"
    let accentColor: Color = .mint

    @MainActor
    func makeRootView() -> AnyView {
        AnyView(ShellPilotRootView())
    }
}

struct VaultPilotWorkspaceDescriptor: WorkspaceDescriptor {
    let id: WorkspaceID = .vaultPilot
    let name: String = "VaultPilot"
    let shortName: String = "云盘媒体"
    let subtitle: String = "WebDAV · SFTP · SMB · FTP · S3 · Rclone Crypt 实时解密"
    let systemImage: String = "externaldrive.fill.badge.icloud"
    let accentColor: Color = .orange

    @MainActor
    func makeRootView() -> AnyView {
        AnyView(VaultPilotRootView())
    }
}

/// Concrete type-erased wrapper so SwiftUI `ForEach` works cleanly across all Swift versions.
struct AnyWorkspaceDescriptor: Identifiable {
    let id: WorkspaceID
    let name: String
    let shortName: String
    let subtitle: String
    let systemImage: String
    let accentColor: Color
    private let rootBuilder: @MainActor () -> AnyView

    init<D: WorkspaceDescriptor>(_ descriptor: D) {
        self.id = descriptor.id
        self.name = descriptor.name
        self.shortName = descriptor.shortName
        self.subtitle = descriptor.subtitle
        self.systemImage = descriptor.systemImage
        self.accentColor = descriptor.accentColor
        self.rootBuilder = { descriptor.makeRootView() }
    }

    @MainActor
    func makeRootView() -> AnyView {
        rootBuilder()
    }
}

/// Central registry of workspaces. Future workspaces (3rd, 4th, ...) only need
/// to be appended here to appear automatically in the top workspace switcher,
/// global settings, and URL scheme router.
enum WorkspaceRegistry {
    static func defaultWorkspaces() -> [AnyWorkspaceDescriptor] {
        [
            AnyWorkspaceDescriptor(LinkDeskWorkspaceDescriptor()),
            AnyWorkspaceDescriptor(NodePilotWorkspaceDescriptor()),
            AnyWorkspaceDescriptor(ProxyWebWorkspaceDescriptor()),
            AnyWorkspaceDescriptor(DockerPilotWorkspaceDescriptor()),
            AnyWorkspaceDescriptor(ShellPilotWorkspaceDescriptor()),
            AnyWorkspaceDescriptor(VaultPilotWorkspaceDescriptor())
        ]
    }
}
