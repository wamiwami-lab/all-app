import Foundation

/// Static defaults for RingApp.
///
/// The bridge is a thin HTTP service on the home server K70, in front of
/// the musegadget resident service. It is always reached over Tailscale
/// (owner decision 2026-12-13), so the same address works at home and
/// away as long as Tailscale is on. When the bridge cannot be reached,
/// calls fail over to the mock response in BridgeClient so the full
/// pipeline (record -> transcribe -> send -> speak) can still be
/// exercised.
enum RingConfig {
    /// Default bridge base URL (K70's tailnet address). Port 55227 is
    /// reserved for the ring bridge (55225 = music relay, 55226 = camera
    /// relay). The user can override this in Settings.
    static let defaultBridgeURLString = "http://100.100.226.11:55227"

    /// The previous default (home LAN address). Devices that still have
    /// this exact value saved are migrated to the tailnet default on
    /// launch; any other saved value is treated as a manual override
    /// and left alone.
    static let legacyDefaultBridgeURLString = "http://192.168.11.100:55227"
}
