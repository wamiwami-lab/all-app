import AVFoundation
import Foundation

/// Direct playback route: downloads each track's audio file from the
/// K70 relay and plays it locally through AVAudioEngine with the
/// "perfect" parametric EQ inserted (player -> EQ -> output).
///
/// Why this exists (2026-11-29): the MA/Sendspin route's faint noise is
/// suspected to come from SendspinKit's clock-sync correction reacting
/// to multi-second send stalls on the Tailscale-routed socket. A plain
/// file download has no sync to correct: the whole track is buffered
/// locally before (and while) it plays, so network jitter cannot bend
/// the audio. This player is the A/B counterpart to SendspinService.
@MainActor
final class DirectPlayer: ObservableObject {
    @Published private(set) var queue: [DirectTrack] = []
    @Published private(set) var currentIndex: Int = -1
    @Published private(set) var isPlaying = false
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isLoading = false
    @Published var shuffleEnabled = false
    @Published var repeatMode = "off" // off / all / one
    @Published var eqBypass = false {
        didSet { eq.bypass = eqBypass }
    }

    /// Extra output trim for the direct route (dB), on top of the
    /// preset's -11 dB. The direct route sounded quieter than the
    /// MA route to the user (2026-11-30), and at lower loudness the
    /// bass feels thinner first, so the level is adjustable here
    /// instead of baked in. Range -6...+6, persisted.
    private static let gainTrimKey = "musicapp.directGainTrim"
    @Published var gainTrimDb: Double = UserDefaults.standard.double(forKey: DirectPlayer.gainTrimKey) {
        didSet {
            UserDefaults.standard.set(gainTrimDb, forKey: Self.gainTrimKey)
            eq.globalGain = Float(EQPreset.outputGainIPhone + gainTrimDb)
        }
    }
    @Published private(set) var statusText = "直接再生: 待機中"

    /// Set by MusicAppState; the relay client knows the server address.
    var relay: RelayClient?
    /// Set by MusicAppState; the user's slider-adjusted EQ gains. Read
    /// when the engine is built; later changes arrive live through
    /// applyEQGains (MusicAppState subscribes to EQSettings).
    var eqSettings: EQSettings?

    /// Apply slider gains to the live EQ unit. Safe before the
    /// engine is set up too: the unit keeps the values and setup
    /// reads the same store, so nothing is lost either way.
    func applyEQGains(_ gains: [Double]) {
        for (i, g) in gains.enumerated() where eq.bands.indices.contains(i) {
            eq.bands[i].gain = Float(g)
        }
    }
    /// Set by MusicAppState; notified after a track is saved so a
    /// Remix generation job can be queued (auto-generate).
    var remix: RemixManager?

    init() {
        loadLibrary()
    }

    var currentTrack: DirectTrack? {
        queue.indices.contains(currentIndex) ? queue[currentIndex] : nil
    }

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let eq = AVAudioUnitEQ(numberOfBands: EQPreset.bands.count)
    private var engineReady = false

    private var currentFile: AVAudioFile?
    private var segmentStartFrame: AVAudioFramePosition = 0
    /// True after stopEngine() flushed the player node's schedule.
    /// A bare playerNode.play() on a flushed node renders silence
    /// while playerTime (and therefore the progress bar) keeps
    /// advancing — the "bar moves, no sound, next track fixes it"
    /// symptom reported on device 2026-12-25 after ring turns.
    /// playPause() checks this and re-schedules from `elapsed`
    /// instead of just pressing play on an empty node.
    private var scheduleFlushedByEngineStop = false
    /// The effective play order (queue indices). Identity order when
    /// shuffle is off; rebuilt by play() / toggleShuffle(). Published
    /// so the queue view can show the REAL upcoming order — with a
    /// plain private var the queue screen kept showing the original
    /// list order and shuffle looked like a no-op (2026-11-29).
    @Published private(set) var playOrder: [Int] = []
    @Published private(set) var orderPos: Int = 0
    private var generation = 0
    private var progressTask: Task<Void, Never>?
    private var inflight: [String: Task<URL?, Never>] = [:]
    /// Track audio downloads must never be satisfied by the
    /// shared HTTP cache. URLSession.shared owns a disk URLCache
    /// that lives outside our cache directory and survives
    /// removeFromLibrary's file deletions; a bulk re-save after
    /// deletion completed instantly with zero /track requests
    /// reaching the relay (checked in the relay log 2026-12-22),
    /// i.e. the files came back from that store instead of being
    /// re-fetched. An ephemeral, cache-less session plus a reload
    /// policy closes the hole for good.
    private static let audioDownloadSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()
    private var interruptionObserver: NSObjectProtocol?
    private var wasPlayingBeforeInterruption = false

