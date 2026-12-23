import Combine
import Foundation
import MediaPlayer
import SwiftUI
import UIKit

@MainActor
final class MusicAppState: ObservableObject {
    let ma = MAClient()
    let sendspin = SendspinService()
    let relay = RelayClient()
    let direct = DirectPlayer()
    /// User-adjustable EQ band gains (slider UI in EQView).
    /// Persisted by EQSettings itself; feeds both playback routes.
    let eqSettings = EQSettings()
    /// Remix generation jobs on the relay + downloaded
    /// remix files (the remix playlist in the saved tab).
    let remix = RemixManager()
    /// Dynamic Island Live Activity for the direct route (pixel
    /// Yachiyo + the relay's real waveform peaks).
    let liveActivity = LiveActivityController()

    /// Playback route: false = Music Assistant + Sendspin (original),
    /// true = direct route (K70 relay + local AVAudioEngine playback
    /// with EQ, added 2026-11-29). Persisted across launches.
    private static let directModeKey = "musicapp.directMode"
    @Published var directMode: Bool = UserDefaults.standard.bool(forKey: MusicAppState.directModeKey) {
        didSet { UserDefaults.standard.set(directMode, forKey: Self.directModeKey) }
    }

    @Published var isReady = false
    @Published var errorText: String?
    /// Selected tab in MusicContentView (0 = Now Playing, 3 = Queue) so views
    /// can jump between tabs, e.g. Now Playing -> Queue.
    @Published var selectedTab = 0
    @Published var ownPlayer: MAPlayer?
    @Published var queue = MAQueueInfo(JSONValue.null)
    @Published var queueItems: [MAQueueItem] = []
    @Published var volume: Double = 30

    private var pollTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var remoteCommandsSetUp = false
    private var artworkURL: String?
    private var artworkImage: UIImage?

    // MARK: - Search history (queries + tracks played from search)

    @Published var searchHistory: [String] = []
    @Published var recentTracks: [RecentTrack] = []

    private static let searchHistoryKey = "musicapp.searchHistory"
    private static let recentTracksKey = "musicapp.recentTracks"

    // MARK: - Active playlist (what the current queue was built from)

    /// The playlist the current queue was started from, persisted so
    /// the Now Playing shuffle toggle can rebuild the queue from the
    /// WHOLE playlist even after an app relaunch.
    struct ActivePlaylist: Codable {
        let providerItemID: String
        let providerInstance: String
        let name: String
    }

    private static let activePlaylistKey = "musicapp.activePlaylist"

    func rememberActivePlaylist(_ playlist: MAPlaylist) {
        guard let pid = playlist.providerItemID, let inst = playlist.providerInstance else { return }
        let active = ActivePlaylist(providerItemID: pid, providerInstance: inst, name: playlist.name)
        if let data = try? JSONEncoder().encode(active) {
            UserDefaults.standard.set(data, forKey: Self.activePlaylistKey)
        }
    }

    func clearActivePlaylist() {
        UserDefaults.standard.removeObject(forKey: Self.activePlaylistKey)
    }

    func storedActivePlaylist() -> ActivePlaylist? {
        guard let data = UserDefaults.standard.data(forKey: Self.activePlaylistKey) else { return nil }
        return try? JSONDecoder().decode(ActivePlaylist.self, from: data)
    }

