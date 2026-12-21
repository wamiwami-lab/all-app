import ActivityKit
import Foundation

/// Owns the Live Activity for the current voice turn.
///
/// Lifecycle: `startRecording()` when a turn's recording begins,
/// `updateThinking()` while the bridge works, `showReply(_:)` when
/// the reply text is final (returns whether a live activity is
/// actually carrying it — the caller falls back to a plain local
/// notification when it returns false), and an end call when
/// playback finishes or the turn dies.
///
/// Failure / unavailability handling: if Live Activities are disabled
/// for the app (system Settings) or `Activity.request` throws, no
/// activity exists and every later call is a no-op, with `showReply`
/// returning false so the notification fallback fires. Nothing here
/// throws into the turn pipeline.
@MainActor
final class ReplyLiveActivity {
    static let shared = ReplyLiveActivity()

    private var activity: Activity<ReplyActivityAttributes>?
    private var startTask: Task<Void, Never>?
    private var lastState = ReplyActivityAttributes.ContentState(
        phase: .recording, replyText: "")

    /// A turn started recording: clear any leftover activity from a
    /// previous turn and start a fresh one in the recording phase.
    func startRecording() {
        endLeftovers()
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        lastState = .init(phase: .recording, replyText: "")
        let attributes = ReplyActivityAttributes()
        let content = ActivityContent(state: lastState, staleDate: nil)
        startTask = Task { [weak self] in
            do {
                let started = try Activity.request(
                    attributes: attributes, content: content, pushType: nil)
                self?.activity = started
            } catch {
                self?.activity = nil
            }
        }
    }

    /// The reply is being waited on (transcription done, bridge
    /// working). Fire-and-forget; a no-op without an activity.
    func updateThinking() {
        guard activity != nil else { return }
        lastState = .init(phase: .thinking, replyText: "")
        let content = ActivityContent(state: lastState, staleDate: nil)
        let current = activity
        Task { await current?.update(content) }
    }

    /// Put the reply text on the card. Waits for a still-pending start
    /// request first, so a fast reply cannot outrun the activity it
    /// belongs to. Returns false when no activity is carrying the
    /// reply (disabled, or the start failed) — the caller then falls
    /// back to a local notification.
    func showReply(_ replyText: String) async -> Bool {
        await startTask?.value
        guard let activity else { return false }
        lastState = .init(phase: .reply, replyText: replyText)
        await activity.update(ActivityContent(state: lastState, staleDate: nil))
        return true
    }

    /// Playback finished normally: end the activity but keep the
    /// final card (with the reply text) on the Lock Screen for a
    /// couple of minutes so it can still be read after listening.
    func endAfterPlayback() {
        end(dismissalPolicy: .after(Date().addingTimeInterval(120)))
    }

    /// The turn ended early (stopped, or an error): remove the card
    /// right away — there is no reply worth keeping on screen.
    func endNow() {
        end(dismissalPolicy: .immediate)
    }

    private func end(dismissalPolicy: ActivityUIDismissalPolicy) {
        guard let current = activity else { return }
        activity = nil
        startTask = nil
        let final = ActivityContent(state: lastState, staleDate: nil)
        Task { await current.end(final, dismissalPolicy: dismissalPolicy) }
    }

    private func endLeftovers() {
        activity = nil
        startTask = nil
        for leftover in Activity<ReplyActivityAttributes>.activities {
            Task { await leftover.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
