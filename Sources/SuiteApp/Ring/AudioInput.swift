import AVFoundation
import Foundation

/// Abstraction over "where the utterance audio comes from".
///
/// v1 ships with exactly one implementation: the iPhone microphone, driven
/// by the on-screen PTT button as a stand-in for the ring. When the BLE
/// ring is built, a second implementation will deliver the ring's audio
/// (ADPCM over BLE, decoded to a file) behind this same protocol, and the
/// rest of the pipeline (transcription -> bridge -> reply playback) will
/// not need to change.
protocol AudioInputSource: AnyObject {
    var isRecording: Bool { get }
    /// Start capturing. Throws if the audio session or recorder fails.
    func startRecording() throws
    /// Stop capturing and return the recorded audio file, if any.
    @discardableResult
    func stopRecording() -> URL?
    /// Called when the input detects the end of the utterance by
    /// itself (silence auto-stop). The owner reacts exactly like a
    /// manual stop: finish the recording and send the turn.
    var onSilenceAutoStop: (() -> Void)? { get set }
}

enum AudioInputError: LocalizedError {
    case startFailed
    /// Another app holds a non-interruptible audio session
    /// (AVAudioSessionErrorCodeCannotInterruptOthers, OSStatus
    /// '!int' = 560557684), so our session could not activate even
    /// after retries. Seen on device 2026-12-23 while Side Search
    /// (side-button assistant experiment) was holding the mic.
    case cannotInterrupt

    var errorDescription: String? {
        switch self {
        case .startFailed: return "録音を開始できませんでした。"
        case .cannotInterrupt:
            return "ほかのアプリが音声を使用しているため、録音を開始できませんでした。そのアプリを閉じてからもう一度試してください。"
        }
    }
}

/// iPhone-microphone input: records 16 kHz mono WAV, a good fit for the
/// Speech framework's file-based recognition.
///
/// Silence auto-stop: while recording, the meter level is polled and
/// `onSilenceAutoStop` fires after `silenceLimit` of continuous
/// silence, so every microphone entry point (on-screen PTT hold,
/// Action Button / URL-scheme toggle) ends the utterance the same
/// way. The limit was unified at 1.5 s on 2026-12-22 (the older
/// ~10 s figure in the spec was never actually implemented in this
/// mic path — only the ring firmware ended recordings on silence,
/// at its own 2 s, which stays firmware-side and out of app control).
final class MicrophoneInput: AudioInputSource {
    /// Continuous silence (seconds) after which recording auto-stops.
    static let silenceLimit: TimeInterval = 2.0
    /// averagePower (dBFS) below this counts as silence. Speech at a
    /// normal distance sits around -25…-35 dB, while the .voiceChat
    /// noise suppression keeps a quiet room's floor near -50 dB.
    static let silenceThresholdDB: Float = -45

    var onSilenceAutoStop: (() -> Void)?

    private var recorder: AVAudioRecorder?
    private var currentURL: URL?
    private var silenceTimer: Timer?
    private var lastAudibleDate = Date()
    private var autoStopFired = false

    var isRecording: Bool { recorder?.isRecording ?? false }

    static func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    /// OSStatus for AVAudioSessionErrorCodeCannotInterruptOthers
    /// ('!int'): another app is using audio in a way our session
    /// cannot interrupt (e.g. Side Search actively listening).
    private static let cannotInterruptCode = 560_557_684

    /// Configure and activate the session, retrying briefly while
    /// another app's session winds down. A competing app that just
    /// finished (assistant UI dismissed, call ending) often releases
    /// the session within a few hundred milliseconds, so a short
    /// retry turns a hard failure into a slightly late start. A
    /// persistent conflict maps to a readable error instead of the
    /// raw OSStatus text the session throws.
    private func activateSession(_ session: AVAudioSession) throws {
        // playAndRecord so the reply can be played back through the same
        // session. .voiceChat mode turns on the system's echo
        // cancellation / noise suppression / automatic gain, which is
        // what keeps speech intelligible in station noise; .spokenAudio
        // left the raw noisy signal for the recognizer to choke on.
        // allowBluetooth lets earphone mics be used when connected.
        for attempt in 0..<3 {
            do {
                try session.setCategory(
                    .playAndRecord, mode: .voiceChat,
                    options: [.allowBluetooth, .defaultToSpeaker])
                try session.setActive(true, options: [])
                return
            } catch {
                let isInterruptConflict =
                    (error as NSError).code == Self.cannotInterruptCode
                guard isInterruptConflict else { throw error }
                if attempt == 2 { throw AudioInputError.cannotInterrupt }
                Thread.sleep(forTimeInterval: 0.35)
            }
        }
    }

    func startRecording() throws {
        let session = AVAudioSession.sharedInstance()
        try activateSession(session)
        // Input priority (user decision 2026-12-23): an earphone mic
        // (Bluetooth HFP) wins when connected — the earphones sit close
        // to the mouth, which beats the phone's far-field pickup. While
        // an HFP input is in use the route is the call profile, so
        // reply playback quality can drop; that is accepted, and the
        // reply player re-selects the .playback category afterwards,
        // which returns output to the normal route. Without a Bluetooth
        // input, fall back to the built-in mic array; the bare default
        // route can pick a far-field input in noise.
        if let inputs = session.availableInputs {
            if let bluetooth = inputs.first(where: { $0.portType == .bluetoothHFP }) {
                try? session.setPreferredInput(bluetooth)
            } else if let builtIn = inputs.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtIn)
            }
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ring-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let rec = try AVAudioRecorder(url: url, settings: settings)
        rec.isMeteringEnabled = true
        rec.prepareToRecord()
        if !rec.record() {
            // A Bluetooth HFP route selected just above settles
            // asynchronously; the first record() can refuse while
            // the route is still switching. One short retry covers
            // that window (seen on device 2026-12-23 as a bare
            // "録音を開始できませんでした。").
            Thread.sleep(forTimeInterval: 0.3)
            rec.prepareToRecord()
            guard rec.record() else { throw AudioInputError.startFailed }
        }
        recorder = rec
        currentURL = url
        startSilenceMonitor()
    }

    @discardableResult
    func stopRecording() -> URL? {
        stopSilenceMonitor()
        recorder?.stop()
        recorder = nil
        return currentURL
    }

    // MARK: - Silence auto-stop

    /// Poll the meter on the main run loop (startRecording is always
    /// called from the main actor). The silence clock starts when
    /// recording starts, so pressing the button and never speaking
    /// also ends the recording after `silenceLimit`.
    private func startSilenceMonitor() {
        stopSilenceMonitor()
        lastAudibleDate = Date()
        autoStopFired = false
        silenceTimer = Timer.scheduledTimer(
            withTimeInterval: 0.1, repeats: true
        ) { [weak self] _ in
            self?.checkSilence()
        }
    }

    private func stopSilenceMonitor() {
        silenceTimer?.invalidate()
        silenceTimer = nil
    }

    private func checkSilence() {
        guard let rec = recorder, rec.isRecording else { return }
        rec.updateMeters()
        if rec.averagePower(forChannel: 0) >= Self.silenceThresholdDB {
            lastAudibleDate = Date()
            return
        }
        guard !autoStopFired,
              Date().timeIntervalSince(lastAudibleDate) >= Self.silenceLimit
        else { return }
        autoStopFired = true
        stopSilenceMonitor()
        onSilenceAutoStop?()
    }
}