    init() {
        direct.relay = relay
        direct.remix = remix
        direct.eqSettings = eqSettings
        // Slider moves land on the direct route's live EQ unit the
        // moment they happen, and views that only observe MusicAppState
        // still refresh (EQ entry points show a "custom" state).
        eqSettings.$gainsDb
            .sink { [weak self] gains in self?.direct.applyEQGains(gains) }
            .store(in: &cancellables)
        eqSettings.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        remix.relay = relay
        liveActivity.relay = relay
        // Views observe MusicAppState only; re-emit the direct player's
        // changes so the Now Playing UI follows it in direct mode.
        direct.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        remix.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Keep the Live Activity in step with track / play-state
        // changes immediately, not just on the 2 s poll — the poll
        // can lag when the app is backgrounded.
        Publishers.CombineLatest(direct.$currentIndex, direct.$isPlaying)
            .sink { [weak self] _, _ in
                guard let self, self.directMode else { return }
                self.liveActivity.sync(
                    track: self.direct.currentTrack,
                    isPlaying: self.direct.isPlaying,
                    elapsed: self.direct.elapsed,
                    duration: self.direct.duration
                )
            }
            .store(in: &cancellables)
        // Unified-app audio arbitration: report play state to the
        // coordinator and let a ring turn pause/resume music explicitly
        // (no OS interruption arrives inside one process).
        let coordinator = AudioSessionCoordinator.shared
        coordinator.pauseMusicHandler = { [weak self] in
            guard let self else { return false }
            return await self.pauseForRingTurn()
        }
        coordinator.resumeMusicHandler = { [weak self] in
            await self?.resumeAfterRingTurn()
        }
        coordinator.stopMusicEngineHandler = { [weak self] in
            self?.direct.stopEngine()
        }
        Publishers.CombineLatest(direct.$isPlaying, $queue)
            .sink { [weak self] _, _ in
                guard let self else { return }
                AudioSessionCoordinator.shared.setMusicPlaying(self.npIsPlaying)
            }
            .store(in: &cancellables)
        if let arr = UserDefaults.standard.array(forKey: Self.searchHistoryKey) as? [String] {
            searchHistory = arr
        }
        if let data = UserDefaults.standard.data(forKey: Self.recentTracksKey),
           let decoded = try? JSONDecoder().decode([RecentTrack].self, from: data) {
            recentTracks = decoded
        }
    }

    func recordSearchQuery(_ raw: String) {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchHistory.removeAll { $0 == q }
        searchHistory.insert(q, at: 0)
        searchHistory = Array(searchHistory.prefix(10))
        UserDefaults.standard.set(searchHistory, forKey: Self.searchHistoryKey)
    }

    func clearSearchHistory() {
        searchHistory = []
        UserDefaults.standard.removeObject(forKey: Self.searchHistoryKey)
    }

    private func persistRecentTracks() {
        if let data = try? JSONEncoder().encode(recentTracks) {
            UserDefaults.standard.set(data, forKey: Self.recentTracksKey)
        }
    }

    func recordRecentTrack(_ track: MATrack) {
        let rec = RecentTrack(uri: track.uri, name: track.name,
                              artists: track.artists, imageURL: track.imageURL)
        recentTracks.removeAll { $0.uri == rec.uri }
        recentTracks.insert(rec, at: 0)
        recentTracks = Array(recentTracks.prefix(12))
        persistRecentTracks()
    }

    /// Play a track chosen from search results: remember it in the
    /// recents row, then play it.
    func playFromSearch(_ track: MATrack) async {
        recordRecentTrack(track)
        clearActivePlaylist()
        if directMode {
            if let dt = DirectTrack(track) {
                await direct.play(tracks: [dt], index: 0)
            } else {
                errorText = "この曲は直接再生できません（YouTube以外の音源です）。"
            }
            return
        }
        guard let pid = ownPlayer?.id else { return }
        try? await ma.playMedia(queueID: pid, mediaURI: track.uri)
        await refresh()
    }

    /// Play a track from the recents row (moves it back to the front).
    func playRecentTrack(_ rec: RecentTrack) async {
        recentTracks.removeAll { $0.uri == rec.uri }
        recentTracks.insert(rec, at: 0)
        persistRecentTracks()
        clearActivePlaylist()
        if directMode {
            if let dt = DirectTrack(rec) {
                await direct.play(tracks: [dt], index: 0)
            }
            return
        }
        guard let pid = ownPlayer?.id else { return }
        try? await ma.playMedia(queueID: pid, mediaURI: rec.uri)
        await refresh()
    }

