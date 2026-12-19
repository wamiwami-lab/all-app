import Foundation

/// User-adjustable EQ band gains, edited with the Soundcore-style
/// vertical sliders in EQView (added 2026-12-19 at the user's
/// request: "not numbers — sliders like the Soundcore app").
///
/// The band frequencies and Q values stay fixed from EQPreset
/// ("perfect"); only the per-band gains are user-editable. Gains
/// start at the perfect preset, persist in UserDefaults across
/// launches, and feed BOTH playback routes:
/// - direct route: DirectPlayer applies them live to its
///   AVAudioUnitEQ (wired in MusicAppState.init),
/// - MA route: MusicAppState.applyEQToPlayer() sends them to the MA
///   player's DSP config as a parametric_eq.
@MainActor
final class EQSettings: ObservableObject {
    /// Slider range per band (dB). The perfect preset's own gains
    /// sit between -3.5 and +9.5, so ±15 leaves headroom both ways
    /// without letting a single band run away.
    static let gainRange: ClosedRange<Double> = -15...15

    private static let key = "musicapp.eqBandGains.v1"

    @Published private(set) var gainsDb: [Double]

    init() {
        let preset = EQPreset.bands.map { $0.2 }
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([Double].self, from: data),
           saved.count == preset.count {
            gainsDb = saved.map { Self.clamp($0) }
        } else {
            gainsDb = preset
        }
    }

    /// True when the sliders differ from the "perfect" preset.
    var isCustomized: Bool {
        gainsDb != EQPreset.bands.map { $0.2 }
    }

    func setGain(band index: Int, db: Double) {
        guard gainsDb.indices.contains(index) else { return }
        let v = Self.clamp(db)
        guard v != gainsDb[index] else { return }
        gainsDb[index] = v
        persist()
    }

    func resetToPerfect() {
        gainsDb = EQPreset.bands.map { $0.2 }
        persist()
    }

    func flatten() {
        gainsDb = Array(repeating: 0, count: gainsDb.count)
        persist()
    }

    private static func clamp(_ db: Double) -> Double {
        min(max(db, gainRange.lowerBound), gainRange.upperBound)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(gainsDb) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}