    // MARK: - Engine setup

    /// Q -> bandwidth in octaves, the unit AVAudioUnitEQ expects.
    private static func bandwidthOctaves(q: Double) -> Double {
        2.0 * asinh(1.0 / (2.0 * q)) / log(2.0)
    }

    private func setupEngineIfNeeded() {
        guard !engineReady else { return }
        engineReady = true
        for (i, band) in EQPreset.bands.enumerated() {
            let p = eq.bands[i]
            p.filterType = .parametric
            p.frequency = Float(band.1)
            p.gain = Float(eqSettings?.gainsDb[i] ?? band.2)
            p.bandwidth = Float(Self.bandwidthOctaves(q: band.3))
            p.bypass = false
        }
        eq.globalGain = Float(EQPreset.outputGainIPhone + gainTrimDb)
        eq.bypass = eqBypass
        engine.attach(playerNode)
        engine.attach(eq)
        engine.connect(playerNode, to: eq, format: nil)
        engine.connect(eq, to: engine.mainMixerNode, format: nil)
        engine.prepare()
        observeInterruptions()
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    private func observeInterruptions() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            // Extract the Sendable payload here (this closure runs on
            // the main queue); NSNotification itself is not Sendable
            // and must not be sent into the MainActor task (Swift 6).
            guard let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began:
                    if self.isPlaying {
                        self.wasPlayingBeforeInterruption = true
                        self.playerNode.pause()
                        self.isPlaying = false
                    }
                case .ended:
                    // Consume the flag on ANY .ended: leaving it set
                    // lets a later, unrelated .ended resume playback
                    // the user never asked for.
                    let resumeWanted = self.wasPlayingBeforeInterruption
                        && AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                            .contains(.shouldResume)
                    self.wasPlayingBeforeInterruption = false
                    // While a ring turn owns the session, this
                    // auto-resume must not fire: playPause() would
                    // restart the engine AND reset the session
                    // category to .playback in the middle of the
                    // turn (the recording attempt's own session
                    // deactivation/reactivation can surface as an
                    // interruption cycle — Lock Screen presses made
                    // music blip on its own, 2026-12-23). The turn
                    // machinery decides what plays when it ends.
                    if resumeWanted,
                       AudioSessionCoordinator.shared.owner != .ringRecording,
                       AudioSessionCoordinator.shared.owner != .ringReply {
                        await self.playPause()
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    // MARK: - Queue entry points

    func play(tracks: [DirectTrack], index: Int) async {
        guard tracks.indices.contains(index) else { return }
        queue = tracks
        if shuffleEnabled {
            var rest = tracks.indices.filter { $0 != index }
            rest.shuffle()
            playOrder = [index] + rest
            orderPos = 0
        } else {
            playOrder = Array(tracks.indices)
            orderPos = index
        }
        currentIndex = index
        await startCurrent()
    }

    /// Append tracks to the end of the queue (radio continuation
    /// for a home-shelf tap). `expectedIds` is the queue's videoId
    /// list captured when the radio fetch started; if the queue
    /// has been replaced since (the user started another list),
    /// the append is dropped so a stale radio never lands in a
    /// new queue. Tracks already queued are skipped. New entries
    /// join the end of the play order in radio order — with
    /// shuffle on, the radio mix is already a generated order,
    /// so no second shuffle is applied.
    func appendToQueue(_ newTracks: [DirectTrack], ifQueueMatches expectedIds: [String]) {
        guard queue.map(\.videoId) == expectedIds else { return }
        let existing = Set(queue.map(\.videoId))
        let fresh = newTracks.filter { !existing.contains($0.videoId) }
        guard !fresh.isEmpty else { return }
        let start = queue.count
        queue.append(contentsOf: fresh)
        playOrder.append(contentsOf: Array(start..<(start + fresh.count)))
        prefetchNext()
    }

    /// Jump to a queue position (the direct queue view's row tap).
    func playAt(queueIndex: Int) async {
        guard queue.indices.contains(queueIndex) else { return }
        if let pos = playOrder.firstIndex(of: queueIndex) {
            orderPos = pos
        } else {
            playOrder = Array(queue.indices)
            orderPos = queueIndex
        }
        currentIndex = queueIndex
        await startCurrent()
    }

    func playPause() async {
        if isPlaying {
            playerNode.pause()
            isPlaying = false
            return
        }
        if currentFile != nil {
            activateSession()
            if scheduleFlushedByEngineStop, !rescheduleFromElapsed() {
                // The saved position cannot be re-scheduled (track
                // effectively over): start the track fresh instead
                // of playing an empty node in silence.
                await startCurrent()
                return
            }
            try? engine.start()
            playerNode.play()
            isPlaying = true
            startProgressLoop()
        } else if currentTrack != nil {
            await startCurrent()
        }
    }

    func stopPlayback() {
        generation += 1
        playerNode.stop()
        isPlaying = false
        isLoading = false
        elapsed = 0
        segmentStartFrame = 0
        currentFile = nil
        scheduleFlushedByEngineStop = false
        statusText = "直接再生: 停止"
    }

    /// Whether the playback engine is currently running. The engine
    /// keeps running across pause/stop (only the player node stops),
    /// which is fine for music-only use.
    var isEngineRunning: Bool { engine.isRunning }

    /// Stop the engine itself (not just the player node) so another
    /// in-process audio client — the ring microphone recorder — can
    /// claim the audio I/O unit. A running AVAudioEngine keeps its
    /// I/O unit alive across audio-session category changes, and the
    /// recorder's own unit then cannot start (record() returned false
    /// in every session category while route/inputs/permission all
    /// looked healthy; regression found on device 2026-12-23).
    /// Playback restarts the engine on the next play, so stopping it
    /// here is recoverable.
    func stopEngine() {
        playerNode.stop()
        engine.stop()
        isPlaying = false
        // playerNode.stop() discards the scheduled file; remember
        // that a later resume must re-schedule, not just play.
        scheduleFlushedByEngineStop = true
    }

    /// Re-schedule the current file from the position `elapsed`
    /// last reported, after stopEngine() flushed the schedule.
    /// Returns false when there is nothing sensible to schedule
    /// (no file, or the saved position is at/past the end), leaving
    /// the caller to fall back to a fresh startCurrent().
    private func rescheduleFromElapsed() -> Bool {
        guard let file = currentFile else { return false }
        let sr = file.processingFormat.sampleRate
        let frame = AVAudioFramePosition(elapsed * sr)
        guard frame >= 0, frame < file.length else { return false }
        generation += 1
        let gen = generation
        playerNode.stop()
        segmentStartFrame = frame
        playerNode.scheduleSegment(
            file, startingFrame: frame,
            frameCount: AVAudioFrameCount(file.length - frame),
            at: nil, completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in self?.handleCompletion(generation: gen) }
        }
        scheduleFlushedByEngineStop = false
        return true
    }

    func next() async {
        if !advanceInOrder(wrap: repeatMode == "all") {
            await startCurrent() // at the end with repeat off: restart
        }
    }

    func previous() async {
        if elapsed > 3 {
            await startCurrent()
            return
        }
        if orderPos > 0 {
            orderPos -= 1
            currentIndex = playOrder[orderPos]
            await startCurrent()
        } else {
            await startCurrent()
        }
    }

    func toggleShuffle() {
        shuffleEnabled.toggle()
        guard queue.indices.contains(currentIndex) else { return }
        if shuffleEnabled {
            var rest = queue.indices.filter { $0 != currentIndex }
            rest.shuffle()
            playOrder = [currentIndex] + rest
            orderPos = 0
        } else {
            playOrder = Array(queue.indices)
            orderPos = currentIndex
        }
        prefetchNext()
    }

    func cycleRepeat() {
        repeatMode = switch repeatMode {
        case "off": "all"
        case "all": "one"
        default: "off"
        }
    }

    func setVolume(percent: Double) {
        engine.mainMixerNode.outputVolume = Float(max(0, min(100, percent)) / 100.0)
    }

    func seek(to seconds: Double) async {
        guard let file = currentFile else { return }
        let sr = file.processingFormat.sampleRate
        let frame = AVAudioFramePosition(seconds * sr)
        guard frame >= 0, frame < file.length else { return }
        let wasPlaying = isPlaying
        generation += 1
        let gen = generation
        playerNode.stop()
        segmentStartFrame = frame
        elapsed = seconds
        playerNode.scheduleSegment(
            file, startingFrame: frame,
            frameCount: AVAudioFrameCount(file.length - frame),
            at: nil, completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in self?.handleCompletion(generation: gen) }
        }
        if wasPlaying {
            try? engine.start()
            playerNode.play()
        }
    }

