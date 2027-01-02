import Foundation
import os

/// Client for the K70 music relay (~/server/relay on K70, port 55225).
/// The relay resolves YouTube audio with yt-dlp and serves it as a plain
/// file; search runs on ytmusicapi without account auth. The relay lives
/// on the same host as Music Assistant, so it reuses the host setting.
final class RelayClient: Sendable {
    /// Lock-guarded so the class can stay Sendable under Swift 6
    /// (a plain mutable stored property is rejected).
    private let storage = OSAllocatedUnfairLock(initialState: "")

    var baseURL: String { storage.withLock { $0 } }

    func configure(host: String) {
        storage.withLock { $0 = "http://\(host):55225" }
    }

    var isConfigured: Bool { !baseURL.isEmpty }

    func health() async -> Bool {
        guard let url = URL(string: baseURL + "/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        return (obj["ok"] as? Bool) == true
    }

    func search(query: String) async throws -> [DirectTrack] {
        var comps = URLComponents(string: baseURL + "/search")
        comps?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps?.url else { return [] }
        let (data, _) = try await URLSession.shared.data(from: url)
        let raw = try JSONSerialization.jsonObject(with: data)
        let root = JSONValue.from(raw)
        // Results are shown exactly as the relay returns them,
        // duplicates included: the same videoId can appear on
        // several releases (single / album / compilation) under
        // different albums/artwork. A videoId de-duplication added
        // 2026-12-20 was reverted 2026-12-22 at the user's request
        // because it also removed rows they wanted to see.
        return (root["results"]?.array ?? []).compactMap { DirectTrack(relayJSON: $0) }
    }

    /// Public playlist search from the relay's /search_playlists
    /// (YouTube Music catalogue, no auth — only public playlists
    /// surface). Results open in RelayPlaylistView through their
    /// browseId, exactly like home-shelf playlists.
    func searchPlaylists(query: String) async throws -> [PlaylistSearchResult] {
        var comps = URLComponents(string: baseURL + "/search_playlists")
        comps?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps?.url else { return [] }
        let (data, _) = try await URLSession.shared.data(from: url)
        let raw = try JSONSerialization.jsonObject(with: data)
        let root = JSONValue.from(raw)
        return (root["results"]?.array ?? []).compactMap { PlaylistSearchResult(relayJSON: $0) }
    }

    /// Typing-time search suggestions from the relay's /suggest
    /// (YouTube Music suggestions, no auth). Returns [] on any
    /// failure — suggestions are a typing aid, never an error path.
    func suggest(query: String) async -> [String] {
        var comps = URLComponents(string: baseURL + "/suggest")
        comps?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps?.url else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let raw = try? JSONSerialization.jsonObject(with: data)
        else { return [] }
        let root = JSONValue.from(raw)
        return (root["suggestions"]?.array ?? []).compactMap { $0.string }
    }

    /// The relay URL the player downloads this track's audio file from.
    func trackURL(videoId: String) -> URL? {
        URL(string: "\(baseURL)/track?v=\(videoId)")
    }

    /// YouTube Music home shelves from the relay's /home. When the
    /// relay's Premium cookies are valid these are the user's own
    /// shelves (もう一度聴く etc.); otherwise generic ones. Throws on
    /// transport errors — the caller hides the section silently.
    func home() async throws -> [HomeShelf] {
        guard let url = URL(string: baseURL + "/home") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        let (data, _) = try await URLSession.shared.data(for: req)
        let raw = try JSONSerialization.jsonObject(with: data)
        let root = JSONValue.from(raw)
        return (root["shelves"]?.array ?? []).compactMap { HomeShelf(relayJSON: $0) }
    }

    /// Tracks of a YouTube Music playlist or album via the relay
    /// (for home-shelf playlist/album items, which MA does not know
    /// about). The id is the item's browseId; the relay resolves
    /// album browseIds (MPRE…) through get_album. The response shape
    /// matches /search, so tracks decode as DirectTrack.
    func playlist(id: String) async throws -> (title: String, tracks: [DirectTrack]) {
        var comps = URLComponents(string: baseURL + "/playlist")
        comps?.queryItems = [URLQueryItem(name: "id", value: id)]
        guard let url = comps?.url else { return ("", []) }
        let (data, _) = try await URLSession.shared.data(from: url)
        let raw = try JSONSerialization.jsonObject(with: data)
        let root = JSONValue.from(raw)
        let tracks = (root["tracks"]?.array ?? []).compactMap { DirectTrack(relayJSON: $0) }
        return (root["title"]?.string ?? "", tracks)
    }

    /// Radio continuation for one seed track from the relay's
    /// /radio (YouTube Music's "start radio" mix). The response
    /// shape matches /playlist, so tracks decode as DirectTrack;
    /// the relay already removed the seed itself. Returns [] on
    /// any failure — this is a background queue enrichment, so
    /// the caller just plays the original queue out.
    func radio(seedVideoId: String) async -> [DirectTrack] {
        var comps = URLComponents(string: baseURL + "/radio")
        comps?.queryItems = [URLQueryItem(name: "videoId", value: seedVideoId)]
        guard let url = comps?.url else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let raw = try? JSONSerialization.jsonObject(with: data)
        else { return [] }
        let root = JSONValue.from(raw)
        return (root["tracks"]?.array ?? []).compactMap { DirectTrack(relayJSON: $0) }
    }

    // MARK: - Remix generation (relay /remix*)

    /// Enqueue a remix generation job for a saved track. Idempotent
    /// on the relay: an existing queued/running/done job is returned
    /// as-is, a failed one is re-queued. Returns nil on transport
    /// failure (the next status refresh reconciles).
    func submitRemix(track: DirectTrack) async -> RemixJobStatus? {
        await remixPOST(path: "/remix", body: [
            "videoId": track.videoId, "title": track.title,
            "artist": track.artist,
        ])
    }

    /// Re-queue a failed remix job.
    func retryRemix(videoId: String) async -> RemixJobStatus? {
        await remixPOST(path: "/remix/retry", body: ["videoId": videoId])
    }

    private func remixPOST(path: String, body: [String: String]) async -> RemixJobStatus? {
        guard let url = URL(string: baseURL + path),
              let data = try? JSONSerialization.data(withJSONObject: body)
        else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = data
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 15
        guard let (respData, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let raw = try? JSONSerialization.jsonObject(with: respData)
        else { return nil }
        return RemixJobStatus(relayJSON: JSONValue.from(raw))
    }

    /// All remix jobs the relay knows about, oldest first. One call
    /// feeds the whole remix playlist screen. Returns nil on failure
    /// so the caller keeps its previous statuses.
    func remixList() async -> [RemixJobStatus]? {
        guard let url = URL(string: baseURL + "/remix/list") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let raw = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        let root = JSONValue.from(raw)
        return (root["jobs"]?.array ?? []).compactMap { RemixJobStatus(relayJSON: $0) }
    }

    /// The relay URL the generated remix mp3 is downloaded from.
    func remixFileURL(videoId: String) -> URL? {
        var comps = URLComponents(string: baseURL + "/remix/file")
        comps?.queryItems = [URLQueryItem(name: "v", value: videoId)]
        return comps?.url
    }

    /// Whole-track waveform peaks from the relay (240 values,
    /// 0...255), for the Live Activity's Dynamic Island waveform.
    /// The first call for an uncached track makes the relay download
    /// and decode it, which can take a while — hence the long
    /// timeout. Returns nil on any failure; the island then shows a
    /// flat line and the next sync retries.
    func waveform(videoId: String) async -> [Int]? {
        var comps = URLComponents(string: baseURL + "/waveform")
        comps?.queryItems = [URLQueryItem(name: "v", value: videoId)]
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 120
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["peaks"] as? [Any]
        else { return nil }
        let peaks = raw.compactMap { ($0 as? NSNumber)?.intValue }
        return peaks.isEmpty ? nil : peaks
    }
}

/// One public playlist found through the relay's
/// /search_playlists. The relay reuses the /home item shape plus
/// trackCount (usually null: the catalogue search does not report
/// a count for community playlists, so the row shows the author
/// only and the real count appears once the playlist is opened).
struct PlaylistSearchResult: Identifiable, Sendable {
    let browseId: String
    let title: String
    let author: String
    let trackCount: Int?
    let thumbnailURL: String?

    var id: String { browseId }

    init?(relayJSON v: JSONValue) {
        guard let browseId = v["browseId"]?.string,
              let title = v["title"]?.string else { return nil }
        self.browseId = browseId
        self.title = title
        self.author = v["artist"]?.string ?? ""
        self.trackCount = v["trackCount"]?.int
        self.thumbnailURL = v["thumbnail"]?.string
    }
}

/// One item on a YouTube Music home shelf (relay /home). Songs and
/// videos carry a videoId and play on the direct route; playlists
/// and albums carry a browseId and open a track list; anything else
/// is display-only.
struct HomeShelfItem: Identifiable, Sendable {
    let videoId: String?
    let browseId: String?
    let title: String
    let artist: String
    let subtitle: String
    let thumbnailURL: String?
    let kind: String // song | video | playlist | album | other

    var id: String { videoId ?? browseId ?? title }
    var isPlayable: Bool { videoId != nil }
    var isOpenable: Bool { browseId != nil && (kind == "playlist" || kind == "album") }

    var directTrack: DirectTrack? {
        guard let videoId else { return nil }
        return DirectTrack(videoId: videoId, title: title, artist: artist,
                           album: "", duration: 0, thumbnailURL: thumbnailURL)
    }

    init?(relayJSON v: JSONValue) {
        guard let title = v["title"]?.string else { return nil }
        self.title = title
        self.videoId = v["videoId"]?.string
        self.browseId = v["browseId"]?.string
        self.artist = v["artist"]?.string ?? ""
        self.subtitle = v["subtitle"]?.string ?? ""
        self.thumbnailURL = v["thumbnail"]?.string
        self.kind = v["kind"]?.string ?? "other"
    }
}

/// One YouTube Music home shelf: a title plus its items, in order.
struct HomeShelf: Identifiable, Sendable {
    let title: String
    let items: [HomeShelfItem]

    var id: String { title }

    init?(relayJSON v: JSONValue) {
        guard let title = v["title"]?.string else { return nil }
        self.title = title
        self.items = (v["items"]?.array ?? []).compactMap { HomeShelfItem(relayJSON: $0) }
        if items.isEmpty { return nil }
    }

    /// The shelf's playable items as a direct-route queue, in
    /// shelf order.
    var playableTracks: [DirectTrack] { items.compactMap { $0.directTrack } }
}

/// One Remix generation job on the relay (POST /remix,
/// GET /remix/status, GET /remix/list share this shape).
struct RemixJobStatus: Identifiable, Sendable, Equatable {
    let videoId: String
    let title: String
    let artist: String
    /// queued | running | done | failed | none
    let state: String
    /// Human-readable progress stage while queued/running.
    let stage: String
    let error: String?
    /// Measurement-check failures on a done job (LUFS / true peak /
    /// dynamics …). The remix is still playable; this is shown as a
    /// small warning next to the row. Nil when all checks passed.
    let warning: String?
    let queuedAt: Double?
    let finishedAt: Double?

    var id: String { videoId }
    var isActive: Bool { state == "queued" || state == "running" }

    init?(relayJSON v: JSONValue) {
        guard let videoId = v["videoId"]?.string, let state = v["state"]?.string
        else { return nil }
        self.videoId = videoId
        self.title = v["title"]?.string ?? ""
        self.artist = v["artist"]?.string ?? ""
        self.state = state
        self.stage = v["stage"]?.string ?? ""
        self.error = v["error"]?.string
        let warning = v["warning"]?.string
        self.warning = (warning?.isEmpty == false) ? warning : nil
        self.queuedAt = v["queuedAt"]?.double
        self.finishedAt = v["finishedAt"]?.double
    }
}
