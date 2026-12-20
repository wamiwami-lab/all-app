import Foundation

/// The reply voice persona selected in Settings (user decision
/// 2026-12-20: the three-way sampler choice - MeanFlow / PDD2 / PDD4 -
/// is replaced by exactly two voices).
///
/// Each persona bundles everything the on-device Irodori synthesis
/// needs (reference audio, sampler, seed, style/instructions) and is
/// also sent to the bridge with every turn, so the Muse side can
/// answer in the matching personality:
///   - jarvis: the bundled Jarvis reference, MeanFlow sampler, seed 11,
///     the calm butler style. Replies are expected in the JARVIS
///     register (calm, polite, first person Watashi).
///   - yachiyo: the bundled Yachiyo reference (the condition finalized
///     on 2026-12-20: ref-user3-nr3.wav, NR-H), PDD4 sampler, seed 4,
///     the bright "clear voice" instructions (s2-bright-clear).
///     Replies are expected in the Yachiyo register.
///
/// This is separate from the Echo route, where JARVIS is fixed by a
/// standing rule; the persona applies to this app's bridge turns only.
enum VoicePersona: String, CaseIterable {
    case jarvis
    case yachiyo

    static let defaultsKey = "voicePersona"

    static var current: VoicePersona {
        let raw = UserDefaults.standard.string(forKey: defaultsKey)
        return VoicePersona(rawValue: raw ?? "") ?? .jarvis
    }

    /// Japanese label used in the UI and in the bridge persona marker.
    var label: String {
        switch self {
        case .jarvis: return "ジャービス"
        case .yachiyo: return "ヤチヨ"
        }
    }

    /// Value sent to the bridge in the POST /turn body ("persona").
    var bridgeValue: String { rawValue }

    /// Marker the bridge prepends to the turn text it forwards to
    /// Muse (the Japanese "voice:" label in full-width brackets,
    /// written with unicode escapes so the literal marker characters
    /// never appear in this source file).
    var marker: String { "\u{3010}声:\(label)\u{3011}" }
}
