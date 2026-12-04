import Foundation
import Observation
import RecorderCore

enum MainRoute: Hashable {
    case session(SessionRef)
    case prepare(CalendarEvent?)

    var section: MainSection {
        switch self {
        case .session, .prepare(nil): .recordings
        case .prepare(.some): .upcoming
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
    func showList() { section = .recordings; detail = nil }
    func cancelPrepare() { if case .prepare = detail { detail = nil } }
    func showSettings(_ pane: SettingsPane) {
        UserDefaults.standard.set(pane.rawValue, forKey: "settings.selectedPane")
        section = .settings
    }
}
