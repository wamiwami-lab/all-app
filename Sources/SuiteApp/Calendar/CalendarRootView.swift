import EventKit
import EventKitUI
import SwiftUI
import UIKit

/// Calendar tab: a month grid where days with events stand out
/// (larger, bolder, tinted), the selected day's events below, and the
/// system event editor for add / edit / delete (design memo:
/// unified-app/calendar-design-2026-12-29.md).
struct CalendarRootView: View {
    @StateObject private var store = CalendarStore()
    @State private var displayedMonth: Date = CalendarStore.monthStart(of: Date())
    @State private var selectedDay: Date = Calendar.current.startOfDay(for: Date())
    @State private var editorEvent: EKEvent?
    @State private var showingEditor = false

    private let calendar = Calendar.current
    private let weekdaySymbols = ["日", "月", "火", "水", "木", "金", "土"]

    var body: some View {
        Group {
            if store.isAuthorized {
                calendarBody
            } else {
                permissionBody
            }
        }
        .task {
            await store.requestAccess()
            store.show(monthContaining: displayedMonth)
        }
        .sheet(isPresented: $showingEditor, onDismiss: { store.refresh() }) {
            EventEditorView(store: store.eventStore, event: editorEvent)
                .ignoresSafeArea()
        }
    }

    // MARK: - Permission

