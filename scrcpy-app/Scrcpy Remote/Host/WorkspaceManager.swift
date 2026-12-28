//
//  WorkspaceManager.swift
//  OmniDesk
//
//  Manages active workspace switching, lazy-mount keep-alive, and global host sheets.
//

import SwiftUI
import UIKit

@MainActor
final class WorkspaceManager: ObservableObject {
    static let shared = WorkspaceManager()

    let workspaces: [AnyWorkspaceDescriptor]

    @Published var activeWorkspace: WorkspaceID {
        didSet {
            UserDefaults.standard.set(activeWorkspace.rawValue, forKey: Keys.lastWorkspace)
            mountedWorkspaces.insert(activeWorkspace)
        }
    }

    /// Workspaces mounted on first visit and kept alive across switches so state
    /// (scroll position, PVE polling, active Web/SSH sessions) is never lost.
    @Published private(set) var mountedWorkspaces: Set<WorkspaceID>

    @Published var launchBehavior: WorkspaceLaunchBehavior {
        didSet {
            UserDefaults.standard.set(launchBehavior.rawValue, forKey: Keys.launchBehavior)
        }
    }

    @Published var skipLaunchSplash: Bool {
        didSet {
            UserDefaults.standard.set(skipLaunchSplash, forKey: Keys.skipLaunchSplash)
        }
    }

    @Published var isGlobalSettingsPresented: Bool = false
    @Published var isUnifiedTailscalePresented: Bool = false
    @Published var isUnifiedLogsPresented: Bool = false

    private enum Keys {
        static let lastWorkspace = "omnidesk.host.last_workspace"
        static let launchBehavior = "omnidesk.host.launch_behavior"
        static let skipLaunchSplash = "omnidesk.host.skip_launch_splash"
    }

    init(workspaces: [AnyWorkspaceDescriptor] = WorkspaceRegistry.defaultWorkspaces()) {
        self.workspaces = workspaces

        let savedBehaviorRaw = UserDefaults.standard.string(forKey: Keys.launchBehavior)
            ?? WorkspaceLaunchBehavior.rememberLast.rawValue
        let behavior = WorkspaceLaunchBehavior(rawValue: savedBehaviorRaw) ?? .rememberLast
        self.launchBehavior = behavior

        self.skipLaunchSplash = UserDefaults.standard.bool(forKey: Keys.skipLaunchSplash)

        let initial: WorkspaceID
        switch behavior {
        case .rememberLast:
            if let lastRaw = UserDefaults.standard.string(forKey: Keys.lastWorkspace),
               let lastID = WorkspaceID(rawValue: lastRaw),
               workspaces.contains(where: { $0.id == lastID }) {
                initial = lastID
            } else {
                initial = workspaces.first?.id ?? .linkDesk
            }
        case .linkDesk:
            initial = .linkDesk
        case .nodePilot:
            initial = .nodePilot
        case .proxyWeb:
            initial = .proxyWeb
        case .dockerPilot:
            initial = .dockerPilot
        case .shellPilot:
            initial = .shellPilot
        case .vaultPilot:
            initial = .vaultPilot
        }

        self.activeWorkspace = initial
        self.mountedWorkspaces = [initial]
    }

    var currentDescriptor: AnyWorkspaceDescriptor {
        workspaces.first(where: { $0.id == activeWorkspace }) ?? workspaces[0]
    }

    func descriptor(for id: WorkspaceID) -> AnyWorkspaceDescriptor? {
        workspaces.first(where: { $0.id == id })
    }

    func switchTo(_ id: WorkspaceID) {
        guard activeWorkspace != id else { return }
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        withAnimation(.easeInOut(duration: 0.18)) {
            activeWorkspace = id
        }
    }

    func isMounted(_ id: WorkspaceID) -> Bool {
        mountedWorkspaces.contains(id)
    }

    func openGlobalSettings() {
        isGlobalSettingsPresented = true
    }

    func openUnifiedTailscale() {
        isUnifiedTailscalePresented = true
    }

    func openUnifiedLogs() {
        isUnifiedLogsPresented = true
    }
}
