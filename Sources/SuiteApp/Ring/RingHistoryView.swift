import SwiftUI

/// Turn history (newest first), persisted in-app by RingAppState.
struct RingHistoryView: View {
    @EnvironmentObject private var state: RingAppState

    var body: some View {
        NavigationStack {
            Group {
                if state.turns.isEmpty {
                    ContentUnavailableView(
                        "まだ履歴がありません",
                        systemImage: "waveform.slash",
                        description: Text("「話す」タブでボタンを押して話しかけると、ここに残ります。")
                    )
                } else {
                    List {
                        ForEach(state.turns) { turn in
                            TurnRow(turn: turn)
                        }
                        .onDelete { state.deleteTurns(at: $0) }
                    }
                }
            }
            .navigationTitle("履歴")
        }
    }
}

private struct TurnRow: View {
    let turn: Turn

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(turn.date, style: .time)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if turn.usedMock {
                    badge("モック応答", color: .gray)
                } else if let route = turn.voiceRoute.flatMap(PlaybackKind.init(rawValue:)) {
                    badge(route.historyLabel,
                          color: route == .iosTTS ? .blue : .orange)
                } else if turn.usedJarvisAudio {
                    badge("ジャービス音声", color: .orange)
                } else {
                    badge("iOS音声", color: .blue)
                }
            }
            Text(turn.userText)
                .font(.body)
            Text(turn.replyText)
                .font(.body)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.25), in: Capsule())
    }
}
