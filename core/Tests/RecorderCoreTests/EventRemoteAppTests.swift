import Foundation
import Testing
@testable import RecorderCore

@Test func eventRemoteAppPrefersRunningZoomAndTeamsOverSavedChoice() {
    for (url, candidates, expected) in [
        ("https://us02web.zoom.us/j/123", ["browser", "us.zoom.xos"], "us.zoom.xos"),
        ("https://zoom.us/j/123", ["browser", "us.zoom.xos"], "us.zoom.xos"),
        ("https://teams.microsoft.com/l/meetup-join/123", ["browser", "com.microsoft.teams"], "com.microsoft.teams"),
        ("https://teams.live.com/meet/123", ["com.microsoft.teams", "browser", "com.microsoft.teams2"], "com.microsoft.teams2")
    ] {
        #expect(EventRemoteApp.select(meetingURL: URL(string: url), candidateBundleIDs: candidates, savedID: "browser") == expected)
    }
}

@Test func missingMeetingAppNeverPicksAnUnrelatedSource() {
    let ids = ["browser", "all-system-audio"]
    for url in ["https://zoom.us/j/123", "https://teams.microsoft.com/l/meetup-join/123"] {
        let meeting = URL(string: url)
        #expect(EventRemoteApp.select(meetingURL: meeting, candidateBundleIDs: ids, savedID: "browser") == nil)
        #expect(EventRemoteApp.select(meetingURL: meeting, candidateBundleIDs: ids, savedID: "all-system-audio") == nil)
    }
}

@Test func sourceRefreshRespectsExplicitBrowserAndStopsWhenItQuits() {
    let meeting = URL(string: "https://zoom.us/j/123")
    let ids = ["browser", "us.zoom.xos"]
    #expect(EventRemoteApp.select(meetingURL: meeting, candidateBundleIDs: ids, savedID: nil) == "us.zoom.xos")
    #expect(EventRemoteApp.select(meetingURL: meeting, candidateBundleIDs: ids, savedID: nil, manualID: "browser") == "browser")
    #expect(EventRemoteApp.select(meetingURL: meeting, candidateBundleIDs: ["us.zoom.xos"], savedID: nil, manualID: "browser") == nil)
}

@Test func webMeetingsRequireChoosingTheBrowserAndAdHocRecordingsKeepTheLastChoice() {
    for url in [nil, "https://meet.google.com/abc", "https://example.com/meeting", "https://notzoom.us/123"] {
        let meeting = url.flatMap(URL.init(string:))
        let ids = ["first", "saved"]
        #expect(EventRemoteApp.select(meetingURL: meeting, candidateBundleIDs: ids, savedID: "saved") == (meeting == nil ? "saved" : nil))
        #expect(EventRemoteApp.select(meetingURL: meeting, candidateBundleIDs: ids, savedID: "absent") == nil)
        #expect(EventRemoteApp.select(meetingURL: meeting, candidateBundleIDs: ids, savedID: nil) == nil)
    }
    #expect(EventRemoteApp.select(meetingURL: nil, candidateBundleIDs: ["browser", "all-system-audio"],
                                 savedID: "all-system-audio") == "all-system-audio")
}
