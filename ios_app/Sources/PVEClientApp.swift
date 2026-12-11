import SwiftUI

@main
struct PVEClientApp: App {
    @StateObject private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("app_appearance") private var appearanceRaw: String = AppAppearance.system.rawValue

    private var preferredScheme: ColorScheme? {
        (AppAppearance(rawValue: appearanceRaw) ?? .system).colorScheme
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(appState)
                .preferredColorScheme(preferredScheme)
                .task {
                    await appState.bootstrap()
                }
                .onChange(of: scenePhase) { newPhase in
                    if newPhase == .background {
                        appState.handleDidEnterBackground()
                    } else if newPhase == .active {
                        Task { await appState.handleForegroundResume() }
                    }
                }
        }
    }
}

struct RootTabView: View {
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
    }
}
