import CryptoKit
import Foundation
import HaasCoreML
import UIKit

/// On-device Japanese transcription via Haas-ja-v1.5 (official Core ML
/// engine, vendored under Packages/HaasCoreML; swapped in 2026-12-23
/// for the v1.0 ternary model + Rust haas-core engine, whose accuracy
/// the user found wanting on device).
///
/// Position in the pipeline: offline insurance. The auto route still
/// races iOS Speech against Kanaria (on-device since 2026-12-24;
/// before that the K70 server) first; Haas runs only when
/// both heard nothing (e.g. iOS Speech and Kanaria both lost in
/// noise), or when the user picks the Haas-only route in Settings.
/// It is deliberately not a third racer: an engine run cannot be
/// cancelled, so as a race loser it would keep burning CPU and memory
/// after the winner already returned.
///
/// The model (about 719 MB on disk: pre-compiled .mlmodelc bundles,
/// decoder and tokenizer files) is too large for a single repository
/// file, so it is hosted split on the `haas-assets` branch of the
/// all-app repository (the same arrangement as the PDD packs on
/// ring-app's `pdd-assets` branch): a manifest lists every model file
/// with its byte count and SHA-256, and files over 30 MiB are stored
/// as ordered part files the download reassembles. Every file is
/// verified (size + SHA-256) before it is moved into place, and the
/// verified manifest is kept next to the model so `installed` can be
/// checked without trusting a single sentinel file.
///
/// Speaker focus: the user can import one enrollment recording
/// (0.5–60 s of their voice alone) in Settings; the speaker network
/// turns it into a 192-value voiceprint, stored outside the model
/// directory so it survives model deletion. Transcription then passes
/// the voiceprint to the engine, which follows that voice when other
/// voices overlap. The voiceprint is data about the user's own voice,
/// generated and kept only on this device.
@MainActor
final class HaasTranscriber: ObservableObject {
    static let enabledDefaultsKey = "haasEnabled"
    /// Transcription mode preference: "verbatim" (the model's own
    /// default, and the user's choice on 2026-12-23 — a faithful
    /// transcript) or "intended" (fillers and slips cleaned up).
    /// Switchable in Settings.
    static let modeDefaultsKey = "haasMode"
    static let defaultMode = "verbatim"
    static let modes = ["verbatim", "intended"]
    /// Whether transcription uses the registered voiceprint.
    static let focusDefaultsKey = "haasSpeakerFocus"

    static let distributionBase = URL(string:
        "https://raw.githubusercontent.com/wamiwami-lab/all-app"
        + "/haas-assets/haas-v15")!
    /// Sum of the manifest's file sizes for the shipped model
    /// (Haas-ja-v1.5, Core ML INT8, pre-compiled). The manifest the
    /// app downloads is authoritative; this constant only backs the
    /// Settings labels and the free-space check before it is fetched.
    nonisolated static let expectedTotalBytes: UInt64 = 718_517_228
    /// Speaker embedding size in the model's config.json.
    nonisolated static let voiceprintDimension = 192
    /// Enrollment length limits from the model's config.json
    /// (enrollment_seconds), in 16 kHz samples.
    nonisolated static let enrollmentSamples = 8_000...960_000

    @Published private(set) var installed = false
    @Published private(set) var downloading = false
    @Published private(set) var downloadFraction: Double?
    @Published private(set) var downloadBytesText: String?
    @Published private(set) var freeBytes: UInt64?
    @Published private(set) var message: String?
    @Published private(set) var voiceprintRegistered = false
    @Published private(set) var enrolling = false

    private let modelDirectory: URL
    private let enrollmentDirectory: URL
    private let engine = HaasEngineBox()
    private var downloadTask: Task<Void, Never>?
    private var currentDownload: HaasFileDownload?
    private var cachedVoiceprint: [Float]?

