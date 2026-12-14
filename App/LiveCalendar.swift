import EventKit
import Foundation
import Observation
import OSLog
import RecorderCore

@MainActor
final class LiveCalendar: CalendarSource {
    static let changedNotification = Notification.Name.EKEventStoreChanged
    private let store = EKEventStore()

    func access() -> CalendarAccess {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        case .denied, .writeOnly: .denied
        case .fullAccess: .authorized
        @unknown default: .denied
        }
    }

    func requestAccess() async -> CalendarAccess {
        do { _ = try await store.requestFullAccessToEvents() }
        catch { Logger(subsystem: "as.ason.Kikimimi", category: "calendar").error("Calendar access request failed: \(error)") }
        return access()
    }

    func calendars() -> [CalendarInfo] {
        guard access() == .authorized else { return [] }
        return store.calendars(for: .event).map {
            CalendarInfo(id: $0.calendarIdentifier, title: $0.title, source: $0.source.title)
        }.sorted {
            if $0.source != $1.source { return $0.source < $1.source }
            if $0.title != $1.title { return $0.title < $1.title }
            return $0.id < $1.id
        }
    }

    func events(from: Date, to: Date) -> [CalendarEvent] {
        guard access() == .authorized, from < to else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: predicate).map { event in
            let declined = event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } == true
            let location = event.location?.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = event.notes?.trimmingCharacters(in: .whitespacesAndNewlines)
            let meetingURL = MeetingLink.find(url: event.url, location: event.location, notes: event.notes)
            let attendees = (event.attendees ?? []).compactMap { participant -> String? in
                if let name = participant.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    return name
                }
                guard participant.url.scheme?.lowercased() == "mailto" else { return nil }
                return (participant.url as NSURL).resourceSpecifier
            }
            return CalendarEvent(id: "\(event.eventIdentifier ?? event.calendarItemIdentifier)/\(event.startDate.timeIntervalSinceReferenceDate)",
                          title: event.title ?? "（タイトルなし）", start: event.startDate, end: event.endDate,
                          calendarID: event.calendar.calendarIdentifier, calendarTitle: event.calendar.title,
                          meetingURL: meetingURL,
                          isAllDay: event.isAllDay,
                          eventIdentifier: event.eventIdentifier.flatMap { $0.isEmpty ? nil : $0 },
                          externalIdentifier: event.calendarItemExternalIdentifier.flatMap { $0.isEmpty ? nil : $0 },
                          location: location.flatMap { $0.isEmpty ? nil : $0 },
                          notes: notes.flatMap { $0.isEmpty ? nil : $0 }, attendees: attendees,
                          links: EventLinks.collect(meetingURL: meetingURL, url: event.url,
                                                    location: event.location, notes: event.notes),
                          allowsRecordingPrompt: event.status != .canceled && !declined)
        }
    }
}

@MainActor @Observable
final class CalendarModel {
    private let source: any CalendarSource
    private(set) var access: CalendarAccess = .notDetermined
    private(set) var calendars: [CalendarInfo] = []
    private(set) var events: [CalendarEvent] = []
    private(set) var requesting = false
    private(set) var prompts = RecordingPrompts()
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    func dismissPrompt(_ event: CalendarEvent) { prompts.dismiss(event) }

    init(source: any CalendarSource) { self.source = source }

    func refresh(calendars selected: Set<String>?, now: Date = Date()) {
        refreshTask?.cancel()
        access = source.access()
        guard access == .authorized else {
            calendars = []; events = []
            prompts.update(upcoming: [], now: now)
            return
        }
        calendars = source.calendars()
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        guard let midnight = calendar.date(byAdding: .day, value: 1, to: today),
              let end = calendar.date(byAdding: .day, value: 2, to: today) else {
            events = []; prompts.update(upcoming: [], now: now); return
        }
        events = UpcomingEvents.select(source.events(from: now, to: end), now: now, calendars: selected)
        prompts.update(upcoming: events, now: now)
        // Re-query at the next boundary, even with every window closed. Roll the two-day horizon forward too.
        let next = min(prompts.nextChange ?? midnight, midnight)
        refreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow))) } catch { return }
            guard !Task.isCancelled else { return }
            self?.refresh(calendars: selected)
        }
    }

    func requestAccess(calendars selected: Set<String>?) async {
        guard !requesting else { return }
        requesting = true
        defer { requesting = false }
        _ = await source.requestAccess()
        refresh(calendars: selected)
    }
}
