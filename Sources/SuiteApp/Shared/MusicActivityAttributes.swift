import ActivityKit
import Foundation

/// Live Activity payload for direct-route playback: a pixel-art
/// Yachiyo in the Dynamic Island (singing while playing, idle and
/// blinking while paused) next to the track's REAL waveform, which
/// the K70 relay serves as whole-track peaks. Shared verbatim by the
/// app (which publishes) and the widget extension (which renders).
struct MusicActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var isPlaying: Bool
        /// While playing: the wall-clock moment at which the track
        /// position was 0, so the widget derives the live position
        /// from the current time without further updates. A fixed
        /// epoch placeholder while paused (position is frozen).
        var startedAt: Date
        /// While paused: the frozen playback position in seconds.
        var frozenElapsed: Double
        var duration: Double
        /// Whole-track waveform peaks, 0...255 (240 values from the
        /// relay; empty until the fetch lands).
        var peaks: [Int]
        /// Dynamic Island rotation image index (1...50): the
        /// widget's compact leading and minimal regions show the
        /// matching illustration from the widget's embedded
        /// base64 image data (RotationImageData*.swift). The
        /// app re-picks it at random every 5-15 s for as long as
        /// the activity lives (playing or paused), never repeating
        /// the current value. 0 means "no pick yet" and the widget
        /// treats it as 1 (rot-01). The field itself is older - it
        /// selected the animfx frame back when the app drove the
        /// animation with pushed updates - and is reused so the
        /// payload shape stays unchanged.
        var frameIndex: Int

        /// Playback position at `date`.
        func elapsed(at date: Date) -> Double {
            guard duration > 0 else { return 0 }
            if isPlaying {
                return min(duration, max(0, date.timeIntervalSince(startedAt)))
            }
            return min(duration, max(0, frozenElapsed))
        }

        /// `count` peak values sampled around the current position,
        /// for the compact island's mini waveform.
        func windowPeaks(at date: Date, count: Int) -> [Int] {
            guard !peaks.isEmpty, duration > 0 else {
                return Array(repeating: 0, count: count)
            }
            let frac = elapsed(at: date) / duration
            let center = frac * Double(peaks.count - 1)
            let half = Double(count) / 2
            return (0..<count).map { i in
                let idx = Int((center - half + Double(i)).rounded())
                return peaks[min(peaks.count - 1, max(0, idx))]
            }
        }

        /// `count` peak values spread over the whole track, for the
        /// expanded island's full waveform.
        func fullPeaks(count: Int) -> [Int] {
            guard !peaks.isEmpty else { return Array(repeating: 0, count: count) }
            return (0..<count).map { i in
                peaks[min(peaks.count - 1, i * peaks.count / count)]
            }
        }
    }
}
