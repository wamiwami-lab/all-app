import SwiftUI

struct CameraRootView: View {
    @State private var selection = 0

    var body: some View {
        TabView(selection: $selection) {
            CameraView(switchToHistory: { selection = 1 })
                .tabItem {
                    Label("カメラ", systemImage: "camera.fill")
                }
                .tag(0)

            CameraHistoryView()
                .tabItem {
                    Label("履歴", systemImage: "clock.arrow.circlepath")
                }
                .tag(1)

            CameraSettingsView()
                .tabItem {
                    Label("設定", systemImage: "gearshape.fill")
                }
                .tag(2)
        }
        // The suite root hides its own tab bar; this feature's tab
        // bar must stay visible (see SuiteApp.swift).
        .toolbar(.visible, for: .tabBar)
        .tint(.teal)
    }
}
