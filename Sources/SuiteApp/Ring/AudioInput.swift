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
    /// All fallback session configurations failed too; the payload
    /// is a one-line session snapshot (see sessionDiagnostics) so the
    /// failure banner itself shows what the session looked like.
    case startFailedWithDetail(String)
    /// The session could not activate because audio could not be
    /// interrupted (AVAudioSessionErrorCodeCannotInterruptOthers,
    /// OSStatus '!int' = 560557684), even after a deactivate-reset
    /// and retries. First seen on device 2026-12-23 during the Side
    /// Search experiment, but it also reproduced with Side Search
    /// force-quit and music stopped, so a stuck session/route state
    /// on our side is at least as likely as another app.
    case cannotInterrupt

    var errorDescription: String? {
        switch self {
        case .startFailed: return "録音を開始できませんでした。"
        case .startFailedWithDetail(let detail):
            return "録音を開始できませんでした。(\(detail))"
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
        var didResetSession = false
        for attempt in 0..<4 {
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
                if attempt == 3 { throw AudioInputError.cannotInterrupt }
                if !didResetSession {
                    // Clear any half-active session state (including a
                    // route left half-switched by an earlier attempt)
                    // before retrying; a plain retry can keep hitting
                    // the same stuck activation. Reproduced on device
                    // 2026-12-23 even with Side Search force-quit and
                    // music stopped, so the reset matters more than
                    // waiting for another app.
                    try? session.setActive(
                        false, options: [.notifyOthersOnDeactivation])
                    didResetSession = true
                }
                Thread.sleep(forTimeInterval: 0.4)
            }
        }
    }

    /// Poll until the session's input route actually includes the
    /// given port type (or the timeout passes). setPreferredInput
    /// only *asks* for a route change; a Bluetooth HFP switch settles
    /// asynchronously, and starting the recorder before the input
    /// exists makes record() return false.
    private func waitForInputRoute(
        _ session: AVAudioSession,
        portType: AVAudioSession.Port,
        timeout: TimeInterval
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if session.currentRoute.inputs.contains(
                where: { $0.portType == portType }) { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    func startRecording() throws {
        let session = AVAudioSession.sharedInstance()
        // Start from a clean slate: deactivate first, so a half-active
        // session state left by a previous turn (or another in-process
        // client) cannot poison the activation below. RingAppState
        // stops the in-process audio engines before this call for the
        // same reason (2026-12-23 record() start-failure regression).
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])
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
        var selectedBluetooth = false
        var builtInInput: AVAudioSessionPortDescription?
        if let inputs = session.availableInputs {
            builtInInput = inputs.first(where: { $0.portType == .builtInMic })
            if let bluetooth = inputs.first(where: { $0.portType == .bluetoothHFP }) {
                try? session.setPreferredInput(bluetooth)
                selectedBluetooth = true
            } else if let builtIn = builtInInput {
                try? session.setPreferredInput(builtIn)
            }
        }
        if selectedBluetooth {
            // The HFP route switch settles asynchronously; recording
            // before the input route exists makes record() return
            // false. This wait is the fix for the regression the
            // Bluetooth-first priority (2026-12-23) introduced:
            // on-device failures with Side Search killed and music
            // stopped showed exactly that record() refusal.
            waitForInputRoute(session, portType: .bluetoothHFP, timeout: 1.5)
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
        func makeRecorder() throws -> AVAudioRecorder {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.isMeteringEnabled = true
            rec.prepareToRecord()
            return rec
        }
        var rec = try makeRecorder()
        if !rec.record() {
            Thread.sleep(forTimeInterval: 0.3)
            rec.prepareToRecord()
            if !rec.record(), selectedBluetooth, let builtIn = builtInInput {
                // Drop the Bluetooth preference and fall back to the
                // built-in mic for this recording. A recording on the
                // phone mic beats no recording when the HFP route
                // never settles.
                try? session.setPreferredInput(builtIn)
                waitForInputRoute(session, portType: .builtInMic, timeout: 1.0)
                rec = try makeRecorder()
                _ = rec.record()
            }
        }
        if !rec.isRecording {
            // Diagnostic ladder (added 2026-12-23): on device, record()
            // kept returning false with Bluetooth off, Side Search
            // killed and music stopped — activation succeeds, the
            // recorder simply refuses, and nothing else in the app
            // uses the microphone. Climb down the session
            // configurations that could be blocking the recorder;
            // whichever rung starts identifies the blocker. If none
            // starts, the thrown error carries a session snapshot so
            // the next screenshot shows the exact state.
            //
            // Rung B: same category, plain .default mode (drops the
            // .voiceChat voice-processing unit).
            try? session.setCategory(
                .playAndRecord, mode: .default,
                options: [.allowBluetooth, .defaultToSpeaker])
            try? session.setActive(true, options: [])
            if let builtIn = builtInInput {
                try? session.setPreferredInput(builtIn)
            }
            rec = try makeRecorder()
            _ = rec.record()
        }
        if !rec.isRecording {
            // Rung C: record-only category.
            try? session.setCategory(.record, mode: .default)
            try? session.setActive(true, options: [])
            rec = try makeRecorder()
            _ = rec.record()
        }
        guard rec.isRecording else {
            throw AudioInputError.startFailedWithDetail(
                sessionDiagnostics(session))
        }
        recorder = rec
        currentURL = url
        startSilenceMonitor()
    }

    /// One-line snapshot of the audio session for the failure banner:
    /// which inputs the current route has, which inputs exist at all,
    /// and the record-permission state.
    private func sessionDiagnostics(_ session: AVAudioSession) -> String {
        let routeInputs = session.currentRoute.inputs
            .map { $0.portType.rawValue }.joined(separator: ",")
        let available = (session.availableInputs ?? [])
            .map { $0.portType.rawValue }.joined(separator: ",")
        let permission: String
        switch AVAudioApplication.shared.recordPermission {
        case .granted: permission = "granted"
        case .denied: permission = "denied"
        case .undetermined: permission = "undetermined"
        @unknown default: permission = "unknown"
        }
        return "route=[\(routeInputs)] available=[\(available)] "
            + "inputAvailable=\(session.isInputAvailable) "
            + "permission=\(permission) "
            + "category=\(session.category.rawValue) "
            + "mode=\(session.mode.rawValue)"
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

// CI re-run trigger (2026-12-23): previous run failed to acquire a hosted runner; no behavior change.
// CI re-run trigger #2 (2026-12-23): run 51289380458 also failed to acquire a hosted runner; retrying.
// CI re-run trigger #3 (2026-12-23): run 51293177907 was cancelled while queued without a runner; retrying.