    // MARK: - Internals

    private func startCurrent() async {
        guard let track = currentTrack else { return }
        generation += 1
        let gen = generation
        isLoading = true
        statusText = "直接再生: 読み込み中"
        guard let fileURL = await localFile(for: track) else {
            if gen == generation {
                isLoading = false
                isPlaying = false
                statusText = "直接再生: 音源の取得に失敗しました"
            }
            return
        }
        guard gen == generation else { return }
        do {
            let file = try AVAudioFile(forReading: fileURL)
            setupEngineIfNeeded()
            activateSession()
            playerNode.stop()
            currentFile = file
            scheduleFlushedByEngineStop = false
            duration = Double(file.length) / file.processingFormat.sampleRate
            segmentStartFrame = 0
            elapsed = 0
            playerNode.scheduleFile(
                file, at: nil, completionCallbackType: .dataPlayedBack
            ) { [weak self] _ in
                Task { @MainActor in self?.handleCompletion(generation: gen) }
            }
            try engine.start()
            playerNode.play()
            isPlaying = true
            isLoading = false
            statusText = "直接再生: 再生中"
            startProgressLoop()
            prefetchNext()
        } catch {
            isLoading = false
            isPlaying = false
            statusText = "直接再生: 再生エラー \(error.localizedDescription)"
        }
    }

