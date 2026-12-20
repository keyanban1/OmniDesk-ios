//
//  ShellPilotRootView.swift
//  OmniDesk
//
//  4-Tab root shell for the ShellPilot (Termius-style SSH) workspace.
//

import SwiftUI

struct ShellPilotRootView: View {
    @EnvironmentObject var shellStore: ShellPilotStore

    var body: some View {
        TabView(selection: $shellStore.selectedTab) {
            ShellHostsView()
                .tabItem { Label("主机", systemImage: "server.rack") }
                .tag(ShellPilotTab.hosts)

            ShellMultiTerminalView()
                .tabItem { Label("终端", systemImage: "terminal.fill") }
                .badge(shellStore.terminalTabs.count)
                .tag(ShellPilotTab.terminals)

            ShellSFTPView()
                .tabItem { Label("SFTP", systemImage: "folder.fill") }
                .tag(ShellPilotTab.sftp)

            ShellToolboxView()
                .tabItem { Label("工具箱", systemImage: "wrench.and.screwdriver.fill") }
                .tag(ShellPilotTab.toolbox)
        }
        .tint(.mint)
        .task {
            await shellStore.bootstrapIfNeeded()
        }
    }
}
