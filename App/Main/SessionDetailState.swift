import Foundation
import Observation
import RecorderCore

enum SessionTranscriptDisplay: Equatable {
    case loading, absent, loaded([TranscriptLine]), failed(String)
}

@MainActor @Observable
final class SessionDetailState {
    let ref: SessionRef
    var tab: SessionDocumentTab
    private(set) var meta: SessionMeta?
    private(set) var metadataError: String?
    private(set) var transcript: SessionTranscriptDisplay = .loading
    private(set) var markdownAvailable = false
    private(set) var segmentsAvailable = false
    private(set) var exportOutdated = false
    private(set) var notes: [SessionNoteRow] = []
    private let vocabulary: VocabularyStore

    init(ref: SessionRef, vocabulary: VocabularyStore) {
        self.ref = ref; self.vocabulary = vocabulary
        tab = FileManager.default.fileExists(atPath: ref.folder.summary.path) ? .summary : .transcript
    }

    /// True when an edit or a new copy of the vocabulary is saved but transcript.md, which the copy button and the summary
    /// read, still has the older text. Read from the files on every refresh, so it holds after the page is opened again.
    private(set) var markdownBehindEdits = false
    /// The files show the failure only through their modification times; a failure seen here is kept until a write succeeds.
    private var markdownWriteFailed = false

    /// True when the current vocabulary would change a line this recording shows: it reads with an older copy.
    private(set) var vocabularyBehind = false
    private(set) var applyingVocabulary = false
    /// What `vocabularyBehind` was last worked out from. Refresh runs every second, and while none of these change, the
    /// answer cannot either.
    private var vocabularyChecked: VocabularyCheck?
    private struct VocabularyCheck: Equatable {
        let modified: [Date?]
        let rules: ReplacementRules
    }

    /// Returns the message to show when the edit was not saved.
    func saveEdit(_ line: TranscriptLine, text: String, store: SessionStore) async -> String? {
        await change(store: store, failure: "修正を保存できませんでした") { try await store.saveEdit(self.ref, replacing: line, text: text) }
    }

    func revertEdit(_ id: UUID, store: SessionStore) async -> String? {
        await change(store: store, failure: "文字起こしに戻せませんでした") { try await store.revertEdit(self.ref, id) }
    }

    private func change(store: SessionStore, failure: String, _ write: () async throws -> Void) async -> String? {
        do { try await write(); markdownWriteFailed = false }
        catch TranscriptEditError.lineChanged {
            await refresh(store: store)
            return "この行が変わったため保存できませんでした。もう一度「修正」から直してください。"
        }
        // The edit itself is saved, so the row shows it; only the Markdown copy is behind
        catch TranscriptEditError.markdownNotUpdated { markdownWriteFailed = true }
        catch { return "\(failure): \(error.localizedDescription)" }
        await refresh(store: store)
        return nil
    }

    /// Replaces the copy of the vocabulary this recording reads with the current one. A hand-edited transcript.md is kept
    /// as transcript.prev.md first, as an edit keeps it. Returns the message to show when it was not applied.
    func applyVocabulary(store: SessionStore) async -> String? {
        applyingVocabulary = true
        defer { applyingVocabulary = false }
        let rules = vocabulary.vocabulary.rules
        return await change(store: store, failure: "用語集を反映できませんでした") {
            _ = try await store.applyRules(self.ref, rules, whenHandEdited: .keepAsPrevious)
        }
    }

    /// Writes transcript.md again from the saved edits.
    func repairMarkdown(store: SessionStore) async {
        do { try await store.repairTranscript(ref); markdownWriteFailed = false } catch {}
        await refresh(store: store)
    }

    func refresh(store: SessionStore) async {
        do {
            let value = try await store.meta(of: ref)
            guard !Task.isCancelled else { return }
            meta = value; metadataError = nil
        } catch { if !Task.isCancelled { metadataError = "録音情報を読み込めませんでした: \(error.localizedDescription)" } }
        do {
            let lines = try await store.transcriptLines(of: ref)
            guard !Task.isCancelled else { return }
            transcript = lines.map(SessionTranscriptDisplay.loaded) ?? .absent
            segmentsAvailable = lines != nil
        } catch { if !Task.isCancelled { transcript = .failed(error.localizedDescription); segmentsAvailable = false } }
        if let meta {
            // URLs and memos are an extra; a file that cannot be read leaves the tab hidden rather than failing the page.
            let entries = (try? await store.notes(of: ref)) ?? []
            let records = (try? await store.references(of: ref)) ?? []
            guard !Task.isCancelled else { return }
            notes = SessionNoteRow.rows(notes: entries, references: records, meta: meta)
        }
        markdownAvailable = FileManager.default.fileExists(atPath: ref.folder.transcript.path)
        markdownBehindEdits = await store.transcriptIsBehindOverlay(ref) || markdownWriteFailed
        let rules = vocabulary.vocabulary.rules
        let check = VocabularyCheck(modified: [ref.folder.segments, ref.folder.edits, ref.folder.replacements].map {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }, rules: rules)
        if check != vocabularyChecked {
            let behind = (try? await store.vocabularyIsBehind(ref, current: rules)) ?? false
            if !Task.isCancelled { vocabularyBehind = behind; vocabularyChecked = check }
        }
        if let exported = meta?.export {
            let dates = ref.folder.exportInputs.compactMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            exportOutdated = SessionExportFreshness.isOutdated(exportedAt: exported.at, modifiedAt: dates)
        } else { exportOutdated = false }
    }
}
