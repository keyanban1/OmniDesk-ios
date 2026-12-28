import SwiftUI

struct NodePilotRootView: View {
    @EnvironmentObject var appState: AppState
    @State private var selectedTab = 0
    @State private var totpCode = ""

    private var showTotpBinding: Binding<Bool> {
        Binding(
            get: { appState.pendingTfaChallenge != nil },
            set: { if !$0 { appState.pendingTfaChallenge = nil } }
        )
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            DashboardView(selectedTab: $selectedTab)
                .tabItem {
                    Label("总览", systemImage: "square.grid.2x2.fill")
                }
                .tag(0)

            GuestsView()
                .tabItem {
                    Label("VM/容器", systemImage: "desktopcomputer")
                }
                .tag(1)

            StorageTasksView()
                .tabItem {
                    Label("存储/任务", systemImage: "internaldrive.fill")
                }
                .tag(2)

            SettingsHubView()
                .tabItem {
                    Label("设置", systemImage: "gearshape.fill")
                }
                .tag(3)
        }
        .task {
            await appState.bootstrap()
        }
        .alert("Proxmox 二步验证 (TOTP)", isPresented: showTotpBinding) {
            TextField("6 位动态验证码", text: $totpCode)
                .keyboardType(.numberPad)
            Button("取消", role: .cancel) {
                appState.pendingTfaChallenge = nil
                totpCode = ""
            }
            Button("验证") {
                let code = totpCode
                totpCode = ""
                Task { await appState.submitTotp(code: code) }
            }
        } message: {
            Text("请输入 \(appState.pendingTfaUsername ?? "") 的 TOTP 验证码")
        }
    }
}
