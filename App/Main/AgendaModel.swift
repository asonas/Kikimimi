import Foundation
import Observation
import RecorderCore

/// A single snapshot for both windows. Progress and the clock update the views without listing the disk.
@MainActor @Observable
final class AgendaModel {
    private(set) var value = Agenda(events: [], sessions: [])
    private(set) var sessions: [SessionListing] = []
    private(set) var loaded = false
    private(set) var error: String?
    private var events: [CalendarEvent] = []
    private var links: [UUID: String] = [:]
    @ObservationIgnored private var generation = 0

    func replaceEvents(_ events: [CalendarEvent]) {
        guard self.events != events else { return }
        self.events = events
        assemble()
    }

    func event(_ id: String) -> CalendarEvent? { events.first { $0.id == id } }
    func session(_ id: UUID) -> SessionListing? { sessions.first { $0.id == id } }

    func started(_ recording: RecordingPhase.Recording, event: CalendarEvent?, title: String) {
        generation += 1
        links[recording.ref.id] = event?.id
        sessions.removeAll { $0.id == recording.ref.id }
        sessions.insert(.recording(recording.ref, startedAt: recording.startedAt, title: title), at: 0)
        assemble()
    }

    func refresh(from store: SessionStore) async {
        generation += 1
        let requested = generation
        do {
            let next = try await store.list()
            guard requested == generation else { return }
            if sessions != next {
                let ids = Set(next.map(\.id))
                links = links.filter { ids.contains($0.key) }
                sessions = next
                assemble()
            }
            error = nil
        } catch {
            guard requested == generation else { return }
            self.error = "録音一覧を取得できませんでした。\(error.localizedDescription)"
        }
        loaded = true
    }

    private func assemble() {
        value = Agenda(events: events, sessions: sessions, links: links)
    }
}
