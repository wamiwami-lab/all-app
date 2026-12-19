import SwiftUI

/// Unified app entry point: Music / Camera / Ring in one bundle so the
/// three home apps fit in a single free-Apple-ID slot (decided
/// 2026-12-20; design memo: app-dev/unified-app-design-2026-12-20.md).
///
/// Each feature keeps its own internal tab structure. The music subtree
/// owns its MusicAppState, the ring subtree its RingAppState; the two
/// meet only in AudioSessionCoordinator, which arbitrates the single
/// process-wide AVAudioSession.
@main
struct SuiteApp: App {
    @StateObject private var musicState = MusicAppState()
    @StateObject private var ringState = RingAppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            SuiteRootView()
                .environmentObject(musicState)
                .environmentObject(ringState)
                .preferredColorScheme(.dark)
                .task {
                    await musicState.connect()
                }
                .onChange(of: scenePhase) { _, phase in
                    // Same as the standalone MusicApp: backgrounding
                    // kills the sockets, rebuild them on return.
                    if phase == .active {
                        Task { await musicState.reconnectIfNeeded() }
                    }
                }
        }
    }
}

struct SuiteRootView: View {
    var body: some View {
        TabView {
            MusicContentView()
                .tabItem { Label("音楽", systemImage: "music.note") }

            CameraRootView()
                .tabItem { Label("カメラ", systemImage: "camera.fill") }

            RingRootView()
                .tabItem { Label("リング", systemImage: "mic.fill") }
        }
    }
}
