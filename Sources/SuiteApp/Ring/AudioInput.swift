import AVFoundation
import Foundation
import os
import UIKit

/// Abstraction over "where the utterance audio comes from".
///
/// v1 ships with exactly one implementation: the iPhone microphone, driven
/// by the on-screen PTT button as a stand-in for the ring. When the BLE
/// ring is built, a second implementation will deliver the ring's audio
/// (ADPCM over BLE, decoded to a file) behind this same protocol, and
/// the rest of the pipeline (transcription -> bridge -> reply playback)
/// will not need to change.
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
    /// Peak level (dBFS) at or above this also counts as audible.
    /// The average alone misjudged real speech as silence (user
    /// report, 2026-12-23, on both the auto and Haas-only routes, so
    /// the fault was here and not in any transcription path): each
    /// poll averages only ~0.1 s, the .voiceChat voice processing
    /// gates everything that is not clearly voice, and the Bluetooth
    /// HFP mic delivers a low-level signal to begin with — between
    /// phrases the average can sit under -45 dBFS for seconds while
    /// the user is still talking. Peaks are not fooled that way:
    /// speech peaks inside the same window reach -30 dBFS or higher
    /// even when its average is low, while a quiet room's noise peaks
    /// stay far below this line. True silence fails both tests, so
    /// the 2 s stop after the user actually stops is unchanged.
    static let silencePeakThresholdDB: Float = -32

    var onSilenceAutoStop: (() -> Void)?

    private var recorder: AVAudioRecorder?
    private var currentURL: URL?
    /// Round-3 engine recording state (see attemptEngineRecording):
    /// while `isEngineRecording` is true the live capture is the
    /// AVAudioEngine input tap, not the AVAudioRecorder.
    private var tapEngine: AVAudioEngine?
    private var tapFile: AVAudioFile?
    private var tapConverter: AVAudioConverter?
    private var isEngineRecording = false
    private let engineWriteQueue =
        DispatchQueue(label: "suiteapp.ring.engine-writer")
    /// Tap statistics, written on the render thread and read from
    /// the main thread (start-wait poll, silence monitor); lock-guarded.
    private let tapLock = NSLock()
    private var tapBufferCount = 0
    private var tapLevelDB: Float = -120
    private var tapPeakDB: Float = -120
    /// Peak of the most recent tap buffer only (tapPeakDB is the
    /// cumulative maximum, kept for the start trace). The silence
    /// monitor reads this: it needs "was there a speech peak just
    /// now", not "was there ever one".
    private var tapLastPeakDB: Float = -120
    private var silenceTimer: Timer?
    private var lastAudibleDate = Date()
    private var autoStopFired = false
    /// HFP capture-repair state (user report 2026-12-25: with
    /// earbuds connected, normal speech was not picked up at all.
    /// The phone sits in a pocket in that setup, so the earbuds
    /// mic itself has to work — switching to the built-in mic is
    /// not an acceptable remedy). Three layered defences, all in
    /// startRecording / the silence monitor below:
    /// 1. When the route settles on HFP, the session is cycled to
    ///    mode .default: the .voiceChat voice-processing unit is
    ///    built around the built-in mic array and can gate or
    ///    starve a Bluetooth HFP signal, while the built-in route
    ///    (proven on device) keeps .voiceChat.
    /// 2. The silence auto-stop gets a longer initial grace on
    ///    HFP (the A2DP -> HFP profile switch can take seconds to
    ///    actually flow audio after the route lists HFP).
    /// 3. If no meter peak above `deadInputPeakDB` has been seen
    ///    after `deadInputGrace`, the HFP route is re-established
    ///    once (full session cycle + re-prefer + fresh recorder)
    ///    in case it half-switched, and the clocks restart.
    private var routeIsHFP = false
    private var recordStartedAt = Date()
    private var maxPeakDB: Float = -120
    private var sawAudible = false
    private var didHFPRekick = false
    private static let deadInputGrace: TimeInterval = 1.5
    private static let deadInputPeakDB: Float = -55
    /// On HFP, no auto-stop before this much total dead air: the
    /// profile switch gets time to start flowing before the turn
    /// is declared empty.
    private static let hfpInitialSilenceGrace: TimeInterval = 4.0
    private let recordLog = Logger(subsystem: "suiteapp.ring",
                                   category: "recording")

    var isRecording: Bool {
        if isEngineRecording { return true }
        return recorder?.isRecording ?? false
    }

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

    /// The recorder settings used by the normal path: LPCM 16 kHz
    /// mono WAV, unchanged since the path last worked (2026-12-22).
    private var lpcmSettings: [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    }

    private func freshURL(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ring-\(UUID().uuidString).\(ext)")
    }

    /// Environment facts that can make record() refuse in EVERY
    /// session configuration: can a file actually be created where
    /// the recorder writes, and how much volume space is left. A
    /// full disk or an unwritable temp directory fails
    /// prepareToRecord before any audio exists, which matches the
    /// "healthy session, recorder always refuses" symptom exactly.
    private func environmentProbe() -> String {
        var parts: [String] = []
        let probeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ring-probe-\(UUID().uuidString).tmp")
        do {
            try Data([0]).write(to: probeURL)
            try? FileManager.default.removeItem(at: probeURL)
            parts.append("tmp=ok")
        } catch {
            parts.append("tmp=ERR\((error as NSError).code)")
        }
        if let values = try? FileManager.default.temporaryDirectory
            .resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            parts.append("free=\(capacity / 1_000_000)MB")
        } else {
            parts.append("free=?")
        }
        return "env:" + parts.joined(separator: " ")
    }

    /// One ladder rung (round-2 diagnostics, 2026-12-23): set the
    /// category/mode, activate, optionally prefer the built-in mic,
    /// then create a FRESH recorder (after the session is settled)
    /// and try to start it. Every step's result is appended to
    /// `trace` in compact form — cat/act/init errors with their
    /// NSError codes, prep/record as 0/1 — so the failure banner
    /// shows exactly which step refused, in which configuration.
    /// Returns the running recorder, or nil when this rung failed.
    private func attemptRung(
        label: String,
        session: AVAudioSession,
        category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions,
        url: URL,
        settings: (AVAudioSession) -> [String: Any],
        preferBuiltIn: AVAudioSessionPortDescription?,
        trace: inout [String]
    ) -> AVAudioRecorder? {
        var steps: [String] = []
        do {
            try session.setCategory(category, mode: mode, options: options)
            steps.append("cat=ok")
        } catch {
            steps.append("cat=ERR\((error as NSError).code)")
            trace.append("\(label):" + steps.joined(separator: " "))
            return nil
        }
        do {
            try session.setActive(true, options: [])
            steps.append("act=ok")
        } catch {
            steps.append("act=ERR\((error as NSError).code)")
            trace.append("\(label):" + steps.joined(separator: " "))
            return nil
        }
        if let preferBuiltIn {
            try? session.setPreferredInput(preferBuiltIn)
        }
        let rec: AVAudioRecorder
        do {
            rec = try AVAudioRecorder(url: url, settings: settings(session))
            steps.append("init=ok")
        } catch {
            steps.append("init=ERR\((error as NSError).code)")
            trace.append("\(label):" + steps.joined(separator: " "))
            return nil
        }
        rec.isMeteringEnabled = true
        steps.append("prep=\(rec.prepareToRecord() ? 1 : 0)")
        let started = rec.record()
        steps.append("rec=\(started ? 1 : 0)")
        trace.append("\(label):" + steps.joined(separator: " "))
        return started ? rec : nil
    }

    // MARK: - Engine input-tap recording (round 3)

    private func tapStatsSnapshot() -> (buffers: Int, levelDB: Float, peakDB: Float, lastPeakDB: Float) {
        tapLock.lock()
        defer { tapLock.unlock() }
        return (tapBufferCount, tapLevelDB, tapPeakDB, tapLastPeakDB)
    }

    private func resetTapStats() {
        tapLock.lock()
        tapBufferCount = 0
        tapLevelDB = -120
        tapPeakDB = -120
        tapLastPeakDB = -120
        tapLock.unlock()
    }

    /// Round-3 separation rung (2026-12-23): capture through
    /// AVAudioEngine's input tap instead of AVAudioRecorder.
    ///
    /// Why: the round-2 trace showed prepareToRecord() succeeding on
    /// every rung (A–G, every category/mode/settings combination)
    /// while record() alone returned false — and the same failure on
    /// the first attempt after a device reboot, in a process where
    /// no audio engine had ever started, while Voice Memos recorded
    /// fine. AVAudioRecorder is a thin wrapper over an input
    /// AudioQueue; the engine's I/O unit is a different path into the
    /// same hardware. If buffers arrive here, the input path itself
    /// is alive and only the recorder is blocked, so this rung is
    /// promoted to the primary recording path (the recorder ladder
    /// below stays as the fallback). If the engine also starves, the
    /// block sits below both APIs, inside this process's audio
    /// session, and the H trace (hardware format, start result,
    /// buffer count, peak level) says so in one screenshot.
    ///
    /// The output file matches the recorder's exactly (16 kHz mono
    /// LPCM WAV), so transcription downstream cannot tell the two
    /// paths apart. Level metering for the silence auto-stop is
    /// computed from the converted buffers in the tap.
    /// Returns the file URL on success, nil on failure; either way
    /// the step results land in `trace` as the "H:" entry.
    private func attemptEngineRecording(trace: inout [String]) -> URL? {
        let url = freshURL("wav")
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hwFormat = input.outputFormat(forBus: 0)
        var steps: [String] =
            ["fmt=\(Int(hwFormat.sampleRate))/\(hwFormat.channelCount)"]
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            steps.append("fmtInvalid")
            trace.append("H:" + steps.joined(separator: " "))
            return nil
        }
        let file: AVAudioFile
        let converter: AVAudioConverter
        do {
            file = try AVAudioFile(forWriting: url, settings: lpcmSettings)
            guard let conv = AVAudioConverter(
                from: hwFormat, to: file.processingFormat) else {
                steps.append("conv=nil")
                trace.append("H:" + steps.joined(separator: " "))
                return nil
            }
            converter = conv
        } catch {
            steps.append("file=ERR\((error as NSError).code)")
            trace.append("H:" + steps.joined(separator: " "))
            return nil
        }
        resetTapStats()
        let writeQueue = engineWriteQueue
        input.installTap(onBus: 0, bufferSize: 4096, format: hwFormat) {
            [weak self] buffer, _ in
            guard let self else { return }
            // Level for the silence auto-stop, taken from the RAW
            // input buffer (the input node's native float format),
            // and buffers counted here. The converted buffer below
            // is not guaranteed to expose float channel data (its
            // processing format follows the file settings); a level
            // read only from there can stay at -120 dB forever, and
            // the silence monitor then kills a healthy recording
            // after 2 s — the "starts, then cuts at once, nothing
            // transcribed" symptom seen on device 2026-12-23.
            var rawLevelSeen = false
            if let channel = buffer.floatChannelData?[0],
               buffer.frameLength > 0 {
                let count = Int(buffer.frameLength)
                var sumSquares: Float = 0
                var peak: Float = 0
                for i in 0..<count {
                    let v = channel[i]
                    sumSquares += v * v
                    let a = abs(v)
                    if a > peak { peak = a }
                }
                let rms = sqrt(sumSquares / Float(max(count, 1)))
                self.tapLock.lock()
                self.tapLevelDB = Float(
                    20 * log10(Double(max(rms, 1e-7))))
                let peakDB = Float(
                    20 * log10(Double(max(peak, 1e-7))))
                if peakDB > self.tapPeakDB { self.tapPeakDB = peakDB }
                self.tapLastPeakDB = peakDB
                self.tapBufferCount += 1
                self.tapLock.unlock()
                rawLevelSeen = true
            }
            let ratio = file.processingFormat.sampleRate / hwFormat.sampleRate
            let capacity = AVAudioFrameCount(
                ceil(Double(buffer.frameLength) * ratio)) + 1024
            guard let out = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: capacity)
            else { return }
            var consumed = false
            let status = converter.convert(to: out, error: nil) {
                _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, out.frameLength > 0 else { return }
            // Level fallback from the converted buffer, only when
            // the raw input buffer above exposed no float data.
            if !rawLevelSeen, let channel = out.floatChannelData?[0] {
                let count = Int(out.frameLength)
                var sumSquares: Float = 0
                var peak: Float = 0
                for i in 0..<count {
                    let v = channel[i]
                    sumSquares += v * v
                    let a = abs(v)
                    if a > peak { peak = a }
                }
                let rms = sqrt(sumSquares / Float(max(count, 1)))
                let levelDB = Float(
                    20 * log10(Double(max(rms, 1e-7))))
                let peakDB = Float(
                    20 * log10(Double(max(peak, 1e-7))))
                self.tapLock.lock()
                self.tapLevelDB = levelDB
                if peakDB > self.tapPeakDB { self.tapPeakDB = peakDB }
                self.tapLastPeakDB = peakDB
                self.tapBufferCount += 1
                self.tapLock.unlock()
            } else {
                self.tapLock.lock()
                self.tapBufferCount += 1
                self.tapLock.unlock()
            }
            writeQueue.async { try? file.write(from: out) }
        }
        engine.prepare()
        do {
            try engine.start()
            steps.append("eng=ok")
        } catch {
            steps.append("eng=ERR\((error as NSError).code)")
            input.removeTap(onBus: 0)
            trace.append("H:" + steps.joined(separator: " "))
            return nil
        }
        // A started engine that never delivers a buffer is the same
        // refusal as record() false, one layer down; give the input
        // unit a brief window to produce its first buffer before
        // declaring this rung failed.
        let deadline = Date().addingTimeInterval(0.9)
        while Date() < deadline {
            if tapStatsSnapshot().buffers > 0 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let stats = tapStatsSnapshot()
        steps.append("buf=\(stats.buffers)")
        steps.append("peak=\(Int(stats.peakDB))")
        trace.append("H:" + steps.joined(separator: " "))
        guard stats.buffers > 0 else {
            input.removeTap(onBus: 0)
            engine.stop()
            return nil
        }
        tapEngine = engine
        tapFile = file
        tapConverter = converter
        isEngineRecording = true
        return url
    }

    /// Tear down the engine capture: stop the unit first (no new tap
    /// callbacks), then close the file on the write queue so queued
    /// writes land before AVAudioFile finalizes the WAV header.
    private func stopEngineRecording() {
        guard isEngineRecording else { return }
        isEngineRecording = false
        tapEngine?.inputNode.removeTap(onBus: 0)
        tapEngine?.stop()
        tapEngine = nil
        tapConverter = nil
        engineWriteQueue.sync { tapFile = nil }
    }

    func startRecording() throws {
        let session = AVAudioSession.sharedInstance()
        // Start-failure regression of 2026-12-23, root-caused by
        // bisection: the 2026-12-22 build (ea85f39d) records fine on
        // the same device and container, so the breakage sits in
        // today's changes, not in the device. Three findings shape
        // this implementation:
        //
        // 1. The Bluetooth-first input preference (ad2044f3) called
        //    setPreferredInput(HFP) and then record() immediately.
        //    An HFP route switch settles asynchronously; while it
        //    has not settled, the recorder's input unit cannot start
        //    and record() returns false. Below, the route is given
        //    time to settle and the built-in mic is selected BEFORE
        //    recording when it never settles.
        // 2. The remaining failures cluster on starts while the app
        //    is not open (background App Intent from the Lock Screen
        //    / Action Button, per the user's own report): setActive
        //    succeeds, yet the input unit of a background-state
        //    process can need a beat to spin up, so one immediate
        //    record() is not enough. tryRecorder retries briefly on
        //    the SAME settled session.
        // 3. The round-2 ladder (rungs B-G) reconfigured the session
        //    half a dozen times per attempt and never once produced
        //    a start on device; that churn is gone. The sequence is
        //    again the 2026-12-22-proven one — activate, prefer,
        //    record — plus the two fixes above. The engine input-tap
        //    path (round 3) stays as the fallback, not the primary:
        //    the recorder is the path the bisection proved.
        //
        // The per-step trace still rides in the thrown error, so a
        // failure banner keeps the whole picture in one screenshot.
        var trace: [String] = [environmentProbe()]
        // Clean slate: a half-active session left by a previous turn
        // (or another in-process client) must not poison activation.
        // RingAppState stops the in-process audio engines before
        // this call for the same reason.
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])

        var builtInInput: AVAudioSessionPortDescription?
        var bluetoothInput: AVAudioSessionPortDescription?
        if let inputs = session.availableInputs {
            builtInInput = inputs.first(where: { $0.portType == .builtInMic })
            bluetoothInput = inputs.first(
                where: { $0.portType == .bluetoothHFP })
        }

        try activateSession(session)
        trace.append("A:act=ok")

        // Input selection (user decision 2026-12-23: an earphone mic
        // wins when connected). setPreferredInput only *asks* for a
        // route; verify where the route actually landed before
        // recording, and fall back to the built-in mic first when
        // the HFP route never settles.
        var onBluetooth = false
        if let bluetooth = bluetoothInput {
            try? session.setPreferredInput(bluetooth)
            waitForInputRoute(session, portType: .bluetoothHFP, timeout: 1.5)
            onBluetooth = session.currentRoute.inputs.contains(
                where: { $0.portType == .bluetoothHFP })
            if !onBluetooth, let builtIn = builtInInput {
                try? session.setPreferredInput(builtIn)
                waitForInputRoute(session, portType: .builtInMic, timeout: 1.0)
            }
        } else if let builtIn = builtInInput {
            try? session.setPreferredInput(builtIn)
        }
        trace.append(onBluetooth ? "A:route=hfp" : "A:route=builtin")
        routeIsHFP = onBluetooth
        recordStartedAt = Date()
        maxPeakDB = -120
        sawAudible = false
        didHFPRekick = false

        // Defence 1 (see the state declarations): on the HFP route,
        // drop .voiceChat for .default before recording. Cycle the
        // session so the mode change lands cleanly, then re-assert
        // the HFP preference — a category change can drop it.
        if onBluetooth, let bluetooth = bluetoothInput {
            do {
                try session.setActive(
                    false, options: [.notifyOthersOnDeactivation])
                try session.setCategory(
                    .playAndRecord, mode: .default,
                    options: [.allowBluetooth, .defaultToSpeaker])
                try session.setActive(true, options: [])
                try? session.setPreferredInput(bluetooth)
                waitForInputRoute(
                    session, portType: .bluetoothHFP, timeout: 1.0)
                trace.append("A:mode=default")
            } catch {
                trace.append("A:mode=ERR\((error as NSError).code)")
            }
        }

        if let started = tryRecorder(trace: &trace, label: "A") {
            recordLog.notice(
                "record started: \(trace.joined(separator: " | "), privacy: .public)")
            recorder = started.rec
            currentURL = started.url
            startSilenceMonitor()
            return
        }

        // The HFP route settled, yet the recorder would not start on
        // it: one clean retry on the built-in mic beats no recording.
        if onBluetooth, let builtIn = builtInInput {
            try? session.setPreferredInput(builtIn)
            waitForInputRoute(session, portType: .builtInMic, timeout: 1.0)
            if let started = tryRecorder(trace: &trace, label: "Abt") {
                recordLog.notice(
                    "record started: \(trace.joined(separator: " | "), privacy: .public)")
                recorder = started.rec
                currentURL = started.url
                routeIsHFP = false
                startSilenceMonitor()
                return
            }
        }

        // Engine input-tap fallback (round 3): a different path into
        // the same hardware, kept for the case the recorder is
        // blocked below the session layer.
        if let engineURL = attemptEngineRecording(trace: &trace) {
            recordLog.notice(
                "record started (engine): \(trace.joined(separator: " | "), privacy: .public)")
            currentURL = engineURL
            startSilenceMonitor()
            return
        }

        let detail = trace.joined(separator: " | ")
            + " || " + sessionDiagnostics(session)
        recordLog.error("record start failed: \(detail, privacy: .public)")
        throw AudioInputError.startFailedWithDetail(detail)
    }

    /// Create a fresh recorder with the proven settings (LPCM
    /// 16 kHz mono, unchanged since the path last worked on
    /// 2026-12-22) and try to start it on the already-settled
    /// session, retrying briefly: in a background-state process the
    /// input unit can lag the successful setActive by a few hundred
    /// milliseconds, and a retry on the same session turns that lag
    /// into a slightly late start instead of a failure. Appends one
    /// trace entry; returns the running recorder and its file URL.
    private func tryRecorder(
        trace: inout [String], label: String
    ) -> (rec: AVAudioRecorder, url: URL)? {
        let url = freshURL("wav")
        let rec: AVAudioRecorder
        do {
            rec = try AVAudioRecorder(url: url, settings: lpcmSettings)
        } catch {
            trace.append("\(label):init=ERR\((error as NSError).code)")
            return nil
        }
        rec.isMeteringEnabled = true
        var steps = "init=ok prep=\(rec.prepareToRecord() ? 1 : 0)"
        var started = rec.record()
        var tries = 1
        while !started && tries < 4 {
            Thread.sleep(forTimeInterval: 0.3)
            _ = rec.prepareToRecord()
            started = rec.record()
            tries += 1
        }
        steps += " rec=\(started ? 1 : 0) tries=\(tries)"
        trace.append("\(label):" + steps)
        return started ? (rec, url) : nil
    }

    /// One-line snapshot of the audio session for the failure banner:
    /// which inputs the current route has, which inputs exist at all,
    /// and the record-permission state. Round 2 adds the session
    /// sample rate, input channel count, and whether other audio is
    /// playing (another app holding the session shows up there even
    /// when the route looks clean).
    private func sessionDiagnostics(_ session: AVAudioSession) -> String {
        let routeInputs = session.currentRoute.inputs
            .map { $0.portType.rawValue }.joined(separator: ",")
        let routeOutputs = session.currentRoute.outputs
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
        let appState: String
        switch UIApplication.shared.applicationState {
        case .active: appState = "active"
        case .inactive: appState = "inactive"
        case .background: appState = "background"
        @unknown default: appState = "unknown"
        }
        return "route=[\(routeInputs)] out=[\(routeOutputs)] "
            + "available=[\(available)] "
            + "inputAvailable=\(session.isInputAvailable) "
            + "permission=\(permission) "
            + "category=\(session.category.rawValue) "
            + "mode=\(session.mode.rawValue) "
            + "sr=\(Int(session.sampleRate)) "
            + "inCh=\(session.inputNumberOfChannels) "
            + "pref=\(session.preferredInput?.portType.rawValue ?? "none") "
            + "other=\(session.isOtherAudioPlaying ? 1 : 0) "
            + "silHint=\(session.secondaryAudioShouldBeSilencedHint ? 1 : 0) "
            + "app=\(appState)"
    }

    @discardableResult
    func stopRecording() -> URL? {
        stopSilenceMonitor()
        stopEngineRecording()
        recorder?.stop()
        recorder = nil
        // One line per turn so a "not heard at all" report can be
        // checked against the route and the loudest peak actually
        // captured, instead of guessed at afterwards. (Locals, not
        // properties: Logger interpolation is a closure context and
        // Swift 6 demands explicit self there.)
        let routeName = routeIsHFP ? "hfp" : "builtin"
        let peakInt = Int(maxPeakDB)
        let rekicked = didHFPRekick ? 1 : 0
        recordLog.notice(
            "record stopped: route=\(routeName, privacy: .public) maxPeak=\(peakInt, privacy: .public) rk=\(rekicked, privacy: .public)")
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
        if isEngineRecording {
            // Engine path: the tap keeps the latest buffer level;
            // it plays the role of the recorder's meter. Same
            // average-or-peak rule as the recorder path (see
            // silencePeakThresholdDB): the buffer RMS alone reads
            // real speech as silence under voice processing.
            let stats = tapStatsSnapshot()
            if stats.levelDB >= Self.silenceThresholdDB
                || stats.lastPeakDB >= Self.silencePeakThresholdDB {
                sawAudible = true
                lastAudibleDate = Date()
                return
            }
            fireAutoStopIfSilenceElapsed()
            return
        }
        guard let rec = recorder, rec.isRecording else { return }
        rec.updateMeters()
        let peak = rec.peakPower(forChannel: 0)
        if peak > maxPeakDB { maxPeakDB = peak }
        // If this call restarted capture on a re-established HFP
        // route, the old recorder's meters are meaningless here.
        if maybeRekickDeadHFP(recorder: rec) { return }
        // Average OR peak: updateMeters() covers only the ~0.1 s
        // since the previous poll, and under .voiceChat the average
        // of genuine speech can stay below the silence line for a
        // full 2 s (phrase gaps, quiet voice, low-level HFP mic),
        // which cut users off mid-sentence. A speech peak in the
        // same window is unambiguous evidence of talking.
        if rec.averagePower(forChannel: 0) >= Self.silenceThresholdDB
            || peak >= Self.silencePeakThresholdDB {
            sawAudible = true
            lastAudibleDate = Date()
            return
        }
        fireAutoStopIfSilenceElapsed()
    }

    /// One-time re-establishment of a dead HFP input (defence 3 in
    /// the state declarations above): full session cycle, re-prefer
    /// HFP, fresh recorder, clocks restarted. Returns true when it
    /// restarted capture, so the caller skips this poll's meter
    /// test. Runs on the silence monitor's timer (main run loop);
    /// the brief route-settle waits mirror what startRecording
    /// already does on the main actor.
    @discardableResult
    private func maybeRekickDeadHFP(
        recorder rec: AVAudioRecorder
    ) -> Bool {
        guard routeIsHFP, !didHFPRekick,
              Date().timeIntervalSince(recordStartedAt)
                  >= Self.deadInputGrace,
              maxPeakDB < Self.deadInputPeakDB
        else { return false }
        didHFPRekick = true
        rec.stop()
        if recorder === rec { recorder = nil }
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(
            false, options: [.notifyOthersOnDeactivation])
        try? session.setCategory(
            .playAndRecord, mode: .default,
            options: [.allowBluetooth, .defaultToSpeaker])
        try? session.setActive(true, options: [])
        if let bluetooth = (session.availableInputs ?? []).first(
            where: { $0.portType == .bluetoothHFP }) {
            try? session.setPreferredInput(bluetooth)
            waitForInputRoute(
                session, portType: .bluetoothHFP, timeout: 1.0)
        }
        var trace: [String] = []
        if let started = tryRecorder(trace: &trace, label: "RK") {
            recorder = started.rec
            currentURL = started.url
            recordStartedAt = Date()
            maxPeakDB = -120
            sawAudible = false
            lastAudibleDate = Date()
            recordLog.notice(
                "dead HFP input: re-established route (\(trace.joined(separator: " | "), privacy: .public))")
        } else {
            recordLog.error(
                "dead HFP input: re-establish failed (\(trace.joined(separator: " | "), privacy: .public))")
            // Nothing is capturing now; end the turn with whatever
            // was recorded rather than hanging on a dead recorder.
            onSilenceAutoStop?()
        }
        return true
    }

    private func fireAutoStopIfSilenceElapsed() {
        // Defence 2 (see the state declarations): on HFP with no
        // audible signal yet, give the profile switch the longer
        // initial grace before declaring the turn empty. Once
        // anything audible has been seen, the normal 2 s rule is
        // untouched, and the built-in route is unchanged.
        if routeIsHFP, !sawAudible,
           Date().timeIntervalSince(recordStartedAt)
               < Self.hfpInitialSilenceGrace {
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
// CI re-run trigger #4 (2026-12-23): run 51309338484 (round-2 diagnostics) was cancelled while queued without a runner; retrying.
