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
    private var silenceTimer: Timer?
    private var lastAudibleDate = Date()
    private var autoStopFired = false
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

    private func tapStatsSnapshot() -> (buffers: Int, levelDB: Float, peakDB: Float) {
        tapLock.lock()
        defer { tapLock.unlock() }
        return (tapBufferCount, tapLevelDB, tapPeakDB)
    }

    private func resetTapStats() {
        tapLock.lock()
        tapBufferCount = 0
        tapLevelDB = -120
        tapPeakDB = -120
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
            // Level from the converted (always float32) buffer.
            if let channel = out.floatChannelData?[0] {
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
        // Round-2 diagnostics (2026-12-23): the round-1 fix (stop all
        // in-process engines + deactivate/reactivate) did NOT cure the
        // failure — record() still returns false even on the ladder's
        // last rung (.record/.default) while the snapshot shows a
        // healthy route, available input and granted permission. So
        // this version records every step of every rung (see
        // attemptRung) plus an environment probe, and adds rungs for
        // the hypotheses round 1 could not separate: recorder
        // settings (AAC 44.1 kHz, hardware-rate LPCM) and recorder
        // creation timing (created before session activation). The
        // full trace rides in the thrown error's detail, so one
        // screenshot of the failure banner carries the whole picture.
        // Round 3 (same day): the round-2 trace came back with
        // prep=1 / rec=0 on EVERY rung and a healthy environment, so
        // the engine input-tap path (attemptEngineRecording) now runs
        // first and the ladder below is the fallback; see the H rung.
        var trace: [String] = [environmentProbe()]
        // Start from a clean slate: deactivate first, so a half-active
        // session state left by a previous turn (or another in-process
        // client) cannot poison the activation below. RingAppState
        // stops the in-process audio engines before this call for the
        // same reason (2026-12-23 record() start-failure regression).
        try? session.setActive(false, options: [.notifyOthersOnDeactivation])

        // Input priority (user decision 2026-12-23): an earphone mic
        // (Bluetooth HFP) wins when connected — the earphones sit close
        // to the mouth, which beats the phone's far-field pickup. While
        // an HFP input is in use the route is the call profile, so
        // reply playback quality can drop; that is accepted, and the
        // reply player re-selects the .playback category afterwards,
        // which returns output to the normal route. Without a Bluetooth
        // input, fall back to the built-in mic array; the bare default
        // route can pick a far-field input in noise.
        var builtInInput: AVAudioSessionPortDescription?
        var bluetoothInput: AVAudioSessionPortDescription?
        if let inputs = session.availableInputs {
            builtInInput = inputs.first(where: { $0.portType == .builtInMic })
            bluetoothInput = inputs.first(
                where: { $0.portType == .bluetoothHFP })
        }

        // Rung A: the normal path — .playAndRecord/.voiceChat via
        // activateSession (with its '!int' retry/reset semantics),
        // Bluetooth-first input preference, HFP route wait, and the
        // built-in fallback when the HFP route never settles.
        try activateSession(session)
        trace.append("A:act=ok")
        var selectedBluetooth = false
        if let bluetooth = bluetoothInput {
            try? session.setPreferredInput(bluetooth)
            selectedBluetooth = true
        } else if let builtIn = builtInInput {
            try? session.setPreferredInput(builtIn)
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
        // Rung H (round 3, 2026-12-23): the AVAudioEngine input-tap
        // path, tried FIRST. The round-2 trace proved the recorder
        // refuses (record() false) in every configuration while its
        // prepare step succeeds, so the engine path is the primary
        // recording route now; the recorder ladder below remains as
        // the fallback (and, when both fail, its trace plus the H
        // trace together pin the block below both APIs).
        if let engineURL = attemptEngineRecording(trace: &trace) {
            recordLog.notice(
                "record started (engine): \(trace.joined(separator: " | "), privacy: .public)")
            currentURL = engineURL
            startSilenceMonitor()
            return
        }
        var started: (rec: AVAudioRecorder, url: URL)?
        do {
            let urlA = freshURL("wav")
            let recA = try AVAudioRecorder(url: urlA, settings: lpcmSettings)
            recA.isMeteringEnabled = true
            var steps = "init=ok prep=\(recA.prepareToRecord() ? 1 : 0)"
            var ok = recA.record()
            steps += " rec=\(ok ? 1 : 0)"
            if !ok {
                Thread.sleep(forTimeInterval: 0.3)
                _ = recA.prepareToRecord()
                ok = recA.record()
                steps += " rec2=\(ok ? 1 : 0)"
            }
            trace.append("A:" + steps)
            if ok {
                started = (recA, urlA)
            } else if selectedBluetooth, let builtIn = builtInInput {
                // Drop the Bluetooth preference and fall back to the
                // built-in mic for this recording. A recording on the
                // phone mic beats no recording when the HFP route
                // never settles.
                try? session.setPreferredInput(builtIn)
                waitForInputRoute(session, portType: .builtInMic, timeout: 1.0)
                let urlB = freshURL("wav")
                if let recB = try? AVAudioRecorder(
                    url: urlB, settings: lpcmSettings) {
                    recB.isMeteringEnabled = true
                    let prepB = recB.prepareToRecord()
                    let okB = recB.record()
                    trace.append(
                        "Abt:init=ok prep=\(prepB ? 1 : 0) rec=\(okB ? 1 : 0)")
                    if okB { started = (recB, urlB) }
                } else {
                    trace.append("Abt:init=ERR")
                }
            }
        } catch {
            trace.append("A:init=ERR\((error as NSError).code)")
        }

        // Rung B: same category as A, plain .default mode (drops the
        // .voiceChat voice-processing unit). Fresh recorder, created
        // after the session configuration settles.
        if started == nil {
            let url = freshURL("wav")
            if let rec = attemptRung(
                label: "B", session: session,
                category: .playAndRecord, mode: .default,
                options: [.allowBluetooth, .defaultToSpeaker],
                url: url, settings: { _ in self.lpcmSettings },
                preferBuiltIn: builtInInput, trace: &trace) {
                started = (rec, url)
            }
        }
        // Rung C: record-only category.
        if started == nil {
            let url = freshURL("wav")
            if let rec = attemptRung(
                label: "C", session: session,
                category: .record, mode: .default, options: [],
                url: url, settings: { _ in self.lpcmSettings },
                preferBuiltIn: builtInInput, trace: &trace) {
                started = (rec, url)
            }
        }
        // Rung D: the most vanilla recorder configuration there is —
        // AAC 44.1 kHz mono .m4a, the Voice Memos recipe. Separates
        // "recorder settings" from "session state": if only this
        // rung starts, the LPCM settings are the blocker.
        if started == nil {
            let url = freshURL("m4a")
            let aacSettings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            if let rec = attemptRung(
                label: "D", session: session,
                category: .playAndRecord, mode: .default,
                options: [.allowBluetooth, .defaultToSpeaker],
                url: url, settings: { _ in aacSettings },
                preferBuiltIn: builtInInput, trace: &trace) {
                started = (rec, url)
            }
        }
        // Rung E: LPCM at the session's own sample rate (typically
        // 48 kHz). Separates a hardware-rate / sample-rate-conversion
        // refusal from everything else: the settings are computed
        // after this rung's activation, from the live session.
        if started == nil {
            let url = freshURL("wav")
            if let rec = attemptRung(
                label: "E", session: session,
                category: .playAndRecord, mode: .default,
                options: [.allowBluetooth, .defaultToSpeaker],
                url: url,
                settings: { s in
                    var hw = self.lpcmSettings
                    hw[AVSampleRateKey] = s.sampleRate
                    return hw
                },
                preferBuiltIn: builtInInput, trace: &trace) {
                started = (rec, url)
            }
        }
        // Rung F: creation-timing swap — the recorder is created and
        // prepared BEFORE the session is configured/activated, and
        // record() is only called afterwards. Every other rung
        // creates the recorder after the session settles; if only
        // this rung starts, creation timing is the blocker.
        if started == nil {
            var steps: [String] = []
            let url = freshURL("wav")
            do {
                let recF = try AVAudioRecorder(url: url, settings: lpcmSettings)
                recF.isMeteringEnabled = true
                steps.append("init=ok")
                steps.append("prep=\(recF.prepareToRecord() ? 1 : 0)")
                do {
                    try session.setCategory(
                        .playAndRecord, mode: .default,
                        options: [.allowBluetooth, .defaultToSpeaker])
                    steps.append("cat=ok")
                    try session.setActive(true, options: [])
                    steps.append("act=ok")
                } catch {
                    steps.append("sess=ERR\((error as NSError).code)")
                }
                if let builtIn = builtInInput {
                    try? session.setPreferredInput(builtIn)
                }
                let ok = recF.record()
                steps.append("rec=\(ok ? 1 : 0)")
                trace.append("F:" + steps.joined(separator: " "))
                if ok { started = (recF, url) }
            } catch {
                steps.append("init=ERR\((error as NSError).code)")
                trace.append("F:" + steps.joined(separator: " "))
            }
        }

        // Rung G: input preference explicitly cleared. Every rung
        // above either sets a preferred input (A/B/C/D/E) or inherits
        // A's choice (F); if a stale preferred input is what poisons
        // the recorder, only a rung that clears it can start.
        if started == nil {
            try? session.setPreferredInput(nil)
            let url = freshURL("wav")
            if let rec = attemptRung(
                label: "G", session: session,
                category: .playAndRecord, mode: .default,
                options: [.allowBluetooth, .defaultToSpeaker],
                url: url, settings: { _ in self.lpcmSettings },
                preferBuiltIn: nil, trace: &trace) {
                started = (rec, url)
            }
        }

        guard let started else {
            let detail = trace.joined(separator: " | ")
                + " || " + sessionDiagnostics(session)
            recordLog.error("record start failed: \(detail, privacy: .public)")
            throw AudioInputError.startFailedWithDetail(detail)
        }
        recordLog.notice(
            "record started: \(trace.joined(separator: " | "), privacy: .public)")
        recorder = started.rec
        currentURL = started.url
        startSilenceMonitor()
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
            // it plays the role of the recorder's meter.
            if tapStatsSnapshot().levelDB >= Self.silenceThresholdDB {
                lastAudibleDate = Date()
                return
            }
            fireAutoStopIfSilenceElapsed()
            return
        }
        guard let rec = recorder, rec.isRecording else { return }
        rec.updateMeters()
        if rec.averagePower(forChannel: 0) >= Self.silenceThresholdDB {
            lastAudibleDate = Date()
            return
        }
        fireAutoStopIfSilenceElapsed()
    }

    private func fireAutoStopIfSilenceElapsed() {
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
