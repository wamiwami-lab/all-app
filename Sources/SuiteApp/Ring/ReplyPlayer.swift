import AVFoundation
import Foundation

/// Which voice route actually spoke a reply.
enum PlaybackKind: String {
    /// Synthesized on-device with Irodori TTS (preferred route).
    case irodori
    /// PCM audio synthesized on K70 (JARVIS voice route).
    case jarvisPCM
    /// On-device AVSpeechSynthesizer fallback.
    case iosTTS

    var historyLabel: String {
        switch self {
        case .irodori: return "端末内ジャービス"
        case .jarvisPCM: return "ジャービス音声"
        case .iosTTS: return "iOS音声"
        }
    }
}

/// Plays Muse's reply back to the user's earphones.
///
/// Routes, in preference order (orchestrated by RingAppState): on-device
/// Irodori synthesis (playFloatSamplesAndWait), then PCM audio synthesized
/// on K70 with the JARVIS voice (OpenAI TTS via the tts-effect proxy),
/// then the iOS standard voice when there is no usable audio.
///
/// Playback uses a FRESH AVAudioEngine for every reply. Reusing one
/// engine across record/play cycles left it in states where the second
/// reply silently never played; a fresh engine per play removes that
/// whole class of failure. The background keep-alive runs on its own
/// separate engine so the two never interfere.
final class ReplyPlayer: NSObject {
    private var playbackEngine: AVAudioEngine?
    private var playbackNode: AVAudioPlayerNode?
    private let keepAliveEngine = AVAudioEngine()
    private let keepAliveNode = AVAudioPlayerNode()
    private var keepAliveAttached = false
    private var keepAliveRunning = false
    private let synthesizer = AVSpeechSynthesizer()
    private var onFinished: (() -> Void)?
    /// Incremented per play() so stale callbacks (e.g. didCancel from
    /// stopping the previous utterance) cannot finish the new playback.
    private var generation = 0
    private var currentUtterance: AVSpeechUtterance?
    private var watchdog: DispatchWorkItem?
    /// Continuation for the async play APIs; resumed exactly once by
    /// finish() (true) or stop() (false).
    private var playbackContinuation: CheckedContinuation<Bool, Never>?

    /// True while the caller wants background keep-alive; used to resume
    /// after an audio-session interruption (phone call, alarm, another
    /// app taking audio focus).
    private var wantsKeepAlive = false

