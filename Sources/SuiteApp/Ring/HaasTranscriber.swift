import CryptoKit
import Foundation
import HaasFFI
import UIKit

/// On-device Japanese transcription via Haas-ja (ternary-quantized
/// model, Rust engine vendored under Rust/haas-core, C FFI in
/// Rust/haas-ffi).
///
/// Position in the pipeline: offline insurance. The auto route still
/// races iOS Speech against Kanaria (K70) first; Haas runs only when
/// both heard nothing (e.g. K70 unreachable and iOS Speech lost in
/// noise), or when the user picks the Haas-only route in Settings.
/// It is deliberately not a third racer: the FFI call is blocking and
/// cannot be cancelled, so as a race loser it would keep burning CPU
/// and memory (rayon threads, ~200 MB RSS on the measured host) after
/// the winner already returned, competing with reply synthesis.
///
/// The model (167 MiB) is downloaded in-app from Settings, verified
/// against the pinned SHA-256 (same file and hash as the Android
/// app), and kept in Application Support, excluded from backup —
/// the same arrangement as the Irodori voice model. Unlike Irodori
/// there is no partial-download resume: at 167 MiB a restart is
/// acceptable, and a single file keeps verification simple.
@MainActor
final class HaasTranscriber: ObservableObject {
    static let enabledDefaultsKey = "haasEnabled"

    /// Same model file, URL, size and hash as Haas Voice for Android
    /// (HaasEngine.kt in the upstream source).
    static let modelFilename = "haas-ja-ternary.safetensors"
    static let modelURL = URL(string:
        "https://huggingface.co/StudioYebisu-ship-it/Haas-ja-v1.0-Ternary"
        + "/resolve/main/haas-ja-ternary.safetensors")!
    nonisolated static let expectedBytes: UInt64 = 174_627_045
    nonisolated static let expectedSHA256 =
        "d213d05ce39b86a345ed165eec036d3620b040c0945ca66508297b98d3b5d84f"

    @Published private(set) var installed = false
    @Published private(set) var downloading = false
    @Published private(set) var downloadFraction: Double?
    @Published private(set) var downloadBytesText: String?
    @Published private(set) var freeBytes: UInt64?
    @Published private(set) var message: String?

    private let directory: URL
    private let engine = HaasEngineBox()
    private var downloadTask: Task<Void, Never>?
    private var urlSessionTask: URLSessionDownloadTask?

    var enabled: Bool {
        UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true
    }

    /// True when the on-device route can be attempted right now.
    var available: Bool { enabled && installed }

    private var modelURLOnDisk: URL {
        directory.appendingPathComponent(Self.modelFilename)
    }

