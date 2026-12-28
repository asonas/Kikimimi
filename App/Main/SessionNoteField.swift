import Observation
import RecorderCore
import SwiftUI

@MainActor @Observable
final class SessionNotes {
    private(set) var entries: [SessionRef: [SessionNote]] = [:]
    var drafts: [SessionRef: String] = [:]
    private(set) var unsaved: [SessionRef: [SessionNote]] = [:]
    private(set) var writing: Set<UUID> = []
    private(set) var readFailures: Set<SessionRef> = []

    /// One draft after another, as the single-line memo field shows them.
    static func joined(_ first: String?, _ second: String) -> String {
        guard let first, !first.isEmpty else { return second }
        return first + " " + second
    }

    func load(_ ref: SessionRef, store: SessionStore) async {
        do {
            let saved = try await store.notes(of: ref)
            readFailures.remove(ref)
            let ids = Set(saved.map(\.id))
            entries[ref] = saved + (entries[ref] ?? []).filter { !ids.contains($0.id) }
        } catch {
            if !Task.isCancelled { readFailures.insert(ref) }
        }
    }

    /// False when this call did not write the note: another call is writing it, or it waits in `unsaved`, where 再保存
    /// offers to write it again.
    @discardableResult
    func append(_ note: SessionNote, to ref: SessionRef, store: SessionStore) async -> Bool {
        guard writing.insert(note.id).inserted else { return false }
        defer { writing.remove(note.id) }
        let retry = unsaved[ref]?.contains { $0.id == note.id } == true
        do {
            if retry { try await store.retryNote(ref, note) }
            else { try await store.appendNote(ref, note) }
            if !(entries[ref] ?? []).contains(where: { $0.id == note.id }) {
                entries[ref, default: []].append(note)
            }
            unsaved[ref]?.removeAll { $0.id == note.id }
            if retry, readFailures.contains(ref) { await load(ref, store: store) }
            return true
        } catch {
            if !retry { unsaved[ref, default: []].append(note) }
            return false
        }
    }
}

struct SessionNoteField: View {
    let env: AppEnvironment
    let ref: SessionRef
    var menu = false
    var mainRecording = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            let notes = env.sessionNotes
            let text = Binding(get: { notes.drafts[ref] ?? "" }, set: { notes.drafts[ref] = $0 })
            Group {
                if menu {
                    TextField("メモやURLを入力", text: text)
                        .textFieldStyle(.plain).font(.system(size: 14))
                        .padding(.horizontal, 12).frame(height: 50)
                        .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(AgendaMenuColor.noteBorder) }
                        .help("Returnでメモを保存").accessibilityHint("Returnでメモを保存")
                } else if mainRecording {
                    TextField("メモやURLを入力してReturnで保存", text: text)
                        .textFieldStyle(.plain).font(.system(size: 14))
                        .padding(.horizontal, 10).frame(height: 36)
                        .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 7))
                        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(KikimimiColor.agendaNoteBorder) }
                        .accessibilityLabel("メモやURL").accessibilityHint("Returnでメモを保存")
                } else {
                    TextField("メモやURLを入力してReturnで保存", text: text)
                        .kikimimiField().accessibilityLabel("メモやURL")
                        .accessibilityHint("Returnでメモを保存")
                }
            }.onSubmit {
                guard let kind = SessionNote.classify(notes.drafts[ref] ?? "") else { return }
                let note = SessionNote(kind: kind)
                notes.drafts[ref] = nil
                Task { await env.sessionNotes.append(note, to: ref, store: env.store) }
            }
            NoteProblems(env: env, ref: ref)
        }
        .task(id: ref) { await env.sessionNotes.load(ref, store: env.store) }
    }
}

/// What went wrong with a recording's notes: those not written yet, or written ones that could not be read back.
struct NoteProblems: View {
    let env: AppEnvironment
    let ref: SessionRef

    var body: some View {
        UnsavedNotes(env: env, ref: ref)
        if env.sessionNotes.readFailures.contains(ref), env.sessionNotes.unsaved[ref]?.first == nil {
            Text("保存したメモを読み込めませんでした").kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
        }
    }
}

struct UnsavedNotes: View {
    let env: AppEnvironment
    let ref: SessionRef

    var body: some View {
        if let pending = env.sessionNotes.unsaved[ref], let note = pending.first {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("未保存のメモ \(pending.count)件。終了すると失われます。")
                        .foregroundStyle(KikimimiColor.warning)
                    Group {
                        switch note.kind {
                        case .url(let url): Text(url.absoluteString)
                        case .memo(let text): Text(text)
                        }
                    }.lineLimit(2).textSelection(.enabled)
                }.kikimimiText(.small)
                Spacer(minLength: 0)
                Button("再保存") {
                    Task { await env.sessionNotes.append(note, to: ref, store: env.store) }
                }.buttonStyle(KikimimiButtonStyle.secondary).disabled(env.sessionNotes.writing.contains(note.id))
            }
        }
    }
}

struct RecordingNotesList: View {
    let env: AppEnvironment
    let ref: SessionRef
    let startedAt: Date
    let meta: SessionMeta?
    let maxHeight: CGFloat

    private var entries: [SessionNote] { env.sessionNotes.entries[ref] ?? [] }

    var body: some View {
        if !entries.isEmpty {
            ViewThatFits(in: .vertical) {
                rows.fixedSize(horizontal: false, vertical: true)
                ScrollViewReader { proxy in
                    ScrollView { rows }.frame(height: maxHeight)
                        .onChange(of: entries.last?.id, initial: true) { _, id in
                            if let id { proxy.scrollTo(id, anchor: .bottom) }
                        }
                }
            }
            .frame(maxHeight: maxHeight)
            .textSelection(.enabled)
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(entries) { note in
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(TranscriptTimestamp.format(meta.map { note.timelineSeconds(in: $0) }
                            ?? max(0, note.at.timeIntervalSince(startedAt))))
                            .monospacedDigit().foregroundStyle(KikimimiColor.secondary)
                        Text(label(note))
                    }
                    content(note).frame(maxWidth: .infinity, alignment: .leading)
                }
                .kikimimiText(.small)
                .id(note.id)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func label(_ note: SessionNote) -> String {
        if case .url = note.kind { "URL" } else { "メモ" }
    }

    @ViewBuilder private func content(_ note: SessionNote) -> some View {
        switch note.kind {
        case .url(let url):
            Link(url.absoluteString, destination: url)
        case .memo(let text):
            Text(text)
        }
    }
}
