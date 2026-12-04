import Foundation
import Observation
import RecorderCore
import RecorderSummary

enum SummaryJob: Sendable, Equatable {
    case running
    case failed(String)
    case finished(Date)
}

@MainActor @Observable
final class SummaryJobs {
    private(set) var jobs: [SessionRef: SummaryJob] = [:]
    @ObservationIgnored private weak var environment: AppEnvironment?
    @ObservationIgnored private var operations: [SessionRef: (id: UUID, task: Task<SummaryJob?, Never>)] = [:]

    init(environment: AppEnvironment) { self.environment = environment }

    /// Returns the task of this session's summary, including one that was already running. Its value is that run's own
    /// result: `.finished`, `.failed`, or nil when it was cancelled. `jobs[ref]` may already belong to a later run.
    @discardableResult
    func start(ref: SessionRef) -> Task<SummaryJob?, Never>? {
        if let running = operations[ref] { return running.task }
        guard let env = environment else { return nil }
        let id = UUID()
        let model = env.settings.settings.summaryModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = env.summaryTokenSource
        let usesChatGPT = env.settings.settings.summaryProvider == .chatGPT
        let fetchReferenceURLs = env.settings.settings.fetchReferenceURLs
        jobs[ref] = .running
        let task = Task { () -> SummaryJob? in
            var outcome: SummaryJob?
            do {
                // A line the user hid must not be sent because transcript.md missed the edit; if it cannot be
                // brought up to date, the summary fails here
                if await env.store.transcriptIsBehindEdits(ref) { try await env.store.rerenderTranscript(ref) }
                let transcript = try String(contentsOf: ref.folder.transcript, encoding: .utf8)
                let notes = try await env.store.notes(of: ref)
                let meta = try await env.store.meta(of: ref)
                let memos: [(time: String, text: String)] = notes.compactMap {
                    guard case .memo(let text) = $0.kind else { return nil }
                    return (TranscriptTimestamp.format($0.timelineSeconds(in: meta)), text)
                }
                var seen = Set<String>()
                let urlNotes: [(note: SessionNote, url: URL)] = Array(notes.compactMap { note in
                    guard case .url(let url) = note.kind, seen.insert(url.absoluteString).inserted else { return nil }
                    return (note, url)
                }.prefix(10))
                let urls = urlNotes.map(\.url)
                let pages = fetchReferenceURLs ? try await ReferenceFetcher().fetch(urls) : urls.map { ReferencePage(url: $0) }
                let references = pages.enumerated().map { index, page in
                    (id: "R\(index + 1)", url: page.url, title: page.title, text: page.text)
                }
                let input = SummaryInput(transcript: transcript, memos: memos, references: references)
                let result = try await ResponsesClient().summarize(input: input, model: model, tokenSource: source)
                let (summary, oneLines) = SummaryOutput.split(result)
                try Task.checkCancellation()
                if !urlNotes.isEmpty {
                    let records = pages.enumerated().map { index, page in
                        ReferenceRecord(url: page.url, title: page.title,
                                        oneLine: page.text == nil ? nil : oneLines["R\(index + 1)"], noteID: urlNotes[index].note.id)
                    }
                    try await env.store.saveReferences(ref, records)
                }
                try await env.store.saveSummary(ref, markdown: summary)
                outcome = .finished(Date())
            } catch {
                outcome = error is CancellationError || Task.isCancelled ? nil : .failed(error.localizedDescription)
            }
            // `cancel` removed this run, maybe after the save had committed: it still counts as cancelled.
            // An old cancelled task must not touch a replacement job for the same session either.
            if operations[ref]?.id == id { jobs[ref] = outcome; operations[ref] = nil } else { outcome = nil }
            // Not awaited: a slow keychain read must not hold back the result the automatic export waits for.
            // Only after a ChatGPT run, which may have rotated its tokens; the API key path never reads that item.
            if usesChatGPT { Task { await env.chatGPT.refresh() } }
            return outcome
        }
        operations[ref] = (id, task)
        return task
    }

    func cancel(ref: SessionRef) {
        guard let operation = operations.removeValue(forKey: ref) else { return }
        operation.task.cancel()
        jobs[ref] = nil
    }

    func cancelAll() {
        for ref in Array(operations.keys) { cancel(ref: ref) }
    }
}

enum SummarySendContents {
    /// What a summary run sends. URLs go even when fetching is off; page bodies only when it is on.
    static func phrase(fetchesPages: Bool) -> String {
        fetchesPages ? "文字起こし、収録中のメモ、入力したURLと取得したページの本文" : "文字起こし、収録中のメモ、入力したURL"
    }
}
