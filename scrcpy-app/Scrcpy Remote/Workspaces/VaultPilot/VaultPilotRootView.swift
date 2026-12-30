//
//  VaultPilotRootView.swift
//  OmniDesk
//
//  3-tab -> 4-tab root shell for VaultPilot workspace:
//  Tab 1: 存储源 (WebDAV / SFTP / SMB / FTP / S3 + Rclone Crypt overlays)
//  Tab 2: 文件浏览 (Online file manager + Image/Video/Audio/Text/QuickLook preview)
//  Tab 3: 传输与续播 (Upload/Download queue + Offline files + Resume playback history)
//  Tab 4: 相册同步 (Incremental one-way iOS Photo Library sync to plain or Crypt mounts)
//

import SwiftUI

struct VaultPilotRootView: View {
    @ObservedObject private var store = VaultPilotStore.shared
    @ObservedObject private var photoSync = VaultPhotoSyncManager.shared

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

            VaultPhotoSyncView()
                .tabItem {
                    Label("相册同步", systemImage: "photo.on.rectangle.angled")
                }
                .badge(photoSync.phase.isRunning ? Text("同步") : nil)
                .tag(VaultPilotTab.photoSync)
        }
        .task {
            await store.syncMountsToGo()
            photoSync.triggerAutoSyncIfNeeded()
        }
    }
}
