import Foundation
import Observation
import RecorderCore

enum MainRoute: Hashable {
    case session(SessionRef)
    case conversation(SessionRef)
    case event(CalendarEvent)
    case prepare(CalendarEvent?)
    case setup

    var section: MainSection {
        switch self {
        case .conversation: .chats
        case .session, .prepare(nil), .setup: .recordings
        case .event, .prepare(.some): .upcoming
        }
    }
}

enum MainSection: String, CaseIterable, Identifiable {
    case upcoming, recordings, chats, settings
    var id: Self { self }
    var title: String {
        switch self {
        case .upcoming: "これからの予定"
        case .recordings: "録音"
        case .chats: "チャット"
        case .settings: "設定"
        }
    }
}

@MainActor @Observable
final class MainNavigation {
    var section: MainSection = .recordings
    var detail: MainRoute? {
        didSet {
            if oldValue != detail {
                documentTab = nil
                preparationTitle = nil
                preparationSource = nil
            }
        }
    }
    var documentTab: SessionDocumentTab?
    var preparationTitle: String?
    var preparationSource: String?
    private var returnSection: MainSection = .recordings

    func select(_ target: MainSection) {
        guard target != section else { return }
        if target == .settings { returnSection = section }
        else if detail?.section != target { detail = nil }
        section = target
    }
    func returnFromSettings() { section = detail?.section ?? returnSection }
    func showChat(_ ref: SessionRef) { section = .chats; detail = .conversation(ref) }
    func isPreparing(_ event: CalendarEvent) -> Bool {
        guard case .prepare(let current?) = detail else { return false }
        return current.id == event.id
    }
    func recordingTitle(for event: CalendarEvent) -> String {
        guard isPreparing(event), let preparationTitle else { return event.title }
        return preparationTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    }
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
        select(.settings)
    }
}
