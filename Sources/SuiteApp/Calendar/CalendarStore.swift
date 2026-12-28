import EventKit
import Foundation
import WidgetKit

/// EventKit-backed calendar data for the Calendar tab.
///
/// The source of truth is the device's standard calendar (iCloud /
/// Google / local), so events Muse adds through Google Calendar show
/// up here after sync, and events added here are visible to Muse the
/// same way (design memo: unified-app/calendar-design-2026-12-29.md).
@MainActor
final class CalendarStore: ObservableObject {
    let eventStore = EKEventStore()

    @Published private(set) var authorization: EKAuthorizationStatus =
        EKEventStore.authorizationStatus(for: .event)
    /// Events of the visible month window, keyed by start-of-day.
    @Published private(set) var eventsByDay: [Date: [EKEvent]] = [:]

    private var visibleMonthStart: Date = CalendarStore.monthStart(of: Date())
    private var changeObserver: NSObjectProtocol?

    var isAuthorized: Bool { authorization == .fullAccess }

    init() {
        changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: eventStore, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    deinit {
        if let changeObserver {
            NotificationCenter.default.removeObserver(changeObserver)
        }
    }

    func requestAccess() async {
        if authorization == .notDetermined {
            _ = try? await eventStore.requestFullAccessToEvents()
            authorization = EKEventStore.authorizationStatus(for: .event)
        }
        if isAuthorized {
            ReminderScheduler.requestAuthorization()
        }
        refresh()
    }

    /// Move the visible month and reload its events.
    func show(monthContaining date: Date) {
        visibleMonthStart = CalendarStore.monthStart(of: date)
        refresh()
    }

    func refresh() {
        authorization = EKEventStore.authorizationStatus(for: .event)
        guard isAuthorized else {
            eventsByDay = [:]
            return
        }
        let cal = Calendar.current
        // Grid window: the visible month plus the spill-over weeks the
        // 6-row grid can show.
        guard let gridStart = cal.date(byAdding: .day, value: -7, to: visibleMonthStart),
              let gridEnd = cal.date(byAdding: .month, value: 2, to: visibleMonthStart)
        else { return }
        let monthEvents = fetch(from: gridStart, to: gridEnd)
        var grouped: [Date: [EKEvent]] = [:]
        for event in monthEvents {
            grouped[cal.startOfDay(for: event.startDate), default: []].append(event)
        }
        for key in grouped.keys {
            grouped[key]?.sort { $0.startDate < $1.startDate }
        }
        eventsByDay = grouped

        // Reminders look 30 days ahead regardless of the visible month.
        let upcoming = fetch(from: Date(), to: cal.date(byAdding: .day, value: 30, to: Date()) ?? Date())
        ReminderScheduler.reschedule(events: upcoming)
        WidgetCenter.shared.reloadAllTimelines()
    }

    func events(on day: Date) -> [EKEvent] {
        eventsByDay[Calendar.current.startOfDay(for: day)] ?? []
    }

    func hasEvents(on day: Date) -> Bool {
        !events(on: day).isEmpty
    }

    private func fetch(from start: Date, to end: Date) -> [EKEvent] {
        let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: nil)
        return eventStore.events(matching: predicate)
            .filter { $0.status != .canceled }
            .sorted { $0.startDate < $1.startDate }
    }

    static func monthStart(of date: Date) -> Date {
        let comps = Calendar.current.dateComponents([.year, .month], from: date)
        return Calendar.current.date(from: comps) ?? Calendar.current.startOfDay(for: date)
    }
}
