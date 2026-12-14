import Foundation
import Testing
@testable import RecorderCore

@Test func eventLinksPreserveOrderDeduplicateAndAllowOnlyHTTP() {
    let meeting = URL(string: "https://meeting.example/join")!
    let page = URL(string: "https://event.example/details")!
    let location = URL(string: "http://location.example/room")!
    let notes = URL(string: "https://notes.example/agenda")!
    #expect(EventLinks.collect(meetingURL: meeting, url: page,
                               location: "\(meeting) \(location) mailto:guest@event.example",
                               notes: "\(page) \(notes) \(location) tel:1234567890") == [meeting, page, location, notes])
    #expect(EventLinks.collect(meetingURL: URL(string: "mailto:guest@event.example"),
                               url: URL(string: "tel:1234567890"), location: nil, notes: nil).isEmpty)
    #expect(EventLinks.collect(meetingURL: nil, url: nil, location: nil, notes: nil).isEmpty)
}

@Test func sessionEventKeepsNotesAndAttendeesButNotDisplayOnlyCalendarDetails() throws {
    let event = CalendarEvent(id: "event", title: "予定A", start: Date(timeIntervalSince1970: 100),
                              end: Date(timeIntervalSince1970: 200), calendarID: "calendar", calendarTitle: "予定",
                              meetingURL: nil, eventIdentifier: "event-id", externalIdentifier: "external-id",
                              location: "会議室A", notes: "Tsukimino の説明", attendees: ["月見野 ひかり"],
                              links: [URL(string: "https://event.example/details")!])
    let json = String(decoding: try JSONEncoder().encode(SessionEvent(event)), as: UTF8.self)
    for value in ["会議室A", "event.example"] {
        #expect(!json.contains(value))
    }
    let decoded = try JSONDecoder().decode(SessionEvent.self, from: Data(json.utf8))
    #expect(decoded.eventIdentifier == "event-id")
    #expect(decoded.externalIdentifier == "external-id")
    #expect(decoded.notes == "Tsukimino の説明")
    #expect(decoded.attendees == ["月見野 ひかり"])
}

@Test func meetingLinkPrefersURLThenFirstSupportedLocationLinkThenNotes() {
    let meet = URL(string: "https://meet.google.com/abc-defg-hij")!
    let zoom = URL(string: "https://us02web.zoom.us/j/123")!
    let teams = URL(string: "https://teams.microsoft.com/l/meetup-join/abc")!
    #expect(MeetingLink.find(url: meet, location: zoom.absoluteString, notes: teams.absoluteString) == meet)
    #expect(MeetingLink.find(url: URL(string: "https://example.com"),
                            location: "会議 https://example.com 次に \(zoom) または \(meet)", notes: teams.absoluteString) == zoom)
    #expect(MeetingLink.find(url: nil, location: "会議室A", notes: "参加: \(teams)") == teams)
    #expect(MeetingLink.find(url: nil, location: nil, notes: nil) == nil)
}

@Test func meetingLinkAllowsOnlyHTTPSAndExactSupportedHostsOrZoomSubdomains() {
    for host in ["meet.google.com", "zoom.us", "a.b.zoom.us", "teams.microsoft.com", "teams.live.com"] {
        let url = URL(string: "https://\(host)/meeting")!
        #expect(MeetingLink.find(url: url, location: nil, notes: nil) == url)
    }
    for text in ["http://meet.google.com/abc", "https://meet.google.com.evil.example/abc",
                 "https://notzoom.us/abc", "https://zoom.us.evil.example/abc", "https://sub.teams.live.com/abc",
                 "https://example.com/meet.google.com", "ftp://zoom.us/abc"] {
        #expect(MeetingLink.find(url: URL(string: text), location: text, notes: text) == nil)
    }
}

private func calendarEvent(_ id: String, title: String = "面接", start: Double = 100, end: Double = 200,
                           calendar: String = "work", allDay: Bool = false, allowsRecordingPrompt: Bool = true) -> CalendarEvent {
    CalendarEvent(id: id, title: title, start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: end),
                  calendarID: calendar, calendarTitle: calendar, meetingURL: nil, isAllDay: allDay,
                  allowsRecordingPrompt: allowsRecordingPrompt)
}

@Test func upcomingEventsDropAllDayAndExpiredButKeepOngoingAndEndBoundary() {
    let rows = [calendarEvent("expired", end: 149), calendarEvent("boundary", end: 150),
                calendarEvent("allDay", allDay: true), calendarEvent("ongoing"),
                calendarEvent("future", start: 180, end: 220)]
    #expect(UpcomingEvents.select(rows, now: Date(timeIntervalSince1970: 150), calendars: nil).map(\.id)
            == ["boundary", "ongoing", "future"])
}

