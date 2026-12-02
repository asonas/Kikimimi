import Observation
import RecorderCore
import SwiftUI

@MainActor @Observable
final class SessionNotes {
    private(set) var entries: [SessionRef: [SessionNote]] = [:]
    private(set) var failures: Set<SessionRef> = []

    func load(_ ref: SessionRef, store: SessionStore) async {
        do {
            let saved = try await store.notes(of: ref)
            let ids = Set(saved.map(\.id))
            entries[ref] = saved + (entries[ref] ?? []).filter { !ids.contains($0.id) }
        } catch {
            if !Task.isCancelled { failures.insert(ref) }
        }
    }

    func append(_ note: SessionNote, to ref: SessionRef, store: SessionStore) async {
        do {
            try await store.appendNote(ref, note)
            if !(entries[ref] ?? []).contains(where: { $0.id == note.id }) {
                entries[ref, default: []].append(note)
            }
            failures.remove(ref)
        } catch { failures.insert(ref) }
    }
}

struct SessionNoteField: View {
    let env: AppEnvironment
    let ref: SessionRef
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("URLかメモを入力してReturn", text: $text)
                .kikimimiField()
                .onSubmit {
                    guard let kind = SessionNote.classify(text) else { return }
                    let note = SessionNote(kind: kind)
                    text = ""
                    Task { await env.sessionNotes.append(note, to: ref, store: env.store) }
                }
            if env.sessionNotes.failures.contains(ref) {
                Text("メモを保存できませんでした").kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
            }
        }
        .task(id: ref) { await env.sessionNotes.load(ref, store: env.store) }
    }
}

struct SessionNoteEntry: View {
    let note: SessionNote
    var body: some View {
        switch note.kind {
        case .url(let url):
            Label(url.absoluteString, systemImage: "link")
        case .memo(let text):
            Text(text)
        }
    }
}
