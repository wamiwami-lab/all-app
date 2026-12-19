import ActivityKit
import Foundation

/// Owns the MusicApp Live Activity for direct-route playback.
///
/// AppState calls sync() next to its Now Playing updates (the 2 s
/// poll) and immediately on track / play-state changes; the
/// controller dedupes against the last pushed state, so the chatty
/// call sites cost nothing. Waveform peaks are fetched from the
/// relay once per track and cached; until they land, the island
/// shows a flat line and the next poll fills them in.
///
/// The animfx Yachiyo animation itself needs no updates at all:
/// the widget flipbooks it from timer text and a mask font (see
/// AnimMaskView / YachiyoMaskFont in the widget target), so this
/// controller only pushes on track, play-state and peaks changes,
/// like it did before the animation existed.
///
/// The one exception is the Dynamic Island's compact leading /
/// minimal illustration: it rotates through the 50 bundled rot-XX
/// images, and rotation is driven from here - a timer re-picks
/// ContentState.frameIndex at random every 5-15 s and pushes an
/// update that changes nothing else. It runs for as long as the
/// activity exists, playing or paused (the user wants the
/// rotation whenever the app is open, not only while playing).
@MainActor
final class LiveActivityController {
    /// Live Activity is DISABLED (2026-12-02, user decision:
    /// drop the Yachiyo island display and behave like a normal
    /// music app - system Now Playing only). The 2026-12-01/02
    /// rotation build worked (the widget rendered fine in the
    /// expanded view and whenever it held the pill), but during
    /// playback the system Now Playing owns the Dynamic Island,
    /// and displacing it would have meant dropping the app's
    /// Now Playing info - losing lock-screen and headset remote
    /// controls with it. The user chose the controls. All the
    /// activity, flipbook and rotation code stays in the tree,
    /// dormant; flip this back to true to revive it.
    /// History: disabled on 2026-11-30 after the first trial,
    /// re-enabled 2026-12-01 for the animfx / rotation tests.
    static let isEnabled = false

    /// Set by AppState (same instance the DirectPlayer uses).
    var relay: RelayClient?

    private var activity: Activity<MusicActivityAttributes>?
    private var cleanedLeftovers = false
    private var peaksCache: [String: [Int]] = [:]
    private var peaksInFlight: Set<String> = []

    // Last pushed state signature, for dedupe.
    private var lastVideoId: String?
    private var lastIsPlaying: Bool?
    private var lastStartedAt: Date?
    private var lastPeaksCount = -1

    // Island illustration rotation: the last pushed state (kept
    // whole so a rotation tick can re-push it with only
    // frameIndex changed) and the task driving the ticks.
    private var lastState: MusicActivityAttributes.ContentState?
    private var lastStaleDate: Date?
    private var rotationIndex = Int.random(in: 1...50)
    private var rotationTask: Task<Void, Never>?

