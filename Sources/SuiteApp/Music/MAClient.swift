import Foundation

enum MAError: Error, LocalizedError {
    case notConnected
    case serverError(code: Int, details: String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notConnected: return "未接続です"
        case .serverError(let code, let details):
            return "サーバーエラー（code \(code)）: \(details)"
        case .badResponse: return "不正な応答です"
        }
    }
}

/// Client for the Music Assistant WebSocket API (ws://<host>:8095/ws).
///
/// Protocol (verified live against MA 2.10.12):
///  - The server sends one initial message after connect.
///  - Auth uses the same CommandMessage envelope as every command:
///    {"message_id": ..., "command": "auth", "args": {"token": ...}}
///  - Commands are answered by a message with the same message_id, carrying
///    either "result" or "error_code"/"details".
actor MAClient {
    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var seq = 0
    private var pending: [String: CheckedContinuation<JSONValue, Error>] = [:]
    private(set) var isAuthed = false

    /// Base URL of the connected server, used to resolve relative
    /// artwork paths (builtin playlists carry "logo.png", which MA
    /// serves from its web root).
    private var serverBaseURL = ""
    private var serverHost = ""

    /// Artwork learned on other screens (track uri -> absolute image
    /// URL), persisted across launches. player_queues/items only
    /// carries artwork for the handful of items around the playing
    /// track (verified live on MA 2.10.12: in an 81-track queue only
    /// the items within a few positions of the current index had
    /// metadata.images), so queue rows need this fallback.
    private var artworkCache: [String: String]?
    private static let artworkCacheKey = "musicapp.artworkCache"

    /// host like "10.39.0.50" (LAN) or "100.100.226.11" (Tailscale).
    func connect(host: String, token: String) async throws {
        disconnect()
        serverHost = host
        serverBaseURL = "http://\(host):8095"
        guard let url = URL(string: "ws://\(host):8095/ws") else { throw MAError.badResponse }
        let t = URLSession.shared.webSocketTask(with: url)
        task = t
        t.resume()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
        // The server greets us with one message; the receive loop buffers
        // unmatched messages, so we can go straight to auth.
        let result = try await call("auth", args: ["token": .string(token)])
        // MA answers a successful auth with {"authenticated": true, "user": {...}}.
        // Accept either signal so a parsing quirk on one field cannot fail
        // an otherwise good login; report the keys when both are missing.
        guard result["authenticated"]?.bool == true || result["user"] != nil else {
            let keys = result.object?.keys.sorted().joined(separator: ",") ?? "?"
            throw MAError.serverError(code: -1, details: "authentication failed (result keys: \(keys))")
        }
        isAuthed = true
    }

    func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isAuthed = false
        for (_, cont) in pending { cont.resume(throwing: MAError.notConnected) }
        pending.removeAll()
    }

    private func receiveLoop() async {
        guard let task else { return }
        while !Task.isCancelled {
            do {
                let msg = try await task.receive()
                let data: Data
                switch msg {
                case .data(let d): data = d
                case .string(let s): data = Data(s.utf8)
                @unknown default: continue
                }
                guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let mid = obj["message_id"] as? String,
                      let cont = pending.removeValue(forKey: mid) else { continue }
                if let code = obj["error_code"] as? Int {
                    cont.resume(throwing: MAError.serverError(
                        code: code, details: (obj["details"] as? String) ?? ""))
                } else if let raw = obj["result"] {
                    cont.resume(returning: JSONValue.from(raw))
                } else {
                    cont.resume(returning: .null)
                }
            } catch {
                isAuthed = false
                for (_, cont) in pending { cont.resume(throwing: MAError.notConnected) }
                pending.removeAll()
                return
            }
        }
    }

    @discardableResult
    func call(_ command: String, args: [String: JSONValue] = [:]) async throws -> JSONValue {
        guard let task else { throw MAError.notConnected }
        seq += 1
        let mid = "app-\(seq)"
        let payload: [String: Any] = [
            "message_id": mid,
            "command": command,
            "args": args.mapValues { $0.foundationObject },
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let text = String(data: data, encoding: .utf8) else { throw MAError.badResponse }
        return try await withCheckedThrowingContinuation { cont in
            pending[mid] = cont
            task.send(.string(text)) { error in
                if error != nil {
                    // resume happens via receive loop failure path; nothing to do here
                }
            }
            // A dead socket (e.g. after iOS suspended the app) can leave a
            // call waiting forever; fail it after a timeout so the app's
            // reconnect path can rebuild the connection.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                await self?.timeoutPending(mid)
            }
        }
    }

    private func timeoutPending(_ mid: String) {
        if let cont = pending.removeValue(forKey: mid) {
            cont.resume(throwing: MAError.notConnected)
        }
    }

    /// Liveness check with a short fuse. A socket killed by iOS
    /// suspension does not fail fast — a normal call can hang until the
    /// 20 s timeout — so race a lightweight call against 4 seconds.
    func ping() async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await self.call("players/all")) != nil }
            group.addTask {
                try? await Task.sleep(for: .seconds(4))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    // MARK: - Typed helpers (all verified live against MA 2.10.12)

    func players() async throws -> [MAPlayer] {
        let r = try await call("players/all")
        return (r.array ?? []).compactMap(MAPlayer.init)
    }

    func queueInfo(queueID: String) async throws -> MAQueueInfo {
        MAQueueInfo(try await call("player_queues/get", args: ["queue_id": .string(queueID)]))
    }

    func queueItems(queueID: String, limit: Int = 100) async throws -> [MAQueueItem] {
        let r = try await call("player_queues/items", args: [
            "queue_id": .string(queueID), "limit": .number(Double(limit)), "offset": .number(0),
        ])
        return (r.array ?? []).compactMap(MAQueueItem.init).map { item in
            var item = item
            item.imageURL = absolutize(item.imageURL)
            if let url = item.imageURL, let uri = item.uri {
                noteArtwork(uri: uri, imageURL: url)
            } else if item.imageURL == nil {
                item.imageURL = fallbackArtwork(uri: item.uri)
            }
            return item
        }
    }

    /// Jump playback to a queue position (verified live on MA 2.10.12).
    func playQueueIndex(queueID: String, index: Int) async throws {
        try await call("player_queues/play_index", args: [
            "queue_id": .string(queueID), "index": .number(Double(index)),
        ])
    }

    /// Play a single media item (URI string or full media dict) right now.
    func playMedia(queueID: String, mediaURI: String) async throws {
        // A specific track was chosen: with queue shuffle on, MA shuffles
        // the new items and a different track starts (same behaviour the
        // user hit in Mobile MA). Turn shuffle off so the chosen track
        // actually plays; it can be re-enabled from Now Playing.
        try? await setShuffle(queueID: queueID, enabled: false)
        try await call("player_queues/play_media", args: [
            "queue_id": .string(queueID),
            "media": .array([.string(mediaURI)]),
            "option": .string("replace"),
        ])
    }

    /// Play one specific track out of a playlist: fetch the playlist's tracks
    /// through its provider instance (NOT "library" — that route can hang on
    /// YouTube Music playlists) and play from the chosen index onward so the
    /// rest of the playlist follows as the queue.
    func playPlaylistTrack(playlist: MAPlaylist, trackIndex: Int) async throws {
        guard let pid = playlist.providerItemID, let inst = playlist.providerInstance else {
            // Fallback: play the playlist itself.
            try await playMedia(queueID: ownQueueID, mediaURI: playlist.uri)
            return
        }
        let tracks = try await playlistTracks(itemID: pid, providerInstance: inst, limit: 500)
        guard trackIndex < tracks.count else { return }
        // Same shuffle guard as playMedia: the tapped track must come
        // first, not a shuffled neighbour.
        try? await setShuffle(queueID: ownQueueID, enabled: false)
        // Enqueue the WHOLE playlist, then jump to the tapped track
        // (player_queues/play_index, verified live on MA 2.10.12). If only
        // the tail from the tapped track were enqueued, enabling shuffle
        // afterwards could never reach the earlier tracks.
        let uris = tracks.map { $0.uri }
        try await call("player_queues/play_media", args: [
            "queue_id": .string(ownQueueID),
            "media": .array(uris.map { JSONValue.string($0) }),
            "option": .string("replace"),
        ])
        try? await call("player_queues/play_index", args: [
            "queue_id": .string(ownQueueID),
            "index": .number(Double(trackIndex)),
        ])
        Self.recordPlaylistPlayed(playlist.id)
    }

    /// Shuffle-play a whole playlist: enqueue every track, turn shuffle
    /// ON (playMedia / playPlaylistTrack turn it off for specific-track
    /// playback; here shuffle is the point), then start at a random index.
    func playPlaylistShuffled(playlist: MAPlaylist) async throws {
        guard let pid = playlist.providerItemID, let inst = playlist.providerInstance else {
            // Fallback: play the playlist itself with shuffle on.
            try await call("player_queues/play_media", args: [
                "queue_id": .string(ownQueueID),
                "media": .array([.string(playlist.uri)]),
                "option": .string("replace"),
            ])
            try? await setShuffle(queueID: ownQueueID, enabled: true)
            Self.recordPlaylistPlayed(playlist.id)
            return
        }
        let tracks = try await playlistTracks(itemID: pid, providerInstance: inst, limit: 500)
        guard !tracks.isEmpty else { return }
        let uris = tracks.map { $0.uri }
        try await call("player_queues/play_media", args: [
            "queue_id": .string(ownQueueID),
            "media": .array(uris.map { JSONValue.string($0) }),
            "option": .string("replace"),
        ])
        try await setShuffle(queueID: ownQueueID, enabled: true)
        try? await call("player_queues/play_index", args: [
            "queue_id": .string(ownQueueID),
            "index": .number(Double(Int.random(in: 0..<tracks.count))),
        ])
        Self.recordPlaylistPlayed(playlist.id)
    }

    /// Last-played timestamps per playlist (library item_id), used to sort
    /// the playlist list most-recently-played first.
    private static let lastPlayedKey = "musicapp.playlistLastPlayed"

    static func recordPlaylistPlayed(_ playlistID: String) {
        var map = playlistLastPlayed()
        map[playlistID] = Date().timeIntervalSince1970
        UserDefaults.standard.set(map, forKey: lastPlayedKey)
    }

    static func playlistLastPlayed() -> [String: TimeInterval] {
        UserDefaults.standard.dictionary(forKey: lastPlayedKey) as? [String: TimeInterval] ?? [:]
    }

    func cmd(_ action: String, playerID: String) async throws {
        // Next/previous are QUEUE commands in MA 2.10: players/cmd/next_track
        // returns an error for this player and the queue does not move
        // (verified live). The player's own queue_id equals its player_id.
        if action == "next" || action == "previous" {
            try await call("player_queues/\(action)", args: ["queue_id": .string(playerID)])
            return
        }
        let map = [
            "play": "players/cmd/play",
            "pause": "players/cmd/pause",
            "play_pause": "players/cmd/play_pause",
            "stop": "players/cmd/stop",
        ]
        guard let command = map[action] else { return }
        try await call(command, args: ["player_id": .string(playerID)])
    }

    func setVolume(playerID: String, level: Int) async throws {
        try await call("players/cmd/volume_set", args: [
            "player_id": .string(playerID),
            "volume_level": .number(Double(max(0, min(100, level)))),
        ])
    }

    func setShuffle(queueID: String, enabled: Bool) async throws {
        try await call("player_queues/shuffle", args: [
            "queue_id": .string(queueID), "shuffle_enabled": .bool(enabled),
        ])
    }

    /// mode: "off" / "one" / "all"
    func setRepeat(queueID: String, mode: String) async throws {
        try await call("player_queues/repeat", args: [
            "queue_id": .string(queueID), "repeat_mode": .string(mode),
        ])
    }

    /// Reorder the queue. Verified live: posShift -1 moves an item one up.
    func moveQueueItem(queueID: String, queueItemID: String, posShift: Int) async throws {
        try await call("player_queues/move_item", args: [
            "queue_id": .string(queueID),
            "queue_item_id": .string(queueItemID),
            "pos_shift": .number(Double(posShift)),
        ])
    }

    func deleteQueueItem(queueID: String, queueItemID: String) async throws {
        // The argument is "item_id_or_index", NOT "queue_item_id"
        // (verified live on MA 2.10.12: with "queue_item_id" the
        // server rejects the call and nothing is deleted).
        try await call("player_queues/delete_item", args: [
            "queue_id": .string(queueID), "item_id_or_index": .string(queueItemID),
        ])
    }

    /// Seek the player to a position in seconds (players/cmd/seek,
    /// verified live on MA 2.10.12, 2026-11-23).
    func seek(playerID: String, position: Int) async throws {
        try await call("players/cmd/seek", args: [
            "player_id": .string(playerID), "position": .number(Double(position)),
        ])
    }

    func clearQueue(queueID: String) async throws {
        try await call("player_queues/clear", args: ["queue_id": .string(queueID)])
    }

    /// Append tracks at the end of the queue without removing or
    /// reordering anything already queued (play_media option "add").
    func enqueueTracks(queueID: String, uris: [String]) async throws {
        guard !uris.isEmpty else { return }
        try await call("player_queues/play_media", args: [
            "queue_id": .string(queueID),
            "media": .array(uris.map { JSONValue.string($0) }),
            "option": .string("add"),
        ])
    }

    /// Replace the whole queue with the given tracks and start
    /// playing the first one (play_media option "replace"). This is
    /// the same mechanism playlist playback uses: MA starts the
    /// first item itself, so no separate play_index is needed.
    func replaceQueue(queueID: String, uris: [String]) async throws {
        guard !uris.isEmpty else { return }
        try await call("player_queues/play_media", args: [
            "queue_id": .string(queueID),
            "media": .array(uris.map { JSONValue.string($0) }),
            "option": .string("replace"),
        ])
    }

    // MARK: - Artwork cache

    private func loadArtworkCache() -> [String: String] {
        if let artworkCache { return artworkCache }
        let stored = UserDefaults.standard.dictionary(forKey: Self.artworkCacheKey) as? [String: String] ?? [:]
        artworkCache = stored
        return stored
    }

    private func noteArtwork(uri: String, imageURL: String) {
        var cache = loadArtworkCache()
        guard cache[uri] != imageURL else { return }
        if cache.count > 2000 { cache.removeAll() }
        cache[uri] = imageURL
        artworkCache = cache
        UserDefaults.standard.set(cache, forKey: Self.artworkCacheKey)
    }

    /// Artwork for a track whose own payload carried none: the cache
    /// of artwork seen on other screens first, then, for YouTube
    /// Music tracks, the video thumbnail (the track's item id IS the
    /// YouTube video id).
    private func fallbackArtwork(uri: String?) -> String? {
        guard let uri else { return nil }
        if let cached = loadArtworkCache()[uri] { return cached }
        return Self.youtubeThumbnailURL(forURI: uri)
    }

    static func youtubeThumbnailURL(forURI uri: String) -> String? {
        // ytmusic--<instance>://track/<video_id>
        guard let sep = uri.range(of: "://"),
              String(uri[..<sep.lowerBound]).contains("ytmusic") else { return nil }
        let path = uri[sep.upperBound...]
        guard path.hasPrefix("track/") else { return nil }
        let videoID = path.dropFirst("track/".count)
        guard !videoID.isEmpty, !videoID.contains("/") else { return nil }
        return "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg"
    }

    /// MA hands out some artwork as a path relative to its own web
    /// server (e.g. "logo.png" for builtin playlists). Resolve those
    /// against the connected server so AsyncImage can load them.
    private func absolutize(_ url: String?) -> String? {
        guard let url, !url.hasPrefix("http") else { return url }
        return serverBaseURL + "/" + url
    }

    func searchTracks(query: String, limit: Int = 25) async throws -> [MATrack] {
        // Do NOT pass media_types: with a track-only filter, MA's YouTube
        // Music search uses the "songs" catalogue and returns different
        // results from the MA web UI. The UI's search omits the filter
        // (general search) and its track section matches what we show when
        // we omit it too (verified live, 2026-11-19). Shown exactly as MA
        // returns them: no local re-ranking or de-duplication.
        let r = try await call("music/search", args: [
            "search_query": .string(query),
            "limit": .number(Double(limit)),
        ])
        let mapped = (r["tracks"]?.array ?? []).compactMap(MATrack.init).map { t in
            var t = t
            t.imageURL = absolutize(t.imageURL)
            if let url = t.imageURL {
                noteArtwork(uri: t.uri, imageURL: url)
            } else {
                t.imageURL = fallbackArtwork(uri: t.uri)
            }
            return t
        }
        // Collapse only exact-uri duplicates: MATrack.id is the uri,
        // so a repeated uri is the same row twice and breaks list
        // identity. The same song under a different uri (another
        // provider/release) is a distinct entry and stays — no
        // re-ranking or cross-release de-duplication (see above).
        var seen = Set<String>()
        return mapped.filter { seen.insert($0.uri).inserted }
    }

    func playlists(limit: Int = 100) async throws -> [MAPlaylist] {
        let r = try await call("music/playlists/library_items", args: [
            "limit": .number(Double(limit)), "offset": .number(0),
        ])
        return (r.array ?? []).compactMap(MAPlaylist.init).map { p in
            var p = p
            p.imageURL = absolutize(p.imageURL)
            // The "okini" playlist's cover 404s on YouTube's image
            // servers (the file is gone upstream; Mobile MA showed the
            // same hole). The user picked a replacement image, hosted on
            // the home server's HA www folder; use it for this playlist.
            if p.providerItemID == "PLR5tpzSWB7Fg" {
                p.imageURL = "http://\(serverHost):8123/local/okini-cover.jpg"
            }
            return p
        }
    }

    /// Always address tracks through the provider instance id (e.g.
    /// "ytmusic--..."), never through "library".
    func playlistTracks(itemID: String, providerInstance: String, limit: Int = 200) async throws -> [MATrack] {
        let r = try await call("music/playlists/playlist_tracks", args: [
            "item_id": .string(itemID),
            "provider_instance_id_or_domain": .string(providerInstance),
            "limit": .number(Double(limit)),
            "offset": .number(0),
        ])
        return (r.array ?? []).compactMap(MATrack.init).map { t in
            var t = t
            t.imageURL = absolutize(t.imageURL)
            if let url = t.imageURL {
                noteArtwork(uri: t.uri, imageURL: url)
            } else {
                t.imageURL = fallbackArtwork(uri: t.uri)
            }
            return t
        }
    }

    /// Add tracks to a playlist. NOTE (verified live, MA 2.10.12): this works
    /// at the API level, but the YouTube Music provider does NOT support
    /// editing playlists — the background task fails server-side with
    /// "Provider YouTube Music does not support editing playlists".
    /// The call is kept for providers that do support it.
    func addToPlaylist(dbPlaylistID: String, uris: [String]) async throws {
        try await call("music/playlists/add_playlist_tracks", args: [
            "db_playlist_id": .string(dbPlaylistID),
            "uris": .array(uris.map { .string($0) }),
        ])
    }

    // MARK: - DSP / EQ

    func dspConfig(playerID: String) async throws -> JSONValue {
        try await call("config/players/dsp/get", args: ["player_id": .string(playerID)])
    }

    func saveDSP(playerID: String, config: JSONValue) async throws {
        try await call("config/players/dsp/save", args: [
            "player_id": .string(playerID), "config": config,
        ])
    }

    /// The queue/player this app controls for itself; set by MusicAppState once
    /// the Sendspin player registration is found in players/all.
    var ownQueueID: String = ""
}

extension JSONValue {
    var foundationObject: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let a): return a.map { $0.foundationObject }
        case .object(let o): return o.mapValues { $0.foundationObject }
        }
    }
}
