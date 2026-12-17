import SwiftUI

struct NodePilotRootView: View {
    @EnvironmentObject var appState: AppState
    @State private var selectedTab = 0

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
    }
}
