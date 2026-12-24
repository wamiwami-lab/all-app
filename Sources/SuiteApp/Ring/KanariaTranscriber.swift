import CryptoKit
import Foundation
import OrtKanaria
import UIKit

/// On-device Japanese transcription via Kanaria v1.0 (Parakeet Inc.),
/// running the model's original INT8 ONNX files on ONNX Runtime
/// through the small C shim in Packages/OnnxRuntime (OrtKanaria).
/// The front-end (Kaldi fbank), the encoder/decoder/joiner sessions
/// and the greedy RNN-T decode all live in the shim, transliterated
/// from the K70 server (~/server/kanaria-stt/server.py) and verified
/// against it on identical audio: the shim's features match the
/// server's kaldi-native-fbank output to float32 noise, and its
/// transcripts matched the server's on every test file.
///
/// Position in the pipeline: Kanaria was the server-side transcriber
/// (K70) that the auto route raced against iOS Speech. On-device it
/// becomes the racer itself (user decision 2026-12-24): the auto
/// route races on-device Kanaria against iOS Speech, the K70 server
/// stays available as a manual route, and Haas remains the final
/// fallback. One caveat the race design accepts: a shim call cannot
/// be cancelled, so as a race loser it keeps running to the end of
/// the utterance — bounded in practice because on-device Kanaria
/// runs faster than real time on short voice turns.
///
/// The model (287 MB: encoder.q8.onnx, decoder.onnx, joiner.onnx,
/// tokens.txt, model.json) is hosted split on the `kanaria-assets`
/// branch of the all-app repository, with the same manifest scheme
/// as Haas (every file listed with byte count and SHA-256, files
/// over 30 MiB stored as ordered parts). Every file is verified
/// before it is moved into place, and the verified manifest is kept
/// next to the model so `installed` needs no sentinel file.
@MainActor
final class KanariaTranscriber: ObservableObject {
    static let enabledDefaultsKey = "kanariaEnabled"

    static let distributionBase = URL(string:
        "https://raw.githubusercontent.com/wamiwami-lab/all-app"
        + "/kanaria-assets/kanaria-v1")!
    /// Sum of the manifest's file sizes (Kanaria v1.0, INT8 ONNX).
    /// The manifest the app downloads is authoritative; this constant
    /// only backs the Settings labels and the free-space check.
    nonisolated static let expectedTotalBytes: UInt64 = 287_011_439
    /// Token count in tokens.txt (model.json's vocab size).
    nonisolated static let vocabularySize = 5_238

    @Published private(set) var installed = false
    @Published private(set) var downloading = false
    @Published private(set) var downloadFraction: Double?
    @Published private(set) var downloadBytesText: String?
    @Published private(set) var freeBytes: UInt64?
    @Published private(set) var message: String?

    private let modelDirectory: URL
    private let engine = KanariaEngineBox()
    private var downloadTask: Task<Void, Never>?
    private var currentDownload: HaasFileDownload?

    var enabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
    }

    /// True when the on-device route can be attempted right now.
    var available: Bool { enabled && installed }

    private var manifestOnDisk: URL {
        modelDirectory.appendingPathComponent("kanaria-manifest.json")
    }

    init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        modelDirectory = support.appendingPathComponent("KanariaV1")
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

    /// Warm the engine (load the three ONNX sessions) ahead of the
    /// first transcription, e.g. when a recording starts: the first
    /// load reads 287 MB and takes seconds, which the recording and
    /// the race against iOS Speech then hide. A no-op unless the
    /// model is downloaded and the route is on.
    func preload() {
        guard available else { return }
        let directory = modelDirectory
        Task { await engine.preload(directory: directory) }
    }

    /// Installed means: a verified manifest is on disk and every file
    /// it lists is present with the exact byte count (the SHA-256 of
    /// each file was verified when it was downloaded, before it was
    /// moved into place). The manifest format is the shared one
    /// defined by HaasV15Manifest.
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
            message = "端末の空き容量が足りません（約287MB必要です）。"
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
                self.message = "モデルを取得しました。端末内文字起こし（Kanaria）が使えます。"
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

    private enum KanariaError: LocalizedError {
        case verificationFailed(String)
        var errorDescription: String? {
            switch self {
            case .verificationFailed(let file):
                return "ダウンロードしたモデルの検証（サイズ・SHA-256）に失敗しました（\(file)）。もう一度お試しください。"
            }
        }
    }

    /// Fetch the manifest, then download every listed file (large
    /// ones as ordered parts), verify size + SHA-256 per file, and
    /// move each into place. The manifest is written last, so
    /// `installed` only turns true for a complete, verified model.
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
            throw KanariaError.verificationFailed(relativePath)
        }
        let destination = modelDirectory.appendingPathComponent(relativePath)
        try files.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? files.removeItem(at: destination)
        try files.moveItem(at: staging, to: destination)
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
        return await engine.transcribe(
            directory: modelDirectory, samples: samples)
    }

    /// Parse a RIFF/WAVE file into 16 kHz mono f32 samples. Accepts
    /// PCM16 (what MicrophoneInput and RingBLE write) and float32;
    /// anything else (different rate, stereo, compressed) returns
    /// nil rather than feeding the engine audio it cannot handle.
    /// (Same parser as HaasTranscriber's, kept per class like the
    /// rest of the model-management code.)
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

