import Foundation
import os
import Speech
import UIKit

/// One finished turn, kept in the in-app history.
struct Turn: Codable, Identifiable {
    let id: UUID
    let date: Date
    let userText: String
    let replyText: String
    /// The bridge was unreachable, so the reply is the built-in mock.
    let usedMock: Bool
    /// Playback route: true = JARVIS PCM from the bridge, false = iOS TTS.
    /// Kept for history recorded before the on-device route existed.
    let usedJarvisAudio: Bool
    /// PlaybackKind raw value; nil for turns recorded before this field.
    let voiceRoute: String?
}

/// Transcription route. Kanaria (Parakeet Inc.) runs in two places:
/// on-device (model downloaded in Settings; ONNX Runtime) and on the
/// K70 server (via the bridge). On-device Kanaria is far more robust
/// in noise than iOS Speech, which often detects no speech at all in
/// a station. Haas (on-device, model downloaded in Settings) is the
/// final fallback: in the auto route it runs only when both racers
/// heard nothing, because its engine call cannot be cancelled and as
/// a race loser it would keep consuming CPU/memory after the winner
/// returned. (The on-device Kanaria call cannot be cancelled either;
/// the user accepted that cost for the auto race on 2026-12-24
/// because a run is short — faster than real time on voice turns.)
/// The raw value "kanaria" has always meant the K70 server and keeps
/// that meaning, so saved preferences survive the on-device addition.
enum STTRoute: String, CaseIterable {
    case auto           // on-device Kanaria + iOS in parallel, Haas if both empty
    case kanariaLocal   // Kanaria (on-device) only
    case kanaria        // Kanaria (K70 server) only
    case ios            // iOS Speech first, then on-device Kanaria, then Haas
    case haas           // Haas (on-device) only

    static let defaultsKey = "sttRoute"
    static var current: STTRoute {
        STTRoute(rawValue: UserDefaults.standard.string(forKey: defaultsKey)
            ?? "") ?? .auto
    }
    var label: String {
        switch self {
        case .auto: return "自動（並行）"
        case .kanariaLocal: return "Kanariaのみ（端末内）"
        case .kanaria: return "Kanariaのみ（サーバー）"
        case .ios: return "iOS標準優先"
        case .haas: return "Haasのみ（端末内）"
        }
    }
}

/// First-non-empty-wins race between two transcription attempts.
/// Thread-safe; the losing task is cancelled as soon as a winner lands,
/// and the continuation resumes exactly once.
private final class RaceState: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [Task<Void, Never>] = []
    private var finishedCount = 0
    private var resumed = false
    private let continuation: CheckedContinuation<String, Never>

    init(continuation: CheckedContinuation<String, Never>) {
        self.continuation = continuation
    }

    func start(_ attempt: @escaping @Sendable () async -> String?) {
        let task = Task { [self] in
            finish(await attempt())
        }
        lock.lock()
        tasks.append(task)
        let alreadyResumed = resumed
        lock.unlock()
        if alreadyResumed { task.cancel() }
    }

    private func finish(_ text: String?) {
        lock.lock()
        if resumed {
            lock.unlock()
            return
        }
        if let text {
            resumed = true
            let losers = tasks
            lock.unlock()
            losers.forEach { $0.cancel() }
            continuation.resume(returning: text)
            return
        }
        finishedCount += 1
        let bothDone = finishedCount >= 2
        if bothDone { resumed = true }
        lock.unlock()
        if bothDone {
            continuation.resume(returning: "")
        }
    }
}

/// Pipeline phase for the main screen's status display.
enum Phase: Equatable {
    case idle
    case recording
    case transcribing
    case waitingBridge
    case playing
    case error(String)
}

/// Owns the whole turn pipeline:
///   PTT press -> record (AudioInputSource) -> transcribe (Speech)
///   -> bridge (BridgeClient, mock fallback) -> play reply (ReplyPlayer)
/// and the persisted turn history.
@MainActor
final class RingAppState: ObservableObject {
    /// Process-wide instance. The App's @StateObject and the
    /// background App Intent (BackgroundTalkIntent) must drive the
    /// SAME pipeline: a background launch creates no scene and no
    /// view-owned state, so the intent reaches the pipeline through
    /// here — and when the user later opens the app, the UI shows
    /// this very instance's in-flight turn instead of a second,
    /// idle state object.
    static let shared = RingAppState()

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var turns: [Turn] = []
    /// Reply text of the turn currently playing. A Turn is only added
    /// to `turns` after playback finishes, so during .playing the view
    /// must show this instead of turns.first (which is still the
    /// previous turn at that point).
    @Published private(set) var currentReplyText: String?
    @Published private(set) var lastTranscript: String?
    @Published private(set) var micGranted = false
    @Published private(set) var speechGranted = false
    @Published private(set) var ringState: RingConnectionState = .searching

