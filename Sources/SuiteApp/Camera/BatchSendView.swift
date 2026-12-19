import PhotosUI
import SwiftUI

/// Multi-photo send: pick several photos and send them together.
///
/// Photos sent in one go are posted to the relay as a single group
/// (POST /submitphotogroup), so the study board makes ONE question
/// card holding all of them. The relay accepts a group atomically
/// (all photos or none), so a failed group send is retried as a whole
/// group with the same group id — the relay deduplicates it, so a
/// retry never creates a second card. A batch of exactly one photo
/// uses the existing single-photo API and stays a single card.
struct BatchSendView: View {
    var onSent: () -> Void
    /// Called on dismiss with the images that were not sent (pending or
    /// failed). The shooting flow uses it to put unsent photos back
    /// into the staging tray; the library flow passes nil.
    var onClose: (([UIImage]) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    private enum ItemStatus {
        case pending
        case sending
        case sent
        case failed(String)

        var isSent: Bool {
            if case .sent = self { return true }
            return false
        }

        var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    private struct Item: Identifiable {
        let id = UUID()
        let image: UIImage
        var status: ItemStatus = .pending
    }

    @State private var items: [Item]
    @State private var note = ""
    @State private var isSending = false
    /// Idempotency key for the group endpoint. Generated once per view
    /// and regenerated after every successful group send, so a retry
    /// of the same unsent set reuses it (relay deduplicates) while a
    /// later, different set gets a fresh group.
    @State private var groupId = UUID().uuidString
    @State private var addPickerItems: [PhotosPickerItem] = []

    static let maxCount = 10

    init(initialImages: [UIImage],
         onSent: @escaping () -> Void,
         onClose: (([UIImage]) -> Void)? = nil) {
        self.onSent = onSent
        self.onClose = onClose
        _items = State(initialValue: initialImages.map { Item(image: $0) })
    }

    private var sentCount: Int { items.filter { $0.status.isSent }.count }
    private var failedItems: [Item] { items.filter { $0.status.isFailed } }
    private var pendingCount: Int {
        items.filter { if case .pending = $0.status { return true } else { return false } }.count
    }
    private var allSent: Bool { !items.isEmpty && sentCount == items.count }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                photoGrid

                TextField("聞きたいこと（任意・全部の写真に共通）", text: $note, axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isSending)

                if !failedItems.isEmpty {
                    failureList
                }

                statusLine

                actionButtons

                Spacer()
            }
            .padding()
            .navigationTitle("まとめて送信（\(items.count)枚）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                        .disabled(isSending)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    PhotosPicker(
                        selection: $addPickerItems,
                        maxSelectionCount: max(0, Self.maxCount - items.count),
                        matching: .images
                    ) {
                        Label("追加", systemImage: "plus")
                    }
                    .disabled(isSending || items.count >= Self.maxCount)
                }
            }
            .onChange(of: addPickerItems) { _, picked in
                guard !picked.isEmpty else { return }
                Task {
                    var loaded: [UIImage] = []
                    for item in picked {
                        if let data = try? await item.loadTransferable(type: Data.self),
                           let image = UIImage(data: data) {
                            loaded.append(image.normalizedOrientation())
                        }
                    }
                    let room = Self.maxCount - items.count
                    if room > 0 {
                        items.append(contentsOf: loaded.prefix(room).map { Item(image: $0) })
                    }
                    addPickerItems = []
                }
            }
            .onDisappear {
                onClose?(items.filter { !$0.status.isSent }.map { $0.image })
            }
        }
    }

    // MARK: - Pieces

    private var photoGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 10)], spacing: 10) {
                ForEach(items) { item in
                    ZStack(alignment: .topTrailing) {
                        Image(uiImage: item.image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 96, height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        statusBadge(item.status)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)

                        if !isSending && !item.status.isSent {
                            Button {
                                items.removeAll { $0.id == item.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.white, .black.opacity(0.55))
                            }
                            .padding(4)
                        }
                    }
                    .frame(width: 96, height: 96)
                }
            }
        }
        .frame(maxHeight: 320)
    }

    @ViewBuilder
    private func statusBadge(_ status: ItemStatus) -> some View {
        switch status {
        case .pending:
            EmptyView()
        case .sending:
            Label("送信中", systemImage: "arrow.up.circle")
                .font(.caption2.bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.orange.opacity(0.9), in: Capsule())
                .foregroundStyle(.white)
                .padding(4)
        case .sent:
            Label("送信済み", systemImage: "checkmark.circle.fill")
                .font(.caption2.bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.green.opacity(0.9), in: Capsule())
                .foregroundStyle(.white)
                .padding(4)
        case .failed:
            Label("失敗", systemImage: "exclamationmark.circle.fill")
                .font(.caption2.bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.red.opacity(0.9), in: Capsule())
                .foregroundStyle(.white)
                .padding(4)
        }
    }

    private var failureList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if case .failed(let message) = item.status {
                    Text("写真\(index + 1): \(message)")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var statusLine: some View {
        if isSending {
            HStack(spacing: 8) {
                ProgressView()
                Text("送信中… \(sentCount + failedItems.count) / \(items.count) 枚処理済み")
                    .font(.callout)
            }
        } else if sentCount > 0 || !failedItems.isEmpty {
            Text("送信済み \(sentCount) 枚 / 失敗 \(failedItems.count) 枚 / 全 \(items.count) 枚")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        if allSent {
            Button {
                onSent()
                dismiss()
            } label: {
                Text("全部送れました。履歴を見る")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        } else {
            if !failedItems.isEmpty {
                Button {
                    Task { await sendBatch(retryFailedOnly: true) }
                } label: {
                    Text("失敗した \(failedItems.count) 枚だけ再送する")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSending)
            }
            if pendingCount > 0 {
                if failedItems.isEmpty {
                    Button {
                        Task { await sendBatch(retryFailedOnly: false) }
                    } label: {
                        Text("\(items.count) 枚を送信する")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSending)
                } else {
                    Button {
                        Task { await sendBatch(retryFailedOnly: false) }
                    } label: {
                        Text("未送信の \(pendingCount) 枚を送信する")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(isSending)
                }
            }
        }
    }

    // MARK: - Sending

    /// Sends the targeted photos. Two or more photos go as one group
    /// (one card on the board, accepted atomically by the relay); a
    /// single targeted photo uses the existing single-photo API.
    private func sendBatch(retryFailedOnly: Bool) async {
        isSending = true
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let noteValue: String? = trimmed.isEmpty ? nil : trimmed
        let targets = items.indices.filter { index in
            switch items[index].status {
            case .failed: return retryFailedOnly
            case .pending: return !retryFailedOnly
            case .sending, .sent: return false
            }
        }
        if targets.count >= 2 {
            for index in targets { items[index].status = .sending }
            do {
                let id = try await APIClient.submitPhotoGroup(
                    targets.map { items[$0].image }, note: noteValue, groupId: groupId)
                // One history record per group (the board has one card);
                // the first photo serves as its thumbnail.
                LocalStore.save(id: id, image: items[targets[0]].image, note: noteValue)
                for index in targets { items[index].status = .sent }
                groupId = UUID().uuidString
            } catch {
                for index in targets {
                    items[index].status = .failed(error.localizedDescription)
                }
            }
        } else {
            for index in targets {
                items[index].status = .sending
                do {
                    let id = try await APIClient.submitPhoto(items[index].image, note: noteValue)
                    LocalStore.save(id: id, image: items[index].image, note: noteValue)
                    items[index].status = .sent
                } catch {
                    items[index].status = .failed(error.localizedDescription)
                }
            }
        }
        isSending = false
    }
}
