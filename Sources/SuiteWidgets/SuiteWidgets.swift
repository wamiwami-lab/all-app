import ActivityKit
import EventKit
import SwiftUI
import WidgetKit

@main
struct SuiteWidgetsBundle: WidgetBundle {
    var body: some Widget {
        ReplyLiveActivityWidget()
        NextEventWidget()
    }
}

/// Live Activity for a voice turn: a large card on the Lock Screen
/// showing the turn phase, then the reply text itself once it lands.
/// The Dynamic Island shows a compact phase indicator, expanding to
/// the same card content.
struct ReplyLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ReplyActivityAttributes.self) { context in
            ReplyCardView(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.4))
                .activitySystemActionForegroundColor(Color.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    ReplyCardView(state: context.state)
                }
            } compactLeading: {
                Image(systemName: context.state.phase.systemImage)
            } compactTrailing: {
                Text(context.state.phase.label)
                    .font(.caption2)
            } minimal: {
                Image(systemName: context.state.phase.systemImage)
            }
            .keylineTint(.orange)
        }
    }
}

/// Lock Screen widget: the nearest upcoming event with its date
/// (user request, 2026-12-29; design memo:
/// unified-app/calendar-design-2026-12-29.md). Reads the device
/// calendar directly through EventKit; the app asks for full access
/// the first time the Calendar tab is opened.
struct NextEventWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "NextEventWidget", provider: NextEventProvider()) { entry in
            NextEventView(entry: entry)
        }
        .configurationDisplayName("次の予定")
        .description("いちばん近い予定を日付つきで表示します。")
        .supportedFamilies([.accessoryRectangular, .accessoryInline])
    }
}

struct NextEventEntry: TimelineEntry {
    let date: Date
    var title: String?
    var start: Date?
    var isAllDay: Bool = false
    var needsAccess: Bool = false
}

struct NextEventProvider: TimelineProvider {
    func placeholder(in context: Context) -> NextEventEntry {
        NextEventEntry(date: Date(), title: "予定", start: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (NextEventEntry) -> Void) {
        loadEntry { completion($0) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NextEventEntry>) -> Void) {
        loadEntry { entry in
            // Refresh at the event's start, otherwise in 30 minutes.
            let next = entry.start.flatMap { $0 > Date() ? $0 : nil }
                ?? Date().addingTimeInterval(1800)
            completion(Timeline(entries: [entry], policy: .after(next)))
        }
    }

    private func loadEntry(completion: @escaping (NextEventEntry) -> Void) {
        let store = EKEventStore()
        let status = EKEventStore.authorizationStatus(for: .event)
        guard status == .fullAccess else {
            if status == .notDetermined {
                Task {
                    _ = try? await store.requestFullAccessToEvents()
                    completion(Self.fetch(from: store))
                }
            } else {
                completion(NextEventEntry(date: Date(), needsAccess: true))
            }
            return
        }
        completion(Self.fetch(from: store))
    }

    /// The nearest event that has not ended yet (an ongoing one wins),
    /// searching from 12 hours ago to 30 days ahead.
    private static func fetch(from store: EKEventStore) -> NextEventEntry {
        let now = Date()
        let predicate = store.predicateForEvents(
            withStart: now.addingTimeInterval(-12 * 3600),
            end: now.addingTimeInterval(30 * 24 * 3600),
            calendars: nil)
        let event = store.events(matching: predicate)
            .filter { $0.status != .canceled && $0.endDate > now }
            .sorted { $0.startDate < $1.startDate }
            .first
        guard let event else { return NextEventEntry(date: now) }
        return NextEventEntry(date: now, title: event.title,
                              start: event.startDate, isAllDay: event.isAllDay)
    }
}

struct NextEventView: View {
    @Environment(\.widgetFamily) private var family
    let entry: NextEventEntry

    var body: some View {
        switch family {
        case .accessoryInline:
            Text(inlineText)
        default:
            rectangularBody
        }
    }

    private var rectangularBody: some View {
        VStack(alignment: .leading, spacing: 1) {
            if entry.needsAccess {
                Text("カレンダーの許可が必要です")
                    .font(.caption)
                Text("SuiteAppのカレンダータブで許可してください")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if let start = entry.start, let title = entry.title {
                HStack(spacing: 6) {
                    Text(dateText(start))
                        .font(.headline)
                    if !entry.isAllDay {
                        Text(timeText(start))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("終日")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(title)
                    .font(.body)
                    .lineLimit(2)
            } else {
                Text("次の予定はありません")
                    .font(.body)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var inlineText: String {
        if entry.needsAccess { return "カレンダー許可が必要" }
        guard let start = entry.start, let title = entry.title else {
            return "予定なし"
        }
        return "\(dateText(start)) \(title)"
    }

    private func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M/d（EEE）"
        return formatter.string(from: date)
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

/// The card itself, shared by the Lock Screen presentation and the
/// expanded Dynamic Island.
struct ReplyCardView: View {
    let state: ReplyActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: state.phase.systemImage)
                Text("Muse")
                    .font(.headline)
                Spacer()
                Text(state.phase.label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if state.phase == .reply {
                Text(state.replyText)
                    .font(.body)
                    .lineLimit(8)
            } else if state.phase == .recording {
                Text("話しかけてください")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if state.phase == .idle {
                Text("待機しています")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("返信を待っています")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }
}