    init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        directory = support.appendingPathComponent("Haas")
        refresh()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // The model is mmap-backed; dropping the handle is cheap
            // and the next transcription reloads it (tens of ms on
            // the measured host).
            Task { @MainActor [weak self] in self?.engine.unload() }
        }
    }

    func refresh() {
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: modelURLOnDisk.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value
        // Size is the cheap installed check; the full SHA-256 was
        // verified when the file was downloaded, before it was moved
        // into place.
        installed = size == Self.expectedBytes
        let key: Set<URLResourceKey> = [.volumeAvailableCapacityKey]
        let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let available = (try? directory.resourceValues(forKeys: key)
            .volumeAvailableCapacity)
            ?? (try? documents.resourceValues(forKeys: key)
                .volumeAvailableCapacity)
        freeBytes = available.map { UInt64(max(0, $0)) }
        if installed {
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? folder.setResourceValues(values)
        }
    }

    // MARK: - Model download / removal (Settings)

    func downloadModel() {
        guard !downloading, !installed else { return }
        refresh()
        if let freeBytes, freeBytes < Self.expectedBytes + 50_000_000 {
            message = "端末の空き容量が足りません（約167MB必要です）。"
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
                self.urlSessionTask = nil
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
        urlSessionTask?.cancel()
        downloadTask?.cancel()
    }

    func deleteModel() {
        guard installed, !downloading else { return }
        Task { [weak self] in
            guard let self else { return }
            // Wait for any in-flight transcription to finish and the
            // handle to be freed before removing the file.
            await self.engine.unloadAndWait()
            do {
                try FileManager.default.removeItem(at: self.modelURLOnDisk)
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
        case verificationFailed
        var errorDescription: String? {
            "ダウンロードしたモデルの検証（サイズ・SHA-256）に失敗しました。もう一度お試しください。"
        }
    }

    /// Download to a staging file, verify size + SHA-256, then move
    /// into place. A failed or cancelled download never leaves a
    /// half-written file at the installed path.
    private func downloadAndInstall() async throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".haas-download.partial")
        try? FileManager.default.removeItem(at: staging)
        defer { try? FileManager.default.removeItem(at: staging) }

        let delegate = HaasDownloadDelegate(stagingURL: staging) { [weak self] received in
            Task { @MainActor [weak self] in
                guard let self, self.downloading else { return }
                self.downloadFraction =
                    Double(received) / Double(Self.expectedBytes)
                self.downloadBytesText =
                    "\(Self.formatBytes(UInt64(max(0, received)))) / "
                    + Self.formatBytes(Self.expectedBytes)
            }
        }
        let session = URLSession(
            configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: Self.modelURL)
        urlSessionTask = task
        try await delegate.run(task: task)

        let verified = await Task.detached(priority: .userInitiated) {
            Self.verifyModelFile(at: staging)
        }.value
        guard verified else { throw HaasError.verificationFailed }
        try Task.checkCancellation()

        try? FileManager.default.removeItem(at: modelURLOnDisk)
        try FileManager.default.moveItem(at: staging, to: modelURLOnDisk)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    /// Size + SHA-256 check, streamed so the 167 MiB file is never
    /// held in memory. Runs off the main actor.
    private nonisolated static func verifyModelFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: UInt64 = 0
        while true {
            let chunk: Data
            do {
                guard let data = try handle.read(upToCount: 1 << 20),
                      !data.isEmpty else { break }
                chunk = data
            } catch {
                return false
            }
            total += UInt64(chunk.count)
            hasher.update(data: chunk)
        }
        guard total == expectedBytes else { return false }
        let digest = hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
        return digest == expectedSHA256
    }

    // MARK: - Transcription

    /// Transcribe a recorded WAV file (both inputs write 16 kHz mono
    /// PCM16). Returns nil when the model is not downloaded, the
    /// route is off, the file is not in the expected format, the
    /// engine fails, or nothing was heard.
    func transcribe(fileURL: URL) async -> String? {
        guard available else { return nil }
        let modelPath = modelURLOnDisk.path
        let samples = await Task.detached(priority: .userInitiated) {
            Self.pcm16kFloatSamples(from: fileURL)
        }.value
        guard let samples, !samples.isEmpty else { return nil }
        guard let text = await engine.transcribe(
            modelPath: modelPath, samples: samples)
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

/// Serializes all FFI calls on one queue: the handle must not be used
/// concurrently or freed mid-transcription, and the blocking
/// transcribe call must stay off the main thread.
private final class HaasEngineBox: @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "com.yachiyo.ringapp.haas", qos: .userInitiated)
    /// Only touched on `queue`.
    private var handle: OpaquePointer?

    func transcribe(modelPath: String, samples: [Float]) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if handle == nil {
                    handle = haas_load(modelPath)
                }
                guard let handle else {
                    continuation.resume(returning: nil)
                    return
                }
                guard let cText = haas_transcribe(
                    handle, samples, samples.count)
                else {
                    continuation.resume(returning: nil)
                    return
                }
                let text = String(cString: cText)
                haas_free_string(cText)
                continuation.resume(returning: text)
            }
        }
    }

    /// Drop the loaded model after any in-flight transcription.
    func unload() {
        queue.async { [self] in
            if let handle { haas_free(handle) }
            handle = nil
        }
    }

    /// Drop the loaded model and wait until that has happened (used
    /// before deleting the model file).
    func unloadAndWait() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let handle { haas_free(handle) }
                handle = nil
                continuation.resume()
            }
        }
    }
}

/// URLSession download delegate: reports progress and moves the
/// finished temporary file to the staging path synchronously (the
/// temporary file is deleted when the delegate callback returns).
private final class HaasDownloadDelegate: NSObject,
    URLSessionDownloadDelegate, @unchecked Sendable {
    private let stagingURL: URL
    private let onProgress: @Sendable (Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?

    init(stagingURL: URL, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.stagingURL = stagingURL
        self.onProgress = onProgress
    }

    func run(task: URLSessionDownloadTask) async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            task.resume()
        }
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
            try? FileManager.default.removeItem(at: stagingURL)
            try FileManager.default.moveItem(at: location, to: stagingURL)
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
        // HTTP errors still "finish" the download with an error page
        // as the body; the size/SHA-256 check would catch it, but
        // fail here with a clearer path.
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
