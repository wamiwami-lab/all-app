import AppIntents
import SwiftUI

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
        // bisect: no-op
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
