import AppIntents

struct TalkToClaudeIntent: AppIntent {
    static var title: LocalizedStringResource = "Museに話す"

    func perform() async throws -> some IntentResult {
        return .result()
    }
}