    var enabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
    }

    /// The mode new transcriptions run in (Settings preference,
    /// defaulting to verbatim per the user's 2026-12-23 decision).
    var currentMode: String {
        let saved = UserDefaults.standard.string(forKey: Self.modeDefaultsKey)
        return Self.modes.contains(saved ?? "") ? saved! : Self.defaultMode
    }

    var speakerFocusEnabled: Bool {
        UserDefaults.standard.object(forKey: Self.focusDefaultsKey) as? Bool ?? true
    }

    /// True when the on-device route can be attempted right now.
    var available: Bool { enabled && installed }

    private var manifestOnDisk: URL {
        modelDirectory.appendingPathComponent("haas-manifest.json")
    }

    private var voiceprintURL: URL {
        enrollmentDirectory.appendingPathComponent("voiceprint.f32")
    }

    init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        modelDirectory = support.appendingPathComponent("HaasV15")
        enrollmentDirectory = support.appendingPathComponent("HaasEnrollment")
        // The v1.0 model file belongs to the removed Rust engine and
        // can never be read again; reclaim its 167 MB on first launch
        // after the swap.
        let legacy = support.appendingPathComponent("Haas")
        if FileManager.default.fileExists(atPath: legacy.path) {
            try? FileManager.default.removeItem(at: legacy)
        }
        refresh()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.engine.unload() }
        }
    }

    func refresh() {
        installed = Self.verifyInstalled(
            modelDirectory: modelDirectory, manifestURL: manifestOnDisk)
        let key: Set<URLResourceKey> = [.volumeAvailableCapacityKey]
        let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let available = (try? modelDirectory.resourceValues(forKeys: key)
            .volumeAvailableCapacity)
            ?? (try? documents.resourceValues(forKeys: key)
                .volumeAvailableCapacity)
        freeBytes = available.map { UInt64(max(0, $0)) }
        voiceprintRegistered = FileManager.default.fileExists(
            atPath: voiceprintURL.path)
        if installed {
            excludeFromBackup(modelDirectory)
        }
    }

    private func excludeFromBackup(_ url: URL) {
        var folder = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    /// Installed means: a verified manifest is on disk and every file
    /// it lists is present with the exact byte count (the SHA-256 of
    /// each file was verified when it was downloaded, before it was
    /// moved into place — the same arrangement as the v1.0 model).
    private nonisolated static func verifyInstalled(
        modelDirectory: URL, manifestURL: URL
    ) -> Bool {
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(
                HaasV15Manifest.self, from: data)
        else { return false }
        let files = FileManager.default
        for (relativePath, entry) in manifest.files {
            let url = modelDirectory.appendingPathComponent(relativePath)
            let size = (try? files.attributesOfItem(atPath: url.path))?[.size]
                as? NSNumber
            if size?.uint64Value != entry.bytes { return false }
        }
        return true
    }

    // MARK: - Model download / removal (Settings)

    func downloadModel() {
        guard !downloading, !installed else { return }
        refresh()
        if let freeBytes, freeBytes < Self.expectedTotalBytes + 100_000_000 {
            message = "端末の空き容量が足りません（約719MB必要です）。"
            return
        }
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
                self.currentDownload = nil
                self.refresh()
            }
            do {
                try await self.downloadAndInstall()
                self.message = "モデルを取得しました。端末内文字起こし（Haas）が使えます。"
            } catch is CancellationError {
                self.message = "ダウンロードを中止しました。"
            } catch let error as URLError where error.code == .cancelled {
                self.message = "ダウンロードを中止しました。"
            } catch {
                self.message = error.localizedDescription
            }
        }
    }

    func cancelDownload() {
        currentDownload?.cancel()
        downloadTask?.cancel()
    }

    func deleteModel() {
        guard installed, !downloading else { return }
        Task { [weak self] in
            guard let self else { return }
            // Wait for any in-flight transcription to finish and the
            // engine to let go before removing the files.
            await self.engine.unload()
            do {
                try FileManager.default.removeItem(at: self.modelDirectory)
                self.message = "モデルを削除しました。"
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

    private enum HaasError: LocalizedError {
        case verificationFailed(String)
        case enrollmentOutOfRange
        case enrollmentUnreadable
        var errorDescription: String? {
            switch self {
            case .verificationFailed(let file):
                return "ダウンロードしたモデルの検証（サイズ・SHA-256）に失敗しました（\(file)）。もう一度お試しください。"
            case .enrollmentOutOfRange:
                return "登録音声は0.5〜60秒の長さにしてください。"
            case .enrollmentUnreadable:
                return "登録音声を読み込めませんでした。音声ファイルを選んでください。"
            }
        }
    }

    /// Fetch the manifest, then download every listed file (large
    /// ones as ordered parts), verify size + SHA-256 per file, and
    /// move each into place. A failed or cancelled download never
    /// leaves a half-written file at an installed path; the manifest
    /// is written last, so `installed` only turns true for a complete,
    /// verified model.
    private func downloadAndInstall() async throws {
        let files = FileManager.default
        try files.createDirectory(
            at: modelDirectory, withIntermediateDirectories: true)
        let stagingRoot = modelDirectory.appendingPathComponent(".staging")
        try? files.removeItem(at: stagingRoot)
        try files.createDirectory(
            at: stagingRoot, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: stagingRoot) }

        let (manifestData, manifestResponse) = try await URLSession.shared
            .data(from: Self.distributionBase
                .appendingPathComponent("manifest.json"))
        guard let http = manifestResponse as? HTTPURLResponse,
              http.statusCode == 200
        else { throw URLError(.badServerResponse) }
        let manifest = try JSONDecoder().decode(
            HaasV15Manifest.self, from: manifestData)
        let total = manifest.totalBytes
        var completed: UInt64 = 0
        // Small files first: progress moves immediately, and the one
        // huge weights file (already split into parts) lands last.
        let ordered = manifest.files.sorted { $0.value.bytes < $1.value.bytes }
        for (relativePath, entry) in ordered {
            try Task.checkCancellation()
            try await downloadAndVerifyFile(
                entry: entry, relativePath: relativePath,
                stagingRoot: stagingRoot,
                progressBase: completed, total: total)
            completed += entry.bytes
        }
        try Task.checkCancellation()
        try manifestData.write(to: manifestOnDisk, options: .atomic)
        excludeFromBackup(modelDirectory)
    }

    /// Download one manifest file (as a single file or as its ordered
    /// parts) into staging, stream-verify it, and move it into place.
    private func downloadAndVerifyFile(
        entry: HaasV15Manifest.File, relativePath: String,
        stagingRoot: URL, progressBase: UInt64, total: UInt64
    ) async throws {
        let files = FileManager.default
        let staging = stagingRoot.appendingPathComponent(
            relativePath.replacingOccurrences(of: "/", with: "_"))
        try? files.removeItem(at: staging)
        files.createFile(atPath: staging.path, contents: nil)
        let writer = try FileHandle(forWritingTo: staging)
        defer { try? writer.close() }
        var hasher = SHA256()
        var written: UInt64 = 0
        let sources = entry.parts ?? [relativePath]
        for source in sources {
            try Task.checkCancellation()
            let partURL = Self.distributionBase.appendingPathComponent(source)
            let partTemp = stagingRoot.appendingPathComponent(
                "part-\(UUID().uuidString)")
            let download = HaasFileDownload(destination: partTemp) {
                [weak self] received in
                Task { @MainActor [weak self] in
                    guard let self, self.downloading else { return }
                    let done = progressBase + written + UInt64(max(0, received))
                    self.downloadFraction = Double(done) / Double(total)
                    self.downloadBytesText =
                        "\(Self.formatBytes(done)) / \(Self.formatBytes(total))"
                }
            }
            currentDownload = download
            try await download.run(url: partURL)
            currentDownload = nil
            let reader = try FileHandle(forReadingFrom: partTemp)
            while true {
                let chunk = try reader.read(upToCount: 1 << 20)
                guard let chunk, !chunk.isEmpty else { break }
                hasher.update(data: chunk)
                try writer.write(contentsOf: chunk)
                written += UInt64(chunk.count)
            }
            try? reader.close()
            try? files.removeItem(at: partTemp)
        }
        let digest = hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
        guard written == entry.bytes, digest == entry.sha256 else {
            throw HaasError.verificationFailed(relativePath)
        }
        let destination = modelDirectory.appendingPathComponent(relativePath)
        try files.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? files.removeItem(at: destination)
        try files.moveItem(at: staging, to: destination)
    }

    // MARK: - Speaker enrollment (Settings)

    /// Import an enrollment recording, generate its voiceprint with
    /// the speaker network, and store the voiceprint (192 Float32
    /// values) outside the model directory. The audio itself is not
    /// kept. Runs only with the model installed: the speaker network
    /// is part of the model directory.
    func importEnrollment(fileURL: URL) {
        guard installed, !enrolling else { return }
        enrolling = true
        message = nil
        Task { [weak self] in
            guard let self else { return }
            defer { self.enrolling = false; self.refresh() }
            do {
                let scoped = fileURL.startAccessingSecurityScopedResource()
                defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
                // Decoding and resampling a near-minute file does not
                // belong on the main actor; the security scope stays
                // held across the await because this task's defer only
                // runs once the whole body finishes.
                let samples = try await Task.detached(
                    priority: .userInitiated
                ) { try HaasCoreML.loadAudio(url: fileURL) }.value
                guard !samples.isEmpty else {
                    throw HaasError.enrollmentUnreadable
                }
                guard Self.enrollmentSamples.contains(samples.count) else {
                    throw HaasError.enrollmentOutOfRange
                }
                guard let voiceprint = await self.engine.voiceprint(
                    directory: self.modelDirectory, samples: samples),
                    voiceprint.count == Self.voiceprintDimension
                else {
                    throw HaasError.enrollmentUnreadable
                }
                try FileManager.default.createDirectory(
                    at: self.enrollmentDirectory,
                    withIntermediateDirectories: true)
                let data = voiceprint.withUnsafeBufferPointer {
                    Data(buffer: $0)
                }
                try data.write(to: self.voiceprintURL, options: .atomic)
                self.cachedVoiceprint = voiceprint
                self.excludeFromBackup(self.enrollmentDirectory)
                self.message = "声を登録しました。話者フォーカスが使えます。"
            } catch {
                self.message = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    func deleteEnrollment() {
        try? FileManager.default.removeItem(at: voiceprintURL)
        cachedVoiceprint = nil
        refresh()
        message = "声の登録を削除しました。"
    }

    /// The stored voiceprint, when focus is on and the stored data is
    /// well-formed (right dimension, unit length — the engine refuses
    /// anything else, and a bad voiceprint must not cost the whole
    /// transcription, so invalid data is ignored here instead).
    private func speakerEmbedding() -> [Float]? {
        guard speakerFocusEnabled, voiceprintRegistered else { return nil }
        if let cachedVoiceprint { return cachedVoiceprint }
        guard let data = try? Data(contentsOf: voiceprintURL),
              data.count == Self.voiceprintDimension * 4
        else { return nil }
        var values = [Float](repeating: 0, count: Self.voiceprintDimension)
        values.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            data.withUnsafeBytes { raw in
                if let source = raw.baseAddress {
                    memcpy(base, source, data.count)
                }
            }
        }
        let norm = values.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        guard abs(norm - 1) <= 0.01 else { return nil }
        cachedVoiceprint = values
        return values
    }

    // MARK: - Transcription

    /// Transcribe a recorded WAV file (both inputs write 16 kHz mono
    /// PCM16). Returns nil when the model is not downloaded, the
    /// route is off, the file is not in the expected format, the
    /// engine fails, or nothing was heard.
    func transcribe(fileURL: URL) async -> String? {
        guard available else { return nil }
        let samples = await Task.detached(priority: .userInitiated) {
            Self.pcm16kFloatSamples(from: fileURL)
        }.value
        guard let samples, !samples.isEmpty else { return nil }
        guard let text = await engine.transcribe(
            directory: modelDirectory, samples: samples,
            mode: currentMode, speaker: speakerEmbedding())
        else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Parse a RIFF/WAVE file into 16 kHz mono f32 samples. Accepts
    /// PCM16 (what MicrophoneInput and RingBLE write) and float32;
    /// anything else (different rate, stereo, compressed) returns
    /// nil rather than feeding the engine audio it cannot handle.
    private nonisolated static func pcm16kFloatSamples(from url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url), data.count > 44 else {
            return nil
        }
        func tag(at offset: Int) -> String? {
            guard offset + 4 <= data.count else { return nil }
            return String(bytes: data[offset..<offset + 4], encoding: .ascii)
        }
        func u16(at offset: Int) -> UInt16? {
            guard offset + 2 <= data.count else { return nil }
            return UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
        }
        func u32(at offset: Int) -> UInt32? {
            guard offset + 4 <= data.count else { return nil }
            return UInt32(data[offset])
                | UInt32(data[offset + 1]) << 8
                | UInt32(data[offset + 2]) << 16
                | UInt32(data[offset + 3]) << 24
        }
        guard tag(at: 0) == "RIFF", tag(at: 8) == "WAVE" else { return nil }

        var audioFormat: UInt16?
        var channels: UInt16?
        var sampleRate: UInt32?
        var bitsPerSample: UInt16?
        var pcmRange: Range<Int>?

        var offset = 12
        while offset + 8 <= data.count {
            guard let chunkTag = tag(at: offset),
                  let chunkSize = u32(at: offset + 4) else { break }
            let bodyStart = offset + 8
            let bodyEnd = min(data.count, bodyStart + Int(chunkSize))
            if chunkTag == "fmt " {
                audioFormat = u16(at: bodyStart)
                channels = u16(at: bodyStart + 2)
                sampleRate = u32(at: bodyStart + 4)
                bitsPerSample = u16(at: bodyStart + 14)
            } else if chunkTag == "data" {
                pcmRange = bodyStart..<bodyEnd
            }
            // Chunks are word-aligned.
            offset = bodyStart + Int(chunkSize) + (Int(chunkSize) % 2)
        }

        guard channels == 1, sampleRate == 16_000, let pcmRange else {
            return nil
        }
        let pcm = data[pcmRange]
        if audioFormat == 1, bitsPerSample == 16 {
            let count = pcm.count / 2
            guard count > 0 else { return nil }
            var samples = [Float](repeating: 0, count: count)
            pcm.withUnsafeBytes { raw in
                for index in 0..<count {
                    let value = raw.loadUnaligned(
                        fromByteOffset: index * 2, as: Int16.self)
                    samples[index] = Float(Int16(littleEndian: value)) / 32_768
                }
            }
            return samples
        }
        if audioFormat == 3, bitsPerSample == 32 {
            let count = pcm.count / 4
            guard count > 0 else { return nil }
            var samples = [Float](repeating: 0, count: count)
            pcm.withUnsafeBytes { raw in
                for index in 0..<count {
                    let bits = raw.loadUnaligned(
                        fromByteOffset: index * 4, as: UInt32.self)
                    samples[index] = Float(bitPattern: UInt32(littleEndian: bits))
                }
            }
            return samples
        }
        return nil
    }
}

/// The distribution manifest (haas-assets branch, haas-v15/):
/// every model file with its byte count and SHA-256; large files
/// name the part files they are split into, in order.
struct HaasV15Manifest: Decodable {
    struct File: Decodable {
        let bytes: UInt64
        let sha256: String
        let parts: [String]?
    }
    let format: Int
    let model: String
    let totalBytes: UInt64
    let files: [String: File]
}

/// Serializes all engine use behind an async lock: the Core ML
/// transcriber is documented as not thread-safe, and a race loser
/// must never share the instance with the call that matters. Loads
/// the model lazily and keeps it for the process (a load compiles
/// nothing — the bundles ship pre-compiled — but still costs
/// seconds on first use).
actor HaasEngineBox {
    private var engine: HaasCoreML.HaasTranscriber?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            // Ownership passes to the next waiter; `busy` stays true.
            waiters.removeFirst().resume()
        }
    }

    private func loadEngine(directory: URL) async -> HaasCoreML.HaasTranscriber? {
        if let engine { return engine }
        do {
            let loaded = try await HaasCoreML.HaasTranscriber.load(
                directory: directory)
            engine = loaded
            return loaded
        } catch {
            return nil
        }
    }

    func transcribe(
        directory: URL, samples: [Float], mode: String,
        speaker: [Float]?
    ) async -> String? {
        await acquire()
        defer { release() }
        guard let engine = await loadEngine(directory: directory)
        else { return nil }
        // A stored mode the model does not offer must not fail the
        // transcription: fall back to the model's first (default)
        // mode, which is verbatim for Haas-ja-v1.5.
        let modes = engine.modes
        let effectiveMode = modes.contains(mode) ? mode : modes.first
        do {
            return try await engine.transcribe(
                samples, mode: effectiveMode, speakerEmbedding: speaker)
        } catch {
            return nil
        }
    }

    /// The voiceprint of an enrollment, computed in segments of at
    /// most ten seconds and combined the way the engine's own
    /// documentation prescribes for several enrollments of one
    /// speaker: average the voiceprints, then normalise the average
    /// to unit length.
    ///
    /// Why segment at all: the speaker network's front end computes
    /// its spectrogram as convolutions over the raw waveform, so one
    /// prediction over a near-maximum enrollment (the first real file
    /// was 56.7 s, 907,605 samples) materialises intermediates on the
    /// order of a gigabyte on the GPU, and the app died during
    /// enrollment on device — no error, just gone, the signature of a
    /// memory kill. Ten-second segments cap each prediction's
    /// intermediates at a few hundred megabytes at most. A tail
    /// shorter than the model's minimum cannot be embedded alone, so
    /// it is folded into the previous segment (which stays far under
    /// the model's maximum).
    func voiceprint(directory: URL, samples: [Float]) async -> [Float]? {
        await acquire()
        defer { release() }
        guard let engine = await loadEngine(directory: directory)
        else { return nil }
        guard let seconds = engine.config.enrollmentSeconds,
              seconds.count == 2
        else { return nil }
        let rate = engine.config.sampleRate
        let minimum = Int((seconds[0] * Double(rate)).rounded())
        let maximum = Int((seconds[1] * Double(rate)).rounded())
        let segmentLength = min(10 * rate, maximum)
        guard segmentLength >= minimum else { return nil }
        // Enrollment does not use the ASR encoder; free any window
        // functions an earlier transcription loaded, because memory
        // headroom is the whole point of this change. They reload
        // lazily on the next transcription.
        engine.releaseEncoder()
        var segments: [ArraySlice<Float>] = []
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + segmentLength)
            segments.append(samples[start..<end])
            start = end
        }
        if segments.count > 1, let last = segments.last,
           last.count < minimum {
            let previous = segments[segments.count - 2]
            segments[segments.count - 2] =
                samples[previous.startIndex..<last.endIndex]
            segments.removeLast()
        }
        do {
            var sum: [Float]?
            for segment in segments {
                let part = try await engine.voiceprint(
                    enrollment: Array(segment))
                if sum == nil {
                    sum = [Float](repeating: 0, count: part.count)
                }
                guard var total = sum, total.count == part.count
                else { return nil }
                for index in part.indices { total[index] += part[index] }
                sum = total
            }
            guard var average = sum, !average.isEmpty else { return nil }
            let norm = average.reduce(Float(0)) { $0 + $1 * $1 }
                .squareRoot()
            guard norm > 1e-6 else { return nil }
            for index in average.indices { average[index] /= norm }
            return average
        } catch {
            return nil
        }
    }

    /// Drop the loaded model after any in-flight engine use (memory
    /// pressure, and before the model files are deleted).
    func unload() async {
        await acquire()
        defer { release() }
        engine?.releaseEncoder()
        engine = nil
    }
}

/// One URLSession download of a single file (a whole model file or
/// one part of a split one) to a destination path, with progress.
/// The temporary file URLSession hands over is deleted when the
/// delegate callback returns, so the delegate moves it to the
/// destination synchronously, like the v1.0 downloader did.
final class HaasFileDownload: NSObject,
    URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?
    private var task: URLSessionDownloadTask?

    init(destination: URL,
         onProgress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    func run(url: URL) async throws {
        let session = URLSession(
            configuration: .default, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: url)
        lock.lock()
        self.task = task
        lock.unlock()
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            task.resume()
        }
    }

    func cancel() {
        lock.lock()
        let task = self.task
        lock.unlock()
        task?.cancel()
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            lock.lock()
            moveError = error
            lock.unlock()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            finish(.failure(error))
            return
        }
        if let http = task.response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        lock.lock()
        let moveError = self.moveError
        lock.unlock()
        if let moveError {
            finish(.failure(moveError))
        } else {
            finish(.success(()))
        }
    }
}
