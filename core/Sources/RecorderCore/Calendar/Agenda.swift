import Foundation

/// Calendar occurrences and recordings share a position, never storage or lifecycle.
public struct Agenda: Sendable, Equatable {
    /// The only calendar data the listing needs after a relaunch. A series ID alone is ambiguous.
    public struct Occurrence: Hashable, Sendable {
        let identifier: String
        let start: Date

        public init?(_ identifier: String?, start: Date) {
            guard let identifier, !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            self.identifier = identifier
            self.start = start
        }
    }

    public struct Row: Identifiable, Sendable, Equatable {
        public enum ID: Hashable, Sendable {
            case event(String)
            case session(UUID)
        }
        public enum Content: Sendable, Equatable {
            case event(CalendarEvent)
            case session(SessionListing)
        }
        public let id: ID
        public let start: Date
        /// The calendar event's end, kept when a recording takes the event's slot. nil for a recording at its own start.
        public let scheduledEnd: Date?
        public let content: Content

        public func isUnderway(at now: Date) -> Bool {
            guard let scheduledEnd else { return false }
            return start <= now && now < scheduledEnd
        }

        public var title: String {
            switch content {
            case .event(let event): event.title
            case .session(let session): session.displayName
            }
        }
        public var session: SessionListing? {
            if case .session(let session) = content { session } else { nil }
        }
        public var event: CalendarEvent? {
            if case .event(let event) = content { event } else { nil }
        }
    }

    public enum Filter: Sendable {
        case all, recordings, chats
    }

    public let rows: [Row]

    /// Prefer a link made by a successful start in this process. Missing, edited and ambiguous
    /// occurrences leave recordings at their actual start. The earliest take keeps the event slot.
    public init(events: [CalendarEvent], sessions: [SessionListing], links: [UUID: String] = [:]) {
        let timed = events.filter { !$0.isAllDay }
        let byID = Dictionary(grouping: timed, by: \.id)
        let byOccurrence = Dictionary(grouping: timed, by: { Occurrence($0.eventIdentifier, start: $0.start) })
        var occupied = Set<String>()
        var listed = Set<UUID>()
        var result: [Row] = []
        for session in sessions.sorted(by: {
            $0.startedAt == $1.startedAt ? $0.id < $1.id : $0.startedAt < $1.startedAt
        }) where listed.insert(session.id).inserted {
            let matches: [CalendarEvent]?
            if let id = links[session.id] {
                matches = byID[id]
            } else if let occurrence = session.occurrence {
                matches = byOccurrence[occurrence]
            } else {
                matches = nil
            }
            if let matches, matches.count == 1, let event = matches.first,
               byID[event.id]?.count == 1, occupied.insert(event.id).inserted {
                result.append(Row(id: .event(event.id), start: event.start, scheduledEnd: event.end, content: .session(session)))
            } else {
                result.append(Row(id: .session(session.id), start: session.startedAt, scheduledEnd: nil, content: .session(session)))
            }
        }
        for event in timed where occupied.insert(event.id).inserted {
            result.append(Row(id: .event(event.id), start: event.start, scheduledEnd: event.end, content: .event(event)))
        }
        rows = result.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            switch (lhs.id, rhs.id) {
            case let (.event(a), .event(b)): return a < b
            case let (.session(a), .session(b)): return a < b
            case (.event, .session): return true
            case (.session, .event): return false
            }
        }
    }

    /// The two windows may be browsing different weeks. Only recordings span the entire history.
    public func filtered(_ filter: Filter, query: String = "", eventsIn range: Range<Date>? = nil) -> [Row] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            if row.event != nil, let range, !range.contains(row.start) { return false }
            switch filter {
            case .all: break
            case .recordings: guard row.session != nil else { return false }
            case .chats: guard row.session?.hasChat == true else { return false }
            }
            return text.isEmpty || row.title.localizedStandardContains(text)
                || row.event?.calendarTitle.localizedStandardContains(text) == true
        }
    }

    /// Keep the ongoing recording reachable even when browsing a different day. For today, include
    /// the most recent completed take and at least the next meeting in the browsing window.
    public func menuRows(day: Date, now: Date, calendar: Calendar, active: UUID?, expanded: String?) -> [Row] {
        let live = active.flatMap { id in rows.first { $0.session?.id == id } }
        guard calendar.isDate(day, inSameDayAs: now) else {
            return rows.filter { calendar.isDate($0.start, inSameDayAs: day) || $0.id == live?.id }
        }
        // An early start and a late start can put the newest recording on either side of "now".
        let latest = rows.lazy.compactMap(\.session).filter { $0.startedAt <= now && $0.id != active }
            .max { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
        let range = Self.browseRange(around: day, calendar: calendar)
        let next = rows.first { $0.event != nil && $0.start > now && range.contains($0.start) }
        return rows.filter { row in
            if row.id == live?.id || row.id == next?.id { return true }
            if let session = row.session { return session.id == latest?.id }
            guard let event = row.event else { return false }
            return event.id == expanded || (range.contains(event.start) && event.end > now
                && (event.start <= now || calendar.isDate(event.start, inSameDayAs: now)))
        }
    }

    public func initialRow(now: Date, calendar: Calendar, active: UUID? = nil) -> Row? {
        if let active, let row = rows.first(where: { $0.session?.id == active }) { return row }
        if let running = rows.last(where: { $0.event != nil && $0.isUnderway(at: now) }) { return running }
        if let next = rows.first(where: { $0.event != nil && $0.start > now }) { return next }
        return rows.filter { row in
            guard let session = row.session else { return false }
            return session.startedAt <= now && calendar.isDate(session.startedAt, inSameDayAs: now)
        }.max { ($0.session?.startedAt ?? $0.start) < ($1.session?.startedAt ?? $1.start) }
    }

    /// Monday through Sunday in the viewer's time zone, independent of the locale's first weekday.
    public static func week(of date: Date, calendar: Calendar) -> [Date] {
        let day = calendar.startOfDay(for: date)
        let offset = (calendar.component(.weekday, from: day) + 5) % 7
        // A midnight clock change can make today start at 01:00. Do not carry that hour to other days.
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0 - offset, to: day) }
            .map(calendar.startOfDay(for:))
    }

    public static func browseRange(around date: Date, calendar: Calendar) -> Range<Date> {
        let monday = week(of: date, calendar: calendar)[0]
        let start = calendar.date(byAdding: .day, value: -7, to: monday)!
        let end = calendar.date(byAdding: .day, value: 14, to: monday)!
        return calendar.startOfDay(for: start)..<calendar.startOfDay(for: end)
    }

    /// An event spanning midnight belongs only to its starting day. Ended events remain browsable.
    public static func select(_ events: [CalendarEvent], in range: Range<Date>, calendars: Set<String>?) -> [CalendarEvent] {
        events.filter { !$0.isAllDay && range.contains($0.start) && (calendars?.contains($0.calendarID) ?? true) }
    }
}
