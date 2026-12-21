import SwiftUI

/// Main screen: one big push-to-talk button.
///
/// Hold to record (the stand-in for the ring's button), release to send.
/// The recognized text and Muse's reply for the latest turn are shown
/// under the button.
struct MainView: View {
    @EnvironmentObject private var state: RingAppState
    @State private var pressing = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 28) {
                Label(state.ringState.label,
                      systemImage: state.ringState == .connected
                          ? "dot.radiowaves.left.and.right"
                          : "antenna.radiowaves.left.and.right.slash")
                    .font(.footnote)
                    .foregroundStyle(state.ringState == .connected
                                     ? Color.green : Color.secondary)

                statusArea
                    .frame(minHeight: 120)
                    .padding(.horizontal)

                pttButton

                Text(hintText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                if !state.permissionsOK {
                    Text("マイクと音声認識の許可が必要です。許可ダイアログが出ない場合は、iPhoneの「設定 > RingApp」で許可してください。")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                Spacer()
            }
            .padding(.top, 32)
            .navigationTitle("RingApp")
            .task {
                await state.requestPermissions()
            }
        }
    }

    // MARK: - Pieces

    private var statusArea: some View {
        VStack(spacing: 8) {
            switch state.phase {
            case .idle:
                if let text = state.lastTranscript {
                    Text("あなた: \(text)")
                        .font(.body)
                } else {
                    Text("ボタンを押している間、話しかけてください。")
                        .foregroundStyle(.secondary)
                }
            case .recording:
                Label("録音中…", systemImage: "waveform")
                    .foregroundStyle(.red)
            case .transcribing:
                ProgressView("文字起こし中…")
            case .waitingBridge:
                ProgressView("Museの返信を待っています…")
            case .playing:
                Label("返信を再生中…", systemImage: "speaker.wave.2.fill")
                Button("止める") { state.resetToIdle() }
                    .font(.footnote)
            case .error(let message):
                Text(message)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                Button("閉じる") { state.resetToIdle() }
                    .font(.footnote)
            }

            if let replyText = displayedReplyText {
                Text("Muse: \(replyText)")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
        }
    }

    /// Reply text shown under the status line. While playing, the
    /// current turn's record is not in `turns` yet (it is inserted
    /// after playback), so use the in-flight reply text; when idle,
    /// the latest recorded turn is the same reply.
    private var displayedReplyText: String? {
        switch state.phase {
        case .playing:
            return state.currentReplyText ?? state.turns.first?.replyText
        case .idle:
            return state.turns.first?.replyText
        default:
            return nil
        }
    }

    private var pttButton: some View {
        let active = state.phase == .recording
        let busy = !(state.phase == .idle || state.phase == .recording)
        return Circle()
            .fill(active ? Color.red : Color.orange)
            .frame(width: 180, height: 180)
            .overlay {
                Image(systemName: "mic.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(.white)
            }
            .scaleEffect(pressing && !busy ? 0.94 : 1.0)
            .opacity(busy ? 0.5 : 1.0)
            .animation(.easeInOut(duration: 0.12), value: pressing)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !pressing else { return }
                        pressing = true
                        state.beginRecording()
                    }
                    .onEnded { _ in
                        pressing = false
                        state.finishRecordingAndSend()
                    }
            )
            .accessibilityLabel("押している間録音するボタン")
    }

    private var hintText: String {
        switch state.phase {
        case .recording: return "離すか、1.5秒黙ると送信します"
        case .idle: return "長押しで録音（指輪のボタンでもOK）"
        default: return " "
        }
    }
}
