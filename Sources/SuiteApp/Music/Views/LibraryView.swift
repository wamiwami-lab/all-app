import SwiftUI

/// Saved library: tracks the user explicitly downloaded through the
/// direct route. Files live in Documents (never purged), so rows here
/// play fully offline. Saving happens from the Now Playing screen's
/// download button; this view lists, plays and deletes them.
struct LibraryView: View {
    @EnvironmentObject var state: MusicAppState

    private var player: DirectPlayer { state.direct }

    var body: some View {
        NavigationStack {
            Group {
                if !state.directMode {
                    ContentUnavailableView(
                        "直接再生がOFFです",
                        systemImage: "arrow.down.circle",
                        description: Text("設定タブで「直接再生（MAを経由しない）」をONにすると、保存した曲をここで再生できます。")
                    )
                } else {
                    List {
                        // Remix playlist entry, always first:
                        // generated remixes of the saved tracks live
                        // behind this row, not mixed into the list.
                        Section {
                            NavigationLink {
                                RemixView()
                            } label: {
                                RemixEntryRow()
                            }
                        }
                        .listRowBackground(Color.white.opacity(0.06))
                        if player.savedTracks.isEmpty {
                            Section {
                                Text("保存した曲はまだありません。直接再生で曲を流して、再生中の画面にある ↓ ボタンを押すと保存され、Remixも自動で生成されます。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .listRowBackground(Color.white.opacity(0.06))
                        } else {
                            Section {
                                ForEach(Array(player.savedTracks.enumerated()), id: \.element.id) { idx, track in
                                    LibraryRow(track: track, isCurrent: track.videoId == player.currentTrack?.videoId)
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            Task { await state.playDirectList(player.savedTracks, index: idx) }
                                        }
                                }
                                .onDelete { offsets in
                                    for i in offsets {
                                        player.removeFromLibrary(player.savedTracks[i])
                                    }
                                }
                            }
                            .listRowBackground(Color.white.opacity(0.06))
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .task { await state.remix.refresh() }
                }
            }
            .background { AppBackground() }
            .navigationTitle("保存済み")
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }
}

struct LibraryRow: View {
    let track: DirectTrack
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 14) {
            artwork
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(track.title).lineLimit(1)
                        .fontWeight(isCurrent ? .bold : .regular)
                    if isCurrent {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption).foregroundStyle(appAccentOn)
                    }
                }
                HStack(spacing: 6) {
                    if !track.artist.isEmpty {
                        Text(track.artist).lineLimit(1)
                    }
                    if track.duration > 0 {
                        Text(formatDuration(track.duration))
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private var artwork: some View {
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
    }

    private var placeholderIcon: some View {
        Image(systemName: "music.note")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The Remix entry row at the top of the saved tab, with a
/// one-line generation summary (done / in flight / failed).
private struct RemixEntryRow: View {
    @EnvironmentObject var state: MusicAppState

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "bolt.fill")
                .font(.title3)
                .foregroundStyle(appAccentOn)
                .frame(width: 56, height: 56)
                .background(Color.white.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text("Remix").fontWeight(.bold)
                Text(summary)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if activeCount > 0 {
                ProgressView()
            }
        }
    }

    private var saved: [DirectTrack] { state.direct.savedTracks }
    private var activeCount: Int {
        saved.filter { state.remix.status(for: $0)?.isActive == true }.count
    }
    private var summary: String {
        let done = saved.filter { state.remix.isPlayable($0) }.count
        let failed = saved.filter { state.remix.status(for: $0)?.state == "failed" }.count
        if saved.isEmpty { return "保存した曲から自動で生成されます" }
        var parts = ["再生可能 \(done)/\(saved.count)曲"]
        if activeCount > 0 { parts.append("生成中 \(activeCount)曲") }
        if failed > 0 { parts.append("失敗 \(failed)曲") }
        return parts.joined(separator: "・")
    }
}
