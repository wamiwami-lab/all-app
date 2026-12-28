import EventKit
import Foundation
import UserNotifications

/// Local-notification reminders for calendar events (design memo:
/// unified-app/calendar-design-2026-12-29.md).
///
/// Per event, up to two notifications: the evening before (21:00) and
/// one hour before the start (timed events only). Events that already
/// carry an alarm from their source calendar are skipped, so a Google
/// Calendar default alert does not double up with ours. Pending
/// requests are capped (iOS allows 64 per app) by keeping the 60
/// soonest of ours.
enum ReminderScheduler {
    private static let identifierPrefix = "calrem."
    private static let maxPending = 60

    static func requestAuthorization() {
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// Rebuild every reminder from scratch. `events` is the upcoming
    /// window (already sorted by start); called on launch, on tab
    /// appearance and whenever EventKit reports a change.
    static func reschedule(events: [EKEvent], now: Date = Date()) {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { requests in
            let ours = requests.map(\.identifier).filter { $0.hasPrefix(identifierPrefix) }
            center.removePendingNotificationRequests(withIdentifiers: ours)

            let cal = Calendar.current
            var candidates: [(fire: Date, request: UNNotificationRequest)] = []
            for event in events {
                guard event.status != .canceled else { continue }
                guard (event.alarms ?? []).isEmpty else { continue }
                let base = identifierPrefix + event.calendarItemIdentifier
                    + ".\(Int(event.startDate.timeIntervalSince1970))"

                if let evening = previousEvening(before: event.startDate, calendar: cal),
                   evening > now {
                    candidates.append((evening, makeRequest(
                        id: base + ".prev",
                        title: "明日の予定",
                        body: label(for: event, calendar: cal),
                        fire: evening, calendar: cal)))
                }
                if !event.isAllDay {
                    let hourBefore = event.startDate.addingTimeInterval(-3600)
                    if hourBefore > now {
                        candidates.append((hourBefore, makeRequest(
                            id: base + ".hour",
                            title: "まもなく予定",
                            body: label(for: event, calendar: cal),
                            fire: hourBefore, calendar: cal)))
                    }
                }
            }
            candidates.sort { $0.fire < $1.fire }
            for candidate in candidates.prefix(maxPending) {
                center.add(candidate.request)
            }
        }
    }

    /// 21:00 on the day before `start`.
    private static func previousEvening(before start: Date, calendar: Calendar) -> Date? {
        let dayBefore = calendar.date(
            byAdding: .day, value: -1, to: calendar.startOfDay(for: start))
        guard let dayBefore else { return nil }
        return calendar.date(bySettingHour: 21, minute: 0, second: 0, of: dayBefore)
    }

    private static func label(for event: EKEvent, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        if event.isAllDay {
            formatter.dateFormat = "M/d（EEE）"
            return "\(formatter.string(from: event.startDate)) 終日 \(event.title ?? "")"
        }
        formatter.dateFormat = "M/d（EEE）HH:mm"
        return "\(formatter.string(from: event.startDate)) \(event.title ?? "")"
    }

    private static func makeRequest(id: String, title: String, body: String,
                                    fire: Date, calendar: Calendar) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let comps = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute], from: fire)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    }
}
