import Foundation
import Testing
@testable import RecorderCore

struct AgendaTests {
    private let now = Date(timeIntervalSince1970: 1_798_000_000)
    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return value
    }

    private func event(_ id: String, _ start: Date, identifier: String? = "series", allDay: Bool = false,
                       calendarID: String = "work") -> CalendarEvent {
        CalendarEvent(id: id, title: "編集会議", start: start, end: start.addingTimeInterval(1800),
                      calendarID: calendarID, calendarTitle: "編集部", meetingURL: nil, isAllDay: allDay,
                      eventIdentifier: identifier, externalIdentifier: "common")
    }

    private func take(_ index: Int, at date: Date, for event: CalendarEvent? = nil, chat: Bool = false) -> SessionListing {
        let id = UUID(uuidString: "00000000-0000-0000-0000-00000000000\(index)")!
        let ref = SessionRef(id: id, folder: SessionFolder(url: URL(fileURLWithPath: "/\(index)")))
        return SessionListing(ref: ref, title: "編集会議", startedAt: date, state: .transcribed, hasChat: chat,
                              occurrence: event.flatMap { Agenda.Occurrence($0.eventIdentifier, start: $0.start) })
    }

    @Test func sameRowFromScheduleThroughFinalization() {
        let scheduled = event("one", now)
        let start = now.addingTimeInterval(180)
        let saved = take(1, at: start, for: scheduled)
        let recording = SessionListing.recording(saved.ref, startedAt: start, title: "録音名")
        let before = Agenda(events: [scheduled], sessions: [])
        let during = Agenda(events: [scheduled], sessions: [recording], links: [recording.id: scheduled.id])
        let after = Agenda(events: [scheduled], sessions: [saved])
        for agenda in [before, during, after] {
            #expect(agenda.rows.map(\.id) == [.event("one")])
            #expect(agenda.rows.first?.start == now)
        }
        #expect(during.rows.first?.session?.state == .capturing)
        #expect(after.rows.first?.session?.startedAt == start)
        #expect(after.rows.first?.session?.state == .transcribed)
    }

    @Test func underwayIncludesStartAndExcludesEnd() {
        let scheduled = event("one", now)
        let row = Agenda(events: [scheduled], sessions: []).rows.first!
        #expect(row.scheduledEnd == scheduled.end)
        #expect(!row.isUnderway(at: now.addingTimeInterval(-0.001)))
        #expect(row.isUnderway(at: now))
        #expect(row.isUnderway(at: scheduled.end.addingTimeInterval(-0.001)))
        #expect(!row.isUnderway(at: scheduled.end))
        #expect(Agenda(events: [scheduled], sessions: []).initialRow(now: scheduled.end, calendar: calendar) == nil)
    }

    @Test func allDayIsExcludedAndOverlappingEventsAreBothUnderway() {
        let first = event("one", now.addingTimeInterval(-600), identifier: "one")
        let second = event("two", now, identifier: "two")
        let allDay = event("allDay", now, allDay: true)
        let agenda = Agenda(events: [allDay, second, first], sessions: [])
        #expect(Agenda(events: [allDay], sessions: []).rows.isEmpty)
        #expect(agenda.rows.filter { $0.isUnderway(at: now) }.map(\.id) == [.event("one"), .event("two")])
        #expect(agenda.initialRow(now: now, calendar: calendar)?.event == second)
    }

    @Test func overnightIsUnderwayOnBothDaysAndListedUnderStartingDay() {
        let midnight = calendar.startOfDay(for: now)
        let scheduled = event("overnight", midnight.addingTimeInterval(-900))
        let row = Agenda(events: [scheduled], sessions: []).rows.first!
        #expect(row.isUnderway(at: midnight.addingTimeInterval(-1)))
        #expect(row.isUnderway(at: midnight.addingTimeInterval(1)))
        let startingDay = calendar.date(byAdding: .day, value: -1, to: midnight)!
        #expect(calendar.startOfDay(for: row.start) == startingDay)
        #expect(Agenda.select([scheduled], in: startingDay..<midnight, calendars: nil) == [scheduled])
        #expect(Agenda.select([scheduled], in: midnight..<midnight.addingTimeInterval(86400), calendars: nil).isEmpty)
    }

    @Test func recordingKeepsSlotEndRegardlessOfCaptureState() {
        let scheduled = event("one", now.addingTimeInterval(-600))
        let saved = take(1, at: now.addingTimeInterval(-300), for: scheduled)
        let live = SessionListing.recording(saved.ref, startedAt: saved.startedAt, title: "編集会議")
        let during = Agenda(events: [scheduled], sessions: [live], links: [live.id: scheduled.id])
        let after = Agenda(events: [scheduled], sessions: [saved])
        for agenda in [during, after] {
            let row = agenda.rows.first!
            #expect(row.event == nil)
            #expect(row.scheduledEnd == scheduled.end)
            #expect(!row.isUnderway(at: scheduled.start.addingTimeInterval(-0.001)))
            #expect(row.isUnderway(at: scheduled.start))
            #expect(row.isUnderway(at: now))
            #expect(row.isUnderway(at: scheduled.end.addingTimeInterval(-0.001)))
            #expect(!row.isUnderway(at: scheduled.end))
            #expect(agenda.initialRow(now: now, calendar: calendar)?.session == row.session)
            #expect(agenda.initialRow(now: now, calendar: calendar, active: live.id)?.session == row.session)
        }
        // A completed slot remains a recording fallback, never the running-event preference.
        let upcoming = event("next", now.addingTimeInterval(600), identifier: "next")
        #expect(Agenda(events: [scheduled, upcoming], sessions: [saved]).initialRow(now: now, calendar: calendar)?.event == upcoming)
    }

    @Test func secondTakeAndAdHocRecordingHaveNoScheduledEnd() {
        let scheduled = event("one", now.addingTimeInterval(-600))
        let first = take(1, at: now.addingTimeInterval(-300), for: scheduled)
        let second = take(2, at: now.addingTimeInterval(-60), for: scheduled)
        let adHoc = SessionListing.recording(take(3, at: now).ref, startedAt: now, title: "週次の打ち合わせ")
        let agenda = Agenda(events: [scheduled], sessions: [adHoc, second, first])
        #expect(agenda.rows.first?.isUnderway(at: now) == true)
        for id in [second.id, adHoc.id] {
            let row = agenda.rows.first { $0.session?.id == id }!
            #expect(row.scheduledEnd == nil)
            #expect(!row.isUnderway(at: now))
        }
    }

    @Test func adHocRecordingNeedsNoCalendarAndUsesItsActualStartForTheName() {
        let ref = take(1, at: now).ref
        let live = SessionListing.recording(ref, startedAt: now, title: "")
        let agenda = Agenda(events: [], sessions: [live])
        #expect(agenda.rows.map(\.id) == [.session(ref.id)])
        #expect(agenda.rows.first?.start == now)
        #expect(agenda.rows.first?.title == FolderNamer.untitled(startedAt: now, timeZone: .current))
        #expect(agenda.menuRows(day: now, now: now, calendar: calendar, active: ref.id, expanded: nil) == agenda.rows)
    }

    @Test func recurrencesAndMultipleTakesAreNeverCollapsed() {
        let first = event("one", now)
        let next = event("two", calendar.date(byAdding: .day, value: 7, to: now)!)
        let early = take(1, at: now.addingTimeInterval(70), for: first, chat: true)
        let late = take(2, at: now.addingTimeInterval(120), for: first)
        let adhoc = take(3, at: now)
        let agenda = Agenda(events: [next, first], sessions: [late, adhoc, early, early])
        #expect(agenda.rows.map(\.id) == [.event("one"), .session(adhoc.id), .session(late.id), .event("two")])
        #expect(agenda.rows.first?.session == early)
        #expect(agenda.filtered(.recordings).count == 3)
        #expect(agenda.filtered(.chats, query: " 会議 ").map(\.session) == [early])
        #expect(agenda.filtered(.all, query: "編集部").map(\.event) == [next])
    }

    @Test func uncertainAndMissingEventsLeaveTheActualStartIntact() {
        let original = event("one", now)
        let clip = take(1, at: now.addingTimeInterval(110), for: original)
        for events in [[], [event("other", now, identifier: "changed")], [event("moved", now.addingTimeInterval(60))],
                       [original, event("copy", now)], [event("unknown", now, identifier: nil)]] {
            let rows = Agenda(events: events, sessions: [clip]).rows
            #expect(rows.count == events.count + 1)
            #expect(rows.first { $0.id == .session(clip.id) }?.start == clip.startedAt)
        }
        for identifier in [nil, "", "  "] {
            let unkeyed = event("unknown", now, identifier: identifier)
            let unlinked = take(1, at: now, for: unkeyed)
            #expect(Agenda(events: [unkeyed], sessions: [unlinked]).rows.count == 2)
            #expect(Agenda(events: [unkeyed], sessions: [unlinked], links: [unlinked.id: unkeyed.id]).rows.count == 1)
        }
    }

    @Test func sameStartOrderSurvivesRefreshAndEachRecording() {
        let events = (0..<3).map { index in
            let base = event("\(index)", now, identifier: "\(index)")
            return CalendarEvent(id: base.id, title: base.title, start: base.start,
                                 end: now.addingTimeInterval(Double(index + 1) * 1800),
                                 calendarID: base.calendarID, calendarTitle: base.calendarTitle,
                                 meetingURL: nil, eventIdentifier: base.eventIdentifier)
        }
        let orders = [[0,1,2], [0,2,1], [1,0,2], [1,2,0], [2,0,1], [2,1,0]]
        let expected = events.map { Agenda.Row.ID.event($0.id) }
        for order in orders {
            let refreshed = order.map { events[$0] }
            #expect(Agenda(events: refreshed, sessions: []).rows.map(\.id) == expected)
            for index in events.indices {
                let saved = take(index + 1, at: now.addingTimeInterval(60), for: events[index])
                let live = SessionListing.recording(saved.ref, startedAt: saved.startedAt, title: "編集会議")
                for agenda in [Agenda(events: refreshed, sessions: [live], links: [live.id: events[index].id]),
                               Agenda(events: refreshed, sessions: [saved])] {
                    #expect(agenda.rows.map(\.id) == expected)
                    for position in events.indices {
                        if position == index {
                            #expect(agenda.rows[position].session?.id == saved.id)
                            #expect(agenda.rows[position].event == nil)
                        } else {
                            #expect(agenda.rows[position].event == events[position])
                            #expect(agenda.rows[position].session == nil)
                        }
                    }
                }
            }
        }
    }

    @Test func tiesHaveAStableOrderAndTheSameFirstTake() {
        let a = event("a", now), b = event("b", now, identifier: "b")
        let one = take(1, at: now, for: a), two = take(2, at: now, for: a)
        let first = Agenda(events: [b, a], sessions: [two, one])
        #expect(first == Agenda(events: [a, b], sessions: [one, two]))
        #expect(first.rows.map(\.id) == [.event("a"), .event("b"), .session(two.id)])
        #expect(first.rows.first?.session == one)
    }

    @Test func viewingPastDatesDoesNotExpandThePromptWindow() {
        let range = Agenda.browseRange(around: now, calendar: calendar)
        let past = event("past", now.addingTimeInterval(-3600))
        let events = [event("outside", range.upperBound), event("allDay", now, allDay: true), past,
                      event("other", now, calendarID: "hidden"), event("first", range.lowerBound)]
        let visible = Agenda.select(events, in: range, calendars: ["work"])
        #expect(visible.map(\.id) == ["past", "first"])
        #expect(UpcomingEvents.select(visible, now: now, calendars: nil).isEmpty)
        #expect(Agenda.select(events, in: range, calendars: []).isEmpty)
        var prompts = RecordingPrompts()
        let current = event("now", now)
        prompts.update(upcoming: [current], now: now)
        prompts.dismiss(current)
        #expect(prompts.events.isEmpty)
        #expect(Agenda(events: [current], sessions: []).rows.first?.event == current)
    }

    @Test func browsingAnotherWeekDoesNotChangeTheMenuOrOmitRecordings() {
        let today = calendar.startOfDay(for: now)
        let noon = calendar.date(byAdding: .hour, value: 12, to: today)!
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: noon)!
        let distant = calendar.date(byAdding: .day, value: 42, to: noon)!
        let past = event("past", today), other = event("other", distant)
        let next = event("next", tomorrow)
        let clip = take(1, at: today.addingTimeInterval(-60)), live = take(2, at: noon)
        let agenda = Agenda(events: [past, next, other], sessions: [live, clip])
        let browsing = agenda.filtered(.all, eventsIn: Agenda.browseRange(around: distant, calendar: calendar))
        #expect(browsing.map(\.id) == [.session(clip.id), .session(live.id), .event("other")])
        let menu = agenda.menuRows(day: noon, now: noon, calendar: calendar, active: live.id, expanded: nil)
        #expect(menu.map(\.id) == [.session(clip.id), .session(live.id), .event("next")])
        let away = agenda.menuRows(day: distant, now: noon, calendar: calendar, active: live.id, expanded: nil)
        #expect(away.map(\.id) == [.session(live.id), .event("other")])
        let local = Agenda(events: [past, other], sessions: [])
        #expect(local.menuRows(day: noon, now: noon, calendar: calendar, active: nil, expanded: nil).isEmpty)
        #expect(local.menuRows(day: noon, now: noon, calendar: calendar, active: nil, expanded: past.id).first?.event == past)
    }

    @Test func menuKeepsTheNewestRecordingEvenWhenItsMeetingHasNotStarted() {
        let soon = event("early", now.addingTimeInterval(120))
        let newest = take(1, at: now, for: soon)
        let previous = take(2, at: now.addingTimeInterval(-600))
        let live = SessionListing.recording(newest.ref, startedAt: now, title: soon.title)
        let links = [live.id: soon.id]
        let recording = Agenda(events: [soon], sessions: [previous, live], links: links)
        let during = recording.menuRows(day: now, now: now, calendar: calendar, active: live.id, expanded: nil)
        #expect(during.map(\.id) == [.session(previous.id), .event(soon.id)])
        #expect(during.last?.session == live)
        #expect(during.last?.start == soon.start)
        let revoked = Agenda(events: [], sessions: [previous, live], links: links)
        #expect(revoked.rows.map(\.id) == [.session(previous.id), .session(live.id)])
        #expect(revoked.rows.last?.start == now)
        let agenda = Agenda(events: [soon], sessions: [previous, newest])
        let menu = agenda.menuRows(day: now, now: now, calendar: calendar, active: nil, expanded: nil)
        #expect(menu.map(\.id) == [.event(soon.id)])
        #expect(menu.first?.session == newest)
        #expect(menu.first?.start == soon.start)
    }

    @Test func midnightClockChangeKeepsDayAndWeekBoundariesStable() {
        var local = calendar
        local.timeZone = TimeZone(identifier: "America/Santiago")!
        let monday = local.date(from: .init(year: 2026, month: 8, day: 31))!
        let sunday = local.date(from: .init(year: 2026, month: 9, day: 6, hour: 12))!
        let days = Agenda.week(of: sunday, calendar: local)
        #expect(days == Agenda.week(of: monday, calendar: local))
        #expect(days.first == monday)
        #expect(days.last == local.startOfDay(for: sunday))
        #expect(Agenda.browseRange(around: sunday, calendar: local) == Agenda.browseRange(around: monday, calendar: local))
    }

    @Test func localWeeksAndOvernightEventsRespectDaylightSaving() {
        var local = calendar
        local.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let sunday = local.date(from: .init(year: 2026, month: 3, day: 8, hour: 12))!
        let days = Agenda.week(of: sunday, calendar: local)
        #expect(days.count == 7)
        #expect(local.component(.weekday, from: days[0]) == 2)
        let following = local.date(byAdding: .day, value: 1, to: days[6])!
        #expect(following.timeIntervalSince(days[6]) == 23 * 3600)
        let range = Agenda.browseRange(around: sunday, calendar: local)
        #expect(local.dateComponents([.day], from: range.lowerBound, to: range.upperBound).day == 21)
        let overnight = event("night", following.addingTimeInterval(-60))
        let clip = take(1, at: following.addingTimeInterval(60), for: overnight)
        #expect(Agenda.select([overnight], in: following..<range.upperBound, calendars: nil).isEmpty)
        #expect(Agenda.select([overnight], in: days[6]..<following, calendars: nil) == [overnight])
        let row = Agenda(events: [overnight], sessions: [clip]).rows.first
        #expect(row.map { local.startOfDay(for: $0.start) } == days[6])
    }

    @Test func initialFocusUsesActiveThenRunningThenUpcomingThenTodaysRecording() {
        let today = calendar.startOfDay(for: now)
        let noon = calendar.date(byAdding: .hour, value: 12, to: today)!
        let active = take(1, at: noon), saved = take(2, at: today.addingTimeInterval(-1))
        let a = event("a", noon.addingTimeInterval(-120), identifier: "a")
        let b = event("b", noon.addingTimeInterval(-60), identifier: "b")
        let c = event("c", noon.addingTimeInterval(300))
        let agenda = Agenda(events: [a, b, c], sessions: [saved, active])
        #expect(agenda.initialRow(now: noon, calendar: calendar, active: active.id)?.session == active)
        #expect(agenda.initialRow(now: noon, calendar: calendar)?.event == b)
        #expect(Agenda(events: [c], sessions: [active]).initialRow(now: noon, calendar: calendar)?.event == c)
        #expect(Agenda(events: [], sessions: [active, saved]).initialRow(now: noon, calendar: calendar)?.session == active)
        #expect(Agenda(events: [], sessions: [saved]).initialRow(now: noon, calendar: calendar) == nil)
    }
}
