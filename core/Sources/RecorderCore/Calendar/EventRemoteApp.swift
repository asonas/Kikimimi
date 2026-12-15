import Foundation

public enum EventRemoteApp {
    public enum MeetingApp: String, Sendable, CaseIterable {
        case zoom = "Zoom", teams = "Teams"

        var ids: [String] {
            switch self {
            case .zoom: ["us.zoom.xos"]
            case .teams: ["com.microsoft.teams2", "com.microsoft.teams"]
            }
        }
    }

    public static func expected(for url: URL?) -> MeetingApp? {
        guard let host = url?.host?.lowercased() else { return nil }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") { return .zoom }
        if host == "teams.microsoft.com" || host == "teams.live.com" { return .teams }
        return nil
    }

    /// An explicit choice (including a browser) wins across refreshes. If it quits, ask again.
    public static func select(meetingURL: URL?, candidateBundleIDs ids: [String], savedID: String?,
                              manualID: String? = nil) -> String? {
        if let manualID { return ids.contains(manualID) ? manualID : nil }
        if let app = expected(for: meetingURL) { return app.ids.first(where: ids.contains) }
        // A web meeting is usually in the browser of the last one. A meeting app saved from a Zoom or Teams call
        // is unrelated to it, so that one is asked again.
        guard let savedID, ids.contains(savedID) else { return nil }
        return meetingURL != nil && MeetingApp.allCases.contains(where: { $0.ids.contains(savedID) }) ? nil : savedID
    }
}
