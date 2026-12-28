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
    // The shared instance, not a fresh one: the background App
    // Intent (BackgroundTalkIntent) drives RingAppState.shared
    // without any scene existing, and the UI must observe that
    // same pipeline — including a turn still in flight from a
    // Lock Screen start when the app is opened afterwards.
    @StateObject private var ringState = RingAppState.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Defensive refresh of the App Shortcut catalog entry. The
        // system re-reads static intent metadata on install, but on
        // the user's device the "Museに話す" shortcut never showed
        // up in the Shortcuts action catalog (2026-12-21); calling
        // this at launch is the documented way to force an update.
        TalkShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            SuiteRootView()
                .environmentObject(musicState)
                .environmentObject(ringState)
                .preferredColorScheme(.dark)
                // suiteapp://talk — URL-scheme fallback for the App
                // Shortcut (see TalkLink in TalkToClaudeIntent.swift).
                .onOpenURL { url in
                    TalkLink.handle(url)
                }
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

/// The three feature areas of the suite. Switching between them moved
/// from a root tab bar to a button at the top-left corner of the
/// screen (user request, 2026-12-20).
enum SuiteAppKind: CaseIterable {
    case music
    case calendar
    case camera
    case ring

    var title: String {
        switch self {
        case .music: return "音楽"
        case .calendar: return "カレンダー"
        case .camera: return "カメラ"
        case .ring: return "リング"
        }
    }

    var systemImage: String {
        switch self {
        case .music: return "music.note"
        case .calendar: return "calendar"
        case .camera: return "camera.fill"
        case .ring: return "mic.fill"
        }
    }
}

struct SuiteRootView: View {
    @State private var selection: SuiteAppKind = .music
    @ObservedObject private var ringTabRequest = RingTabRequest.shared

    var body: some View {
        // The TabView container itself stays: it is what has always
        // kept each feature's view hierarchy — and the state hanging
        // off it (the music queue, the camera tray, an in-flight ring
        // turn) — alive across switches, exactly as in the standalone
        // apps. Only the root tab bar goes away; each feature's own
        // internal tab bar stays (they re-assert .visible on their
        // own TabViews so the .hidden below cannot leak into them).
        TabView(selection: $selection) {
            MusicContentView()
                .toolbar(.hidden, for: .tabBar)
                .tag(SuiteAppKind.music)

            CalendarRootView()
                .toolbar(.hidden, for: .tabBar)
                .tag(SuiteAppKind.calendar)

            CameraRootView()
                .toolbar(.hidden, for: .tabBar)
                .tag(SuiteAppKind.camera)

            RingRootView()
                .toolbar(.hidden, for: .tabBar)
                .tag(SuiteAppKind.ring)
        }
        .overlay(alignment: .topLeading) {
            appSwitcher
                .padding(.leading, 12)
                .padding(.top, 6)
        }
        // App Shortcut ("Museに話す") launch: jump to the Ring tab.
        .onChange(of: ringTabRequest.pending) { _, pending in
            if pending {
                selection = .ring
                ringTabRequest.consume()
            }
        }
        .onAppear {
            if ringTabRequest.pending {
                selection = .ring
                ringTabRequest.consume()
            }
        }
    }

    /// Top-left app switcher, shown at the same position on all three
    /// feature screens: the button names the current app, and tapping
    /// it lists the three apps to jump to.
    private var appSwitcher: some View {
        Menu {
            ForEach(SuiteAppKind.allCases, id: \.self) { kind in
                Button {
                    selection = kind
                } label: {
                    if kind == selection {
                        Label(kind.title, systemImage: "checkmark")
                    } else {
                        Label(kind.title, systemImage: kind.systemImage)
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: selection.systemImage)
                Text(selection.title)
                    .fontWeight(.semibold)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
            }
            .font(.subheadline)
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
        }
        .accessibilityLabel("アプリ切り替え（現在は\(selection.title)）")
    }
}
