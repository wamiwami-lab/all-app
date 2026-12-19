import AVFoundation
import Foundation
import SendspinKit

/// Wraps SendspinKit: this app registers itself as a Sendspin *player*
/// (plus controller/metadata roles) against the Music Assistant server, so
/// audio plays on the iPhone itself.
///
/// Compatibility notes (verified against the SendspinKit v1.0.1 sources and
/// the first GitHub Actions build log, 2026-11-18):
///  - The resolved library is SendspinKit **1.0.1**. Its public API is the
///    older one: `SendspinClient(clientId:name:roles:playerConfig:)`,
///    `events` is an `AsyncStream` *property*, and there is no
///    `SendspinDevice` / pairing-storage type (that API only exists in
///    newer, unreleased revisions — using it caused the first build's
///    "cannot find type 'SendspinDevice'" errors).
///  - MA 2.10.12's Sendspin server speaks protocol version 1 and accepts
///    connections without pairing (guest / legacy access) — verified live
///    from a script probe client, not yet from this app.
///  - UNVERIFIED: whether this client's session activation completes
///    against MA 2.10.12 on a real device. First real test happens after
///    the SideStore install.
@MainActor
final class SendspinService: ObservableObject {
    @Published var isConnected = false
    @Published var statusText = "未接続"
    @Published var nowPlayingTitle: String?
    @Published var nowPlayingArtist: String?

    private var client: SendspinClient?
    private var eventTask: Task<Void, Never>?

    /// The name this app announces; Music Assistant shows it as the player
    /// name, and MusicAppState matches the MA player by this name.
    static let clientName = "MusicApp iPhone"

    /// Stable client id, generated once and kept in UserDefaults. MA keys
    /// the player registration to this id, so it must not change between
    /// launches.
    private static var clientId: String {
        let key = "musicapp.sendspin.clientId"
        if let existing = UserDefaults.standard.string(forKey: key) {
            return existing
        }
        let generated = "musicapp-" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    /// SendspinKit renders through AudioQueue but never touches the audio
    /// session, so without this the app inherits the default ambient
    /// category and the hardware silent switch mutes playback. The
    /// .playback category ignores the silent switch and keeps background
    /// audio (the app declares the audio background mode).
    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            // Non-fatal: playback may still work, just subject to the
            // silent switch. Surface nothing; the stream state is separate.
        }
        observeInterruptions()
    }

    private var interruptionObserver: NSObjectProtocol?

    /// When another app (a video, a call) interrupts the audio session
    /// and the interruption ends, iOS leaves our session inactive and
    /// playback stays silent even though the stream is alive. Reactivate
    /// the session when the system says we may resume.
    private func observeInterruptions() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw),
                  type == .ended else { return }
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            guard AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume) else { return }
            Task { @MainActor in
                try? AVAudioSession.sharedInstance().setActive(true)
                _ = self
            }
        }
    }

    func connect(host: String) async {
        activateAudioSession()
        // Never stack a second client on top of a stale one (e.g. after a
        // background suspension); the clientId is stable, so MA treats the
        // new connection as the same player.
        if client != nil { disconnect() }
        do {
            let playerConfig = try PlayerConfiguration(
                // Start-of-track tuning (2026-11-19): with a zero static
                // delay and a 1 MB buffer, playback began before the clock
                // sync settled, and the sync correction audibly bent the
                // pitch for the first seconds of every track (with a
                // reanchor jump mid-way). A static delay and a much deeper
                // buffer fixed most of that.
                //
                // Format preference history: FLAC first originally; Opus
                // first was tried against dropouts (2026-11-19), but the
                // user heard a faint noise on Opus — MA re-encodes the
                // already lossy YouTube Music source a second time, which
                // FLAC avoids entirely. Back to FLAC first (2026-11-20),
                // with the static delay raised 1000 → 2000 ms instead, so
                // the deeper playout cushion absorbs network jitter (the
                // dropouts' likely cause, especially over Tailscale).
                //
                // Static delay raised 2000 → 5000 ms (2026-11-24): MA logs
                // showed multi-second send stalls (up to 8.5 s) on the
                // Tailscale-routed socket during long sessions; the stalls
                // starve the clock-sync filter and trigger correction
                // bursts heard as faint noise. A deeper initial cushion
                // gives late chunks more room to land before their play
                // time. Trade-off: track starts/skips take longer to sound.
                // 5000 is the kit's maximum (it validates 0–5000 ms and
                // refuses the connection above that).
                bufferCapacity: 8_388_608,
                supportedFormats: [
                    try AudioFormatSpec(codec: .flac, channels: 2, sampleRate: 48_000, bitDepth: 16),
                    try AudioFormatSpec(codec: .opus, channels: 2, sampleRate: 48_000, bitDepth: 16),
                    try AudioFormatSpec(codec: .pcm, channels: 2, sampleRate: 48_000, bitDepth: 16),
                ],
                initialStaticDelayMs: 5000
            )
            let client = try SendspinClient(
                clientId: Self.clientId,
                name: Self.clientName,
                roles: [.playerV1, .controllerV1, .metadataV1],
                playerConfig: playerConfig
            )
            self.client = client
            startEventLoop(client)
            // MA's Sendspin server for external clients listens on 8927.
            // (The /sendspin path on 8095 is reserved for MA's built-in
            // web player and rejects other clients.)
            let url = URL(string: "ws://\(host):8927/sendspin")!
            try await client.connect(to: url)
            isConnected = true
            statusText = "接続済み"
        } catch {
            statusText = "接続エラー: \(error.localizedDescription)"
            isConnected = false
        }
    }

    func disconnect() {
        eventTask?.cancel()
        eventTask = nil
        if let client {
            Task { await client.disconnect() }
        }
        client = nil
        isConnected = false
        statusText = "未接続"
    }

    private func startEventLoop(_ client: SendspinClient) {
        eventTask?.cancel()
        eventTask = Task { [weak self] in
            for await event in client.events {
                guard let self else { return }
                switch event {
                case .serverConnected(let info):
                    self.statusText = "接続済み: \(info.name)"
                    self.isConnected = true
                case .streamStarted(let format):
                    self.statusText = "再生中 (\(format.codec.rawValue) \(format.sampleRate)Hz)"
                case .metadataReceived(let metadata):
                    self.nowPlayingTitle = metadata.title
                    self.nowPlayingArtist = metadata.artist
                case .disconnected(let reason):
                    self.isConnected = false
                    self.statusText = "切断: \(reason)"
                default:
                    break
                }
            }
        }
    }
}
