//
//  VaultPilotRootView.swift
//  OmniDesk
//
//  3-tab root shell for VaultPilot workspace:
//  Tab 1: 存储源 (WebDAV / SFTP / SMB / FTP / S3 + Rclone Crypt overlays)
//  Tab 2: 文件浏览 (Online file manager + Image/Video/Audio/Text/QuickLook preview)
//  Tab 3: 传输与续播 (Upload/Download queue + Offline files + Resume playback history)
//

import SwiftUI

struct VaultPilotRootView: View {
    @ObservedObject private var store = VaultPilotStore.shared

    var body: some View {
        TabView(selection: $store.selectedTab) {
            VaultSourcesView()
                .tabItem {
                    Label("存储源", systemImage: "externaldrive.fill.badge.icloud")
                }
                .tag(VaultPilotTab.sources)

            VaultBrowserView()
                .tabItem {
                    Label("文件浏览", systemImage: "folder.fill")
                }
                .tag(VaultPilotTab.browser)

            VaultTransfersView()
                .tabItem {
                    Label("传输与续播", systemImage: "arrow.up.arrow.down.circle.fill")
                }
                .badge(store.activeTransferCount)
                .tag(VaultPilotTab.transfers)
        }
        .task {
            await store.syncMountsToGo()
        }
    }
}
