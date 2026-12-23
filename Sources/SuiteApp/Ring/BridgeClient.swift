import Foundation

/// One completed exchange with the bridge (real or mock).
struct BridgeResponse {
    let replyText: String
    /// Raw PCM audio of the reply (24 kHz / 16-bit / mono), base64-encoded.
    /// Always nil in practice since 2026-12-23: the K70 JARVIS-audio
    /// fallback route was removed by user decision (stage 3 of the
    /// latency work), and the bridge's /result never embedded audio
    /// anyway. The field stays so ReplyPlayer's PCM branch and the
    /// persisted history format keep their shape.
    let audioBase64: String?
    /// True when this is the built-in mock (bridge unreachable / not built).
    let isMock: Bool
    /// Bridge turn id, when this response came from a real turn.
    let turnId: String?
}

/// Outcome of one polling run (see BridgeClient.pollResult). The cases
/// are kept distinct because the caller must react differently to each:
/// a chunk that merely timed out means "keep waiting for the same
/// turn", while a bridge-reported error means the turn itself failed.
enum PollOutcome {
    /// The turn finished; here is the reply.
    case response(BridgeResponse)
    /// The bridge reported the turn itself as failed (status "error").
    case turnError
    /// The deadline passed with the turn still pending (or the bridge
    /// temporarily unreachable). The turn may still finish; results
    /// are kept server-side for 15 minutes.
    case timedOut
    /// The polling task was cancelled (e.g. suspension teardown).
    case cancelled
}