    /// Play from relay search results: the whole result list becomes
    /// the direct queue, starting at the tapped row.
    func playDirectList(_ tracks: [DirectTrack], index: Int) async {
        clearActivePlaylist()
        await direct.play(tracks: tracks, index: index)
    }

    /// Radio continuation for a home-shelf tap: fetch the tapped
    /// track's radio mix from the relay and append whatever is not
    /// already queued, so playback continues past the shelf's
    /// fixed item list the way YouTube Music's radio does. Runs
    /// detached after playback has started and never blocks it;
    /// failures are silent. If the queue was replaced while the
    /// fetch was in flight, the append is dropped (see
    /// DirectPlayer.appendToQueue).
    func extendQueueWithRadio(seed: DirectTrack, queueSnapshot: [DirectTrack]) {
        Task {
            let radio = await relay.radio(seedVideoId: seed.videoId)
            direct.appendToQueue(radio, ifQueueMatches: queueSnapshot.map(\.videoId))
        }
    }

    /// Start a whole playlist in shuffle mode (the playlist screen's
    /// shuffle button).
    func playPlaylistShuffled(_ playlist: MAPlaylist) async {
        rememberActivePlaylist(playlist)
        if directMode {
            guard let pid = playlist.providerItemID, let inst = playlist.providerInstance,
                  let maTracks = try? await ma.playlistTracks(itemID: pid, providerInstance: inst, limit: 500)
            else { return }
            let converted = maTracks.compactMap { DirectTrack($0) }
            guard !converted.isEmpty else { return }
            direct.shuffleEnabled = true
            await direct.play(tracks: converted, index: 0)
            return
        }
        try? await ma.playPlaylistShuffled(playlist: playlist)
        await refresh()
    }

    /// Play one track out of a playlist (the playlist screen's rows):
    /// remember the playlist so the shuffle toggle can later rebuild
    /// the queue from all of it.
    func playPlaylist(_ playlist: MAPlaylist, trackIndex: Int) async {
        rememberActivePlaylist(playlist)
        if directMode {
            guard let pid = playlist.providerItemID, let inst = playlist.providerInstance,
                  let maTracks = try? await ma.playlistTracks(itemID: pid, providerInstance: inst, limit: 500),
                  maTracks.indices.contains(trackIndex)
            else { return }
            let targetURI = maTracks[trackIndex].uri
            let converted = maTracks.compactMap { DirectTrack($0) }
            guard let start = converted.firstIndex(where: { $0.videoId == DirectTrack.videoId(fromMAURI: targetURI) })
            else { return }
            await direct.play(tracks: converted, index: start)
            return
        }
        try? await ma.playPlaylistTrack(playlist: playlist, trackIndex: trackIndex)
        await refresh()
    }

    var host: String {
        KeychainStore.load(key: SettingsKeys.maHost) ?? ""
    }

    /// Connect both planes: Sendspin (audio) and the MA API (control).
    /// In direct mode the relay is the only hard requirement; MA is
    /// connected best-effort because playlists still come from it.
    func connect() async {
        errorText = nil
        if directMode {
            await connectDirect()
            return
        }
        let host = self.host
        guard !host.isEmpty, let token = KeychainStore.load(key: SettingsKeys.maToken), !token.isEmpty else {
            errorText = "設定タブでサーバーのアドレスとトークンを入力してください。"
            return
        }
        setupRemoteCommands()
        await sendspin.connect(host: host)
        do {
            try await ma.connect(host: host, token: token)
            await discoverOwnPlayer()
            isReady = true
            startPolling()
        } catch {
            errorText = "Music Assistant への接続に失敗しました: \(error.localizedDescription)"
        }
    }

    /// Direct-route connect: configure the relay, check its health,
    /// then try MA silently for playlist browsing.
    private func connectDirect() async {
        let host = self.host
        guard !host.isEmpty else {
            errorText = "設定タブでサーバーのアドレスを入力してください。"
            return
        }
        setupRemoteCommands()
        relay.configure(host: host)
        direct.setVolume(percent: volume)
        if await relay.health() {
            isReady = true
        } else {
            errorText = "中継サーバー（\(host):55225）に接続できませんでした。"
        }
        if let token = KeychainStore.load(key: SettingsKeys.maToken), !token.isEmpty {
            try? await ma.connect(host: host, token: token)
            await discoverOwnPlayer()
        }
        startPolling()
    }

