import SwiftUI

/// Button style that paints the label gray while pressed.
struct PressHighlightButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? Color.white.opacity(0.18) : Color.clear)
    }
}

/// A tappable row with guaranteed visible tap feedback. The previous
/// implementation relied on ButtonStyle.isPressed alone inside a List,
/// which on the user's iOS produced no visible highlight at all — so
/// these rows now live in a plain stack (no List) and additionally
/// flash gray for a beat after every tap.
struct FlashRow<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var flashing = false

    var body: some View {
        Button {
            flashing = true
            action()
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                flashing = false
            }
        } label: {
            content
        }
        .buttonStyle(PressHighlightButtonStyle())
        .background(flashing ? Color.white.opacity(0.18) : Color.clear)
    }
}

/// What the search screen is looking for. Songs keep the
/// route-linked behavior they always had; playlists always go
/// through the relay (public YouTube Music playlists) regardless
/// of the playback route, and play on the direct route.
enum SearchKind {
    case songs
    case playlists
}

struct SearchView: View {
    @EnvironmentObject var state: MusicAppState
    @State private var query = ""
    @State private var results: [MATrack] = []
    @State private var directResults: [DirectTrack] = []
    @State private var playlistResults: [PlaylistSearchResult] = []
    @State private var searchKind: SearchKind = .songs
    @State private var searching = false
    /// Typing-time candidates from the relay's /suggest (YouTube
    /// Music suggestions). Empty until the debounce fetch lands.
    @State private var suggestions: [String] = []
    /// The query the currently shown results belong to, per search
    /// kind. While the field text differs from this, the user is
    /// typing a new search and suggestions are shown instead of
    /// stale results (songs only; playlist search has no
    /// suggestions).
    @State private var searchedSongQuery = ""
    @State private var searchedPlaylistQuery = ""

    private var searchedQuery: String {
        searchKind == .songs ? searchedSongQuery : searchedPlaylistQuery
    }

