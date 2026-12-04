import Foundation
import RecorderCore
import RecorderSummary

/// Asks Jev whether the new lines change the summary, and OpenAI (API key or ChatGPT) to write it.
struct LiveSummaryService: LiveSummarizer {
    let model: String
    let summarySource: any BearerTokenSource
    let jevSource: any BearerTokenSource

    func changed(previous: String, newLines: String) async throws -> Double {
        do { return try await JevClient().changed(previousSummary: previous, newLines: newLines, tokenSource: jevSource) }
        catch JevError.rateLimited { throw LiveSummaryError.rateLimited }
    }

    func summarize(previous: String?, newLines: String) async throws -> String {
        do {
            return try await ResponsesClient().summarize(
                transcript: LiveSummaryPrompt.input(previousSummary: previous, newLines: newLines), model: model,
                tokenSource: summarySource, instructions: LiveSummaryPrompt.instructions)
        } catch SummaryError.rateLimited { throw LiveSummaryError.rateLimited }
    }
}

/// The recording hooks are built before the environment exists; this reaches it once it does.
@MainActor final class LiveSummaryBridge {
    weak var environment: AppEnvironment?

    /// Everything the live summary sends with must be in place, and the user must have agreed to send for summaries.
    func enabled() -> Bool {
        guard let env = environment else { return false }
        let settings = env.settings.settings
        guard settings.liveSummary, settings.liveTranscription, settings.summaryConsent,
              !settings.summaryModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if settings.summaryProvider == .apiKey { env.summaryCredentials.refresh() }
        env.jevCredentials.refresh()
        return env.summaryProviderReady && env.jevCredentials.hasKey
    }

    func make() -> any LiveSummarizer {
        let env = environment
        return LiveSummaryService(
            model: env?.settings.settings.summaryModel.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            summarySource: env?.summaryTokenSource ?? SummaryAPIKey(), jevSource: env?.jevCredentials.source ?? SummaryAPIKey.jev)
    }
}