    /// Our own MA player is the Sendspin registration whose name matches the
    /// name the Sendspin client announces. UNVERIFIED detail: the exact
    /// player_id SendspinKit's device identity maps to is assigned by the
    /// server, so we match by display name instead of assuming an id.
    func discoverOwnPlayer() async {
        guard let players = try? await ma.players() else { return }
        if let mine = players.first(where: { $0.name.contains("MusicApp") }) {
            ownPlayer = mine
            await ma.setOwnQueueID(mine.id)
            if let v = mine.volume { volume = Double(v) }
        }
    }

    /// iOS suspends the app when it is backgrounded and the sockets die.
    /// On return to the foreground, verify both planes and rebuild what
    /// is gone — silently, with retries. This must never raise the modal
    /// error alert: a transient drop after an app switch is normal, and
    /// the user should not have to tap OK to get reconnected (the alert
    /// on every return was the complaint, 2026-11-19). A Sendspin stream
    /// that is still connected is left alone, because rebuilding it
    /// restarts playback.
    func reconnectIfNeeded() async {
        if directMode {
            // No sockets to rebuild on the direct route: just re-point
            // the relay and re-check its health.
            let host = self.host
            guard !host.isEmpty else { return }
            setupRemoteCommands()
            relay.configure(host: host)
            if await relay.health() { isReady = true }
            let authed = await ma.isAuthed
            if !authed,
               let token = KeychainStore.load(key: SettingsKeys.maToken), !token.isEmpty {
                try? await ma.connect(host: host, token: token)
                await discoverOwnPlayer()
            }
            startPolling()
            return
        }
        if await ma.isAuthed, sendspin.isConnected, await ma.ping() {
            return
        }
        let host = self.host
        guard !host.isEmpty, let token = KeychainStore.load(key: SettingsKeys.maToken), !token.isEmpty else {
            return
        }
        setupRemoteCommands()
        let sendspinWasConnected = sendspin.isConnected
        for attempt in 0..<3 {
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(2))
            }
            // Rebuild Sendspin only when it is down (or on a retry, when
            // a stale "connected" flag can no longer be trusted).
            if !sendspinWasConnected || attempt > 0 {
                await sendspin.connect(host: host)
            }
            do {
                try await ma.connect(host: host, token: token)
            } catch {
                continue
            }
            await discoverOwnPlayer()
            isReady = true
            startPolling()
            // A Sendspin socket that died in the background may only
            // report its disconnect after the app resumes; give it a
            // moment, then rebuild it too if it flipped to down.
            if sendspinWasConnected {
                try? await Task.sleep(for: .seconds(1.5))
                if !sendspin.isConnected {
                    await sendspin.connect(host: host)
                }
            }
            return
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func refresh() async {
        if directMode {
            updateNowPlayingInfoDirect()
            return
        }
        // The Live Activity belongs to the direct route only.
        liveActivity.end()
        guard let pid = ownPlayer?.id else {
            await discoverOwnPlayer()
            return
        }
        if let q = try? await ma.queueInfo(queueID: pid) {
            queue = q
        }
        if let items = try? await ma.queueItems(queueID: pid) {
            queueItems = items
        }
        if let players = try? await ma.players(),
           let me = players.first(where: { $0.id == pid }) {
            ownPlayer = me
            if let v = me.volume { volume = Double(v) }
        }
        updateNowPlayingInfo()
    }

    // MARK: - Lock screen / headset remote controls

