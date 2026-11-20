import AppKit
import EventKit

/// Calendar access is requested from the explicit menu action. Match only a
/// single overlapping event with the same title in calendars available on this Mac.
final class MeetingCalendar {
    private let store = EKEventStore()

    func showDuration(for title: String, at start: Date) {
        Task { @MainActor in
            let allowed = (try? await store.requestFullAccessToEvents()) == true
            let alert = NSAlert()
            alert.messageText = title
            if allowed {
                let range = store.predicateForEvents(withStart: start, end: start.addingTimeInterval(1), calendars: nil)
                let matches = store.events(matching: range).filter {
                    !$0.isAllDay && $0.title?.localizedCaseInsensitiveCompare(title) == .orderedSame
                }
                if matches.count == 1, let event = matches.first {
                    let interval = DateIntervalFormatter()
                    interval.dateStyle = .none
                    interval.timeStyle = .short
                    let slot = interval.string(from: event.startDate, to: event.endDate)
                    let minutes = Int(event.endDate.timeIntervalSince(event.startDate) / 60)
                    alert.informativeText = "По календарю · \(slot) · \(minutes) мин"
                } else {
                    alert.informativeText = "В календарях Mac не найдено однозначного совпадения по названию и времени."
                }
            } else {
                alert.informativeText = "Для просмотра длительности разреши доступ к календарям в системных настройках."
            }
            alert.runModal()
        }
    }
}
