import Foundation

/// One completed exchange with the bridge (real or mock).
struct BridgeResponse {
    let replyText: String
    /// Raw PCM audio of the reply (24 kHz / 16-bit / mono), base64-encoded,
    /// when the bridge synthesized it with the JARVIS TTS route.
    let audioBase64: String?
    /// True when this is the built-in mock (bridge unreachable / not built).
    let isMock: Bool
}

/// Client for the K70 bridge (async start + polling).
///
/// The Muse turn takes about two minutes, which is far too long to hold
/// one HTTP request open on a phone: iOS suspends the app when the user
/// switches away, and the connection dies. So the bridge API is:
///
///   POST {baseURL}/turn        { "text": "<utterance>" }
///     -> 202 { "turnId": "<id>" }        (409 while another turn runs)
///   GET  {baseURL}/result/<turnId>
///     -> { "status": "pending" }
///      | { "status": "done",  "replyText": "...", "audioBase64": "..." }
///      | { "status": "error", "error": "..." }
///
/// Results are kept server-side for 15 minutes, so polling can pause while
/// the app is backgrounded and resume on return. The mock fallback is used
/// only when the bridge cannot be reached at all, the turn errors, or the
/// wait exceeds the deadline.
/// Stateless apart from UserDefaults reads and URLSession.shared, both
/// safe to use from any isolation domain; called from the @MainActor
/// app state under Swift 6 checking.
final class BridgeClient: @unchecked Sendable {
    /// UserDefaults key for the user-editable bridge base URL.
    static let urlDefaultsKey = "bridgeURL"

    init() {
        Self.migrateLegacyDefaultIfNeeded()
    }

    /// The bridge is always reached over Tailscale now. If the saved URL
    /// is still the old LAN default (which only worked on home Wi-Fi),
    /// rewrite it to the tailnet default so existing installs switch
    /// over without a manual edit. Any other saved value is a manual
    /// override and is respected as-is.
    static func migrateLegacyDefaultIfNeeded() {
        guard let saved = UserDefaults.standard.string(forKey: urlDefaultsKey)
        else { return }
        var trimmed = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        if trimmed == RingConfig.legacyDefaultBridgeURLString {
            UserDefaults.standard.set(
                RingConfig.defaultBridgeURLString, forKey: urlDefaultsKey)
        }
    }

    var configuredURL: URL? {
        let raw = UserDefaults.standard.string(forKey: Self.urlDefaultsKey)
            ?? RingConfig.defaultBridgeURLString
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return url
    }

    private struct StartResponse: Decodable {
        let turnId: String
    }

    private struct ResultResponse: Decodable {
        let status: String
        let replyText: String?
        let audioBase64: String?
        let error: String?
    }

    /// Start a turn on the bridge. Returns the turnId, or nil when the
    /// bridge is unreachable. A 409 (previous turn still running) is
    /// retried for a while before giving up.
    func startTurn(text: String) async -> String? {
        guard let base = configuredURL else { return nil }
        for attempt in 0..<8 {
            do {
                var request = URLRequest(url: base.appendingPathComponent("turn"))
                request.httpMethod = "POST"
                request.timeoutInterval = 20
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: ["text": text])
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else { return nil }
                if http.statusCode == 202 {
                    return try JSONDecoder().decode(StartResponse.self, from: data).turnId
                }
                if http.statusCode == 409 && attempt < 7 {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    continue
                }
                return nil
            } catch {
                return nil
            }
        }
        return nil
    }

    /// Poll the bridge until the turn finishes or the deadline passes.
    /// Individual poll failures (including the app having been suspended)
    /// are retried, never fatal. Returns nil on error status or timeout;
    /// the caller may re-enter with the same turnId to keep waiting.
    func pollResult(turnId: String, deadline: Date) async -> BridgeResponse? {
        guard let base = configuredURL else { return nil }
        let url = base.appendingPathComponent("result").appendingPathComponent(turnId)
        while Date() < deadline {
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 15
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    let decoded = try JSONDecoder().decode(ResultResponse.self, from: data)
                    switch decoded.status {
                    case "done":
                        guard let reply = decoded.replyText else { return nil }
                        return BridgeResponse(
                            replyText: reply,
                            audioBase64: decoded.audioBase64,
                            isMock: false
                        )
                    case "error":
                        return nil
                    default:
                        break // pending: keep polling
                    }
                }
            } catch {
                // Transient (suspension, network blip): keep polling.
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { return nil }
        }
        return nil
    }

    private struct STTResponse: Decodable {
        let text: String
    }

    /// Transcribe a recorded WAV via the bridge's Kanaria STT relay
    /// (POST /stt). Far more robust in station noise than the on-device
    /// recognizer, which often detects no speech at all there. Returns
    /// nil when the bridge/Kanaria is unreachable or heard nothing; the
    /// caller then falls back to iOS Speech.
    func transcribe(fileURL: URL) async -> String? {
        guard let base = configuredURL,
              let wav = try? Data(contentsOf: fileURL), !wav.isEmpty
        else { return nil }
        do {
            var request = URLRequest(url: base.appendingPathComponent("stt"))
            request.httpMethod = "POST"
            request.timeoutInterval = 60
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(
                withJSONObject: ["audioBase64": wav.base64EncodedString()])
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200 else { return nil }
            let text = try JSONDecoder().decode(STTResponse.self, from: data)
                .text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch {
            return nil
        }
    }

    static func mock(for text: String) -> BridgeResponse {
        let excerpt = String(text.prefix(40))
        return BridgeResponse(
            replyText: "ブリッジ未接続のためモック応答です。『\(excerpt)』と聞きました。",
            audioBase64: nil,
            isMock: true
        )
    }
}