    /// Register MPRemoteCommandCenter handlers once. Together with the
    /// .playback audio session (SendspinService) and the Now Playing info
    /// below, this makes iOS treat the app as a music player: controls
    /// appear on the lock screen and wired-headset buttons work.
    private func setupRemoteCommands() {
        guard !remoteCommandsSetUp else { return }
        remoteCommandsSetUp = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.playPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.playPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.playPause() }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.previous() }
            return .success
        }
        center.stopCommand.addTarget { [weak self] _ in
            Task { @MainActor in await self?.stop() }
            return .success
        }
    }

    /// Build the Now Playing artwork in a nonisolated context. The system
    /// invokes the artwork request handler on its own queue; a handler
    /// closure formed inside this @MainActor class carries MainActor
    /// isolation, and the executor check traps (EXC_BREAKPOINT) when the
    /// system calls it off the main thread — that was the crash seconds
    /// after every track start (crash log 2026-11-19 08:06).
    nonisolated private static func makeArtwork(_ img: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: img.size) { _ in img }
    }

    private func updateNowPlayingInfo() {
        let center = MPNowPlayingInfoCenter.default()
        guard !queue.currentItemName.isEmpty else {
            center.nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: queue.currentItemName,
            MPMediaItemPropertyArtist: queue.currentItemArtist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: queue.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: queue.state == "playing" ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if queue.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = queue.duration
        }
        if let img = artworkImage {
            info[MPMediaItemPropertyArtwork] = Self.makeArtwork(img)
        }
        center.nowPlayingInfo = info

        // Fetch artwork in the background when the track changes.
        if let urlString = queue.currentImageURL, urlString != artworkURL {
            loadArtwork(urlString: urlString) { [weak self] in self?.updateNowPlayingInfo() }
        }
    }

    /// Now Playing info for the direct route (same shape as the MA
    /// version, fed from DirectPlayer instead of the MA queue).
    private func updateNowPlayingInfoDirect() {
        let center = MPNowPlayingInfoCenter.default()
        guard let track = direct.currentTrack else {
            center.nowPlayingInfo = nil
            liveActivity.end()
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: direct.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: direct.isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if direct.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = direct.duration
        }
        if let img = artworkImage {
            info[MPMediaItemPropertyArtwork] = Self.makeArtwork(img)
        }
        center.nowPlayingInfo = info
        liveActivity.sync(
            track: track,
            isPlaying: direct.isPlaying,
            elapsed: direct.elapsed,
            duration: direct.duration
        )

        if let urlString = track.thumbnailURL, urlString != artworkURL {
            loadArtwork(urlString: urlString) { [weak self] in self?.updateNowPlayingInfoDirect() }
        }
    }

    /// ロック画面用アートワークの取得。高解像度版を優先し、無い曲
    /// （maxresdefault が存在しない等）では低解像度へ順に落とす。
    private func loadArtwork(urlString: String, refresh: @escaping () -> Void) {
        artworkURL = urlString
        artworkImage = nil
        var candidates: [String] = []
        for c in [urlString.upgradedArtworkURLString(large: true),
                  urlString.upgradedArtworkURLString(large: false),
                  urlString] where !candidates.contains(c) {
            candidates.append(c)
        }
        Task { [weak self] in
            for cand in candidates {
                guard let url = URL(string: cand) else { continue }
                if let (data, resp) = try? await URLSession.shared.data(from: url),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let img = UIImage(data: data) {
                    self?.artworkImage = img
                    refresh()
                    return
                }
            }
        }
    }

    // MARK: - Unified now-playing values (MA queue or direct player)

    var npTitle: String { directMode ? (direct.currentTrack?.title ?? "") : queue.currentItemName }
    var npArtist: String { directMode ? (direct.currentTrack?.artist ?? "") : queue.currentItemArtist }
    var npImageURL: String? { directMode ? direct.currentTrack?.thumbnailURL : queue.currentImageURL }
    var npElapsed: Double { directMode ? direct.elapsed : queue.elapsed }
    var npDuration: Double { directMode ? direct.duration : queue.duration }
    var npIsPlaying: Bool { directMode ? direct.isPlaying : queue.state == "playing" }
    var npShuffle: Bool { directMode ? direct.shuffleEnabled : queue.shuffleEnabled }
    var npRepeat: String { directMode ? direct.repeatMode : queue.repeatMode }
    var npQueueCount: Int { directMode ? direct.queue.count : queue.items }
    var npStatusText: String { directMode ? direct.statusText : sendspin.statusText }

    // MARK: transport shortcuts used by the views

    func playPause() async {
        if directMode {
            await direct.playPause()
            return
        }
        guard let pid = ownPlayer?.id else { return }
        try? await ma.cmd(queue.state == "playing" ? "pause" : "play", playerID: pid)
        await refresh()
    }

    // MARK: ring-turn arbitration (AudioSessionCoordinator)

    /// Pause whichever route is playing because a ring turn is taking
    /// the audio session. Returns true if something was playing.
    func pauseForRingTurn() async -> Bool {
        if directMode {
            guard direct.isPlaying else { return false }
            await direct.playPause()
            return true
        }
        guard queue.state == "playing", let pid = ownPlayer?.id else { return false }
        try? await ma.cmd("pause", playerID: pid)
        await refresh()
        return true
    }

    /// Resume after a ring turn that paused music via pauseForRingTurn.
    func resumeAfterRingTurn() async {
        if directMode {
            if !direct.isPlaying, direct.currentTrack != nil {
                await direct.playPause()
            }
            return
        }
        guard queue.state != "playing", let pid = ownPlayer?.id else { return }
        try? await ma.cmd("play", playerID: pid)
        await refresh()
    }

    func stop() async {
        if directMode {
            direct.stopPlayback()
            liveActivity.end()
            return
        }
        guard let pid = ownPlayer?.id else { return }
        try? await ma.cmd("stop", playerID: pid)
        await refresh()
    }

    func next() async {
        if directMode {
            await direct.next()
            return
        }
        guard let pid = ownPlayer?.id else { return }
        try? await ma.cmd("next", playerID: pid)
        await refresh()
    }

    func previous() async {
        if directMode {
            await direct.previous()
            return
        }
        guard let pid = ownPlayer?.id else { return }
        try? await ma.cmd("previous", playerID: pid)
        await refresh()
    }

    func applyVolume() async {
        if directMode {
            direct.setVolume(percent: volume)
            return
        }
        guard let pid = ownPlayer?.id else { return }
        try? await ma.setVolume(playerID: pid, level: Int(volume))
    }

    func toggleShuffle() async {
        if directMode {
            direct.toggleShuffle()
            return
        }
        guard let pid = ownPlayer?.id else { return }
        // Rebuild the queue from scratch around the playing track.
        // In-place editing cannot work: MA silently refuses
        // delete_item and move_item for items BEFORE the current
        // index (the played history) — the calls return success but
        // nothing changes (verified live, 2026-11-23). That is why
        // toggling used to leave the played tracks unshuffled and
        // the queue count wrong. Falls back to MA's plain toggle
        // when the rebuild cannot run.
        if !(await rebuildQueue(queueID: pid, shuffled: !queue.shuffleEnabled)) {
            try? await ma.setShuffle(queueID: pid, enabled: !queue.shuffleEnabled)
        }
        await refresh()
    }

    /// Rebuild the queue around the playing track (via an atomic
    /// play_media "replace"):
    /// shuffle-on puts every other track of the source after it and
    /// lets MA randomize the tail (played tracks included, because
    /// the queue is brand new); shuffle-off restores the source
    /// playlist's original order rotated around the playing track.
    /// The playing track restarts at its saved position via seek,
    /// and the play/pause state is restored. Source: the active
    /// playlist when known; for shuffle-on, the queue's own tracks
    /// otherwise. Returns false (queue untouched) when the source
    /// or the playing track cannot be determined.
    private func rebuildQueue(queueID pid: String, shuffled: Bool) async -> Bool {
        guard let info = try? await ma.queueInfo(queueID: pid),
              let items = try? await ma.queueItems(queueID: pid, limit: 500),
              info.currentIndex >= 0, info.currentIndex < items.count,
              let currentURI = items[info.currentIndex].uri else { return false }

        var source: [String] = []
        var fromPlaylist = false
        if let active = storedActivePlaylist(),
           let tracks = try? await ma.playlistTracks(itemID: active.providerItemID,
                                                      providerInstance: active.providerInstance,
                                                      limit: 500),
           tracks.contains(where: { $0.uri == currentURI }) {
            source = tracks.map { $0.uri }
            fromPlaylist = true
        } else if shuffled {
            source = items.compactMap { $0.uri }
        }
        guard !source.isEmpty, source.contains(currentURI) else { return false }
        // Shuffle-off needs the playlist's original order.
        if !shuffled && !fromPlaylist { return false }

        let rest: [String]
        if shuffled {
            var r = source
            if let i = r.firstIndex(of: currentURI) { r.remove(at: i) }
            rest = r
        } else {
            guard let pos = source.firstIndex(of: currentURI) else { return false }
            rest = Array(source[(pos + 1)...]) + Array(source[..<pos])
        }
        let newOrder = [currentURI] + rest
        let elapsed = info.elapsed
        let wasPlaying = info.state == "playing"

        // Swap the queue atomically via play_media "replace" (the
        // same path playlist playback uses): MA starts the first
        // item — the playing track — itself. The previous approach
        // (clear, then "add", then play_index) broke live on
        // 2026-11-27: after a clear on the actively streaming
        // Sendspin player, play_index answered "No playable item
        // found" on the refilled queue and playback died; a failed
        // refill could also leave the queue empty. With "replace"
        // there is no empty-queue window and no play_index. Shuffle
        // stays off during the swap so MA starts the intended first
        // track, and is only enabled afterwards (MA then shuffles
        // the upcoming items around the playing one).
        try? await ma.setShuffle(queueID: pid, enabled: false)
        do {
            try await ma.replaceQueue(queueID: pid, uris: newOrder)
        } catch {
            // The replace did not go through; the old queue is
            // still in place, so let the caller fall back to MA's
            // plain shuffle toggle.
            return false
        }
        if elapsed > 5 {
            do {
                try await ma.seek(playerID: pid, position: Int(elapsed))
            } catch {
                try? await Task.sleep(for: .seconds(2))
                try? await ma.seek(playerID: pid, position: Int(elapsed))
            }
        }
        if shuffled {
            try? await ma.setShuffle(queueID: pid, enabled: true)
        }
        if !wasPlaying {
            try? await ma.cmd("pause", playerID: pid)
        }
        return true
    }

    func cycleRepeat() async {
        if directMode {
            direct.cycleRepeat()
            return
        }
        guard let pid = ownPlayer?.id else { return }
        let next = switch queue.repeatMode {
        case "off": "all"
        case "all": "one"
        default: "off"
        }
        try? await ma.setRepeat(queueID: pid, mode: next)
        await refresh()
    }

    /// Apply the current EQ slider gains (the "perfect" preset's
    /// frequencies/Q, iPhone output gain -11 dB) to this app's own
    /// MA player via the DSP config API. The direct route does not
    /// need this — its EQ unit follows the sliders live.
    func applyEQToPlayer() async {
        guard let pid = ownPlayer?.id else { return }
        do {
            let current = try await ma.dspConfig(playerID: pid)
            try await ma.saveDSP(playerID: pid, config: EQPreset.config(current: current, gains: eqSettings.gainsDb))
        } catch {
            errorText = "EQの適用に失敗しました: \(error.localizedDescription)"
        }
    }
}

extension MAClient {
    func setOwnQueueID(_ id: String) { ownQueueID = id }
}

/// A track the user played from search, persisted for the search
/// screen's "recent" row (MATrack itself is not Codable).
struct RecentTrack: Codable, Identifiable, Sendable {
    let uri: String
    let name: String
    let artists: String
    let imageURL: String?

    var id: String { uri }
}
