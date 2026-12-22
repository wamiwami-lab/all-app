import Foundation

/// Remix: every saved track gets a generated remix on the K70
/// relay (serial queue there), and the finished mp3 is downloaded
/// into the same Documents/direct-library folder as the saved
/// originals, under the synthetic id `remix-<videoId>`. That makes a
/// remix just another DirectTrack for the direct player — queue,
/// shuffle, EQ and offline playback all work unchanged — while the
/// saved-library index (index.json) stays free of remix entries:
/// the remix playlist is derived from savedTracks + job statuses.
///
/// Generation is triggered from DirectPlayer.saveToLibrary (the one
/// save entry point, bulk save included) when autoGenerate is on;
/// pre-existing saved tracks are covered by the settings bulk
/// button and by per-row generate/retry in the remix screen.
@MainActor
final class RemixManager: ObservableObject {
    /// Set by MusicAppState; the relay client knows the server address.
    var relay: RelayClient?

    /// Auto-generate on save. Default ON (user decision 2026-12-10);
    /// UserDefaults.bool defaults to false, so absence means ON.
    private static let autoGenerateKey = "musicapp.remixAutoGenerate"
    @Published var autoGenerate: Bool =
        UserDefaults.standard.object(forKey: RemixManager.autoGenerateKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoGenerate, forKey: Self.autoGenerateKey) }
    }

    /// Latest known job per original videoId (from /remix/list).
    @Published private(set) var statuses: [String: RemixJobStatus] = [:]
    /// Original videoIds whose remix mp3 is already on this phone.
    @Published private(set) var downloaded: Set<String> = []
    @Published private(set) var isRefreshing = false

    private var downloading: Set<String> = []

    /// Same reasoning as DirectPlayer.audioDownloadSession: file
    /// downloads must not be served from the shared HTTP cache
    /// (URLCache), which survives our own file deletions.
    private static let fileDownloadSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    init() {
        refreshDownloaded()
    }

    static func remixId(for videoId: String) -> String { "remix-" + videoId }

    static func originalId(fromRemixId id: String) -> String? {
        id.hasPrefix("remix-") ? String(id.dropFirst("remix-".count)) : nil
    }

    /// The playable remix counterpart of a saved track.
    func remixTrack(for track: DirectTrack) -> DirectTrack {
        DirectTrack(
            videoId: Self.remixId(for: track.videoId),
            title: track.title + " (Remix)",
            artist: track.artist,
            album: track.album,
            duration: track.duration,
            thumbnailURL: track.thumbnailURL
        )
    }

    func status(for track: DirectTrack) -> RemixJobStatus? {
        statuses[track.videoId]
    }

    func isDownloaded(_ track: DirectTrack) -> Bool {
        downloaded.contains(track.videoId)
    }

    /// A remix counts as playable once the job is done AND the file
    /// is on the phone (done-but-not-downloaded rows offer the
    /// download instead, which refresh() also does automatically).
    func isPlayable(_ track: DirectTrack) -> Bool {
        status(for: track)?.state == "done" && isDownloaded(track)
    }

    // MARK: - Triggers

    /// Called by DirectPlayer after a track lands in the saved
    /// library. Fire-and-forget: saving must never wait on the
    /// relay, and a missed submit is reconciled by the next
    /// refresh / bulk generate (the relay enqueue is idempotent).
    func handleSaved(_ track: DirectTrack) {
        guard autoGenerate, Self.originalId(fromRemixId: track.videoId) == nil
        else { return }
        Task { await submit(track) }
    }

    /// Called by DirectPlayer when a saved track is removed from
    /// the library: the downloaded Remix file goes with it. The
    /// relay-side job is untouched, so re-saving the track later
    /// re-downloads the same Remix instead of regenerating it.
    func handleRemoved(_ track: DirectTrack) {
        let f = Self.libraryDirectory()
            .appendingPathComponent(Self.remixId(for: track.videoId) + ".mp3")
        try? FileManager.default.removeItem(at: f)
        downloaded.remove(track.videoId)
    }

    func submit(_ track: DirectTrack) async {
        guard let relay else { return }
        if let status = await relay.submitRemix(track: track) {
            statuses[track.videoId] = status
        }
    }

    func retry(_ track: DirectTrack) async {
        guard let relay else { return }
        if let status = await relay.retryRemix(videoId: track.videoId) {
            statuses[track.videoId] = status
        } else {
            // No job on the relay (e.g. it was reset): a fresh
            // submit is the same thing from the user's seat.
            await submit(track)
        }
    }

    /// Bulk-generate for already-saved tracks (settings button).
    /// Skips tracks that are done or already in flight; failed and
    /// never-submitted ones are (re-)queued. Sequential submits —
    /// the relay queue is serial anyway.
    func submitAll(_ tracks: [DirectTrack]) async {
        await refresh()
        for track in tracks {
            let state = status(for: track)?.state
            if state == "done" || state == "queued" || state == "running" {
                continue
            }
            await submit(track)
        }
    }

    // MARK: - Status + download

    /// Pull all job statuses and download any finished remix that
    /// is not on the phone yet. Called when the library / remix
    /// screens appear and every 10 s while the remix screen is up.
    func refresh() async {
        guard let relay, !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        refreshDownloaded()
        guard let jobs = await relay.remixList() else { return }
        statuses = Dictionary(jobs.map { ($0.videoId, $0) },
                              uniquingKeysWith: { _, new in new })
        for job in jobs where job.state == "done" && !downloaded.contains(job.videoId) {
            await download(videoId: job.videoId)
        }
    }

    /// Make sure one remix file is on the phone; true when playable.
    func ensureDownloaded(_ track: DirectTrack) async -> Bool {
        refreshDownloaded()
        if downloaded.contains(track.videoId) { return true }
        await download(videoId: track.videoId)
        return downloaded.contains(track.videoId)
    }

    private func download(videoId: String) async {
        if downloading.contains(videoId) {
            while downloading.contains(videoId) {
                try? await Task.sleep(for: .milliseconds(200))
            }
            return
        }
        guard let relay, let url = relay.remixFileURL(videoId: videoId)
        else { return }
        downloading.insert(videoId)
        defer { downloading.remove(videoId) }
        do {
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            let (tmp, resp) = try await Self.fileDownloadSession.download(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
            let attrs = try? FileManager.default
                .attributesOfItem(atPath: tmp.path)
            guard ((attrs?[.size] as? NSNumber)?.intValue ?? 0) > 0
            else { return }
            let dest = Self.libraryDirectory()
                .appendingPathComponent(Self.remixId(for: videoId) + ".mp3")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            downloaded.insert(videoId)
        } catch {
            // Left undownloaded; the next refresh retries.
        }
    }

    private func refreshDownloaded() {
        let dir = Self.libraryDirectory()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        downloaded = Set(names.compactMap { name -> String? in
            guard name.hasPrefix("remix-"), name.hasSuffix(".mp3") else { return nil }
            return String(name.dropFirst("remix-".count).dropLast(".mp3".count))
        })
    }

    /// Same folder DirectPlayer's saved library uses
    /// (Documents/direct-library); kept in sync by convention so
    /// libraryFile(for:) finds remix-<videoId>.mp3.
    private static func libraryDirectory() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("direct-library", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
