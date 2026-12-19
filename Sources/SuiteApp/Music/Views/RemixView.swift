import SwiftUI

/// Remix playlist: one row per saved track, showing its
/// generation state on the relay. Finished remixes play through the
/// direct player as remix-<videoId> tracks (queue = the playable
/// remixes in saved order). Statuses refresh on appear and every
/// 10 s while this screen is up; finished files download
/// automatically during refresh.
struct RemixView: View {
    @EnvironmentObject var state: MusicAppState

    private var player: DirectPlayer { state.direct }
    private var remix: RemixManager { state.remix }

    /// Saved tracks whose remix is done and on the phone, in saved
    /// order — this is the playback queue for a row tap.
    private var playable: [DirectTrack] {
        player.savedTracks.filter { remix.isPlayable($0) }
    }

    var body: some View {
        Group {
            if player.savedTracks.isEmpty {
                ContentUnavailableView(
                    "保存した曲はまだありません",
                    systemImage: "bolt.fill",
                    description: Text("曲を保存すると、Remixが自動で生成されてここに並びます。")
                )
            } else {
                List {
                    if !playable.isEmpty {
                        Section {
                            Button {
                                playAll(shuffled: true)
                            } label: {
                                Label("シャッフル再生（\(playable.count)曲）",
                                      systemImage: "shuffle")
                            }
                        }
                        .listRowBackground(Color.white.opacity(0.06))
                    }
                    Section {
                        ForEach(player.savedTracks) { track in
                            RemixRow(track: track)
                                .contentShape(Rectangle())
                                .onTapGesture { play(track) }
                        }
                    }
                    .listRowBackground(Color.white.opacity(0.06))
                }
                .scrollContentBackground(.hidden)
            }
        }
        .background { AppBackground() }
        .navigationTitle("Remix")
        .toolbarColorScheme(.dark, for: .navigationBar)
        .task {
            // Poll while visible; .task cancels on disappear.
            while !Task.isCancelled {
                await remix.refresh()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func play(_ track: DirectTrack) {
        Task {
            if remix.isPlayable(track) {
                let queue = playable.map { remix.remixTrack(for: $0) }
                if let idx = playable.firstIndex(where: { $0.videoId == track.videoId }) {
                    await state.playDirectList(queue, index: idx)
                }
            } else if remix.status(for: track)?.state == "done" {
                // Done on the relay but not downloaded yet.
                if await remix.ensureDownloaded(track) {
                    await state.playDirectList([remix.remixTrack(for: track)], index: 0)
                }
            }
        }
    }

    private func playAll(shuffled: Bool) {
        let queue = playable.map { remix.remixTrack(for: $0) }
        guard !queue.isEmpty else { return }
        player.shuffleEnabled = shuffled
        Task { await state.playDirectList(queue, index: 0) }
    }
}

/// One saved track's remix state: spinner + stage while generating,
/// failure reason + retry, a generate button when never submitted,
/// and a play affordance once the file is on the phone.
private struct RemixRow: View {
    @EnvironmentObject var state: MusicAppState
    let track: DirectTrack

    private var remix: RemixManager { state.remix }
    private var status: RemixJobStatus? { remix.status(for: track) }
    private var isCurrent: Bool {
        state.direct.currentTrack?.videoId == RemixManager.remixId(for: track.videoId)
    }

    var body: some View {
        HStack(spacing: 12) {
            LibraryRow(track: remix.remixTrack(for: track), isCurrent: isCurrent)
            trailing
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch status?.state {
        case "done":
            VStack(alignment: .trailing, spacing: 4) {
                if remix.isDownloaded(track) {
                    Image(systemName: "play.circle.fill")
                        .font(.title2).foregroundStyle(appAccentOn)
                } else {
                    VStack(spacing: 2) {
                        ProgressView()
                        Text("取得中").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                // Measurement checks failed but the remix is still
                // playable: show why, small, next to the play button.
                if let warning = status?.warning {
                    HStack(alignment: .top, spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                        Text(warning)
                            .lineLimit(3)
                            .multilineTextAlignment(.trailing)
                    }
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: 180, alignment: .trailing)
                }
            }
        case "queued", "running":
            VStack(alignment: .trailing, spacing: 2) {
                ProgressView()
                Text(status.flatMap { $0.stage.isEmpty ? nil : $0.stage } ?? "生成中")
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        case "failed":
            VStack(alignment: .trailing, spacing: 4) {
                Text(status?.error ?? "生成に失敗しました")
                    .font(.caption2).foregroundStyle(.red)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                Button("再試行") {
                    Task { await remix.retry(track) }
                }
                .font(.caption)
                .buttonStyle(.bordered)
            }
        default:
            Button("生成") {
                Task { await remix.submit(track) }
            }
            .font(.caption)
            .buttonStyle(.bordered)
        }
    }
}
