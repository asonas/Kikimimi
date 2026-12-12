import Foundation
import Observation
import RecorderCore

enum MainRoute: Hashable {
    case session(SessionRef)
    case event(CalendarEvent)
    case prepare(CalendarEvent?)
    case setup

    var section: MainSection {
        switch self {
        case .session, .prepare(nil), .setup: .recordings
        case .event, .prepare(.some): .upcoming
        }
    }
}

enum MainSection: String, CaseIterable, Identifiable {
    case upcoming, recordings, settings
    var id: Self { self }
    var title: String {
        switch self {
        case .upcoming: "これからの予定"
        case .recordings: "録音したファイル"
        case .settings: "設定"
        }
    }
}

@MainActor @Observable
final class MainNavigation {
    var section: MainSection = .recordings
    var detail: MainRoute?
    func prepare(event: CalendarEvent? = nil) {
        section = event == nil ? .recordings : .upcoming
        detail = .prepare(event)
    }
    func showSession(_ ref: SessionRef) { section = .recordings; detail = .session(ref) }
    func showSetup() { section = .recordings; detail = .setup }
    func showEvent(_ event: CalendarEvent) { section = .upcoming; detail = .event(event) }
    func showList() { section = .recordings; detail = nil }
    func cancelPrepare() { if case .prepare(let event) = detail { detail = event.map(MainRoute.event) } }
    func showSettings(_ pane: SettingsPane) {
        UserDefaults.standard.set(pane.rawValue, forKey: "settings.selectedPane")
        section = .settings
    }
}