    private let input: AudioInputSource = MicrophoneInput()
    private let ring = RingBLE()
    /// True while the current recording comes from the ring, so the PTT
    /// button cannot end it early.
    private var recordingFromRing = false
    private let transcriber = SpeechTranscriber()
    private let bridge = BridgeClient()
    private let player = ReplyPlayer()
    /// On-device Irodori voice (preferred route when the model is
    /// downloaded). Exposed for the Settings screen.
    let voice = IrodoriVoice()
    /// On-device Haas transcription (offline insurance when the model
    /// is downloaded). Exposed for the Settings screen.
    let haas = HaasTranscriber()
    /// On-device Kanaria transcription (the auto route's racer when
    /// the model is downloaded). Exposed for the Settings screen.
    let kanaria = KanariaTranscriber()
    /// Identifies the current reply playback so resetToIdle() can abort
    /// the sentence loop instead of speaking the rest of the reply.
    private var playbackToken: UUID?

    /// Stage-0 latency measurements (2026-12-23), same log category
    /// as IrodoriVoice's per-sentence synthesis metrics.
    private static let latencyLog = Logger(
        subsystem: "suiteapp.ring", category: "latency")

    private static let turnsDefaultsKey = "turns.v1"

    /// Turn currently waiting on the bridge. Kept so polling can resume
    /// after the app has been backgrounded (the bridge holds the result
    /// server-side for 15 minutes).
    private var pendingTurnId: String?
    /// Set by the App Intent entry points when a press will START a
    /// turn; consumed by beginRecording to decide whether the Jarvis
    /// start greeting plays. The on-screen button never sets it.
    private var pendingIntentStart = false
    /// A start greeting is playing; the recorder starts when it ends.
    private var greetingInFlight = false
    /// resetToIdle landed while the greeting was playing: the
    /// pending recorder start must not happen.
    private var greetingAborted = false
    private var pendingUserText: String?
    private var isPolling = false

    /// Stage-3 streaming speech (2026-12-23): while a turn waits on
    /// the bridge, the partial reply text already feeds the Irodori
    /// pipeline, so complete sentences start playing before the reply
    /// is finished. All of this state belongs to the pending turn;
    /// finishTurn adopts the stream (and its playback token) when the
    /// final text lands, and the error/stop paths tear it down.
    private var streamTurnId: String?
    private var streamToken: UUID?
    private var streamContinuation: AsyncStream<String>.Continuation?
    private var streamTask: Task<(spoken: Int, received: Int), Never>?
    /// Last partial text accepted (partials only ever grow; each is a
    /// prefix of the final reply).
    private var streamAccumulated = ""
    /// Sentences of the accumulated partial already handed to the
    /// pipeline. All but the splitter's last segment are queued: a
    /// segment is only closed by a sentence terminator with more
    /// text behind it, so a queued sentence can no longer change.
    private var streamQueued = 0

