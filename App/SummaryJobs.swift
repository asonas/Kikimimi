import Foundation
import Observation
import OSLog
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
        guard let env = environment, env.settings.settings.summaryConsent else { return nil }
        let id = UUID()
        let model = env.settings.settings.summaryModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = env.summaryTokenSource
        let provider = env.settings.settings.summaryProvider
        let fetchReferenceURLs = env.settings.settings.fetchReferenceURLs
        let reader = env.referenceReader()
        let vocabulary = env.vocabulary.vocabulary
        jobs[ref] = .running
        let task = Task { () -> SummaryJob? in
            var outcome: SummaryJob?
            do {
                let materials = try await env.store.materials(of: ref)
                try Task.checkCancellation()
                let urls = materials.links.map(\.url)
                let pages = fetchReferenceURLs ? try await reader.fetch(urls) : urls.map { ReferencePage(url: $0) }
                // A lookup that fails only leaves the earlier summary out
                var earlier = env.settings.settings.includeEarlierSummary ? try? await env.store.earlierSummary(of: ref) : nil
                // The pages above were awaited: a switch turned off meanwhile must still hold
                if !env.settings.settings.includeEarlierSummary { earlier = nil }
                let input = SummaryInput(materials: materials, pages: pages, vocabulary: vocabulary, earlier: earlier)
                let earlierMeeting = earlier?.meeting
                try Task.checkCancellation()
                let issueMap = try await ResponsesClient().summarizeWithIssueMap(input: input, model: model, tokenSource: source) {
                    @MainActor result in
                    let (summary, oneLines) = SummaryOutput.split(result, transcript: materials.transcript)
                    try Task.checkCancellation()
                    if !materials.links.isEmpty {
                        let records = pages.enumerated().map { index, page in
                            ReferenceRecord(url: page.url, title: page.title,
                                            oneLine: page.text == nil ? nil : oneLines["R\(index + 1)"], noteID: materials.links[index].noteID)
                        }
                        try await env.store.saveReferences(ref, records)
                    }
                    try await env.store.saveSummary(ref, markdown: summary, earlier: earlierMeeting)
                }
                // A cancelled run may already be followed by another summary, which this map does not belong to
                try Task.checkCancellation()
                // The map only adds to the saved summary: neither its failure nor a failed save fails the job
                do { try await env.store.saveIssueMap(ref, issueMap.get()) } catch {
                    Logger(subsystem: "as.ason.Kikimimi", category: "summary")
                        .error("Issue map not saved: \(String(describing: error), privacy: .private)")
                }
                outcome = .finished(Date())
            } catch {
                outcome = error is CancellationError || Task.isCancelled ? nil : .failed(error.localizedDescription)
            }
            // `cancel` removed this run, maybe after the save had committed: it still counts as cancelled.
            // An old cancelled task must not touch a replacement job for the same session either.
            if operations[ref]?.id == id { jobs[ref] = outcome; operations[ref] = nil } else { outcome = nil }
            env.refreshAfterSending(provider)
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