    func sync(track: DirectTrack?, isPlaying: Bool, elapsed: Double, duration: Double) {
        guard Self.isEnabled else {
            // Disabled: make sure nothing from an earlier build is
            // still on the island, then stay out of the way.
            endAllActivities()
            return
        }
        guard let track else {
            end()
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if !cleanedLeftovers {
            cleanedLeftovers = true
            // A previous app run may have left an activity behind
            // (the app was killed mid-playback); clear those before
            // starting ours.
            for leftover in Activity<MusicActivityAttributes>.activities {
                Task { await leftover.end(nil, dismissalPolicy: .immediate) }
            }
        }

        fetchPeaksIfNeeded(for: track.videoId)
        let peaks = peaksCache[track.videoId] ?? []
        let dur = duration > 0 ? duration : Double(track.duration)
        // While paused the position is frozen; pin startedAt to a
        // fixed epoch so repeated syncs dedupe instead of pushing a
        // "new" startedAt every poll.
        let startedAt = isPlaying
            ? Date().addingTimeInterval(-elapsed)
            : Date(timeIntervalSince1970: 0)
        let state = MusicActivityAttributes.ContentState(
            title: track.title,
            artist: track.artist,
            isPlaying: isPlaying,
            startedAt: startedAt,
            frozenElapsed: elapsed,
            duration: dur,
            peaks: peaks,
            frameIndex: rotationIndex
        )
        let stale = (isPlaying ? startedAt : Date()).addingTimeInterval(dur + 300)

        if let activity {
            let drift = lastStartedAt.map { abs($0.timeIntervalSince(startedAt)) } ?? 999
            if lastVideoId == track.videoId, lastIsPlaying == isPlaying,
               lastPeaksCount == peaks.count, drift < 3 {
                return
            }
            remember(videoId: track.videoId, isPlaying: isPlaying,
                     startedAt: startedAt, peaksCount: peaks.count)
            lastState = state
            lastStaleDate = stale
            startRotation()
            Task { await activity.update(ActivityContent(state: state, staleDate: stale)) }
        } else {
            do {
                activity = try Activity.request(
                    attributes: MusicActivityAttributes(),
                    content: ActivityContent(state: state, staleDate: stale),
                    pushType: nil
                )
                remember(videoId: track.videoId, isPlaying: isPlaying,
                         startedAt: startedAt, peaksCount: peaks.count)
                lastState = state
                lastStaleDate = stale
                startRotation()
            } catch {
                // Live Activities unavailable (disabled by the user
                // or unsupported): stay silent, playback is unaffected.
                activity = nil
            }
        }
    }

    func end() {
        stopRotation()
        lastState = nil
        lastStaleDate = nil
        lastVideoId = nil
        lastIsPlaying = nil
        lastStartedAt = nil
        lastPeaksCount = -1
        guard let activity else { return }
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    /// Ends our activity plus any leftover from an earlier run or
    /// build. Used while the feature is disabled so an activity
    /// started by a previous build does not linger on the island.
    private func endAllActivities() {
        end()
        for act in Activity<MusicActivityAttributes>.activities {
            Task { await act.end(nil, dismissalPolicy: .immediate) }
        }
    }

    // MARK: - Island illustration rotation

    /// Starts the rotation timer if it is not already running.
    /// The loop lives exactly as long as the activity: end() (and
    /// endAllActivities(), via end()) cancels it. It deliberately
    /// ignores isPlaying - the rotation runs while paused too.
    private func startRotation() {
        guard rotationTask == nil, activity != nil else { return }
        rotationTask = Task { [weak self] in
            while !Task.isCancelled {
                let delay = Double.random(in: 5...15)
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return // cancelled
                }
                guard let self, !Task.isCancelled else { return }
                self.advanceRotation()
            }
        }
    }

    private func stopRotation() {
        rotationTask?.cancel()
        rotationTask = nil
    }

    /// Picks the next illustration (random, never the current
    /// one) and re-pushes the last state with only frameIndex
    /// changed, so a tick cannot clobber a track or play-state
    /// change - and those pushes, built from rotationIndex,
    /// keep the current image in turn.
    private func advanceRotation() {
        guard let activity, var state = lastState else { return }
        var next = rotationIndex
        while next == rotationIndex {
            next = Int.random(in: 1...50)
        }
        rotationIndex = next
        state.frameIndex = next
        lastState = state
        // While playing the stale date rides on startedAt and
        // stays valid; while paused it was anchored to the push
        // time, so re-anchor it or a long pause would go stale.
        let stale: Date
        if state.isPlaying, let lastStaleDate {
            stale = lastStaleDate
        } else {
            stale = Date().addingTimeInterval(state.duration + 300)
            lastStaleDate = stale
        }
        Task { await activity.update(ActivityContent(state: state, staleDate: stale)) }
    }

    private func remember(videoId: String, isPlaying: Bool, startedAt: Date, peaksCount: Int) {
        lastVideoId = videoId
        lastIsPlaying = isPlaying
        lastStartedAt = startedAt
        lastPeaksCount = peaksCount
    }

    private func fetchPeaksIfNeeded(for videoId: String) {
        guard peaksCache[videoId] == nil, !peaksInFlight.contains(videoId),
              let relay else { return }
        peaksInFlight.insert(videoId)
        Task {
            let peaks = await relay.waveform(videoId: videoId)
            peaksInFlight.remove(videoId)
            if let peaks {
                peaksCache[videoId] = peaks
            }
        }
    }
}