    init() {
        loadTurns()
        ring.onStateChange = { [weak self] state in
            Task { @MainActor [weak self] in self?.ringState = state }
        }
        ring.onRecordingStarted = { [weak self] in
            Task { @MainActor [weak self] in self?.ringRecordingStarted() }
        }
        ring.onRecordingFinished = { [weak self] url in
            Task { @MainActor [weak self] in self?.ringRecordingFinished(url) }
        }
        ring.onRecordingCancelled = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.recordingFromRing else { return }
                self.recordingFromRing = false
                self.player.stopKeepAlive()
                self.phase = .idle
            }
        }
        ringState = ring.state
        // Silence auto-stop (mic path): MicrophoneInput fires this
        // after 2 s of continuous silence; ending here is exactly
        // the manual stop path, so the PTT button and the shortcut /
        // URL toggle all send the turn the same way.
        input.onSilenceAutoStop = { [weak self] in
            Task { @MainActor [weak self] in self?.finishRecordingAndSend() }
        }
        // Warm the on-device voice so the first reply does not pay the
        // Core ML first-load cost. Foreground launches only: a BLE wake
        // while asleep should not compete with recording/transcription.
        if UIApplication.shared.applicationState == .active {
            voice.preload()
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resumePendingTurnIfNeeded()
            }
        }
        // App Shortcut ("Museに話す") hand-off. The intent may have
        // fired before this state existed (cold start); the center
        // queues the request and replays it when the handler lands.
        Task { @MainActor [weak self] in
            guard let self else { return }
            TalkShortcutCenter.shared.installHandler { [weak self] in
                guard let self else { return }
                // Intent-originated start: eligible for the Jarvis
                // start greeting (see beginRecording). The on-screen
                // button calls toggleShortcutRecording directly and
                // never sets this flag.
                if self.phase == .idle { self.pendingIntentStart = true }
                self.toggleShortcutRecording()
            }
        }
    }

    // MARK: - App Shortcut ("Museに話す")

    /// Toggle used by the App Shortcut: a press while idle starts a
    /// recording (the same path as the on-screen PTT button); a press
    /// while recording stops and sends. The Action Button is a
    /// momentary press, so press-and-hold semantics are unavailable.
    func toggleShortcutRecording() {
        if phase == .recording {
            finishRecordingAndSend()
        } else if phase == .idle {
            beginRecording()
        }
    }

    /// Toggle used by the background App Intent
    /// (BackgroundTalkIntent, openAppWhenRun = false). Identical to
    /// the shortcut toggle, except that a stale error phase is
    /// cleared first: on the Lock Screen there is no banner to
    /// dismiss, so without this the intent would look dead until
    /// the user opened the app once.
    func toggleBackgroundRecording() {
        if isErrorPhase { resetToIdle() }
        if phase == .idle { pendingIntentStart = true }
        toggleShortcutRecording()
    }

    // MARK: - Permissions

    func requestPermissions() async {
        micGranted = await MicrophoneInput.requestPermission()
        speechGranted = await SpeechTranscriber.requestAuthorization() == .authorized
    }

    /// Mic is always required. Speech authorization is only required
    /// when the iOS recognizer may run; the Kanaria-only (either
    /// place) and Haas-only routes work without it.
    var permissionsOK: Bool {
        micGranted && (speechGranted
            || STTRoute.current == .kanaria
            || STTRoute.current == .kanariaLocal
            || STTRoute.current == .haas)
    }

    // MARK: - PTT

    func beginRecording() {
        guard phase == .idle, !recordingFromRing, !greetingInFlight else { return }
        let fromIntent = pendingIntentStart
        pendingIntentStart = false
        // Start warming the on-device voice now, not only once the
        // bridge wait begins: the recording, transcription and wait
        // are all cover for the model loads, and after a memory
        // warning dropped the engine this is the earliest point the
        // next reply can be made load-free. A no-op when already
        // warmed or already warming.
        voice.preload()
        // Same warm-up for the on-device Kanaria sessions: the first
        // load reads 287 MB, and the recording window hides it so the
        // auto race is not lost to a cold engine. No-op unless the
        // model is downloaded.
        kanaria.preload()
        AudioSessionCoordinator.shared.beginRingTurn()
        // Stop every in-process audio engine before the recorder
        // configures the session (regression 2026-12-23: record()
        // returned false in every session category — .voiceChat,
        // .default, .record — while the failure snapshot showed a
        // healthy route, available input and granted permission).
        // A running AVAudioEngine keeps its audio I/O unit alive
        // across session category changes, and the recorder's own
        // unit then cannot start. The holders in this process are
        // the music player (its pause/stop only stops the player
        // node; the engine keeps running, and the coordinator's
        // pause is async) and this player's keep-alive / reply
        // engines. Stop them all here, synchronously, on the
        // recording path itself.
        player.stopAllEnginesNow()
        AudioSessionCoordinator.shared.stopMusicEngineSync()
        // Start the Live Activity BEFORE the recorder, not after:
        // for a background start (AudioRecordingIntent fired from
        // the Lock Screen) the system only keeps the input unit
        // running while a Live Activity is up, so the card has to
        // exist before the session is reconfigured. The request is
        // synchronous now (see ReplyLiveActivity.startRecording),
        // so this ordering is exact, not racy.
        ReplyLiveActivity.shared.startRecording()
        // Intent-started turns first play a short Jarvis-voice
        // greeting and open the microphone only after it finishes,
        // so the greeting is never recorded (user decision
        // 2026-12-24; Bose long-press -> Siri -> this intent is the
        // primary flow). In-app button starts skip it. Playback
        // failure is fail-open: the turn proceeds silently.
        if fromIntent, StartGreeting.enabled,
           let greeting = StartGreeting.randomSamples() {
            greetingInFlight = true
            greetingAborted = false
            Task { [weak self] in
                guard let self else { return }
                _ = await self.player.playFloatSamplesAndWait(
                    greeting.samples, sampleRate: greeting.sampleRate,
                    rate: 1)
                self.greetingInFlight = false
                guard !self.greetingAborted, self.phase == .idle else {
                    // resetToIdle already tore the turn down.
                    return
                }
                self.startRecorderNow()
            }
            return
        }
        startRecorderNow()
    }

    /// The recorder start itself, shared by the plain path and the
    /// after-greeting path.
    private func startRecorderNow() {
        do {
            try input.startRecording()
            phase = .recording
        } catch {
            // The turn never started: take the card back down and
            // abort the coordinator turn WITHOUT the music resume.
            // Resuming here is what restarted music unrequested
            // after every failed Lock Screen press (2026-12-23):
            // the engine stop above had already silenced playback,
            // and endRingTurn's resume then started it again.
            ReplyLiveActivity.shared.endNow()
            AudioSessionCoordinator.shared.abortRingTurn()
            phase = .error(error.localizedDescription)
        }
    }

    func finishRecordingAndSend() {
        guard phase == .recording, !recordingFromRing else { return }
        guard let fileURL = input.stopRecording() else {
            // No recording to send: the turn is dead, so take the
            // card down instead of leaving it stuck on "録音中".
            ReplyLiveActivity.shared.endNow()
            phase = .idle
            AudioSessionCoordinator.shared.endRingTurn()
            return
        }
        transcribeAndSend(fileURL: fileURL)
    }

    // MARK: - Ring (BLE) input

    private func ringRecordingStarted() {
        guard phase == .idle || isErrorPhase else { return }
        AudioSessionCoordinator.shared.beginRingTurn()
        recordingFromRing = true
        phase = .recording
        ReplyLiveActivity.shared.startRecording()
        // Keep the app alive from the very start of the utterance so the
        // whole turn completes even with the phone asleep: BLE wake ->
        // recording -> transcription -> bridge polling -> reply playback.
        player.startKeepAlive()
    }

    private func ringRecordingFinished(_ fileURL: URL) {
        guard recordingFromRing else { return }
        recordingFromRing = false
        transcribeAndSend(fileURL: fileURL)
    }

    private var isErrorPhase: Bool {
        if case .error = phase { return true }
        return false
    }

    /// Shared pipeline for both inputs: transcribe -> bridge -> play.
    private func transcribeAndSend(fileURL: URL) {
        phase = .transcribing
        // Start the keep-alive NOW, not only once the bridge wait
        // begins: in both input paths the recording has already
        // stopped at this point (mic: stopRecording ran first; ring:
        // the audio arrived over BLE), so the keep-alive's .playback
        // session cannot disturb any capture — and the transcription
        // window is no longer unprotected. A turn started from the
        // background (Lock Screen intent) could otherwise be
        // suspended mid-transcription and stall until the app is
        // opened. Idempotent: the ring path already runs it.
        player.startKeepAlive()
        // Recording is over: move the card off "録音中" to the
        // standby phase for the transcription window; it advances
        // to "考え中" once the bridge wait begins.
        ReplyLiveActivity.shared.updateIdle()
        Task {
            do {
                let text = try await transcribe(fileURL: fileURL)
                guard !text.isEmpty else {
                    player.stopKeepAlive()
                    AudioSessionCoordinator.shared.endRingTurn()
                    ReplyLiveActivity.shared.endNow()
                    phase = .error("聞き取れませんでした。もう一度お試しください。")
                    return
                }
                lastTranscript = text
                phase = .waitingBridge
                ReplyLiveActivity.shared.updateThinking()
                guard let turnId = await bridge.startTurn(
                    text: text, persona: voice.persona) else {
                    finishTurn(userText: text, response: BridgeClient.mock(for: text))
                    return
                }
                pendingTurnId = turnId
                pendingUserText = text
                // The bridge takes about two minutes; use the wait to
                // warm the on-device voice for the reply.
                voice.preload()
                // Keep the app alive in the background so polling
                // continues and the reply can play even if the user
                // switches apps while waiting.
                player.startKeepAlive()
                await awaitPendingResult()
            } catch {
                player.stopKeepAlive()
                AudioSessionCoordinator.shared.endRingTurn()
                ReplyLiveActivity.shared.endNow()
                phase = .error(error.localizedDescription)
            }
        }
    }

    /// Transcribe with the configured route. Auto runs iOS Speech and
    /// on-device Kanaria in parallel and takes the first non-empty
    /// result: in quiet places iOS Speech returns almost immediately,
    /// while in station noise it hears nothing and the on-device
    /// Kanaria result wins instead of serializing the two waits. The
    /// loser is cancelled (the Kanaria shim call itself runs to the
    /// end regardless; see KanariaTranscriber). Only when both heard
    /// nothing does the on-device Haas engine run, as the final
    /// fallback (speaker focus, and a second model family); it is not
    /// a third racer because its blocking call cannot be cancelled
    /// and would keep consuming CPU/memory as a loser. The K70 server
    /// Kanaria is a manual route only since 2026-12-24. Both
    /// on-device engines return nil instantly when their model is not
    /// downloaded, so the fallbacks are free until then.
    private func transcribe(fileURL: URL) async throws -> String {
        func viaKanariaServer() async -> String? {
            await bridge.transcribe(fileURL: fileURL)
        }
        func viaKanariaLocal() async -> String? {
            await kanaria.transcribe(fileURL: fileURL)
        }
        func viaIOS() async -> String? {
            let text = try? await transcriber.transcribe(fileURL: fileURL)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (text?.isEmpty ?? true) ? nil : text
        }
        func viaHaas() async -> String? {
            await haas.transcribe(fileURL: fileURL)
        }
        switch STTRoute.current {
        case .auto:
            let raced = await Self.raceTranscribers(viaKanariaLocal, viaIOS)
            if !raced.isEmpty { return raced }
            return await viaHaas() ?? ""
        case .kanariaLocal:
            return await viaKanariaLocal() ?? ""
        case .kanaria:
            return await viaKanariaServer() ?? ""
        case .ios:
            if let text = await viaIOS() { return text }
            if let text = await viaKanariaLocal() { return text }
            return await viaHaas() ?? ""
        case .haas:
            return await viaHaas() ?? ""
        }
    }

    /// Race two transcription attempts; first non-empty result wins and
    /// cancels the other. Empty string only when both heard nothing.
    private static func raceTranscribers(
        _ first: @escaping @Sendable () async -> String?,
        _ second: @escaping @Sendable () async -> String?
    ) async -> String {
        await withCheckedContinuation { continuation in
            let state = RaceState(continuation: continuation)
            state.start(first)
            state.start(second)
        }
    }

    /// Poll the bridge for the pending turn's result and finish the turn.
    /// Safe to re-enter after a foreground return: if the earlier polling
    /// task died while suspended, this starts a fresh one for the same
    /// turnId.
    ///
    /// Once a turn exists on the bridge it must NEVER fall back to the
    /// mock reply (2026-12-20 bug: switching apps while waiting played
    /// the mock). The old code waited on a single 360 s wall-clock
    /// deadline; when iOS suspended the app mid-wait, the clock kept
    /// running while the task was frozen, the deadline expired in the
    /// meantime, and the empty result was misread as "bridge
    /// unreachable" -> mock — even though the real reply was already
    /// waiting on the bridge (results are kept server-side for
    /// 15 minutes). Polling now runs in 120 s chunks: a chunk that
    /// times out just starts another chunk, and only the full
    /// 15-minute retention window expiring (or an explicit bridge
    /// error) ends the wait — with an error phase, not the mock.
    private func awaitPendingResult() async {
        guard let turnId = pendingTurnId, let userText = pendingUserText,
              !isPolling else { return }
        isPolling = true
        defer { isPolling = false }
        let overallDeadline = Date().addingTimeInterval(15 * 60)
        while pendingTurnId == turnId {
            let outcome = await bridge.pollResult(
                turnId: turnId,
                deadline: min(Date().addingTimeInterval(120), overallDeadline),
                onPartial: { [weak self] partial in
                    // Stage 3: stream the partial reply into the
                    // speech pipeline (MainActor state; hop back).
                    Task { @MainActor [weak self] in
                        self?.feedStreamPartial(partial, turnId: turnId)
                    }
                }
            )
            if Task.isCancelled {
                // Suspended or cancelled mid-wait: stay in
                // .waitingBridge with the turn still pending; the
                // foreground observer re-enters polling.
                return
            }
            guard pendingTurnId == turnId else { return } // superseded / reset
            switch outcome {
            case .response(let response):
                pendingTurnId = nil
                pendingUserText = nil
                finishTurn(userText: userText, response: response)
                return
            case .turnError:
                pendingTurnId = nil
                pendingUserText = nil
                teardownStream()
                player.stopKeepAlive()
                AudioSessionCoordinator.shared.endRingTurn()
                ReplyLiveActivity.shared.endNow()
                phase = .error("ブリッジでエラーが発生しました。もう一度お試しください。")
                return
            case .cancelled:
                // Stay pending, same as the Task.isCancelled path.
                return
            case .timedOut:
                guard Date() < overallDeadline else {
                    pendingTurnId = nil
                    pendingUserText = nil
                    teardownStream()
                    player.stopKeepAlive()
                    AudioSessionCoordinator.shared.endRingTurn()
                    ReplyLiveActivity.shared.endNow()
                    phase = .error("返答が時間内に届きませんでした。もう一度お試しください。")
                    return
                }
                // Still waiting: loop into the next polling chunk.
            }
        }
    }

    private func resumePendingTurnIfNeeded() {
        guard phase == .waitingBridge, pendingTurnId != nil, !isPolling else { return }
        Task { await awaitPendingResult() }
    }

    /// Play a finished response and record it in the history.
    ///
    /// Voice routes, in order: on-device Irodori synthesis (sentence by
    /// sentence, chorus applied), then iOS standard TTS. (The K70
    /// bridge-PCM route was removed on 2026-12-23 by user decision.)
    /// If on-device synthesis fails before anything was spoken, the whole
    /// reply falls through to the iOS voice; if it fails part-way, only
    /// the unspoken remainder is read by the iOS voice. When the reply
    /// was already streaming into the pipeline during the bridge wait
    /// (stage 3), this adopts the stream's playback token instead of
    /// starting a second playback.
    private func finishTurn(userText: String, response: BridgeResponse) {
        // Stage-0 measurement: the reply text is final at this point;
        // speak() logs how long it takes from here to the first sound.
        let replyDeterminedAt = Date()
        AudioSessionCoordinator.shared.ringTurnEnteredReplyPhase()
        currentReplyText = response.replyText
        phase = .playing
        let streaming = streamTask != nil && streamTurnId == response.turnId
        let token: UUID
        if streaming, let existing = streamToken {
            token = existing // playbackToken already holds it
        } else {
            // No live stream for this turn (mock, or streaming never
            // started): drop any stale stream state and play classic.
            if streamTask != nil { teardownStream() }
            token = UUID()
            playbackToken = token
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Surface the reply off-screen: prefer the turn's Live
            // Activity card (started at recording time); if no activity
            // is carrying it (Live Activities disabled, or the start
            // failed), fall back to a local notification. Mock replies
            // go through neither — they are placeholders, not answers.
            var onActivity = false
            if !response.isMock {
                onActivity = await ReplyLiveActivity.shared
                    .showReply(response.replyText)
            }
            if !onActivity {
                ReplyNotifier.notify(
                    replyText: response.replyText, isMock: response.isMock)
            }
            let kind = await self.speak(
                response, token: token, replyDeterminedAt: replyDeterminedAt)
            let stopped = self.playbackToken != token
            if !stopped { self.playbackToken = nil }
            let turn = Turn(
                id: UUID(),
                date: Date(),
                userText: userText,
                replyText: response.replyText,
                usedMock: response.isMock,
                usedJarvisAudio: kind != .iosTTS,
                voiceRoute: kind.rawValue
            )
            self.turns.insert(turn, at: 0)
            self.saveTurns()
            if !stopped, self.phase == .playing {
                self.phase = .idle
                self.player.stopKeepAlive()
                AudioSessionCoordinator.shared.endRingTurn()
                // Keep the reply card on the Lock Screen a little
                // longer so it can be re-read after listening.
                ReplyLiveActivity.shared.endAfterPlayback()
            } else if stopped, self.phase == .playing {
                // Stopped mid-playback: take the card down now. (If a
                // new turn already took over the phase, its activity
                // is not ours to end.)
                ReplyLiveActivity.shared.endNow()
            }
        }
    }

    /// Speak a finished reply. When the reply streamed into the
    /// pipeline during the bridge wait (stage 3), the stream is
    /// completed with the final text's remaining sentences; otherwise
    /// the classic path feeds the whole reply at once. Either way the
    /// fallback semantics are the classic ones: Irodori failure before
    /// anything was spoken falls through to the iOS voice for the
    /// whole reply, and a failure part-way leaves only the unspoken
    /// remainder to the iOS voice.
    private func speak(_ response: BridgeResponse, token: UUID,
                       replyDeterminedAt: Date) async -> PlaybackKind {
        let streaming = streamTask != nil && streamTurnId == response.turnId
        if voice.available || streaming {
            let sentences = IrodoriVoice.sentences(from: response.replyText)
            var spoken = -1 // -1: the pipeline never ran
            if streaming, let task = streamTask {
                // Queue the final text's sentences that the partials
                // had not reached yet, then close the stream. The
                // queued prefix is stable (see streamQueued), so the
                // remainder is a plain suffix of the final split.
                if sentences.count >= streamQueued,
                   let continuation = streamContinuation {
                    for sentence in sentences[streamQueued...] {
                        continuation.yield(sentence)
                    }
                }
                streamContinuation?.finish()
                streamContinuation = nil
                let outcome = await task.value
                spoken = outcome.spoken
                streamTask = nil
                streamTurnId = nil
                streamToken = nil
                streamAccumulated = ""
                streamQueued = 0
            } else if voice.available, !sentences.isEmpty {
                var fixedContinuation: AsyncStream<String>.Continuation!
                let fixedStream = AsyncStream<String> {
                    fixedContinuation = $0
                }
                let continuation = fixedContinuation!
                for sentence in sentences { continuation.yield(sentence) }
                continuation.finish()
                let outcome = await runSpeechPipeline(
                    sentenceStream: fixedStream, token: token,
                    referenceDate: replyDeterminedAt)
                spoken = outcome.spoken
            }
            if spoken >= 0 {
                if !sentences.isEmpty, spoken == sentences.count {
                    return .irodori
                }
                if spoken > 0 {
                    // Read only the unspoken remainder with the iOS
                    // voice (when the final split still covers it).
                    if spoken < sentences.count {
                        let remainder = sentences[spoken...].joined()
                        if playbackToken == token {
                            await player.playTextAndWait(remainder)
                        }
                    }
                    return .irodori
                }
                // Nothing spoken: fall through to the iOS voice.
            }
        }
        guard playbackToken == token else { return .iosTTS }
        return await player.playAndWait(response)
    }

    /// Per-sentence synthesis deadline (user decision 2026-12-26:
    /// 15 s). On-device synthesis can crawl when iOS throttles the
    /// backgrounded app (Lock Screen / in a pocket): nothing fails,
    /// so the failure fallback never fires and the reply stays
    /// silent until the app is brought to the foreground. Past the
    /// deadline the sentence is treated exactly like a synthesis
    /// failure: the pipeline winds down and speak() reads the
    /// unspoken remainder (or the whole reply) through the fallback
    /// route.
    private static let synthesisDeadlineSeconds: TimeInterval = 15

    private struct SynthesisDeadlineExceeded: Error {}

    @MainActor
    private final class SynthesisResultBox {
        var result: Result<[Float], Error>?
    }

    /// Run one sentence's synthesis under the deadline. The SDK
    /// call itself is not cancellable (Core ML), so it runs in a
    /// child task and the deadline is enforced by polling its
    /// result box; an abandoned synthesis finishes in the
    /// background and its samples are discarded. Everything runs
    /// on the main actor, like the pipeline itself, so the box
    /// needs no locking.
    private static func synthesizeWithDeadline(
        voice: IrodoriVoice, sentence: String
    ) async throws -> [Float] {
        let box = SynthesisResultBox()
        let inner = Task { @MainActor in
            do {
                box.result = .success(try await voice.synthesize(sentence))
            } catch {
                box.result = .failure(error)
            }
        }
        let deadline = Date().addingTimeInterval(synthesisDeadlineSeconds)
        while box.result == nil {
            if Task.isCancelled {
                inner.cancel()
                throw CancellationError()
            }
            if Date() >= deadline {
                inner.cancel()
                Self.latencyLog.info(
                    "sentence_synth deadline exceeded; falling back")
                throw SynthesisDeadlineExceeded()
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return try box.result!.get()
    }

    /// The Irodori sentence pipeline: a producer task synthesizes the
    /// next sentence (plus chorus) while the current one is still
    /// playing, so the inter-sentence gaps are no longer the raw
    /// synthesis latency of every sentence. Sentences arrive over the
    /// given stream (pre-filled for the classic path, live for stage-3
    /// streaming). A synthesis failure stops the producer; playback
    /// results arrive in sentence order. Returns how many sentences
    /// were spoken and how many synthesis results were received.
    private func runSpeechPipeline(
        sentenceStream: AsyncStream<String>, token: UUID,
        referenceDate: Date
    ) async -> (spoken: Int, received: Int) {
        var synthContinuation: AsyncStream<
            (Int, Result<[Float], Error>)>.Continuation!
        let synthStream = AsyncStream<(Int, Result<[Float], Error>)> {
            synthContinuation = $0
        }
        let continuation = synthContinuation!
        let voice = self.voice
        let producer = Task { @MainActor in
            var index = 0
            for await sentence in sentenceStream {
                if Task.isCancelled { break }
                do {
                    let synthStartedAt = Date()
                    var samples = try await Self.synthesizeWithDeadline(
                        voice: voice, sentence: sentence)
                    // Stage-0 measurement: sentence index, character
                    // count, synthesis wall time and the generated
                    // audio length (RTF derived from the two). The
                    // SDK's own per-stage breakdown is logged inside
                    // synthesize().
                    let synthMS = Date().timeIntervalSince(synthStartedAt) * 1_000
                    let audioSeconds = Double(samples.count) / 48_000
                    let sentenceLine = String(
                        format: "sentence_synth index=%d chars=%d "
                            + "synthesisMS=%.1f audioSeconds=%.3f rtf=%.3f",
                        index, sentence.count, synthMS, audioSeconds,
                        audioSeconds > 0 ? synthMS / 1_000 / audioSeconds : 0)
                    Self.latencyLog.info("\(sentenceLine, privacy: .public)")
                    if voice.chorusEffective {
                        // Chorus is a per-sample loop; keep it off the
                        // main thread (-Onone build).
                        let chorusInput = samples
                        samples = await Task.detached(
                            priority: .userInitiated) {
                            ChorusEffect.processed(
                                chorusInput, sampleRate: 48_000)
                        }.value
                    }
                    continuation.yield((index, .success(samples)))
                } catch {
                    continuation.yield((index, .failure(error)))
                    break
                }
                index += 1
            }
            continuation.finish()
        }
        var spoken = 0
        var received = 0
        var loggedFirstAudio = false
        var interrupted = false
        for await (_, result) in synthStream {
            received += 1
            guard playbackToken == token else {
                producer.cancel()
                return (spoken, received)
            }
            switch result {
            case .failure:
                interrupted = true
            case .success(let samples):
                if !loggedFirstAudio {
                    loggedFirstAudio = true
                    // Stage-0 measurement: reference point -> first
                    // sound. The classic path passes the moment the
                    // reply text became final; the streaming path
                    // passes the moment its pipeline started (first
                    // partial), so the two are not directly comparable.
                    let firstAudioMS = Date().timeIntervalSince(referenceDate) * 1_000
                    let firstLine = String(
                        format: "reply_to_first_audio ms=%.1f sentences=%d",
                        firstAudioMS, received)
                    Self.latencyLog.info("\(firstLine, privacy: .public)")
                }
                let played = await player.playFloatSamplesAndWait(
                    samples, sampleRate: 48_000,
                    rate: voice.playbackSpeed)
                if played {
                    spoken += 1
                } else {
                    // Interrupted (stop button) or playback failure.
                    producer.cancel()
                    if playbackToken != token { return (spoken, received) }
                    interrupted = true
                }
            }
            if interrupted { break }
        }
        producer.cancel()
        return (spoken, received)
    }

    // MARK: - Stage-3 reply streaming

    /// Accept one partial reply text for the pending turn. Partials
    /// only ever grow and each is a prefix of the final reply, so
    /// anything that is not a strict extension of the last accepted
    /// partial is stale (e.g. a replay after polling resumed) and is
    /// ignored. Complete sentences are handed to the pipeline as soon
    /// as they are final; the splitter's last segment stays queued
    /// back because later text can still extend it.
    private func feedStreamPartial(_ partial: String, turnId: String) {
        guard pendingTurnId == turnId else { return }
        guard partial.count > streamAccumulated.count,
              partial.hasPrefix(streamAccumulated) else { return }
        streamAccumulated = partial
        if streamTask == nil {
            guard voice.available else { return }
            startStreamPipeline(turnId: turnId)
        }
        guard let continuation = streamContinuation else { return }
        let sentences = IrodoriVoice.sentences(from: partial)
        let ready = max(0, sentences.count - 1)
        while streamQueued < ready {
            continuation.yield(sentences[streamQueued])
            streamQueued += 1
        }
    }

    /// Start the speech pipeline for a turn that is still waiting on
    /// the bridge. Playback gets its own token now (finishTurn adopts
    /// it), so the stop paths abort streaming playback exactly like
    /// classic playback.
    private func startStreamPipeline(turnId: String) {
        let token = UUID()
        playbackToken = token
        streamToken = token
        streamTurnId = turnId
        var streamContinuationBox: AsyncStream<String>.Continuation!
        let stream = AsyncStream<String> { streamContinuationBox = $0 }
        streamContinuation = streamContinuationBox!
        let startedAt = Date()
        streamTask = Task { @MainActor [weak self] in
            guard let self else { return (spoken: 0, received: 0) }
            return await self.runSpeechPipeline(
                sentenceStream: stream, token: token,
                referenceDate: startedAt)
        }
    }

    /// Stop streaming speech without a finished reply (bridge error,
    /// overall timeout, user reset). The pipeline notices the closed
    /// stream and the cleared token and winds down on its own.
    private func teardownStream() {
        streamContinuation?.finish()
        streamContinuation = nil
        streamTask?.cancel()
        streamTask = nil
        streamTurnId = nil
        streamToken = nil
        streamAccumulated = ""
        streamQueued = 0
    }

    /// Settings test: speak a sample sentence with the on-device voice.
    func testIrodoriVoice() {
        guard phase == .idle, voice.available else { return }
        finishTurn(
            userText: "（音声テスト）",
            response: BridgeResponse(
                replyText: "おはようございます。システムは正常に稼働しています。"
                    + "端末内ジャービス声のテストです。",
                audioBase64: nil, isMock: false, turnId: nil))
    }

    /// Dismiss an error banner / stop any ongoing playback.
    func resetToIdle() {
        // A greeting still playing belongs to a turn that is being
        // torn down: stop the playback (which resumes the greeting
        // task) and keep it from starting the recorder afterwards.
        if greetingInFlight { greetingAborted = true }
        playbackToken = nil
        teardownStream()
        player.stop()
        player.stopKeepAlive()
        AudioSessionCoordinator.shared.endRingTurn()
        pendingTurnId = nil
        pendingUserText = nil
        phase = .idle
    }

    // MARK: - History

    func deleteTurns(at offsets: IndexSet) {
        turns.remove(atOffsets: offsets)
        saveTurns()
    }

    private func loadTurns() {
        guard let data = UserDefaults.standard.data(forKey: Self.turnsDefaultsKey),
              let decoded = try? JSONDecoder().decode([Turn].self, from: data)
        else { return }
        turns = decoded
    }

    private func saveTurns() {
        if let data = try? JSONEncoder().encode(turns) {
            UserDefaults.standard.set(data, forKey: Self.turnsDefaultsKey)
        }
    }
}
