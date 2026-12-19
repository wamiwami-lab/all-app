import SwiftUI

/// The play queue of this app's own player, displayed starting from the
/// currently playing track: current + upcoming first, already-played
/// tracks in a separate section below. Tapping a row jumps playback to
/// that track (player_queues/play_index). Reordering uses
/// player_queues/move_item (verified live on MA 2.10.12): SwiftUI's
/// onMove gives from/to offsets within a section, which we translate
/// into pos_shift steps against the item's real queue position.
///
/// The row is a separate view on purpose: with the row inline, the body
/// expression grew complex enough that the Swift compiler failed with
/// "failed to produce diagnostic for expression" (CI, Xcode 26.3).
struct QueueView: View {
    @EnvironmentObject var state: MusicAppState
    @Environment(\.editMode) private var editMode

    private var items: [MAQueueItem] { state.queueItems }

    /// Queue position of the first entry in the "upcoming" section.
    private var base: Int {
        let idx = state.queue.currentIndex
        return (idx >= 0 && idx < items.count) ? idx : 0
    }

    private var upcoming: [(offset: Int, item: MAQueueItem)] {
        items.enumerated().dropFirst(base).map { (offset: $0.offset, item: $0.element) }
    }

    private var played: [(offset: Int, item: MAQueueItem)] {
        items.enumerated().prefix(base).map { (offset: $0.offset, item: $0.element) }
    }

    private var isEditing: Bool { editMode?.wrappedValue.isEditing == true }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(upcoming, id: \.item.id) { entry in
                        QueueRow(item: entry.item,
                                 isCurrent: entry.offset == base,
                                 onTap: isEditing ? nil : { Task { await play(entry.offset) } })
                    }
                    .onMove { from, to in
                        Task { await move(from: from, to: to, base: base) }
                    }
                    .onDelete { offsets in
                        Task { await delete(at: offsets, base: base) }
                    }
                }
                .listRowBackground(Color.white.opacity(0.06))
                if !played.isEmpty {
                    Section("再生済み") {
                        ForEach(played, id: \.item.id) { entry in
                            QueueRow(item: entry.item,
                                     isCurrent: false,
                                     onTap: isEditing ? nil : { Task { await play(entry.offset) } })
                        }
                        .onMove { from, to in
                            Task { await move(from: from, to: to, base: 0) }
                        }
                        .onDelete { offsets in
                            Task { await delete(at: offsets, base: 0) }
                        }
                    }
                    .listRowBackground(Color.white.opacity(0.06))
                }
            }
            .scrollContentBackground(.hidden)
            .background { AppBackground() }
            .navigationTitle("キュー")
            .toolbarColorScheme(.dark, for: .navigationBar)
            .task { await state.refresh() }
            .toolbar {
                EditButton()
                Button("全消去", role: .destructive) {
                    Task {
                        if let pid = state.ownPlayer?.id {
                            try? await state.ma.clearQueue(queueID: pid)
                            await state.refresh()
                        }
                    }
                }
            }
            .refreshable { await state.refresh() }
        }
    }

    private func play(_ index: Int) async {
        guard let pid = state.ownPlayer?.id else { return }
        try? await state.ma.playQueueIndex(queueID: pid, index: index)
        await state.refresh()
    }

    private func move(from: IndexSet, to: Int, base: Int) async {
        guard let pid = state.ownPlayer?.id, let src = from.first else { return }
        let srcOriginal = base + src
        // SwiftUI destination semantics: moving down lands at to-1.
        let destOriginal = base + (to > src ? to - 1 : to)
        let shift = destOriginal - srcOriginal
        guard shift != 0, items.indices.contains(srcOriginal) else { return }
        try? await state.ma.moveQueueItem(queueID: pid, queueItemID: items[srcOriginal].queueItemID, posShift: shift)
        await state.refresh()
    }

    private func delete(at offsets: IndexSet, base: Int) async {
        guard let pid = state.ownPlayer?.id else { return }
        for idx in offsets {
            let original = base + idx
            if items.indices.contains(original) {
                try? await state.ma.deleteQueueItem(queueID: pid, queueItemID: items[original].queueItemID)
            }
        }
        await state.refresh()
    }
}

private struct QueueRow: View {
    let item: MAQueueItem
    let isCurrent: Bool
    let onTap: (() -> Void)?
    @State private var flashing = false

    var body: some View {
        HStack(spacing: 14) {
            artwork
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).lineLimit(1)
                        .fontWeight(isCurrent ? .bold : .regular)
                    if isCurrent {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.caption).foregroundStyle(appAccentOn)
                    }
                }
                HStack(spacing: 6) {
                    if !item.artists.isEmpty {
                        Text(item.artists).lineLimit(1)
                    }
                    if item.duration > 0 {
                        Text(formatDuration(item.duration))
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .overlay {
            if flashing {
                Color.white.opacity(0.18)
            }
        }
        .onTapGesture {
            guard let onTap else { return }
            flashing = true
            onTap()
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                flashing = false
            }
        }
    }

    private var artwork: some View {
        Group {
            if let s = item.imageURL, let url = URL(string: s.upgradedArtworkURLString(large: false)) {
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
