import AppIntents
import AVFoundation
import SwiftUI

/// In-process hand-off between the "Museに話す" App Intent and
/// RingAppState.
///
/// The intent runs inside the app process (openAppWhenRun), but on a
/// cold launch it can fire before RingAppState exists. In that case
/// the request is queued here and drained as soon as RingAppState
/// installs its handler, so an Action Button press is never lost
/// just because the app was still starting up.
@MainActor
final class TalkShortcutCenter {
    static let shared = TalkShortcutCenter()

    private var handler: (() -> Void)?
    private var pendingRequest = false

    /// Called from the intent's perform().
    func requestToggleRecording() {
        if let handler {
            handler()
        } else {
            pendingRequest = true
        }
    }

    /// Called once from RingAppState.init.
    func installHandler(_ handler: @escaping () -> Void) {
        self.handler = handler
        if pendingRequest {
            pendingRequest = false
            handler()
        }
    }
}

/// One-shot "show the Ring tab" request, set by the intent and
/// consumed by SuiteRootView. A plain flag (not a queue): switching
/// to the Ring tab once is all a shortcut launch needs.
/// Deliberately not @MainActor: SuiteRootView reads `shared` from a
/// property initializer (nonisolated), which Swift 6 rejects for a
/// MainActor-isolated type. All mutations happen on the main actor
/// in practice (intent perform() and SwiftUI are both main-bound).
final class RingTabRequest: ObservableObject {
    static let shared = RingTabRequest()
    @Published var pending = false

    func request() { pending = true }
    func consume() { pending = false }
}

/// "Museに話す" — opens the app on the Ring screen and toggles a
/// voice turn: first press starts recording, second press stops and
/// sends. This is the stand-in for the ring's button while the ring
/// hardware is unavailable: assign it to the Action Button,
/// Control Center, Back Tap or a Vocal Shortcut.
struct TalkToClaudeIntent: AppIntent {
    static var title: LocalizedStringResource = "Museに話す"
    static var description = IntentDescription(
        "リング画面を開いてそのまま録音を開始します。もう一度実行すると録音を止めて送信します。")
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        RingTabRequest.shared.request()
        TalkShortcutCenter.shared.requestToggleRecording()
        return .result()
    }
}

/// "Museに話す（バックグラウンド）" — the Lock Screen route
/// (added 2026-12-23, user-approved design).
///
/// Unlike TalkToClaudeIntent this does NOT open the app
/// (openAppWhenRun = false). The foreground intent and the
/// suiteapp://talk URL both bring the app forward, which on the
/// Lock Screen forces an unlock first — the user hit exactly that
/// on device. This intent instead runs inside the app process in
/// the background and toggles the very same pipeline through
/// RingAppState.shared: a background launch creates no scene, so
/// the shared instance is what guarantees the intent and the UI
/// drive ONE state object, never two.
///
/// After the toggle, the turn rides the existing flow unchanged:
/// silence auto-stop (2 s) -> transcription -> bridge -> reply
/// playback, with the Live Activity (or the fallback notification)
/// surfacing progress. The active recording plus the `audio`
/// background mode keep the process alive once perform() returns.
///
/// The AudioRecordingIntent + LiveActivityIntent conformance
/// (added 2026-12-23) is what makes the background start itself
/// possible. As a plain AppIntent this intent ran in a process
/// the system treated as fully backgrounded, and the audio input
/// unit never started there: on device the recorder's record()
/// returned false on every retry and the engine input tap failed
/// with 'what' (OSStatus 2003329396), while the identical start
/// succeeded with the app in the foreground (failure trace ended
/// in app=background). AudioRecordingIntent is the system intent
/// protocol for exactly this — an intent that starts recording
/// without bringing the app forward — and it carries the rule
/// that a Live Activity must be running while the recording is:
/// if no activity is up, the recording stops. RingAppState
/// therefore starts the Live Activity BEFORE the recorder (and
/// the request is synchronous, so the card exists before the
/// session is reconfigured). LiveActivityIntent conformance is
/// what lets an intent running in the background work with Live
/// Activities at all.
///
/// The struct name and title are unchanged, so an existing
/// Action Button / Shortcuts assignment to this intent keeps
/// working; CURRENT_PROJECT_VERSION was bumped (2 -> 3) so
/// shortcutsd re-reads the intent metadata.
///
/// No authenticationPolicy is set: the default does not require
/// authentication, so the Action Button can fire this while the
/// phone is locked. Before the first unlock after a reboot it
/// cannot run — the app's data is still sealed by data protection.
/// That is an iOS rule and was accepted in the design.
///
/// Microphone permission cannot be prompted for from the
/// background, so when it has never been granted inside the app
/// the intent throws instead of failing silently; Shortcuts
/// surfaces the error text. (A dialog return was tried first and
/// does not type-check alongside a plain .result() in the same
/// perform() — the two pin different Dialog types. CI 2026-12-23.)
enum BackgroundTalkError: LocalizedError {
    case microphonePermissionRequired

    var errorDescription: String? {
        switch self {
        case .microphonePermissionRequired:
            return "マイクの許可が必要です。一度アプリを開いて、リング画面で許可してください。"
        }
    }
}

struct BackgroundTalkIntent: AppIntent, AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource = "Museに話す（バックグラウンド）"
    static var description = IntentDescription(
        "アプリを開かずに録音を開始します。ロック画面のまま使えます。もう一度実行すると録音を止めて送信します。")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        if AVAudioApplication.shared.recordPermission != .granted {
            // .undetermined cannot show its prompt from the
            // background and .denied never will; either way a false
            // here means "open the app once and grant it there".
            let granted = await MicrophoneInput.requestPermission()
            guard granted else {
                throw BackgroundTalkError.microphonePermissionRequired
            }
        }
        RingAppState.shared.toggleBackgroundRecording()
        return .result()
    }
}

struct TalkShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: TalkToClaudeIntent(),
            phrases: [
                "\(.applicationName)でMuseに話す",
                "\(.applicationName)のMuseに話す",
            ],
            shortTitle: "Museに話す",
            systemImageName: "mic.fill"
        )
        AppShortcut(
            intent: BackgroundTalkIntent(),
            phrases: [
                "\(.applicationName)で画面を開かずMuseに話す",
                "\(.applicationName)のバックグラウンドでMuseに話す",
            ],
            shortTitle: "Museに話す（バックグラウンド）",
            systemImageName: "mic.badge.plus"
        )
    }
}

/// Custom URL scheme fallback for the App Shortcut above:
/// `suiteapp://talk` does exactly what the intent does (open the
/// Ring tab, toggle recording). It exists because on the user's
/// device the App Shortcut never appeared in the Shortcuts action
/// catalog even though Metadata.appintents ships inside the IPA
/// (verified 2026-12-21; likely a shortcutsd catalog cache keyed by
/// CFBundleVersion, which stayed "1" across every overwrite
/// install). A URL needs no system indexing at all: the user adds
/// the Shortcuts app's built-in "Open URL" action with this URL to
/// their Action Button menu shortcut and it just works.
enum TalkLink {
    static let urlString = "suiteapp://talk"

    @MainActor
    static func handle(_ url: URL) {
        guard url.scheme == "suiteapp", url.host == "talk" else { return }
        RingTabRequest.shared.request()
        TalkShortcutCenter.shared.requestToggleRecording()
    }
}
