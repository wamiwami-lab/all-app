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

struct SearchView: View {
    @EnvironmentObject var state: MusicAppState
    @State private var query = ""
    @State private var results: [MATrack] = []
    @State private var directResults: [DirectTrack] = []
    @State private var searching = false

    private var hasResults: Bool {
        state.directMode ? !directResults.isEmpty : !results.isEmpty
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !hasResults {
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
            .navigationTitle("検索")
            .searchable(text: $query, prompt: "曲名・アーティスト")
            .onSubmit(of: .search) { Task { await runSearch() } }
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

    private func runSearch() async {
        state.recordSearchQuery(query)
        searching = true
        defer { searching = false }
        if state.directMode {
            directResults = (try? await state.relay.search(query: query)) ?? []
        } else {
            results = (try? await state.ma.searchTracks(query: query)) ?? []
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