/// Client for the K70 bridge (async start + polling).
///
/// The Muse turn takes about two minutes, which is far too long to hold
/// one HTTP request open on a phone: iOS suspends the app when the user
/// switches away, and the connection dies. So the bridge API is:
///
///   POST {baseURL}/turn        { "text": "<utterance>",
///                                "persona": "jarvis" | "yachiyo" }
///     -> 202 { "turnId": "<id>" }        (409 while another turn runs)
///     The bridge prepends the persona marker (【声:ジャービス】 /
///     【声:ヤチヨ】) to the text it forwards to Muse, so the reply
///     personality follows the selected voice. Omitting "persona"
///     (old builds) forwards the text unmarked.
///   GET  {baseURL}/result/<turnId>?wait=25&since=N
///     -> { "status": "pending", "partialText": "..." }
///      | { "status": "done",  "replyText": "...", "audioStatus": "none" }
///      | { "status": "error", "error": "..." }
///     The wait query asks the bridge to hold the request open for up
///     to 25 s and return as soon as the turn leaves "pending" (long
///     poll, stage 1 of the 2026-12-23 latency work); a turn still
///     pending after the wait returns "pending" as before. Since
///     stage 2/3 the bridge follows the reply on the gadget service's
///     event stream, so a pending result also carries "partialText"
///     (the reply accumulated so far), and the wait additionally
///     returns as soon as the partial grows past the "since"
///     character count — the caller can start speaking complete
///     sentences while Muse is still generating.
///
/// Results are kept server-side for 15 minutes, so polling can pause while
/// the app is backgrounded and resume on return. The mock fallback is used
/// only when a turn cannot be started at all (bridge unreachable at send
/// time). Once a turn exists, the caller waits for the real reply and
/// never falls back to the mock (2026-12-20 fix).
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
        let partialText: String?
        let audioBase64: String?
        let error: String?
    }

    /// Start a turn on the bridge. Returns the turnId, or nil when the
    /// bridge is unreachable. A 409 (previous turn still running) is
    /// retried for a while before giving up.
    func startTurn(text: String, persona: VoicePersona) async -> String? {
        guard let base = configuredURL else { return nil }
        for attempt in 0..<8 {
            do {
                var request = URLRequest(url: base.appendingPathComponent("turn"))
                request.httpMethod = "POST"
                request.timeoutInterval = 20
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: [
                    "text": text, "persona": persona.bridgeValue])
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

    /// Wait for the turn's result using long polling (stage 1,
    /// 2026-12-23): each request asks the bridge to hold it open for
    /// up to 25 s (?wait=25) and returns the moment the turn finishes,
    /// so one request gets one response and the loop repeats until
    /// the deadline. This replaces the old 1.5 s interval polling,
    /// which added up to 1.5 s of pure waiting after the reply landed.
    /// Individual request failures (including the app having been
    /// suspended) are retried, never fatal. The outcome distinguishes
    /// "the turn failed" (.turnError) from "this waiting chunk ran out
    /// of time" (.timedOut): the caller may re-enter with the same
    /// turnId to keep waiting, and must not treat a timeout as a
    /// failed turn.
    ///
    /// Stage 3: `onPartial` is invoked with the reply text accumulated
    /// so far whenever a pending result carries a longer partialText
    /// than the previous one. The bridge counts characters in Unicode
    /// code points for its "since" wakeup; for the Japanese replies
    /// this carries, that matches String.count except for exotic
    /// grapheme clusters, and a mismatch only shifts a wakeup — the
    /// string comparison here is what actually dedups.
    func pollResult(turnId: String, deadline: Date,
                    onPartial: (@Sendable (String) -> Void)? = nil
    ) async -> PollOutcome {
        guard let base = configuredURL else { return .timedOut }
        guard var components = URLComponents(
            url: base.appendingPathComponent("result").appendingPathComponent(turnId),
            resolvingAgainstBaseURL: false) else { return .timedOut }
        var lastPartial = ""
        while Date() < deadline {
            // Cap the hold at the remaining chunk time so a single
            // long poll does not overshoot the caller's deadline by
            // a full 25 s.
            let remaining = deadline.timeIntervalSinceNow
            let waitSeconds = min(25.0, max(0.0, remaining))
            components.queryItems = [
                URLQueryItem(name: "wait", value: String(format: "%.0f", waitSeconds)),
                URLQueryItem(name: "since", value: String(lastPartial.count))
            ]
            guard let url = components.url else { return .timedOut }
            do {
                var request = URLRequest(url: url)
                // The bridge may hold this request for the full wait,
                // so the per-request timeout must comfortably exceed
                // it (URLSession.shared's own defaults stay untouched).
                request.timeoutInterval = waitSeconds + 10
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode == 404 {
                    // The bridge has no such turn (it restarted and
                    // lost its in-memory results, or the result aged
                    // out): waiting cannot bring it back, so fail the
                    // turn now instead of polling an empty slot until
                    // the caller's 15-minute deadline. A turnId is
                    // registered before its POST returns, so a 404 is
                    // never a "not yet" race.
                    return .turnError
                }
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    let decoded = try JSONDecoder().decode(ResultResponse.self, from: data)
                    switch decoded.status {
                    case "done":
                        guard let reply = decoded.replyText else { return .turnError }
                        return .response(BridgeResponse(
                            replyText: reply,
                            audioBase64: decoded.audioBase64,
                            isMock: false,
                            turnId: turnId
                        ))
                    case "error":
                        return .turnError
                    default:
                        // Pending: surface a grown partial reply, then
                        // long-poll again (the wait may have returned
                        // early precisely because the partial grew).
                        if let partial = decoded.partialText,
                           !partial.isEmpty, partial != lastPartial {
                            lastPartial = partial
                            onPartial?(partial)
                        }
                    }
                }
            } catch {
                // Transient (suspension, network blip): brief pause so
                // a fast-failing network does not spin, then retry
                // until the deadline.
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if waitSeconds < 1 {
                // Sub-second remainder: the rounded wait is 0 and the
                // bridge answers at once; do not spin until the deadline.
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if Task.isCancelled { return .cancelled }
        }
        return .timedOut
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
            isMock: true,
            turnId: nil
        )
    }
}

// CI re-trigger (2026-12-23): previous run failed on hosted runner acquisition, no behavior change.
// CI re-trigger 2 (2026-12-23): hosted runner acquisition failed again, no behavior change.
