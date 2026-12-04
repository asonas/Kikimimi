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

    init(ref: SessionRef) {
        self.ref = ref
        tab = FileManager.default.fileExists(atPath: ref.folder.summary.path) ? .summary : .transcript
    }

    /// True when an edit is saved but transcript.md, which the copy button and the summary read, still has the older text.
    /// Read from the files on every refresh, so it holds after the page is opened again.
    private(set) var markdownBehindEdits = false
    /// The files show the failure only through their modification times; a failure seen here is kept until a write succeeds.
    private var markdownWriteFailed = false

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
            return "この行の文字起こしが変わったため、修正を保存できませんでした。もう一度「修正」から直してください。"
        }
        // The edit itself is saved, so the row shows it; only the Markdown copy is behind
        catch TranscriptEditError.markdownNotUpdated { markdownWriteFailed = true }
        catch { return "\(failure): \(error.localizedDescription)" }
        await refresh(store: store)
        return nil
    }

    /// Writes transcript.md again from the saved edits.
    func repairMarkdown(store: SessionStore) async {
        do { try await store.rerenderTranscript(ref); markdownWriteFailed = false } catch {}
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
        markdownBehindEdits = await store.transcriptIsBehindEdits(ref) || markdownWriteFailed
        if let exported = meta?.export {
            let dates = ref.folder.exportInputs.compactMap {
                try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
            exportOutdated = SessionExportFreshness.isOutdated(exportedAt: exported.at, modifiedAt: dates)
        } else { exportOutdated = false }
    }
}