    private func handleCompletion(generation gen: Int) {
        guard gen == generation, isPlaying else { return }
        if repeatMode == "one" {
            Task { await startCurrent() }
            return
        }
        if !advanceInOrder(wrap: repeatMode == "all") {
            isPlaying = false
            elapsed = duration
            statusText = "直接再生: 再生終了"
        }
    }

    @discardableResult
    private func advanceInOrder(wrap: Bool) -> Bool {
        if orderPos + 1 < playOrder.count {
            orderPos += 1
        } else if wrap, !playOrder.isEmpty {
            orderPos = 0
        } else {
            return false
        }
        currentIndex = playOrder[orderPos]
        Task { await startCurrent() }
        return true
    }

    private func startProgressLoop() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.isPlaying, let file = self.currentFile,
                   let nt = self.playerNode.lastRenderTime,
                   let pt = self.playerNode.playerTime(forNodeTime: nt) {
                    let sr = file.processingFormat.sampleRate
                    var e = Double(self.segmentStartFrame + pt.sampleTime) / sr
                    if self.duration > 0 { e = min(e, self.duration) }
                    self.elapsed = e
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func prefetchNext() {
        let nextPos = orderPos + 1
        guard nextPos < playOrder.count else { return }
        let track = queue[playOrder[nextPos]]
        Task { _ = await localFile(for: track) }
    }

    // MARK: - Download + cache

    private func cacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("direct-audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func localFile(for track: DirectTrack) async -> URL? {
        // Saved library copies live in Documents and are never
        // purged by iOS; they win over the playback cache. Library
        // copies are the user's explicit downloads and are NOT
        // quality-refreshed here: deleting and re-saving a track
        // is the documented way to upgrade those.
        if let lib = libraryFile(for: track.videoId) { return lib }
        let dir = cacheDirectory()
        // The relay serves FLAC (Opus source in a lossless wrap) when
        // it can, AAC m4a otherwise; accept either cache entry. FLAC
        // is checked first so an upgraded copy wins over a stale m4a.
        var cached: URL?
        for ext in ["flac", "m4a", "mp3"] {
            let p = dir.appendingPathComponent(track.videoId + "." + ext)
            if FileManager.default.fileExists(atPath: p.path) { cached = p; break }
        }
        let isRemix = RemixManager.originalId(fromRemixId: track.videoId) != nil
        guard let cached else {
            return await downloadToCache(for: track, in: dir)
        }
        // HQ catch-up (2026-12-22): a cache entry downloaded before
        // the relay's best-quality fetch existed can be a
        // ~140kbps-era copy, and because the cache is checked before
        // the network, the relay's lazy upgrade would never run for
        // it — the old copy would keep playing forever (confirmed
        // with 8tm9rXlcwBY, cached 2026-12-11). So an entry plays
        // as-is only when the relay confirmed it as best quality
        // (the "<videoId>.hq" sidecar, stamped from the relay's
        // X-Audio-HQ response header at download time) or when a
        // re-download was already attempted recently
        // ("<videoId>.hqcheck", 24h). An unconfirmed entry is
        // re-downloaded once: the relay upgrades its own copy
        // first and serves the result, which then replaces the
        // phone copy. If the re-download fails, the cached copy
        // plays anyway — an upgrade must never break playback.
        if isRemix || Self.isHQConfirmed(in: dir, videoId: track.videoId)
            || Self.hqCheckIsFresh(in: dir, videoId: track.videoId) {
            return cached
        }
        if let fresh = await downloadToCache(for: track, in: dir) {
            return fresh
        }
        return cached
    }

    /// Download a track's audio from the relay into the playback
    /// cache, deduplicating concurrent fetches per videoId, and
    /// stamp the quality the relay served (its X-Audio-HQ response
    /// header) into the sidecar files described in localFile().
    private func downloadToCache(for track: DirectTrack, in dir: URL) async -> URL? {
        if let task = inflight[track.videoId] { return await task.value }
        // Remix tracks carry the synthetic id remix-<videoId> and
        // are normally pre-downloaded into the library by
        // RemixManager; if one is played before that (or the file
        // was purged), fetch the generated mp3 from /remix/file
        // instead of asking /track for a video that does not exist.
        let remixOriginal = RemixManager.originalId(fromRemixId: track.videoId)
        let url: URL?
        if let remixOriginal {
            url = relay?.remixFileURL(videoId: remixOriginal)
        } else {
            url = relay?.trackURL(videoId: track.videoId)
        }
        guard let url else { return nil }
        let videoId = track.videoId
        let task = Task { () -> URL? in
            do {
                var req = URLRequest(url: url)
                req.cachePolicy = .reloadIgnoringLocalCacheData
                let (tmp, resp) = try await Self.audioDownloadSession.download(for: req)
                guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
                let ext: String
                if remixOriginal != nil || (resp.mimeType?.contains("mpeg") ?? false) {
                    ext = "mp3"
                } else if resp.mimeType?.contains("flac") ?? false {
                    ext = "flac"
                } else {
                    ext = "m4a"
                }
                let dest = dir.appendingPathComponent(videoId + "." + ext)
                // Drop sibling copies in the other formats: a
                // stale pre-upgrade file must not shadow (or
                // outlive) the fresh one.
                for other in ["flac", "m4a", "mp3"] where other != ext {
                    try? FileManager.default.removeItem(
                        at: dir.appendingPathComponent(videoId + "." + other))
                }
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                if remixOriginal == nil {
                    Self.recordHQState(
                        in: dir, videoId: videoId,
                        isHQ: http.value(forHTTPHeaderField: "X-Audio-HQ") == "1")
                }
                return dest
            } catch {
                return nil
            }
        }
        inflight[track.videoId] = task
        let result = await task.value
        inflight[track.videoId] = nil
        return result
    }

    /// "<videoId>.hq" in the cache directory: the relay served
    /// this track at its best quality (X-Audio-HQ: 1) when the
    /// cached copy was downloaded.
    private static func isHQConfirmed(in dir: URL, videoId: String) -> Bool {
        FileManager.default.fileExists(
            atPath: dir.appendingPathComponent(videoId + ".hq").path)
    }

    /// "<videoId>.hqcheck" in the cache directory: a re-download
    /// already happened and the relay still served the legacy
    /// quality (e.g. its own upgrade attempt failed). The stamp
    /// stays fresh for 24 hours so the whole file is not pulled
    /// again on every play; the relay retries its side when its
    /// cookies are refreshed, and this cadence lets the phone
    /// follow along.
    private static func hqCheckIsFresh(in dir: URL, videoId: String) -> Bool {
        let p = dir.appendingPathComponent(videoId + ".hqcheck")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: p.path),
              let mtime = attrs[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(mtime) < 24 * 60 * 60
    }

    private static func recordHQState(in dir: URL, videoId: String, isHQ: Bool) {
        let hq = dir.appendingPathComponent(videoId + ".hq")
        let check = dir.appendingPathComponent(videoId + ".hqcheck")
        if isHQ {
            try? Data().write(to: hq)
            try? FileManager.default.removeItem(at: check)
        } else {
            try? Data().write(to: check)
        }
    }

    // MARK: - Saved library (persistent downloads)

    /// Tracks the user explicitly saved. Unlike the playback cache
    /// (Caches/, which iOS may purge at any time), the library lives
    /// in Documents/, survives, and plays fully offline — the direct
    /// route already moves whole files, so "download" is just a
    /// promise not to throw the file away (added 2026-11-30 at the
    /// user's suggestion).
    @Published private(set) var savedTracks: [DirectTrack] = []

    private func libraryDirectory() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("direct-library", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var libraryIndexURL: URL {
        libraryDirectory().appendingPathComponent("index.json")
    }

    private func loadLibrary() {
        guard let data = try? Data(contentsOf: libraryIndexURL),
              let tracks = try? JSONDecoder().decode([DirectTrack].self, from: data)
        else { return }
        savedTracks = tracks
    }

    private func persistLibrary() {
        if let data = try? JSONEncoder().encode(savedTracks) {
            try? data.write(to: libraryIndexURL, options: .atomic)
        }
    }

    func isSaved(_ track: DirectTrack) -> Bool {
        savedTracks.contains { $0.videoId == track.videoId }
    }

    private func libraryFile(for videoId: String) -> URL? {
        // mp3 = generated Remix files (remix-<videoId>.mp3),
        // downloaded into this same folder by RemixManager.
        for ext in ["flac", "m4a", "mp3"] {
            let p = libraryDirectory().appendingPathComponent(videoId + "." + ext)
            if FileManager.default.fileExists(atPath: p.path) { return p }
        }
        return nil
    }

    /// Save a track into the persistent library, downloading it
    /// first if it is not on the phone yet.
    func saveToLibrary(_ track: DirectTrack) async {
        guard !isSaved(track) else { return }
        guard let src = await localFile(for: track) else { return }
        let dest = libraryDirectory().appendingPathComponent(src.lastPathComponent)
        if src.path != dest.path {
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.copyItem(at: src, to: dest)
        }
        // Never record an entry whose file is not actually there.
        guard FileManager.default.fileExists(atPath: dest.path) else { return }
        savedTracks.append(track)
        persistLibrary()
        // The single save entry point (bulk save funnels through
        // here too): queue the Remix generation job.
        remix?.handleSaved(track)
    }

    func removeFromLibrary(_ track: DirectTrack) {
        // Delete every local file of the original: a track can
        // have been re-saved in the other format after a quality
        // upgrade, so do not stop at the first hit.
        for ext in ["flac", "m4a"] {
            let f = libraryDirectory()
                .appendingPathComponent(track.videoId + "." + ext)
            try? FileManager.default.removeItem(at: f)
        }
        // The downloaded Remix belongs to the saved track, so it
        // goes with it. The relay-side job is kept, so saving the
        // track again re-downloads the Remix as-is instead of
        // regenerating it.
        remix?.handleRemoved(track)
        // Also drop the playback cache copies of this track (and
        // of its Remix), including the HQ sidecar stamps.
        // localFile() prefers the cache over the network, so
        // leaving them would make a re-save silently restore the
        // old-quality file instead of fetching the upgraded one
        // from the relay (found 2026-12-22).
        let cacheDir = cacheDirectory()
        for id in [track.videoId, "remix-" + track.videoId] {
            inflight[id]?.cancel()
            inflight[id] = nil
            for ext in ["flac", "m4a", "mp3", "hq", "hqcheck"] {
                let f = cacheDir.appendingPathComponent(id + "." + ext)
                try? FileManager.default.removeItem(at: f)
            }
        }
        // Also purge any shared-HTTP-cache entries for this
        // track's URLs: copies held by URLCache live outside our
        // directories and would otherwise resurrect the file on
        // the next "download" without a network request.
        for u in [relay?.trackURL(videoId: track.videoId),
                  relay?.remixFileURL(videoId: track.videoId)]
            .compactMap({ $0 }) {
            URLCache.shared.removeCachedResponse(for: URLRequest(url: u))
        }
        savedTracks.removeAll { $0.videoId == track.videoId }
        persistLibrary()
    }

    // MARK: - Bulk remove (delete the whole library)

    /// Progress of a "delete all downloads" run. Each track's
    /// removal is only a handful of file deletions, but with
    /// 100+ saved tracks the whole run still takes a moment,
    /// so it reports progress like bulk save does.
    struct BulkRemoveState {
        var total: Int
        var done: Int = 0
        var isRunning: Bool = true
        var wasCancelled: Bool = false
    }

    @Published private(set) var bulkRemove: BulkRemoveState?
    private var bulkRemoveTask: Task<Void, Never>?

    /// Delete every saved track, each with exactly the same
    /// scope as removeFromLibrary: library files (original +
    /// Remix), playback-cache copies, URLCache entries and the
    /// saved record (which also rewrites the index). Added
    /// 2026-12-22: clearing a large library one row at a time
    /// was too much manual work.
    func removeAllFromLibrary() {
        guard bulkRemove?.isRunning != true else { return }
        let snapshot = savedTracks
        guard !snapshot.isEmpty else { return }
        bulkRemove = BulkRemoveState(total: snapshot.count)
        bulkRemoveTask = Task { [weak self] in
            guard let self else { return }
            for track in snapshot {
                if Task.isCancelled { break }
                self.removeFromLibrary(track)
                self.bulkRemove?.done += 1
                // Let the progress UI breathe between tracks.
                await Task.yield()
            }
            self.bulkRemove?.wasCancelled = Task.isCancelled
            self.bulkRemove?.isRunning = false
        }
    }

    func cancelBulkRemove() {
        bulkRemoveTask?.cancel()
    }

    func dismissBulkRemove() {
        if bulkRemove?.isRunning != true { bulkRemove = nil }
    }

    // MARK: - Bulk save (whole playlist)

    /// Progress of a "save the whole playlist" run. Sequential by
    /// design: the relay downloads/transcodes one track at a time,
    /// and each phone-side fetch is a full file.
    struct BulkSaveState {
        var total: Int
        var done: Int = 0
        var failed: Int = 0
        var currentTitle: String = ""
        var isRunning: Bool = true
        var wasCancelled: Bool = false
    }

    @Published private(set) var bulkSave: BulkSaveState?
    private var bulkSaveTask: Task<Void, Never>?

    func startBulkSave(_ tracks: [DirectTrack]) {
        guard bulkSave?.isRunning != true else { return }
        // Dedupe by videoId, keep order; already-saved tracks count
        // as done without any network work.
        var seen = Set<String>()
        let unique = tracks.filter { seen.insert($0.videoId).inserted }
        bulkSave = BulkSaveState(total: unique.count)
        bulkSaveTask = Task { [weak self] in
            guard let self else { return }
            for track in unique {
                if Task.isCancelled { break }
                if self.isSaved(track) {
                    self.bulkSave?.done += 1
                    continue
                }
                self.bulkSave?.currentTitle = track.title
                await self.saveToLibrary(track)
                if self.isSaved(track) {
                    self.bulkSave?.done += 1
                } else {
                    self.bulkSave?.failed += 1
                }
            }
            self.bulkSave?.currentTitle = ""
            self.bulkSave?.wasCancelled = Task.isCancelled
            self.bulkSave?.isRunning = false
        }
    }

    func cancelBulkSave() {
        bulkSaveTask?.cancel()
    }

    func dismissBulkSave() {
        if bulkSave?.isRunning != true { bulkSave = nil }
    }
}
