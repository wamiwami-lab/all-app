import AppIntents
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
