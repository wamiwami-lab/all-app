import SwiftUI

struct MusicContentView: View {
    @EnvironmentObject var state: MusicAppState

    var body: some View {
        TabView(selection: $state.selectedTab) {
            NowPlayingView()
                .tabItem { Label("再生中", systemImage: "play.circle") }
                .tag(0)
            SearchView()
                .tabItem { Label("検索", systemImage: "magnifyingglass") }
                .tag(1)
            PlaylistsView()
                .tabItem { Label("プレイリスト", systemImage: "music.note.list") }
                .tag(2)
            LibraryView()
                .tabItem { Label("保存済み", systemImage: "arrow.down.circle") }
                .tag(4)
            MusicSettingsView()
                .tabItem { Label("設定", systemImage: "gearshape") }
                .tag(3)
        }
        // The suite root hides its own tab bar; this feature's tab
        // bar must stay visible (see SuiteApp.swift).
        .toolbar(.visible, for: .tabBar)
        .tint(appAccentOn)
        .preferredColorScheme(.dark)
        .alert("エラー", isPresented: Binding(
            get: { state.errorText != nil },
            set: { if !$0 { state.errorText = nil } }
        )) {
            Button("OK") { state.errorText = nil }
        } message: {
            Text(state.errorText ?? "")
        }
    }
}