    private var permissionBody: some View {
        VStack(spacing: 16) {
            Image(systemName: "calendar.badge.exclamationmark")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("カレンダーへのアクセスが必要です")
                .font(.headline)
            Text("予定の表示・追加とリマインドのために、標準カレンダーへのフルアクセスを許可してください。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if store.authorization == .notDetermined {
                Button("許可する") {
                    Task { await store.requestAccess() }
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("設定を開く") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Month grid + day list

    private var calendarBody: some View {
        VStack(spacing: 0) {
            header
            weekdayHeader
            grid
            Divider()
            dayList
        }
    }

    private var header: some View {
        HStack {
            // Clear the root app-switcher capsule at the top-left.
            Spacer().frame(width: 150)
            Button { moveMonth(by: -1) } label: {
                Image(systemName: "chevron.left")
                    .padding(8)
            }
            Text(monthTitle)
                .font(.headline)
                .frame(minWidth: 110)
            Button { moveMonth(by: 1) } label: {
                Image(systemName: "chevron.right")
                    .padding(8)
            }
            Spacer()
            Button("今日") { goToday() }
                .font(.subheadline)
            Button { openNewEvent() } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.title3)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var monthTitle: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "yyyy年M月"
        return formatter.string(from: displayedMonth)
    }

    private var weekdayHeader: some View {
        HStack(spacing: 0) {
            ForEach(0..<7, id: \.self) { index in
                Text(weekdaySymbols[index])
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(weekdayColor(index))
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    private var grid: some View {
        let days = gridDays()
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 7),
                         spacing: 2) {
            ForEach(days, id: \.self) { day in
                dayCell(day)
            }
        }
        .padding(.horizontal, 8)
    }

    private func dayCell(_ day: Date) -> some View {
        let has = store.hasEvents(on: day)
        let count = store.events(on: day).count
        let isToday = calendar.isDateInToday(day)
        let isSelected = calendar.isDate(day, inSameDayAs: selectedDay)
        let inMonth = calendar.isDate(day, equalTo: displayedMonth, toGranularity: .month)
        return Button {
            selectedDay = day
        } label: {
            ZStack(alignment: .topTrailing) {
                Text("\(calendar.component(.day, from: day))")
                    .font(has
                          ? .system(size: 20, weight: .bold)
                          : .system(size: 13, weight: .regular))
                    .foregroundStyle(dayNumberColor(day, inMonth: inMonth))
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(has ? Color.accentColor.opacity(inMonth ? 0.22 : 0.10)
                                      : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(isSelected ? Color.accentColor
                                    : isToday ? Color.secondary.opacity(0.6)
                                    : Color.clear,
                                    lineWidth: isSelected ? 2 : 1)
                    )
                if count > 1 {
                    Text("\(count)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.accentColor, in: Capsule())
                        .padding(3)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var dayList: some View {
        let events = store.events(on: selectedDay)
        return Group {
            if events.isEmpty {
                VStack(spacing: 8) {
                    Text(dayListTitle)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("予定はありません")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
            } else {
                List {
                    Section(dayListTitle) {
                        ForEach(events, id: \.eventIdentifier) { event in
                            Button { openEditor(for: event) } label: {
                                eventRow(event)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func eventRow(_ event: EKEvent) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color(cgColor: event.calendar.cgColor))
                .frame(width: 4, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title ?? "")
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(timeLabel(for: event))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var dayListTitle: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M月d日（EEE）"
        return formatter.string(from: selectedDay)
    }

    private func timeLabel(for event: EKEvent) -> String {
        if event.isAllDay { return "終日" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "HH:mm"
        return "\(formatter.string(from: event.startDate)) – \(formatter.string(from: event.endDate))"
    }

    // MARK: - Actions

    /// 42 cells starting from the Sunday on or before the 1st.
    private func gridDays() -> [Date] {
        let first = displayedMonth
        let weekday = calendar.component(.weekday, from: first) // 1 = Sunday
        guard let start = calendar.date(byAdding: .day, value: -(weekday - 1), to: first)
        else { return [] }
        return (0..<42).compactMap { calendar.date(byAdding: .day, value: $0, to: start) }
    }

    private func moveMonth(by delta: Int) {
        guard let next = calendar.date(byAdding: .month, value: delta, to: displayedMonth)
        else { return }
        displayedMonth = CalendarStore.monthStart(of: next)
        store.show(monthContaining: displayedMonth)
    }

    private func goToday() {
        let today = Date()
        selectedDay = calendar.startOfDay(for: today)
        displayedMonth = CalendarStore.monthStart(of: today)
        store.show(monthContaining: displayedMonth)
    }

    private func openNewEvent() {
        let event = EKEvent(eventStore: store.eventStore)
        let start = calendar.date(bySettingHour: 10, minute: 0, second: 0, of: selectedDay)
            ?? selectedDay
        event.startDate = start
        event.endDate = start.addingTimeInterval(3600)
        event.calendar = store.eventStore.defaultCalendarForNewEvents
        editorEvent = event
        showingEditor = true
    }

    private func openEditor(for event: EKEvent) {
        editorEvent = event
        showingEditor = true
    }

    private func weekdayColor(_ index: Int) -> Color {
        switch index {
        case 0: return .red.opacity(0.8)
        case 6: return .blue.opacity(0.8)
        default: return .secondary
        }
    }

    private func dayNumberColor(_ day: Date, inMonth: Bool) -> Color {
        let base: Color
        switch calendar.component(.weekday, from: day) {
        case 1: base = .red.opacity(0.9)
        case 7: base = .blue.opacity(0.9)
        default: base = .primary
        }
        return inMonth ? base : base.opacity(0.35)
    }
}

/// UIKit bridge for the system event editor (add / edit / delete).
struct EventEditorView: UIViewControllerRepresentable {
    let store: EKEventStore
    let event: EKEvent?
    var onDone: () -> Void = {}

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let controller = EKEventEditViewController()
        controller.eventStore = store
        controller.event = event
        controller.editViewDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: EKEventEditViewController,
                                context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onDone: onDone)
    }

    final class Coordinator: NSObject, EKEventEditViewDelegate {
        let onDone: () -> Void
        init(onDone: @escaping () -> Void) { self.onDone = onDone }
        func eventEditViewController(_ controller: EKEventEditViewController,
                                     didCompleteWith action: EKEventEditViewAction) {
            onDone()
            controller.dismiss(animated: true)
        }
    }
}
