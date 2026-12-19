import AVFoundation
import Foundation

/// Offline chorus matching the production tts-effect proxy
/// (tts-effect-proxy.mjs Chorus class): base 12 ms, depth 6 ms,
/// LFO 0.3 Hz, wet 0.9, feedback 0.25, hard clip at +/-1.
/// The voice clone reproduces timbre but not the effect, so the
/// effect is applied to the synthesized WAV before playback.
enum ChorusEffect {
    static let baseMs = 12.0
    static let depthMs = 6.0
    static let rateHz = 0.3
    static let wet = 0.9
    static let feedback = 0.25

    /// Returns a temporary WAV URL with chorus applied, or nil on failure
    /// (caller falls back to the original file).
    static func processedURL(for url: URL) -> URL? {
        do {
            let input = try AVAudioFile(forReading: url)
            let format = input.processingFormat
            let frames = AVAudioFrameCount(input.length)
            guard frames > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
            else { return nil }
            try input.read(into: buffer)
            guard let channels = buffer.floatChannelData else { return nil }
            let count = Int(buffer.frameLength)
            for channel in 0..<Int(format.channelCount) {
                process(channels[channel], count: count, sampleRate: format.sampleRate)
            }
            let outURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("chorus-\(UUID().uuidString).wav")
            let output = try AVAudioFile(forWriting: outURL, settings: format.settings)
            try output.write(from: buffer)
            return outURL
        } catch {
            return nil
        }
    }

    /// Applies the chorus to in-memory mono samples (48 kHz synthesis
    /// output) and returns the processed copy.
    static func processed(_ samples: [Float], sampleRate: Double) -> [Float] {
        var copy = samples
        copy.withUnsafeMutableBufferPointer { buffer in
            if let base = buffer.baseAddress {
                process(base, count: buffer.count, sampleRate: sampleRate)
            }
        }
        return copy
    }

    private static func process(_ samples: UnsafeMutablePointer<Float>, count: Int, sampleRate: Double) {
        let maxDelay = Int(ceil(((baseMs + depthMs) / 1000) * sampleRate)) + 4
        var line = [Float](repeating: 0, count: maxDelay)
        var write = 0
        var phase = 0.0
        let phaseInc = (2 * Double.pi * rateHz) / sampleRate
        for i in 0..<count {
            let x = Double(samples[i])
            let delaySamples = ((baseMs + depthMs * sin(phase)) / 1000) * sampleRate
            phase += phaseInc
            var readPos = Double(write) - delaySamples
            readPos = readPos.truncatingRemainder(dividingBy: Double(maxDelay))
            if readPos < 0 { readPos += Double(maxDelay) }
            let i0 = Int(floor(readPos))
            let i1 = (i0 + 1) % maxDelay
            let frac = Float(readPos - Double(i0))
            let delayed = line[i0] * (1 - frac) + line[i1] * frac
            line[write] = Float(x) + Float(feedback) * delayed
            write = (write + 1) % maxDelay
            var y = x + wet * Double(delayed)
            if y > 1 { y = 1 } else if y < -1 { y = -1 }
            samples[i] = Float(y)
        }
    }
}