    override init() {
        super.init()
        synthesizer.delegate = self
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    @objc private func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw)
        else { return }
        switch type {
        case .began:
            // System took the audio session; engines are paused by iOS.
            keepAliveRunning = false
        case .ended:
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            if options.contains(.shouldResume) {
                if wantsKeepAlive { startKeepAlive() }
                playbackNode?.play()
            }
        @unknown default:
            break
        }
    }

    /// Play a reply. Returns the route used; `onFinished` fires once when
    /// playback ends (or is cancelled), on an arbitrary queue.
    @discardableResult
    func play(_ response: BridgeResponse, onFinished: @escaping () -> Void) -> PlaybackKind {
        stop()
        generation += 1
        let gen = generation
        self.onFinished = onFinished
        activatePlaybackSession()
        if let audioBase64 = response.audioBase64,
           let data = Data(base64Encoded: audioBase64),
           playPCM(data, generation: gen) {
            // Watchdog: never let a missing completion callback wedge
            // the pipeline in .playing (observed with mock replies).
            let seconds = Double(data.count) / 48_000.0 + 5
            armWatchdog(generation: gen, after: seconds)
            return .jarvisPCM
        }
        let utterance = AVSpeechUtterance(string: response.replyText)
        utterance.voice = AVSpeechSynthesisVoice(language: "ja-JP")
        currentUtterance = utterance
        synthesizer.speak(utterance)
        let seconds = Double(response.replyText.count) * 0.3 + 10
        armWatchdog(generation: gen, after: seconds)
        return .iosTTS
    }

    /// Async wrapper over play(): resolves true when playback finishes,
    /// false when stop() interrupts it. Used for the bridge/iOS fallback
    /// route after the on-device route.
    func playAndWait(_ response: BridgeResponse) async -> PlaybackKind {
        let kind = play(response) { [weak self] in
            self?.resumeContinuation(true)
        }
        _ = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            playbackContinuation = continuation
        }
        return kind
    }

    /// Speak plain text with the iOS standard voice and wait for it.
    /// Used for the remainder of a reply when on-device synthesis fails
    /// part-way through.
    func playTextAndWait(_ text: String) async {
        _ = await playAndWait(BridgeResponse(
            replyText: text, audioBase64: nil, isMock: false, turnId: nil))
    }

    /// Play mono float samples (Irodori synthesis output, 48 kHz) and
    /// wait for completion. `rate` is a pitch-preserving playback speed
    /// (1.2 by default for the on-device voice, which speaks slowly).
    /// Returns false when playback could not start or was interrupted
    /// by stop().
    func playFloatSamplesAndWait(
        _ samples: [Float], sampleRate: Double, rate: Float = 1
    ) async -> Bool {
        stop()
        generation += 1
        let gen = generation
        activatePlaybackSession()
        guard playFloatSamples(
            samples, sampleRate: sampleRate, rate: rate, generation: gen)
        else {
            return false
        }
        let seconds = Double(samples.count) / sampleRate / Double(max(rate, 0.1)) + 5
        armWatchdog(generation: gen, after: seconds)
        return await withCheckedContinuation { continuation in
            playbackContinuation = continuation
        }
    }

    private func resumeContinuation(_ value: Bool) {
        let continuation = playbackContinuation
        playbackContinuation = nil
        continuation?.resume(returning: value)
    }

    private func armWatchdog(generation gen: Int, after seconds: Double) {
        watchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == gen else { return }
            self.finish(generation: gen)
        }
        watchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        currentUtterance = nil
        onFinished = nil
        resumeContinuation(false)
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        // Keep-alive is NOT stopped here: sentence-by-sentence playback
        // has silent synthesis gaps between sentences, and dropping the
        // keep-alive would let iOS suspend the app mid-reply while the
        // phone is asleep. Callers stop it explicitly at turn end/reset.
        teardownPlaybackEngine()
    }

    /// Play back under the .playback category: with .playAndRecord (used
    /// for recording) iOS caps the output volume well below the normal
    /// media level, which made replies sound far too quiet. The mic input
    /// re-selects .playAndRecord when the next recording starts.
    private func activatePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        // duckOthers: music from another app is lowered while the reply
        // plays and comes back afterwards, instead of being stopped.
        try? session.setCategory(.playback, mode: .spokenAudio,
                                 options: [.duckOthers])
        try? session.setActive(true, options: [])
    }

    // MARK: - PCM playback (24 kHz / 16-bit / mono, as produced by the bridge)

    private func playPCM(_ data: Data, generation gen: Int) -> Bool {
        let byteCount = data.count - (data.count % 2)
        guard byteCount >= 2,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: 24_000,
                                         channels: 1,
                                         interleaved: true),
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(byteCount / 2))
        else { return false }

        buffer.frameLength = AVAudioFrameCount(byteCount / 2)
        data.withUnsafeBytes { raw in
            if let src = raw.baseAddress, let dst = buffer.int16ChannelData?[0] {
                memcpy(dst, src, byteCount)
            }
        }

        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            return false
        }
        playbackEngine = engine
        playbackNode = node
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.finish(generation: gen)
        }
        node.play()
        return true
    }

    private func playFloatSamples(
        _ samples: [Float], sampleRate: Double, rate: Float, generation gen: Int
    ) -> Bool {
        guard !samples.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: sampleRate,
                                         channels: 1,
                                         interleaved: false),
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(samples.count))
        else { return false }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.floatChannelData?[0] else { return false }
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channel.update(from: base, count: samples.count)
            }
        }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        if abs(rate - 1) > 0.001 {
            // Pitch-preserving speed-up. The chorus is already baked
            // into the samples offline, so it is sped up along with the
            // voice; at 1.2x the LFO shift is inaudible.
            let timePitch = AVAudioUnitTimePitch()
            timePitch.rate = rate
            engine.attach(timePitch)
            engine.connect(node, to: timePitch, format: format)
            engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        } else {
            engine.connect(node, to: engine.mainMixerNode, format: format)
        }
        do {
            try engine.start()
        } catch {
            return false
        }
        playbackEngine = engine
        playbackNode = node
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.finish(generation: gen)
        }
        node.play()
        return true
    }

    private func teardownPlaybackEngine() {
        let engine = playbackEngine
        let node = playbackNode
        playbackNode = nil
        playbackEngine = nil
        node?.stop()
        if let engine {
            // Stop the engine off the current thread and slightly later:
            // finish() can be called from the player node's buffer
            // completion handler, and stopping the engine synchronously
            // inside that callback crashed the app right as a reply ended.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                engine.stop()
            }
        }
    }

    private func finish(generation gen: Int? = nil) {
        // Buffer completion handlers and synthesizer delegate callbacks
        // arrive on background queues; do all state changes on the main
        // queue so engine teardown never runs inside a render callback.
        // The generation is re-checked on the main queue so a delayed
        // finish cannot tear down a newer playback that started meanwhile.
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.finish(generation: gen) }
            return
        }
        if let gen, gen != generation { return }
        // Clear first so the didCancel delegate callback cannot re-enter.
        currentUtterance = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        watchdog?.cancel()
        watchdog = nil
        let callback = onFinished
        onFinished = nil
        teardownPlaybackEngine()
        callback?()
        resumeContinuation(true)
    }

    // MARK: - Background keep-alive

    /// While a bridge turn is pending, loop a silent buffer so iOS keeps
    /// the app (and its polling) alive in the background and the reply can
    /// start playing the moment it arrives, even if the user has switched
    /// to another app. Requires the `audio` background mode (project.yml)
    /// and an active playback audio session.
    func startKeepAlive() {
        wantsKeepAlive = true
        // Unified app: while music actively owns the session (no ring
        // turn in progress), the silent loop must not reconfigure it.
        guard !AudioSessionCoordinator.shared.keepAliveSuppressed,
              !keepAliveRunning,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                         sampleRate: 24_000,
                                         channels: 1,
                                         interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: 24_000)
        else { return }
        buffer.frameLength = 24_000 // 1 second of zeros (silence)

        activatePlaybackSession()

        if !keepAliveAttached {
            keepAliveEngine.attach(keepAliveNode)
            keepAliveEngine.connect(keepAliveNode, to: keepAliveEngine.mainMixerNode, format: format)
            keepAliveAttached = true
        }
        do {
            try keepAliveEngine.start()
        } catch {
            return
        }
        keepAliveNode.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
        keepAliveNode.play()
        keepAliveRunning = true
    }

    func stopKeepAlive() {
        wantsKeepAlive = false
        guard keepAliveRunning else { return }
        keepAliveNode.stop()
        keepAliveEngine.stop()
        keepAliveRunning = false
    }

    /// Whether the silent keep-alive engine is currently running
    /// (diagnostics for recording-start failures).
    var isKeepAliveRunning: Bool { keepAliveRunning }

    /// Synchronously stop every engine this player owns (keep-alive
    /// and reply playback) so the microphone recorder can claim the
    /// audio I/O unit. Callers are main-actor UI / intent entry
    /// points, not render callbacks, so the synchronous stop is safe
    /// here (the delayed teardown in teardownPlaybackEngine exists
    /// for callers inside a buffer completion handler). Added
    /// 2026-12-23 for the record() start-failure regression: a
    /// running engine keeps its I/O unit alive across session
    /// category changes and blocks the recorder's unit from starting.
    func stopAllEnginesNow() {
        stopKeepAlive()
        let engine = playbackEngine
        let node = playbackNode
        playbackNode = nil
        playbackEngine = nil
        node?.stop()
        engine?.stop()
        stop()
    }
}

extension ReplyPlayer: AVSpeechSynthesizerDelegate {
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        guard utterance === currentUtterance else { return }
        finish()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didCancel utterance: AVSpeechUtterance) {
        guard utterance === currentUtterance else { return }
        finish()
    }
}
