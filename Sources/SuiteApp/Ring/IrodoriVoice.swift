import Foundation
import IrodoriTTSV5
import os
import UIKit

/// On-device JARVIS voice via Irodori TTS v5 (Core ML, INT8).
///
/// The reply text is synthesized on the phone with the bundled Jarvis
/// reference voice, so playback no longer waits on the K70 tts-effect
/// proxy. This is the preferred route; RingAppState falls back to the bridge
/// PCM and then to iOS standard TTS when the model is not downloaded,
/// synthesis fails, or the user turns the route off in Settings.
///
/// The model (~1.46 GiB INT8) is downloaded in-app from Settings and kept
/// in Application Support, excluded from backup. The SDK is the vendored
/// local copy under Packages/IrodoriTTS (upstream v0.3.1 plus a one-line
/// Swift 6.2 compatibility patch; see its Package.swift).
@MainActor
final class IrodoriVoice: ObservableObject {
    static let enabledDefaultsKey = "irodoriEnabled"
    static let chorusDefaultsKey = "irodoriChorusEnabled"
    static let speedDefaultsKey = "irodoriPlaybackSpeed"
    static let samplerDefaultsKey = "irodoriSampler"
    /// Default playback speed (user decision 2026-12-13: the cloned
    /// voice speaks slightly slowly, so play it back at 1.2x).
    static let defaultSpeed = 1.2

    /// Speaking style that matched the Jarvis delivery in the trial app.
    static let style = "落ち着いた、丁寧で執事のような話し方。少し低めの声で、ゆっくり明瞭に。"
    static let seed: UInt32 = 11

    /// Yachiyo voice condition finalized on 2026-12-20 (s2-bright-clear):
    /// bundled NR-H reference, PDD4 sampler, seed 4, these instructions.
    static let yachiyoStyle = "テンション高く、弾むように明るく、元気いっぱいに抑揚大きく、明るく澄んだ声で話す"
    static let yachiyoSeed: UInt32 = 4

    /// Punctuation-free text long enough for the duration predictor to
    /// pick the wide-frame DiT shape (frames > 128, i.e. over ~5 s of
    /// speech). Used only to warm the PDD per-step models during
    /// preload; never spoken.
    static let warmupLongText = "今日はとても良い天気なので外に出かけて気持ちよく散歩をしながらいろいろな話をゆっくり楽しみたいと思います"

    /// Currently selected voice persona (Settings, two choices only).
    @Published private(set) var persona: VoicePersona = VoicePersona.current

    @Published private(set) var installed = false
    @Published private(set) var downloading = false
    @Published private(set) var downloadFraction: Double?
    @Published private(set) var downloadBytesText: String?
    @Published private(set) var partialBytes: UInt64 = 0
    @Published private(set) var installedBytes: UInt64?
    @Published private(set) var freeBytes: UInt64?
    @Published private(set) var message: String?
    /// Human-readable breakdown of the most recent synthesis, shown in
    /// Settings. The same numbers go to the unified log as
    /// irodori_synth, but the user has no Mac to read that log with —
    /// this is the on-device copy for latency reports (2026-12-24).
    @Published private(set) var lastSynthesisReport: String?
    @Published private(set) var warmed = false
    @Published private(set) var pddInstalled: [IrodoriV5Sampler: Bool] = [:]
    @Published private(set) var pddDownloading: IrodoriV5Sampler?
    @Published private(set) var pddFraction: Double?

    /// Stage-0 latency measurements (2026-12-23): per-sentence
    /// synthesis metrics are logged here (and in RingAppState under
    /// the same category) so a later pass can aggregate them from the
    /// unified log. Logging only; it never alters the playback flow.
    private static let latencyLog = Logger(
        subsystem: "suiteapp.ring", category: "latency")

    private let store: IrodoriV5ModelStore
    private var engine: IrodoriV5Engine?
    private var downloadTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?

