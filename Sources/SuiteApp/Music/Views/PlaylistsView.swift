import SwiftUI

struct PlaylistsView: View {
    @EnvironmentObject var state: MusicAppState
    @State private var playlists: [MAPlaylist] = []
    @State private var shelves: [HomeShelf] = []
    @State private var homeLoading = false

    // 表示の作り直し（2026-11-30、本人依頼）：プレイリスト一覧を
    // YouTube Music と同じ「左に正方形サムネ＋タイトル＋サブタイトル」
    // の行リストに変更（2列タイルは廃止）。あわせて同じタブの上部に
    // YouTube Music ホームのおすすめ棚（中継 /home）を置く。
    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    shelvesSection
                    if !shelves.isEmpty {
                        Text("プレイリスト")
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.top, 22)
                            .padding(.bottom, 2)
                    }
                    ForEach(playlists) { playlist in
                        NavigationLink {
                            PlaylistTracksView(playlist: playlist)
                        } label: {
                            PlaylistRow(playlist: playlist)
                        }
                        .buttonStyle(.plain)
                        Divider().padding(.leading, 86)
                    }
                }
                .padding(.vertical, 6)
                }
            }
            .navigationTitle("プレイリスト")
            .toolbarColorScheme(.dark, for: .navigationBar)
            .task { await load() }
            .refreshable { await load() }
        }
    }

    // おすすめ棚の置き場。読み込み中はこの場所だけに小さく
    // インジケータを出し、失敗・空なら棚ごと出さない
    // （プレイリスト一覧は従来どおり動く）。
    @ViewBuilder
    private var shelvesSection: some View {
        if homeLoading && shelves.isEmpty {
            HStack {
                Spacer()
                ProgressView().tint(.white)
                Spacer()
            }
            .padding(.vertical, 14)
        }
        ForEach(Array(shelves.enumerated()), id: \.offset) { _, shelf in
            HomeShelfRow(shelf: shelf)
        }
    }

    private func load() async {
        async let homeFetch: Void = loadHome()
        let fetched = (try? await state.ma.playlists()) ?? []
        // Most recently played first (timestamps recorded when a playlist
        // is started from this app); never-played ones keep MA's order.
        let lastPlayed = MAClient.playlistLastPlayed()
        playlists = fetched.enumerated()
            .sorted { a, b in
                let ta = lastPlayed[a.element.id] ?? 0
                let tb = lastPlayed[b.element.id] ?? 0
                return ta != tb ? ta > tb : a.offset < b.offset
            }
            .map { $0.element }
        await homeFetch
    }

    private func loadHome() async {
        // The relay is only configured during the direct route's
        // connect; point it at the same host so the shelves also
        // load on the MA route (their playback still goes direct).
        if !state.relay.isConfigured, !state.host.isEmpty {
            state.relay.configure(host: state.host)
        }
        guard state.relay.isConfigured else { return }
        homeLoading = true
        defer { homeLoading = false }
        if let fetched = try? await state.relay.home() {
            shelves = fetched
        }
    }
}

/// One playlist row in YouTube Music's library layout: a square
/// thumbnail on the left, the name, and a subtitle line under it.
struct PlaylistRow: View {
    let playlist: MAPlaylist

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let s = playlist.imageURL, let url = URL(string: s.upgradedArtworkURLString(large: false)) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img): img.resizable().scaledToFill()
                        default: placeholderIcon
                        }
                    }
                } else {
                    placeholderIcon
                }
            }
            .frame(width: 56, height: 56)
            .background(Color.white.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.name)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private var placeholderIcon: some View {
        Image(systemName: "music.note.list")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// MA's library listing carries no owner or track count, so the
    /// subtitle names the source the playlist comes from — the part
    /// of YouTube Music's "owner • N tracks" line we actually know.
    private var subtitle: String {
        let domain = (playlist.providerInstance ?? "")
            .split(separator: "-").first.map(String.init) ?? ""
        switch domain {
        case "ytmusic": return "YouTube Music"
        case "builtin": return "Music Assistant"
        case "": return "プレイリスト"
        default: return domain
        }
    }
}