    private var hasResults: Bool {
        state.directMode ? !directResults.isEmpty : !results.isEmpty
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespaces)
    }

    private var showSuggestions: Bool {
        searchKind == .songs && !trimmedQuery.isEmpty && trimmedQuery != searchedQuery
    }

    /// Past searches matching the current input, shown at the top
    /// of the suggestion list (instant, no network).
    private var historyMatches: [String] {
        guard showSuggestions else { return [] }
        let q = trimmedQuery
        return state.searchHistory.filter {
            $0 != q && $0.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(spacing: 0) {
                Picker("検索対象", selection: $searchKind) {
                    Text("曲").tag(SearchKind.songs)
                    Text("プレイリスト").tag(SearchKind.playlists)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 4)
                ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if showSuggestions {
                        suggestionsContent
                    } else if searchKind == .playlists {
                        playlistContent
                    } else if !hasResults {
                        historyContent
                    } else if state.directMode {
                        ForEach(Array(directResults.enumerated()), id: \.element.id) { idx, track in
                            FlashRow {
                                Task { await state.playDirectList(directResults, index: idx) }
                            } content: {
                                DirectTrackRow(track: track)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                            }
                            Divider().padding(.leading, 86)
                        }
                    } else {
                        ForEach(results) { track in
                            FlashRow {
                                Task { await state.playFromSearch(track) }
                            } content: {
                                TrackRow(track: track)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                            }
                            .contextMenu {
                                // Add-to-playlist exists in the MA API, but the YouTube
                                // Music provider rejects playlist edits server-side
                                // (verified on MA 2.10.12), so this is offered only for
                                // playlists whose provider supports editing.
                                Button("プレイリストに追加（対応プロバイダのみ）") {
                                    Task { await addToFirstEditablePlaylist(track) }
                                }
                            }
                            Divider().padding(.leading, 86)
                        }
                    }
                }
                }
            }
            .navigationTitle("検索")
            .searchable(text: $query, prompt: "曲名・アーティスト")
            .onSubmit(of: .search) { Task { await runSearch() } }
            .task(id: query) {
                // Debounced suggestion fetch while typing.
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { await refreshSuggestions() }
            }
            .overlay { if searching { ProgressView() } }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }

    /// Shown before a search runs (YouTube Music style): a horizontal
    /// row of tracks played from search, then past search keywords.
    @ViewBuilder
    private var historyContent: some View {
        if !state.recentTracks.isEmpty {
            Text("最近の検索")
                .font(.title3.bold())
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 4)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    ForEach(state.recentTracks) { rec in
                        Button {
                            Task { await state.playRecentTrack(rec) }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                RecentTrackArtwork(imageURL: rec.imageURL)
                                Text(rec.name)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .frame(width: 104, alignment: .leading)
                            }
                            .padding(4)
                        }
                        .buttonStyle(PressHighlightButtonStyle())
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        if !state.searchHistory.isEmpty {
            HStack {
                Text("検索履歴")
                    .font(.title3.bold())
                Spacer()
                Button("消去") { state.clearSearchHistory() }
                    .font(.caption)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 4)
            ForEach(state.searchHistory, id: \.self) { q in
                FlashRow {
                    query = q
                    Task { await runSearch() }
                } content: {
                    HStack(spacing: 12) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(.secondary)
                        Text(q).lineLimit(1)
                        Spacer()
                        Image(systemName: "arrow.up.left")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                Divider().padding(.leading, 52)
            }
        }
    }

    /// Suggestion rows shown while typing: matching past searches
    /// first (clock icon), then YouTube Music suggestions from the
    /// relay (magnifier icon). Tapping one runs that search at once.
    @ViewBuilder
    private var suggestionsContent: some View {
        ForEach(historyMatches, id: \.self) { q in
            FlashRow {
                applySuggestion(q)
            } content: {
                suggestionRow(icon: "clock.arrow.circlepath", text: q)
            }
            Divider().padding(.leading, 52)
        }
        ForEach(suggestions.filter { !historyMatches.contains($0) && $0 != trimmedQuery }, id: \.self) { s in
            FlashRow {
                applySuggestion(s)
            } content: {
                suggestionRow(icon: "magnifyingglass", text: s)
            }
            Divider().padding(.leading, 52)
        }
    }

    private func suggestionRow(icon: String, text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
            Text(text).lineLimit(1)
            Spacer()
            Image(systemName: "arrow.up.left")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func applySuggestion(_ s: String) {
        query = s
        Task { await runSearch() }
    }

    /// Fetch suggestions for the current input from the relay.
    /// The relay lives on the same host as MA, so in MA mode it is
    /// configured on demand from the shared host setting (the same
    /// safety net the playlist bulk-save uses). Failures just leave
    /// the previous suggestions in place.
    private func refreshSuggestions() async {
        guard searchKind == .songs else { return }
        let q = trimmedQuery
        guard !q.isEmpty, q != searchedQuery else { return }
        if !state.relay.isConfigured, !state.host.isEmpty {
            state.relay.configure(host: state.host)
        }
        guard state.relay.isConfigured else { return }
        let fetched = await state.relay.suggest(query: q)
        // Drop the response if the text moved on while fetching.
        guard trimmedQuery == q else { return }
        suggestions = fetched
    }

    /// Playlist-kind results: rows open RelayPlaylistView (the
    /// home-shelf playlist screen), which loads the tracks through
    /// the relay and plays them on the direct route.
    @ViewBuilder
    private var playlistContent: some View {
        if playlistResults.isEmpty {
            Text(searchedPlaylistQuery.isEmpty
                 ? "プレイリスト名やアーティスト名で検索できます（公開プレイリストのみ）"
                 : "見つかりませんでした")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 24)
        } else {
            ForEach(playlistResults) { item in
                NavigationLink {
                    RelayPlaylistView(title: item.title, browseId: item.browseId,
                                      thumbnailURL: item.thumbnailURL)
                } label: {
                    PlaylistSearchRow(item: item)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
                .buttonStyle(PressHighlightButtonStyle())
                Divider().padding(.leading, 86)
            }
        }
    }

    private func runSearch() async {
        state.recordSearchQuery(query)
        searching = true
        defer { searching = false }
        switch searchKind {
        case .songs:
            searchedSongQuery = trimmedQuery
            if state.directMode {
                directResults = (try? await state.relay.search(query: query)) ?? []
            } else {
                results = (try? await state.ma.searchTracks(query: query)) ?? []
            }
        case .playlists:
            searchedPlaylistQuery = trimmedQuery
            // Same safety net as suggestions: on the MA route the
            // relay may not be configured yet; playlist search
            // always goes through the relay.
            if !state.relay.isConfigured, !state.host.isEmpty {
                state.relay.configure(host: state.host)
            }
            playlistResults = (try? await state.relay.searchPlaylists(query: query)) ?? []
        }
    }

    private func addToFirstEditablePlaylist(_ track: MATrack) async {
        // Builtin/library playlists are editable; YouTube Music-backed ones
        // are not (the server task fails). We simply try the call and surface
        // the outcome through the shared error banner if it throws.
        guard let playlists = try? await state.ma.playlists(),
              let target = playlists.first(where: { $0.providerInstance == "builtin" }) else { return }
        try? await state.ma.addToPlaylist(dbPlaylistID: target.id, uris: [track.uri])
    }
}

private struct RecentTrackArtwork: View {
    let imageURL: String?

    var body: some View {
        Group {
            if let s = imageURL, let url = URL(string: s.upgradedArtworkURLString(large: false)) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let img): img.resizable().scaledToFill()
                    default: placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: 104, height: 104)
        .background(Color.white.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var placeholder: some View {
        Image(systemName: "music.note")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct TrackRow: View {
    let track: MATrack

    var body: some View {
        HStack(spacing: 14) {
            // Always render the artwork block so rows line up whether or
            // not the track has artwork. Enlarged in the 2026-11-23
            // layout pass (44 → 56) so rows read as track entries,
            // not as a settings list.
            Group {
                if let s = track.imageURL, let url = URL(string: s.upgradedArtworkURLString(large: false)) {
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
            .background(Color.white.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(track.name).lineLimit(1)
                Text(subtitle)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if track.duration > 0 {
                Text(formatDuration(track.duration)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var placeholderIcon: some View {
        Image(systemName: "music.note")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var subtitle: String {
        if track.artists.isEmpty { return track.album }
        if track.album.isEmpty { return track.artists }
        return "\(track.artists) • \(track.album)"
    }
}

func formatDuration(_ seconds: Int) -> String {
    "\(seconds / 60):\(String(format: "%02d", seconds % 60))"
}

/// Row for playlist search results; same layout as TrackRow, with
/// the playlist's author (and track count when the catalogue
/// reported one) as the subtitle.
struct PlaylistSearchRow: View {
    let item: PlaylistSearchResult

    var body: some View {
        HStack(spacing: 14) {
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
            .frame(width: 56, height: 56)
            .background(Color.white.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).lineLimit(1)
                Text(subtitle)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var placeholderIcon: some View {
        Image(systemName: "music.note.list")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var subtitle: String {
        if let count = item.trackCount {
            return item.author.isEmpty ? "\(count) 曲" : "\(item.author) • \(count) 曲"
        }
        return item.author
    }
}

/// Row for relay (direct route) search results; same layout as TrackRow.
struct DirectTrackRow: View {
    let track: DirectTrack

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let s = track.thumbnailURL, let url = URL(string: s.upgradedArtworkURLString(large: false)) {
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
            .background(Color.white.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title).lineLimit(1)
                Text(subtitle)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if track.duration > 0 {
                Text(formatDuration(track.duration)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var placeholderIcon: some View {
        Image(systemName: "music.note")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var subtitle: String {
        if track.artist.isEmpty { return track.album }
        if track.album.isEmpty { return track.artist }
        return "\(track.artist) • \(track.album)"
    }
}