@Test func upcomingEventsFilterCalendarsAndSortByStartThenTitle() {
    let rows = [calendarEvent("later", start: 120), calendarEvent("b", title: "B"),
                calendarEvent("a", title: "A"), calendarEvent("personal", start: 90, calendar: "personal")]
    let now = Date(timeIntervalSince1970: 100)
    #expect(UpcomingEvents.select(rows, now: now, calendars: nil).map(\.id) == ["personal", "a", "b", "later"])
    #expect(UpcomingEvents.select(rows, now: now, calendars: ["work"]).map(\.id) == ["a", "b", "later"])
    #expect(UpcomingEvents.select(rows, now: now, calendars: []).isEmpty)
}

@Test func recordingPromptsWakeAtStartAndExpireAfterFiveMinutesOrAtTheEnd() {
    let long = calendarEvent("long", end: 2000)
    let short = calendarEvent("short", start: 150, end: 175)
    let rows = [long, short, calendarEvent("all-day", allDay: true), calendarEvent("empty", end: 100)]
    var prompts = RecordingPrompts()
    func at(_ t: Double) -> Date { Date(timeIntervalSince1970: t) }
    prompts.update(upcoming: rows, now: at(99))
    #expect(prompts.events.isEmpty)
    #expect(prompts.nextChange == at(100))
    prompts.update(upcoming: rows, now: at(100))
    #expect(prompts.events == [long])
    #expect(prompts.nextChange == at(150))
    prompts.update(upcoming: rows, now: at(164))
    #expect(prompts.events == [long, short])
    #expect(prompts.nextChange == at(175))
    prompts.update(upcoming: rows, now: at(175))
    #expect(prompts.events == [long])
    #expect(prompts.nextChange == at(400))
    prompts.update(upcoming: rows, now: at(400))
    #expect(prompts.events.isEmpty)
    #expect(prompts.nextChange == nil)
}

@Test func declinedOrCanceledMeetingsDoNotSchedulePromptsOrChangeTheUpcomingList() {
    let now = Date(timeIntervalSince1970: 100)
    let rows = [calendarEvent("declined", allowsRecordingPrompt: false),
                calendarEvent("canceled", start: 160, allowsRecordingPrompt: false)]
    let upcoming = UpcomingEvents.select(rows, now: now, calendars: nil)
    #expect(upcoming == rows)
    var prompts = RecordingPrompts()
    prompts.update(upcoming: upcoming, now: now)
    #expect(prompts.events.isEmpty)
    #expect(prompts.nextChange == nil)
}

@Test func dismissingOneMeetingSurvivesRefreshAndKeepsOtherOccurrences() {
    let first = calendarEvent("series/100")
    let next = calendarEvent("series/300", start: 300, end: 400)
    let other = calendarEvent("overlap", calendar: "other")
    var prompts = RecordingPrompts()
    let now = Date(timeIntervalSince1970: 104)
    let rows = [first, other, next]
    prompts.update(upcoming: rows, now: now)
    prompts.dismiss(first)
    #expect(prompts.events == [other])
    prompts.update(upcoming: UpcomingEvents.select(rows, now: now, calendars: ["work"]), now: now)
    #expect(prompts.events.isEmpty)
    #expect(prompts.nextChange == next.start)
    prompts.update(upcoming: rows, now: next.start)
    #expect(prompts.events == [next])
    prompts.update(upcoming: [], now: next.start)
    #expect(prompts.events.isEmpty)
    #expect(prompts.nextChange == nil)
}

@Test func oldSettingsDecodeWithCalendarAndSummaryDefaultsAndRoundTrip() throws {
    let old = Data(#"{"language":"en","modelVariant":"test-model","screenCaptureRequested":true,"mic":{"deviceUID":"mic","deviceName":"Microphone","channel":1}}"#.utf8)
    var settings = try JSONDecoder().decode(Settings.self, from: old)
    #expect(settings.calendarIDs == nil)
    #expect(settings.promptToRecordEvents)
    settings.promptToRecordEvents = false
    #expect(settings.summaryModel == "gpt-6.1-sol")
    #expect(!settings.summaryConsent)
    #expect(settings.summaryProvider == .apiKey)
    #expect(settings.language == "en")
    #expect(settings.screenCaptureRequested)
    #expect(settings.mic?.deviceUID == "mic")
    settings.summaryModel = "custom-model"
    settings.summaryConsent = true
    settings.summaryProvider = .chatGPT
    for ids: Set<String>? in [nil, [], ["work", "personal"]] {
        settings.calendarIDs = ids
        #expect(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)) == settings)
    }
}
