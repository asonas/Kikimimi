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
            let identifier = event.eventIdentifier.flatMap { $0.isEmpty ? nil : $0 }
            let occurrence = "\(identifier ?? event.calendarItemIdentifier)/\(event.startDate.timeIntervalSinceReferenceDate)"
            return CalendarEvent(id: "\(event.calendar.calendarIdentifier)/\(occurrence)",
                          title: event.title ?? "（タイトルなし）", start: event.startDate, end: event.endDate,
                          calendarID: event.calendar.calendarIdentifier, calendarTitle: event.calendar.title,
                          meetingURL: meetingURL,
                          isAllDay: event.isAllDay,
                          eventIdentifier: identifier,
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
    private let agenda: AgendaModel
    enum Viewport { case main, menu, detail, recording }
    private var anchors: [Viewport: Date] = [:]
    private var loadedRanges: [Range<Date>] = []
    private var selected: Set<String>?
    private(set) var access: CalendarAccess = .notDetermined
    private(set) var calendars: [CalendarInfo] = []
    private(set) var events: [CalendarEvent] = []
    private(set) var requesting = false
    private(set) var prompts = RecordingPrompts()
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    func dismissPrompt(_ event: CalendarEvent) { prompts.dismiss(event) }

    init(source: any CalendarSource, agenda: AgendaModel) {
        self.source = source
        self.agenda = agenda
    }

    /// Changing the visible week never changes the prompt horizon or dismissal state. Keep the
    /// detail and the recording in scope even when the user reads a different week.
    func browse(_ date: Date?, in viewport: Viewport) {
        guard date != anchors[viewport] else { return }
        anchors[viewport] = date
        refreshAgenda(now: .now)
    }

    private func refreshAgenda(now: Date, force: Bool = false) {
        guard access == .authorized else {
            loadedRanges = []
            agenda.replaceEvents([])
            return
        }
        let ranges = ([now] + anchors.values).map { Agenda.browseRange(around: $0, calendar: .current) }
            .sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Date>] = []
        for range in ranges {
            if let last = merged.last, last.upperBound >= range.lowerBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else { merged.append(range) }
        }
        guard force || loadedRanges != merged else { return }
        loadedRanges = merged
        // CalendarSource is synchronous and main-actor isolated. No suspended request can
        // overwrite a newer viewport, and overlapping ranges are read just once.
        agenda.replaceEvents(merged.flatMap { range in
            Agenda.select(source.events(from: range.lowerBound, to: range.upperBound), in: range, calendars: selected)
        })
    }

    func stillCurrent(_ event: CalendarEvent, calendars: Set<String>?) -> Bool {
        guard source.access() == .authorized else { return false }
        guard let day = Calendar.current.dateInterval(of: .day, for: event.start) else { return false }
        let range = day.start..<day.end
        let matches = Agenda.select(source.events(from: range.lowerBound, to: range.upperBound), in: range, calendars: calendars)
            .filter { $0.id == event.id }
        return matches == [event]
    }

    func refresh(calendars selected: Set<String>?, now: Date = Date()) {
        refreshTask?.cancel()
        access = source.access()
        self.selected = selected
        refreshAgenda(now: now, force: true)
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
