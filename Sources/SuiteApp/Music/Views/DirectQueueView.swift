import SwiftUI

/// Queue view for the direct route: lists the EFFECTIVE play order
/// (DirectPlayer.playOrder), not the raw queue order — with shuffle
/// on, the upcoming tracks appear in the shuffled sequence they will
/// actually play in. Already-played tracks sit in their own section
/// below. Tapping a row jumps playback to that track. (No reorder or
/// delete in v1 — the queue is rebuilt by starting a new list.)
struct DirectQueueView: View {
    @EnvironmentObject var state: MusicAppState

    private var player: DirectPlayer { state.direct }

    var body: some View {
        NavigationStack {
            List {
                if player.playOrder.isEmpty {
                    Section {
                        ForEach(Array(player.queue.indices), id: \.self) { qi in
                            row(queueIndex: qi)
                        }
                    }
                } else {
                    Section("この後の順番") {
                        ForEach(Array(player.playOrder.dropFirst(player.orderPos)), id: \.self) { qi in
                            row(queueIndex: qi)
                        }
                    }
                    if player.orderPos > 0 {
                        Section("再生済み") {
                            ForEach(Array(player.playOrder.prefix(player.orderPos)), id: \.self) { qi in
                                row(queueIndex: qi)
                            }
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background { AppBackground() }
            .navigationTitle("キュー（直接再生）")
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }

    private func row(queueIndex qi: Int) -> some View {
        DirectQueueRow(track: player.queue[qi], isCurrent: qi == player.currentIndex)
            .contentShape(Rectangle())
            .onTapGesture {
                Task { await player.playAt(queueIndex: qi) }
            }
            .listRowBackground(Color.white.opacity(0.06))
    }
}

private struct DirectQueueRow: View {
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