    var enabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
    }

    var chorusEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.chorusDefaultsKey) as? Bool ?? true
    }

    /// Pitch-preserving playback speed for synthesized sentences.
    /// The stored speed compensates for the Jarvis voice speaking
    /// slowly; the Yachiyo voice was finalized at natural speed, so it
    /// always plays at 1.0x.
    var playbackSpeed: Float {
        if persona == .yachiyo { return 1.0 }
        let stored = UserDefaults.standard.object(
            forKey: Self.speedDefaultsKey) as? Double
        return Float(min(1.6, max(0.8, stored ?? Self.defaultSpeed)))
    }

    /// Chorus is part of the Jarvis sound (the tts-effect chorus); the
    /// Yachiyo voice was finalized without it, so it never applies.
    var chorusEffective: Bool {
        persona == .jarvis && chorusEnabled
    }

    /// DiT sampler bound to the persona: Jarvis uses the shipped
    /// MeanFlow model, Yachiyo uses the PDD4 distilled pack (falling
    /// back to MeanFlow inside makeEngine until the pack is installed).
    /// The old three-way sampler defaults key is no longer read; any
    /// stored value is simply ignored, so existing installs migrate
    /// without breakage.
    var sampler: IrodoriV5Sampler {
        persona == .yachiyo ? .pdd4 : .meanFlow
    }

    /// True when the on-device route can be attempted right now.
    var available: Bool { enabled && installed }

    init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        store = IrodoriV5ModelStore(
            directory: support.appendingPathComponent("Irodori/Downloads"))
        refresh()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.engine?.unload()
                self.warmed = false
            }
        }
    }

    func refresh() {
        pddInstalled = [.pdd2: PddPack.isInstalled(.pdd2),
                        .pdd4: PddPack.isInstalled(.pdd4)]
        let copy = store.installed(.int8)
        installed = copy != nil
        partialBytes = store.partialBytes(for: .int8)
        installedBytes = copy.map { IrodoriV5ModelBundle.installedBytes(at: $0.directory) }
        let key: Set<URLResourceKey> = [.volumeAvailableCapacityKey]
        // store.directory does not exist before the first download, so
        // fall back to Documents for the free-space reading.
        let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let available = (try? store.directory.resourceValues(forKeys: key)
            .volumeAvailableCapacity)
            ?? (try? documents.resourceValues(forKeys: key)
                .volumeAvailableCapacity)
        freeBytes = available.map { UInt64(max(0, $0)) }
        if let copy {
            var folder = copy.directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
        }
    }

    // MARK: - Model download / removal (Settings)

    func downloadModel() {
        guard !downloading, !installed else { return }
        downloading = true
        downloadFraction = nil
        downloadBytesText = nil
        message = nil
        downloadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.downloading = false
                self.downloadFraction = nil
                self.downloadBytesText = nil
                self.downloadTask = nil
                self.refresh()
            }
            do {
                _ = try await self.store.install(.int8) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.downloading else { return }
                        self.downloadFraction = progress.fraction
                        self.downloadBytesText =
                            "\(Self.formatBytes(progress.receivedBytes)) / "
                            + Self.formatBytes(progress.totalBytes)
                    }
                }
                self.message = "モデルを取得しました。端末内ジャービス声が使えます。"
                self.refresh()
                self.preload()
            } catch is CancellationError {
                self.message = "ダウンロードを中止しました。完了済みのファイルは再開時に再利用できます。"
            } catch let error as URLError where error.code == .cancelled {
                self.message = "ダウンロードを中止しました。"
            } catch {
                self.message = error.localizedDescription
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    func discardPartial() {
        guard partialBytes > 0, !downloading else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.store.discardPartial(.int8)
                self.message = "ダウンロード途中のファイルを削除しました。"
            } catch {
                self.message = error.localizedDescription
            }
            self.refresh()
        }
    }

    func deleteModel() {
        guard installed, !downloading else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.engine?.unload()
            self.engine = nil
            self.warmed = false
            do {
                try await self.store.remove(.int8)
                self.message = "モデルを削除しました。返信はK70経由の声に戻ります。"
            } catch {
                self.message = error.localizedDescription
            }
            self.refresh()
        }
    }

    // MARK: - PDD distilled packs

    /// Switch the voice persona. The sampler, reference, seed and
    /// style all follow the persona, so the engine is rebuilt and the
    /// new voice is preloaded.
    func setPersona(_ newPersona: VoicePersona) {
        guard newPersona != persona else { return }
        persona = newPersona
        UserDefaults.standard.set(newPersona.rawValue, forKey: VoicePersona.defaultsKey)
        Task { [weak self] in
            guard let self else { return }
            await self.engine?.unload()
            self.engine = nil
            self.warmed = false
            self.preload()
        }
    }

    func downloadPddPack(_ sampler: IrodoriV5Sampler) {
        guard pddDownloading == nil, let copy = store.installed(.int8) else {
            message = "先に通常モデルをダウンロードしてください。"
            return
        }
        pddDownloading = sampler
        pddFraction = nil
        message = nil
        Task { [weak self] in
            guard let self else { return }
            defer {
                self.pddDownloading = nil
                self.pddFraction = nil
                self.refresh()
            }
            do {
                try await PddPack.install(sampler, mfBundle: copy.directory) { [weak self] fraction in
                    Task { @MainActor [weak self] in self?.pddFraction = fraction }
                }
                self.message = "ヤチヨ声用パックを取得しました。"
            } catch {
                self.message = error.localizedDescription
            }
        }
    }

    func deletePddPack(_ sampler: IrodoriV5Sampler) {
        Task { [weak self] in
            guard let self else { return }
            await self.engine?.unload()
            self.engine = nil
            self.warmed = false
            do {
                try PddPack.remove(sampler)
                self.message = "PDDパックを削除しました。"
            } catch {
                self.message = error.localizedDescription
            }
            self.refresh()
        }
    }

    static func formatBytes(_ value: UInt64?) -> String {
        guard let value else { return "計測中" }
        return ByteCountFormatter.string(
            fromByteCount: Int64(clamping: value), countStyle: .file)
    }

    // MARK: - Synthesis

    private func makeEngine() throws -> IrodoriV5Engine {
        if let engine { return engine }
        guard let copy = store.installed(.int8) else {
            throw IrodoriV5Error.input("モデルがダウンロードされていません。")
        }
        let sampler = self.sampler
        let created: IrodoriV5Engine
        if sampler != .meanFlow, PddPack.isInstalled(sampler),
           let override = PddPack.overrideDirectory(for: sampler) {
            created = IrodoriV5Engine(
                modelDirectory: copy.directory,
                componentOverrides: override, sampler: sampler)
        } else {
            created = IrodoriV5Engine(modelDirectory: copy.directory)
        }
        engine = created
        return created
    }

    private func makeRequest(text: String) throws -> IrodoriV5Request {
        switch persona {
        case .jarvis:
            guard let reference = JarvisReference.persistentURL() else {
                throw IrodoriV5Error.input("参照音声を読み込めませんでした。")
            }
            return IrodoriV5Request(
                text: text, style: Self.style, seed: Self.seed,
                referenceURL: reference)
        case .yachiyo:
            guard let reference = YachiyoReference.persistentURL() else {
                throw IrodoriV5Error.input("参照音声を読み込めませんでした。")
            }
            return IrodoriV5Request(
                text: text, style: Self.yachiyoStyle, seed: Self.yachiyoSeed,
                referenceURL: reference)
        }
    }

    /// Warm the Core ML session (first load can take tens of seconds) so
    /// the first reply does not pay it. Safe to call repeatedly; only one
    /// preload runs at a time and failures are silent (synthesis retries).
    func preload() {
        guard available, !warmed, preloadTask == nil else { return }
        preloadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.preloadTask = nil }
            do {
                let engine = try self.makeEngine()
                let request = try self.makeRequest(text: "おはようございます。")
                _ = try await engine.preloadFirstSegment(request) { _ in }
                if self.sampler != .meanFlow {
                    // The short preload only loads the DiT shape its
                    // frame count selects. A PDD voice pays one full
                    // per-step model load for every other shape, so
                    // warm the wide-frame shape here too instead of
                    // stalling on it mid-reply.
                    do {
                        let longRequest = try self.makeRequest(text: Self.warmupLongText)
                        _ = try await engine.preloadFirstSegment(longRequest) { _ in }
                    } catch {
                        // Silent: warmup only; real synthesis retries.
                    }
                }
                // Even both utterances together only load the shapes
                // their own frame/context counts select — and context
                // shifts with sentence length, so a typical reply
                // sentence can select the one remaining shape and pay
                // its full per-step loads mid-reply (18 s of load in
                // the 2026-12-24 on-device breakdown, PDD4 voice).
                // Load the whole selectable DiT set now, while
                // nothing is waiting on it.
                do {
                    try await engine.warmDiTModels()
                } catch {
                    // Silent: warmup only; real synthesis retries.
                }
                self.warmed = true
            } catch {
                // Silent: the real synthesis will surface any failure and
                // RingAppState falls back to the bridge route.
            }
        }
    }

    /// Synthesize one sentence. Returns 48 kHz mono float samples.
    func synthesize(_ sentence: String) async throws -> [Float] {
        // If a preload is still running, let it finish first so the
        // session shape/reference cache it warmed is reused.
        if let preloadTask { await preloadTask.value }
        try Task.checkCancellation()
        let engine = try makeEngine()
        let request = try makeRequest(text: sentence)
        let result = try await engine.synthesize(request)
        warmed = true
        guard !result.samples.isEmpty else {
            throw IrodoriV5Error.input("合成結果が空でした。")
        }
        // Stage-0 measurement: surface the SDK's per-stage breakdown
        // instead of discarding it. rtf is synthesis time over the
        // generated audio length (the SDK also exposes it as
        // metrics.rtf; logged explicitly so one log line aggregates
        // without a calculator).
        let metrics = result.metrics
        let latencyLine = String(
            format: "irodori_synth chars=%d synthesisMS=%.1f audioSeconds=%.3f "
                + "rtf=%.3f loadMS=%.1f referenceMS=%.1f textMS=%.1f "
                + "styleMS=%.1f durationMS=%.1f ditMS=%.1f decoderMS=%.1f "
                + "ditComputeUnits=%@ segments=%d latentFrames=%d "
                + "longestTextTokens=%d",
            sentence.count, metrics.synthesisMS, metrics.audioSeconds,
            metrics.rtf, metrics.loadMS, metrics.referenceMS,
            metrics.textMS, metrics.styleMS, metrics.durationMS,
            metrics.ditMS, metrics.decoderMS,
            metrics.ditComputeUnits ?? "unknown", metrics.segments,
            metrics.latentFrames, metrics.longestTextTokens)
        Self.latencyLog.info("\(latencyLine, privacy: .public)")
        lastSynthesisReport = String(
            format: "%@（%@）・%d文字・音声%.1f秒\n"
                + "合計 %.0fms = 合成 %.0f + 読込 %.0f\n"
                + "DiT %.0f / デコーダ %.0f / 長さ予測 %.0f / テキスト %.0f "
                + "/ 参照 %.0f / スタイル %.0f\n"
                + "RTF %.2f・計算 %@・フレーム %d・区間 %d",
            persona.label, sampler.rawValue, sentence.count,
            metrics.audioSeconds, metrics.elapsedMS, metrics.synthesisMS,
            metrics.loadMS, metrics.ditMS, metrics.decoderMS,
            metrics.durationMS, metrics.textMS, metrics.referenceMS,
            metrics.styleMS, metrics.rtf,
            metrics.ditComputeUnits ?? "不明", metrics.latentFrames,
            metrics.segments)
        return result.samples
    }

    // MARK: - Text preparation

    /// Strip markup that should not be read aloud and split into
    /// sentences, so a long reply starts speaking after the first
    /// sentence instead of waiting for the whole synthesis. Short
    /// fragments are merged with the next sentence; very long sentences
    /// are split at commas.
    static func sentences(from replyText: String) -> [String] {
        var text = replyText
        // Drop fenced code blocks entirely; reading code aloud is noise.
        while let start = text.range(of: "```"),
              let end = text.range(of: "```", range: start.upperBound..<text.endIndex) {
            text.removeSubrange(start.lowerBound..<end.upperBound)
        }
        let stripped = text
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "#", with: "")
            .replacingOccurrences(of: ">", with: "")
        var parts: [String] = []
        var current = ""
        for character in stripped {
            if character == "\n" {
                if !current.trimmingCharacters(in: .whitespaces).isEmpty {
                    current += "。"
                }
                continue
            }
            current.append(character)
            if "。！？!?".contains(character) {
                parts.append(current)
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(current)
        }
        // Merge short fragments forward, then cap sentence length.
        var merged: [String] = []
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            if let last = merged.last, last.count < 8 {
                merged[merged.count - 1] = last + trimmed
            } else {
                merged.append(trimmed)
            }
        }
        var result: [String] = []
        for sentence in merged {
            var rest = sentence
            while rest.count > 80 {
                let window = rest.prefix(80)
                if let comma = window.lastIndex(of: "、") {
                    let cut = rest.index(after: comma)
                    result.append(String(rest[..<cut]))
                    rest = String(rest[cut...])
                } else {
                    result.append(String(window))
                    rest = String(rest.dropFirst(80))
                }
            }
            if !rest.isEmpty { result.append(rest) }
        }
        return result
    }
}
