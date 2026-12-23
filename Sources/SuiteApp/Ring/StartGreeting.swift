import AVFoundation
import Foundation

/// Pre-synthesized Jarvis greetings for intent-started turns
/// (user decision 2026-12-24).
///
/// The user's Lock Screen flow is: Bose long-press -> Siri ->
/// "ジャービス" Vocal Shortcut -> BackgroundTalkIntent. Siri's own
/// voice would be the only spoken feedback before the microphone
/// opens, so instead the app plays one of these short Jarvis-voice
/// acknowledgements first and starts recording only after playback
/// finishes (the greeting is never part of the recording).
///
/// The files were synthesized with the same irodori-cpu Jarvis
/// pipeline as the Echo TTS (PDD4, jarvis.voice.gguf, VM
/// 127.0.0.1:55230 /v1/audio/speech) and are bundled as m4a
/// resources. Playback goes through ReplyPlayer's float-sample
/// path, the same one the Irodori replies use, at rate 1.
enum StartGreeting {
    static let defaultsKey = "ringStartGreetingEnabled"

    /// Default on; Settings can turn it off.
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
    }

    private static let resourceNames = [
        "greeting-1", "greeting-2", "greeting-3", "greeting-4",
    ]

    /// One random greeting decoded to mono float samples, or nil
    /// when the resource is missing/unreadable (the caller then
    /// starts recording immediately — the greeting never blocks a
    /// turn).
    static func randomSamples() -> (samples: [Float], sampleRate: Double)? {
        guard let name = resourceNames.randomElement(),
              let url = Bundle.main.url(forResource: name, withExtension: "m4a"),
              let file = try? AVAudioFile(forReading: url) else {
            return nil
        }
        let format = file.processingFormat
        let frames = AVAudioFrameCount(file.length)
        guard frames > 0,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format, frameCapacity: frames),
              (try? file.read(into: buffer)) != nil,
              let channel = buffer.floatChannelData else {
            return nil
        }
        let samples = Array(UnsafeBufferPointer(
            start: channel[0], count: Int(buffer.frameLength)))
        guard !samples.isEmpty else { return nil }
        return (samples, format.sampleRate)
    }
}
