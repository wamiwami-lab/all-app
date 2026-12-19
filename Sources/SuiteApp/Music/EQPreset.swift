import Foundation

/// The user's "perfect" EQ preset (vocal-forward + strong bass), mirrored
/// from ~/workspace/echo-home/eq-presets/perfect.json (saved 2026-11-14).
/// For iPhone-side players the established output gain is -11 dB
/// (the preset file itself carries -6 dB for the other players).
enum EQPreset {
    static let name = "perfect"
    static let outputGainIPhone: Double = -11.0

    /// (type, frequency Hz, gain dB, Q) — values verbatim from perfect.json.
    static let bands: [(String, Double, Double, Double)] = [
        ("peak", 31, 9.5, 2.0),
        ("peak", 44, 9.5, 2.8),
        ("peak", 63, 9.0, 2.8),
        ("peak", 88, 8.5, 2.8),
        ("peak", 125, 7.0, 2.8),
        ("peak", 175, 4.5, 2.8),
        ("peak", 250, -1.0, 2.8),
        ("peak", 350, -3.5, 2.8),
        ("peak", 500, -3.0, 2.8),
        ("peak", 700, -1.5, 2.8),
        ("peak", 1000, 2.5, 2.8),
        ("peak", 1400, 4.5, 2.8),
        ("peak", 2000, 6.0, 2.8),
        ("peak", 2800, 7.5, 2.8),
        ("peak", 4000, 8.0, 2.8),
        ("peak", 5600, 5.5, 2.8),
        ("peak", 8000, 6.0, 2.8),
        ("peak", 16000, 6.5, 2.0),
    ]

    /// Build a full DSP config for `playerID` by taking the player's current
    /// config (fetched via MAClient.dspConfig) and replacing/adding the
    /// parametric EQ with this preset. Other filter types are preserved.
    /// `gains` overrides the per-band gains (the user's slider values
    /// from EQSettings); frequencies and Q stay from the preset.
    static func config(current: JSONValue, outputGain: Double = outputGainIPhone,
                       gains: [Double]? = nil) -> JSONValue {
        var filters: [JSONValue] = []
        if let existing = current["filters"]?.array {
            filters = existing.filter { $0["type"]?.string != "parametric_eq" }
        }
        let bandObjs: [JSONValue] = bands.enumerated().map { (i, band) in
            let (type, freq, gain, q) = band
            return .object([
                "type": .string(type),
                "frequency": .number(freq),
                "gain": .number(gains.flatMap { i < $0.count ? $0[i] : nil } ?? gain),
                "q": .number(q),
            ])
        }
        filters.append(.object([
            "type": .string("parametric_eq"),
            "enabled": .bool(true),
            "bands": .array(bandObjs),
        ]))
        return .object([
            "enabled": .bool(true),
            "filters": .array(filters),
            "input_gain": current["input_gain"] ?? .number(0),
            "output_gain": .number(outputGain),
            "preset_id": current["preset_id"] ?? .null,
        ])
    }
}
