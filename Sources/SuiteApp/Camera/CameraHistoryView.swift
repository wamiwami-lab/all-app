import SwiftUI

struct CameraHistoryView: View {
    @State private var items: [HistoryItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var expanded: Set<String> = []

    var body: some View {
        NavigationStack {
            Group {
                if items.isEmpty && !isLoading {
                    ContentUnavailableView(
                        "まだ質問がありません",
                        systemImage: "photo.on.rectangle",
                        description: Text("カメラで問題を撮って送ると、ここに回答が届きます。"))
                } else {
                    List(items) { item in
                        row(item)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("履歴")
            .refreshable { await load() }
            .task { await load() }
            .alert("読み込めませんでした", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    @ViewBuilder
    private func row(_ item: HistoryItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                if let thumb = LocalStore.thumbnail(id: item.id) {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.2))
                        .frame(width: 64, height: 64)
                        .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(formattedDate(item.createdAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    statusBadge(item.status)
                    if let note = item.note, !note.isEmpty {
                        Text(note)
                            .font(.callout)
                            .lineLimit(2)
                    }
                }
                Spacer()
            }

            if item.status == "answered", let answer = item.answer, !answer.isEmpty {
                let isOpen = expanded.contains(item.id)
                Text(answer)
                    .font(.body)
                    .lineLimit(isOpen ? nil : 3)
                Button(isOpen ? "閉じる" : "回答を全部見る") {
                    if isOpen { expanded.remove(item.id) } else { expanded.insert(item.id) }
                }
                .font(.callout)
            } else if item.status == "failed" {
                Text("送信に失敗しました。もう一度送ってください。")
                    .font(.callout)
                    .foregroundStyle(.red)
            } else {
                Text("回答を待っています…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func statusBadge(_ status: String) -> some View {
        let label: String
        let color: Color
        switch status {
        case "answered": label = "回答済み"; color = .green
        case "failed": label = "失敗"; color = .red
        default: label = "回答待ち"; color = .orange
        }
        return Text(label)
            .font(.caption.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private func formattedDate(_ iso: String?) -> String {
        guard let iso else { return "" }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = parser.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
        guard let date else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M/d HH:mm"
        return formatter.string(from: date)
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            items = try await APIClient.fetchHistory()
        } catch {
            if items.isEmpty {
                errorMessage = error.localizedDescription
            }
        }
    }
}
