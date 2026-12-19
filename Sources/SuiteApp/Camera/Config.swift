import Foundation

/// Relay endpoints. The shared token is entered in Settings and kept in the Keychain (TokenStore).
///
/// The relay runs on the home server (K70). The tailnet address works from
/// anywhere (home, library) while the iPhone's Tailscale is on; the LAN
/// address is the at-home fallback. Both are plain http, scoped by the ATS
/// exceptions in project.yml.
enum CameraConfig {
    static let relayBaseURLs: [URL] = [
        URL(string: "http://100.100.226.11:55226")!,  // K70 via Tailscale
        URL(string: "http://192.168.11.100:55226")!,  // K70 via home LAN
    ]

}
