import Foundation
import Observation
import RecorderCore

enum MainRoute: Equatable {
    case session(UUID)
    case event(CalendarEvent)
    case prepare
    case setup
}

@MainActor @Observable
final class MainNavigation {
    private(set) var detail: MainRoute?
    private(set) var initialized = false
    private(set) var revealRequest = 0
    var day = Date()
    var filter = Agenda.Filter.all
    var query = ""
    private var tabs: [UUID: SessionDocumentTab] = [:]
    private let defaults: UserDefaults
    private let lastSessionKey = "agenda.selectedSession"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func initialize(_ agenda: Agenda, active: SessionRef?, now: Date = .now) {
        guard !initialized else { return }
        initialized = true
        if let id = active?.id ?? defaults.string(forKey: lastSessionKey).flatMap(UUID.init(uuidString:)),
           let session = agenda.rows.first(where: { $0.session?.id == id })?.session {
            showSession(session.ref)
        } else if let row = agenda.initialRow(now: now, calendar: .current) {
            switch row.content {
            case .event(let event): detail = .event(event)
            case .session(let session): detail = .session(session.id)
            }
            // The list was placed before the calendar and the recordings were read
            day = row.start
            revealRequest += 1
        }
    }

    func selected(_ row: Agenda.Row) -> Bool {
        switch detail {
        case .session(let id): row.session?.id == id
        case .event(let event): row.event?.id == event.id
        default: false
        }
    }

    func tab(for id: UUID) -> SessionDocumentTab? { tabs[id] }
    func select(_ tab: SessionDocumentTab, for id: UUID) { tabs[id] = tab }

    func showSession(_ ref: SessionRef, reveal: Bool = true) {
        initialized = true
        detail = .session(ref.id)
        defaults.set(ref.id.uuidString, forKey: lastSessionKey)
        if reveal {
            filter = .all
            query = ""
            revealRequest += 1
        }
    }

    func showChat(_ ref: SessionRef) {
        select(.chat, for: ref.id)
        showSession(ref, reveal: false)
    }

    func showEvent(_ event: CalendarEvent, reveal: Bool = false) {
        navigate(.event(event))
        if reveal {
            day = event.start
            filter = .all
            query = ""
            revealRequest += 1
        }
    }

    func prepare() { navigate(.prepare) }
    func showSetup() { navigate(.setup) }
    func showList() { navigate(nil) }
    func removed(_ id: UUID) {
        tabs[id] = nil
        if detail == .session(id) { showList() }
    }

    private func navigate(_ route: MainRoute?) {
        initialized = true
        detail = route
        defaults.removeObject(forKey: lastSessionKey)
    }
}