/// One YouTube Music home shelf inside the playlists tab: a section
/// title and a horizontally scrolling row of cards, as on the YTM
/// home tab. Colors stay the app's dark/amber identity; only the
/// structure follows YTM.
struct HomeShelfRow: View {
    @EnvironmentObject var state: MusicAppState
    let shelf: HomeShelf

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(shelf.title)
                .font(.title3.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(Array(shelf.items.enumerated()), id: \.offset) { _, item in
                        shelfCard(item)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .padding(.top, 14)
    }

    @ViewBuilder
    private func shelfCard(_ item: HomeShelfItem) -> some View {
        if item.isPlayable {
            Button {
                play(item)
            } label: {
                HomeShelfCard(item: item)
            }
            .buttonStyle(PressHighlightButtonStyle())
        } else if item.isOpenable, let browseId = item.browseId {
            NavigationLink {
                RelayPlaylistView(title: item.title, browseId: browseId,
                                  thumbnailURL: item.thumbnailURL)
            } label: {
                HomeShelfCard(item: item)
            }
            .buttonStyle(.plain)
        } else {
            HomeShelfCard(item: item)
        }
    }

    /// Play the tapped song/video with the shelf's playable items
    /// as the queue, starting at the tapped one. Shelf items only
    /// exist as YouTube video ids, so they always go through the
    /// direct route (the same entry point relay search results
    /// use); on the MA route, stop MA playback first so the two
    /// routes never sound at once. Once playback is under way, the
    /// tapped track's radio mix is fetched in the background and
    /// appended to the queue, so the music continues past the
    /// shelf's fixed list with related (often unheard) tracks
    /// instead of ending with the user's existing songs.
    private func play(_ item: HomeShelfItem) {
        let tracks = shelf.playableTracks
        guard let track = item.directTrack,
              let index = tracks.firstIndex(of: track) else { return }
        Task {
            if !state.directMode { await state.stop() }
            await state.playDirectList(tracks, index: index)
            state.extendQueueWithRadio(seed: track, queueSnapshot: tracks)
        }
    }
}

struct HomeShelfCard: View {
    let item: HomeShelfItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Group {
                if let s = item.thumbnailURL, let url = URL(string: s.upgradedArtworkURLString(large: false)) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img): img.resizable().scaledToFill()
                        default: placeholderIcon
                        }
                    }
                } else {
                    placeholderIcon
                }
            }
            .frame(width: 140, height: 140)
            .background(Color.white.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(item.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .frame(width: 140, alignment: .leading)
            if !item.subtitle.isEmpty {
                Text(item.subtitle)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                    .frame(width: 140, alignment: .leading)
            }
        }
    }

    private var placeholderIcon: some View {
        Image(systemName: item.isOpenable ? "music.note.list" : "music.note")
            .font(.title)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Track list for a YouTube Music playlist/album that came from a
/// home shelf. MA does not know these, so the tracks come from the
/// relay (/playlist, which also resolves album browseIds) and play
/// on the direct route, like relay search results.
struct RelayPlaylistView: View {
    @EnvironmentObject var state: MusicAppState
    let title: String
    let browseId: String
    let thumbnailURL: String?
    @State private var tracks: [DirectTrack] = []
    @State private var loading = true

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
            LazyVStack(spacing: 0) {
                if loading {
                    ProgressView("読み込み中…")
                        .tint(.white)
                        .padding()
                }
                if !tracks.isEmpty {
                    header
                    Button {
                        playFrom(0, shuffled: true)
                    } label: {
                        HStack {
                            Spacer()
                            Image(systemName: "shuffle")
                            Text("シャッフル再生").bold()
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(appAccentDeep)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    PlaylistBulkSaveSection(tracks: tracks)
                }
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    FlashRow {
                        playFrom(index, shuffled: false)
                    } content: {
                        DirectTrackRow(track: track)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                    Divider().padding(.leading, 86)
                }
            }
            }
        }
        .navigationTitle(title)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .task { await load() }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Group {
                if let s = thumbnailURL, let url = URL(string: s.upgradedArtworkURLString(large: false)) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img): img.resizable().scaledToFill()
                        default: headerPlaceholder
                        }
                    }
                } else {
                    headerPlaceholder
                }
            }
            .frame(width: 64, height: 64)
            .background(Color.white.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text("\(tracks.count) 曲")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var headerPlaceholder: some View {
        Image(systemName: "music.note.list")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func playFrom(_ index: Int, shuffled: Bool) {
        Task {
            if !state.directMode { await state.stop() }
            if shuffled {
                state.direct.shuffleEnabled = true
                await state.playDirectList(tracks, index: 0)
            } else {
                await state.playDirectList(tracks, index: index)
            }
        }
    }

    private func load() async {
        // Same safety net as the playlists tab: on the MA route the
        // relay may not have been configured yet.
        if !state.relay.isConfigured, !state.host.isEmpty {
            state.relay.configure(host: state.host)
        }
        loading = true
        defer { loading = false }
        tracks = (try? await state.relay.playlist(id: browseId))?.tracks ?? []
    }
}

struct PlaylistTracksView: View {
    @EnvironmentObject var state: MusicAppState
    let playlist: MAPlaylist
    @State private var tracks: [MATrack] = []
    @State private var loading = true

    /// Tracks of this playlist that the direct route can fetch
    /// (YouTube-backed). Others are silently out of scope for
    /// offline saving.
    private var directTracks: [DirectTrack] {
        tracks.compactMap { DirectTrack($0) }
    }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
            LazyVStack(spacing: 0) {
                if loading {
                    ProgressView("読み込み中…")
                        .tint(.white)
                        .padding()
                }
                if !tracks.isEmpty {
                    header
                    Button {
                        Task { await state.playPlaylistShuffled(playlist) }
                    } label: {
                        HStack {
                            Spacer()
                            Image(systemName: "shuffle")
                            Text("シャッフル再生").bold()
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(appAccentDeep)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    PlaylistBulkSaveSection(tracks: directTracks)
                }
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    FlashRow {
                        // Play this specific track; the rest of the playlist
                        // follows in the queue (implemented in MAClient).
                        Task {
                            await state.playPlaylist(playlist, trackIndex: index)
                        }
                    } content: {
                        TrackRow(track: track)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                    }
                    Divider().padding(.leading, 86)
                }
            }
            }
        }
        .navigationTitle(playlist.name)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .task { await load() }
    }

    // 曲一覧の頭に、プレイリストの顔（ジャケット＋名前＋曲数）を置く。
    private var header: some View {
        HStack(spacing: 14) {
            Group {
                if let s = playlist.imageURL, let url = URL(string: s.upgradedArtworkURLString(large: false)) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img): img.resizable().scaledToFill()
                        default: headerPlaceholder
                        }
                    }
                } else {
                    headerPlaceholder
                }
            }
            .frame(width: 64, height: 64)
            .background(Color.white.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(playlist.name)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text("\(tracks.count) 曲")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var headerPlaceholder: some View {
        Image(systemName: "music.note.list")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func load() async {
        // Saving goes through the relay even on the MA route; make
        // sure it knows the server address (the playlists tab does
        // the same when loading the home shelves).
        if !state.relay.isConfigured, !state.host.isEmpty {
            state.relay.configure(host: state.host)
        }
        loading = true
        defer { loading = false }
        guard let pid = playlist.providerItemID, let inst = playlist.providerInstance else {
            tracks = []
            return
        }
        tracks = (try? await state.ma.playlistTracks(itemID: pid, providerInstance: inst, limit: 500)) ?? []
    }
}

/// Whole-playlist save section shared by both playlist track
/// screens: MA library playlists (PlaylistTracksView) and
/// YouTube playlists/albums opened from the home shelves
/// (RelayPlaylistView). Until 2026-12-20 the section only existed
/// in PlaylistTracksView and only in direct mode, so a YouTube
/// playlist opened from a shelf — or any playlist browsed on the
/// MA route — had no save button at all.
///
/// Saving always runs through the direct route's library
/// (DirectPlayer.startBulkSave), whatever the current playback
/// route is: it dedupes by videoId, skips tracks already saved,
/// and every save funnels through saveToLibrary, so neither a
/// second tap nor the other screen can double-save a track or
/// double-queue its Remix job. Progress lives on DirectPlayer,
/// so a run started here shows on both screens.
struct PlaylistBulkSaveSection: View {
    @EnvironmentObject var state: MusicAppState
    let tracks: [DirectTrack]
    @State private var confirmSave = false

    private var unsavedCount: Int {
        tracks.filter { !state.direct.isSaved($0) }.count
    }

    var body: some View {
        if let bulk = state.direct.bulkSave {
            VStack(alignment: .leading, spacing: 8) {
                if bulk.isRunning {
                    Text("保存中… \(bulk.done + bulk.failed)/\(bulk.total) 曲")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    if !bulk.currentTitle.isEmpty {
                        Text(bulk.currentTitle)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                    ProgressView(value: Double(bulk.done + bulk.failed),
                                 total: Double(max(bulk.total, 1)))
                        .tint(appAccentDeep)
                    Button("中止", role: .destructive) { state.direct.cancelBulkSave() }
                        .font(.subheadline)
                } else {
                    Text(bulk.wasCancelled
                         ? "中止しました（\(bulk.done) 曲を保存済み）"
                         : "保存が終わりました（\(bulk.done) 曲\(bulk.failed > 0 ? "、\(bulk.failed) 曲は失敗" : "")）")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                    Button("閉じる") { state.direct.dismissBulkSave() }
                        .font(.subheadline)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        } else if unsavedCount > 0 {
            Button {
                confirmSave = true
            } label: {
                HStack {
                    Spacer()
                    Image(systemName: "arrow.down.circle")
                    Text("全曲を保存（あと \(unsavedCount) 曲）").bold()
                    Spacer()
                }
                .padding(.vertical, 6)
            }
            .buttonStyle(.bordered)
            .tint(appAccentDeep)
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
            .confirmationDialog("全曲を保存しますか？", isPresented: $confirmSave, titleVisibility: .visible) {
                Button("保存する（\(unsavedCount) 曲）") {
                    startSave()
                }
                Button("やめる", role: .cancel) {}
            } message: {
                Text("1曲ずつ中継サーバー経由で取得します。FLAC形式で1曲約15〜35MB、合計で数GBになることがあります。終わるまでアプリを開いたままにしてください。")
            }
        } else if !tracks.isEmpty {
            Text("全曲保存済み")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.65))
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
        }
    }

    private func startSave() {
        // Downloads go through the relay even when the playback
        // route is MA; make sure it knows the server address first.
        if !state.relay.isConfigured, !state.host.isEmpty {
            state.relay.configure(host: state.host)
        }
        guard state.relay.isConfigured else { return }
        state.direct.startBulkSave(tracks)
    }
}
