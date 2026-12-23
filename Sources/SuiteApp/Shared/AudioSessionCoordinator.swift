import Foundation

/// Arbitrates the single process-wide AVAudioSession between the music
/// feature and the ring feature (design memo
/// app-dev/unified-app-design-2026-12-20.md, sections 2-3).
///
/// As separate apps the OS mediated between them: when RingApp took the
/// session for recording, the music app received an interruption and
/// auto-paused/resumed. In one process no interruption arrives, so this
/// coordinator makes the hand-off explicit:
///
///   ring turn starts -> pause music (remember it was playing)
///   ring turn ends   -> resume music if it was playing
///
/// It also tells ReplyPlayer when its background keep-alive loop must
/// stay out of the way (music actively playing owns the session).
///
/// Not @MainActor: ReplyPlayer (a plain NSObject) reads
/// `keepAliveSuppressed` from wherever it runs, so the shared flags are
/// lock-guarded instead. The pause/resume handlers themselves are
/// invoked on the main actor.
final class AudioSessionCoordinator: @unchecked Sendable {
    static let shared = AudioSessionCoordinator()

    enum Owner {
        case idle
        case music
        case ringRecording
        case ringReply
    }

    private let lock = NSLock()
    private var _owner: Owner = .idle
    private var _musicIsPlaying = false
    /// Music was playing when the current ring turn began and should be
    /// resumed when the turn ends.
    private var musicWasPlayingBeforeTurn = false
    /// Bumped whenever a ring turn begins, ends or aborts. The pause
    /// below is fired into a Task (the handler is async), so without
    /// a generation check a pause queued by a turn that is already
    /// over could land late — pausing music with no matching resume,
    /// or pausing during the NEXT turn.
    private var turnGeneration = 0

    var owner: Owner {
        lock.lock(); defer { lock.unlock() }
        return _owner
    }

    var musicIsPlaying: Bool {
        lock.lock(); defer { lock.unlock() }
        return _musicIsPlaying
    }

    /// Handlers registered by MusicAppState. Pause returns whether music
    /// was actually playing (and therefore should be resumed later).
    var pauseMusicHandler: (() async -> Bool)?
    var resumeMusicHandler: (() async -> Void)?

    /// Synchronous music-engine stop, registered by MusicAppState.
    /// Unlike the pause handler above (async, fire-and-forget, and it
    /// only pauses the player node), this runs inline on the main
    /// actor before the ring microphone configures the audio session:
    /// a still-running music AVAudioEngine keeps its audio I/O unit
    /// alive across session category changes, and the recorder's own
    /// unit then cannot start (regression found on device 2026-12-23:
    /// record() false in every session category while the session
    /// snapshot looked healthy).
    var stopMusicEngineHandler: (@MainActor () -> Void)?

    /// Stop the music playback engine now. Callers are main-actor
    /// recording entry points (RingAppState.beginRecording).
    @MainActor
    func stopMusicEngineSync() {
        stopMusicEngineHandler?()
    }

    private init() {}

    func setMusicPlaying(_ playing: Bool) {
        lock.lock()
        _musicIsPlaying = playing
        if playing, _owner == .idle {
            _owner = .music
        } else if !playing, _owner == .music {
            _owner = .idle
        }
        lock.unlock()
    }

    /// Called when a ring turn starts (PTT press or BLE START), before
    /// recording reconfigures the session to .playAndRecord/.voiceChat.
    func beginRingTurn() {
        lock.lock()
        guard _owner != .ringRecording, _owner != .ringReply else {
            lock.unlock()
            return
        }
        _owner = .ringRecording
        musicWasPlayingBeforeTurn = _musicIsPlaying
        let shouldPause = _musicIsPlaying
        turnGeneration += 1
        let generation = turnGeneration
        lock.unlock()
        guard shouldPause, let pause = pauseMusicHandler else { return }
        Task { @MainActor in
            guard self.isTurnCurrent(generation) else { return }
            _ = await pause()
        }
    }

    private func isTurnCurrent(_ generation: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return turnGeneration == generation
    }

    /// Called while waiting for the bridge reply / playing it back.
    func ringTurnEnteredReplyPhase() {
        lock.lock()
        if _owner == .ringRecording {
            _owner = .ringReply
        }
        lock.unlock()
    }

    /// Called when a ring turn fully ends (reply finished, error, or
    /// reset). Resumes music if this turn had paused it.
    func endRingTurn() {
        lock.lock()
        turnGeneration += 1
        let shouldResume = musicWasPlayingBeforeTurn
        musicWasPlayingBeforeTurn = false
        _owner = _musicIsPlaying ? .music : .idle
        lock.unlock()
        guard shouldResume, let resume = resumeMusicHandler else { return }
        Task { @MainActor in
            await resume()
        }
    }

    /// End a ring turn whose recording never started (the recorder
    /// threw). The turn never took the session, so there is nothing
    /// to resume — and a pause still queued for it must not land
    /// either, hence the generation bump and NO resume handler.
    /// Firing the normal resume here restarted music the user never
    /// asked to restart after every failed Lock Screen start
    /// (2026-12-23): the synchronous engine stop had already
    /// silenced playback, then endRingTurn's "resume" started it
    /// again (and in direct mode flipped isPlaying to true with
    /// nothing scheduled). Trade-off, accepted: music that was
    /// playing stays stopped after a failed start; it can be
    /// resumed from the music UI or Control Center.
    func abortRingTurn() {
        lock.lock()
        turnGeneration += 1
        musicWasPlayingBeforeTurn = false
        _owner = _musicIsPlaying ? .music : .idle
        lock.unlock()
    }

    /// ReplyPlayer's silent keep-alive loop must not reconfigure the
    /// session while music is actively playing and no ring turn owns it.
    var keepAliveSuppressed: Bool {
        lock.lock(); defer { lock.unlock() }
        return _musicIsPlaying && (_owner == .music || _owner == .idle)
    }
}
