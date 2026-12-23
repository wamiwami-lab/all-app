import SwiftUI

/// Main screen: one big record button.
///
/// Tap to start recording, tap again to stop and send (the same
/// toggle the App Shortcut uses; the stand-in for the ring's
/// button). The recognized text and Muse's reply for the latest
/// turn are shown under the button.
///
/// It used to be push-to-talk — a zero-distance DragGesture began
/// recording on press and sent on release — but a quick tap then
/// started and stopped the recording within the same touch, so a
/// turn only survived while the button was physically held down
/// (found on device 2026-12-23: "長押ししたらできる"). The toggle
/// removes that failure mode entirely.
struct MainView: View {
    @EnvironmentObject private var state: RingAppState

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
                    Text("ボタンをタップして話しかけてください。")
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
        return Button {
            state.toggleShortcutRecording()
        } label: {
            Circle()
                .fill(active ? Color.red : Color.orange)
                .frame(width: 180, height: 180)
                .overlay {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 64))
                        .foregroundStyle(.white)
                }
        }
        .buttonStyle(PressScaleButtonStyle())
        .opacity(busy ? 0.5 : 1.0)
        .disabled(busy)
        .accessibilityLabel("タップで録音を開始・停止するボタン")
    }

    private var hintText: String {
        switch state.phase {
        case .recording: return "もう一度タップするか、2秒黙ると送信します"
        case .idle: return "タップで録音開始（指輪のボタンでもOK）"
        default: return " "
        }
    }
}

/// Press feedback for the mic button: a brief scale-down while the
/// finger is down, replacing the old DragGesture press tracking
/// (which doubled as the recording control — see the MainView
/// header comment for why that had to go).
private struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.easeInOut(duration: 0.12), value: configuration.isPressed)
    }
}
