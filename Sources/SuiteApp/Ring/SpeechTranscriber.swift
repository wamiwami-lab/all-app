import Foundation
import Speech

enum TranscriberError: LocalizedError {
    case unavailable
    case notAuthorized

    var errorDescription: String? {
        switch self {
        case .unavailable: return "音声認識がこの端末で利用できません。"
        case .notAuthorized: return "音声認識の許可がありません。設定で許可してください。"
        }
    }
}

/// Japanese speech-to-text via the Speech framework (ja-JP).
///
/// Design decision (2026-12-04): start with the on-device / Apple-server
/// recognizer — no API key in the app and no extra latency. If accuracy is
/// not enough, transcription can later move behind the K70 bridge (OpenAI
/// transcription, same as the Echo) without changing the call sites: this
/// class is the only place that knows how transcription happens.
/// Holds the in-flight recognition task so cancellation can reach it
/// even when the cancel lands before the task is created.
private final class RecognitionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _task: SFSpeechRecognitionTask?
    private var _cancelled = false
    var resume: ((Result<String, Error>) -> Void)?

    var task: SFSpeechRecognitionTask? {
        get { lock.lock(); defer { lock.unlock() }; return _task }
        set { lock.lock(); defer { lock.unlock() }; _task = newValue }
    }
    var cancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return _cancelled
    }
    func cancel() {
        lock.lock()
        _cancelled = true
        let task = _task
        let resume = resume
        lock.unlock()
        task?.cancel()
        resume?(.failure(CancellationError()))
    }
}

/// Holds only an immutable SFSpeechRecognizer (a thread-safe API
/// object); each call builds its own request/task. Called from the
/// @MainActor app state under Swift 6 checking.
final class SpeechTranscriber: @unchecked Sendable {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ja-JP"))

    static func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    static var authorizationStatus: SFSpeechRecognizerAuthorizationStatus {
        SFSpeechRecognizer.authorizationStatus()
    }

    /// Transcribe a recorded audio file (the microphone input writes
    /// 16 kHz mono WAV) and return the final transcript.
    func transcribe(fileURL: URL) async throws -> String {
        guard Self.authorizationStatus == .authorized else {
            throw TranscriberError.notAuthorized
        }
        guard let recognizer, recognizer.isAvailable else {
            throw TranscriberError.unavailable
        }
        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.shouldReportPartialResults = false
        // requiresOnDeviceRecognition stays false: server-assisted
        // recognition gives better Japanese accuracy when online.

        // Cancellation-aware: in the parallel auto route the loser is
        // cancelled once the other recognizer returns a result, and the
        // recognition task must actually stop instead of running on.
        let taskBox = RecognitionTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // The recognition handler can fire more than once; resume once.
                let lock = NSLock()
                var resumed = false
                func resumeOnce(_ result: Result<String, Error>) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(with: result)
                }
                taskBox.resume = resumeOnce
                taskBox.task = recognizer.recognitionTask(with: request) { result, error in
                    if let error {
                        resumeOnce(.failure(error))
                        return
                    }
                    guard let result, result.isFinal else { return }
                    resumeOnce(.success(result.bestTranscription.formattedString))
                }
                if taskBox.cancelled {
                    taskBox.task?.cancel()
                    resumeOnce(.failure(CancellationError()))
                }
            }
        } onCancel: {
            taskBox.cancel()
        }
    }
}