/// Serializes all engine use behind an async lock: an ONNX Runtime
/// session set is kept for the process once loaded (the first load
/// reads 287 MB and takes seconds), and concurrent transcriptions
/// (the auto race plus a manual retry) must never interleave calls
/// into the shim. The shim call itself is blocking and cannot be
/// cancelled; see the note on KanariaTranscriber.
actor KanariaEngineBox {
    private var engine: OpaquePointer?
    private var tokenTable: [String]?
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

    private func loadEngine(directory: URL) -> OpaquePointer? {
        if let engine { return engine }
        var error = [CChar](repeating: 0, count: 512)
        let created = directory.path.withCString { path in
            ort_kanaria_create(path, 4, &error, 512)
        }
        guard let created else { return nil }
        engine = created
        return created
    }

    /// Load the sessions without transcribing (warm-up).
    func preload(directory: URL) async {
        await acquire()
        defer { release() }
        _ = loadEngine(directory: directory)
    }

    func transcribe(directory: URL, samples: [Float]) async -> String? {
        await acquire()
        defer { release() }
        guard let engine = loadEngine(directory: directory) else {
            return nil
        }
        guard let table = loadTokens(directory: directory) else {
            return nil
        }
        // At most one token per 10 ms frame, so the frame count
        // (samples/160 + 1) is a safe capacity; 8192 also covers the
        // model's 60 s maximum (6000 frames).
        var tokens = [Int32](repeating: 0, count: 8_192)
        var error = [CChar](repeating: 0, count: 512)
        let count = samples.withUnsafeBufferPointer { sampleBuffer in
            tokens.withUnsafeMutableBufferPointer { tokenBuffer in
                ort_kanaria_transcribe(
                    engine, sampleBuffer.baseAddress, Int32(samples.count),
                    tokenBuffer.baseAddress, Int32(tokenBuffer.count),
                    &error, 512)
            }
        }
        guard count > 0 else { return nil }
        var text = ""
        for index in 0..<Int(count) {
            let id = Int(tokens[index])
            if id >= 0, id < table.count {
                text += table[id]
            }
        }
        // Same post-processing as the server: "▁" marks word
        // boundaries and becomes a space.
        let cleaned = text
            .replacingOccurrences(of: "▁", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Drop the loaded sessions (memory pressure, and before the
    /// model files are deleted).
    func unload() async {
        await acquire()
        defer { release() }
        if let engine {
            ort_kanaria_destroy(engine)
        }
        engine = nil
    }

    /// Token table from tokens.txt ("<token> <id>" per line, in id
    /// order). Unparseable lines keep their slot as an empty string
    /// so ids never shift; a table of the wrong size is rejected.
    private func loadTokens(directory: URL) -> [String]? {
        if let tokenTable { return tokenTable }
        guard let data = try? Data(
                contentsOf: directory.appendingPathComponent("tokens.txt")),
              let raw = String(data: data, encoding: .utf8)
        else { return nil }
        var table: [String] = []
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            if let space = line.lastIndex(of: " ") {
                table.append(String(line[line.startIndex..<space]))
            } else {
                table.append("")
            }
        }
        // The file ends with a newline: drop the empty tail element.
        if table.last == "" { table.removeLast() }
        guard table.count == KanariaTranscriber.vocabularySize else {
            return nil
        }
        tokenTable = table
        return table
    }
}
