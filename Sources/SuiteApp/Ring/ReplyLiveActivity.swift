import ActivityKit
import Foundation

/// Owns the Live Activity for the current voice turn.
///
/// Lifecycle: `startRecording()` when a turn's recording begins,
/// `updateIdle()` once recording stops (transcription in flight),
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
    /// Bumped whenever a turn starts or ends, so a phase update
    /// still in flight from a dead turn cannot overwrite the card
    /// of the turn that replaced it.
    private var generation = 0
    private var lastState = ReplyActivityAttributes.ContentState(
        phase: .recording, replyText: "")

    /// A turn started recording: clear any leftover activity from a
    /// previous turn and start a fresh one in the recording phase.
    ///
    /// The request is made synchronously (Activity.request is a
    /// synchronous API), NOT wrapped in a Task: the background
    /// recording intent (AudioRecordingIntent) only keeps the
    /// microphone running while a Live Activity is up, and the
    /// caller starts this activity immediately before starting the
    /// recorder, so the card must already exist when this returns
    /// — a still-in-flight request would leave the recorder
    /// starting with no activity behind it (background start
    /// failure, 2026-12-23). `startTask` stays nil on this path;
    /// the phase-update methods tolerate that (they only await it
    /// to order themselves after a pending start, and with the
    /// synchronous request `activity` is already set by then).
    func startRecording() {
        endLeftovers()
        generation += 1
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        lastState = .init(phase: .recording, replyText: "")
        let attributes = ReplyActivityAttributes()
        let content = ActivityContent(state: lastState, staleDate: nil)
        do {
            activity = try Activity.request(
                attributes: attributes, content: content, pushType: nil)
        } catch {
            activity = nil
        }
    }

    /// Recording has stopped but the turn is still being worked on
    /// (transcription in flight): the card must stop claiming
    /// "録音中" and show the standby phase instead.
    /// Fire-and-forget; a no-op without an activity.
    func updateIdle() {
        updatePhase(.idle)
    }

    /// The reply is being waited on (transcription done, bridge
    /// working). Fire-and-forget; a no-op without an activity.
    func updateThinking() {
        updatePhase(.thinking)
    }

    /// Shared phase transition for the non-final phases. Waits for
    /// a still-pending start request first: `activity` is only set
    /// when `Activity.request` lands, and an update issued before
    /// that (a very short recording, a fast transcription) used to
    /// be silently dropped, leaving the card stuck on "録音中" for
    /// the whole bridge wait.
    private func updatePhase(_ phase: ReplyActivityAttributes.Phase) {
        let pending = startTask
        let issuedAt = generation
        Task { [weak self] in
            await pending?.value
            guard let self, self.generation == issuedAt,
                  let current = self.activity else { return }
            self.lastState = .init(phase: phase, replyText: "")
            await current.update(
                ActivityContent(state: self.lastState, staleDate: nil))
        }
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
        generation += 1
        let issuedAt = generation
        let pending = startTask
        startTask = nil
        guard let current = activity else {
            // The start request may still be in flight (a turn that
            // died within moments of starting): end whatever lands,
            // or the card appears afterwards stuck on "録音中" with
            // no turn behind it. The generation check keeps this
            // sweep away from a newer turn's activity.
            guard let pending else { return }
            Task { [weak self] in
                await pending.value
                guard let self, self.generation == issuedAt else { return }
                for leftover in Activity<ReplyActivityAttributes>.activities {
                    await leftover.end(nil, dismissalPolicy: .immediate)
                }
            }
            return
        }
        activity = nil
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
