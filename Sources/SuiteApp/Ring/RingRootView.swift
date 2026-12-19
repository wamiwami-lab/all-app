import SwiftUI

struct RingRootView: View {
    @EnvironmentObject var state: RingAppState

    var body: some View {
        TabView {
            MainView()
                .tabItem {
                    Label("話す", systemImage: "mic.fill")
                }

            RingHistoryView()
                .tabItem {
                    Label("履歴", systemImage: "clock.arrow.circlepath")
                }

            RingSettingsView()
                .tabItem {
                    Label("設定", systemImage: "gearshape")
                }
        }
        // The suite root hides its own tab bar; this feature's tab
        // bar must stay visible (see SuiteApp.swift).
        .toolbar(.visible, for: .tabBar)
        .tint(.orange)
    }
}
