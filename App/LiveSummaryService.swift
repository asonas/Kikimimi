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

extension AppEnvironment {
    /// The first thing keeping the live summary from running, and where to set it; nil when nothing is.
    var liveSummaryBlocker: (reason: String, pane: SettingsPane)? {
        let settings = settings.settings
        if !settings.liveSummary { return ("「その場で要約する」が切になっています", .summary) }
        if !settings.liveTranscription { return ("「その場で文字起こしする」が切になっています", .transcription) }
        if transcription.model != .ready { return ("文字起こしのモデルの準備ができていません", .transcription) }
        if !settings.summaryConsent { return ("要約の送信に同意していません", .summary) }
        if settings.summaryModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ("要約のモデルが決まっていません", .summary) }
        if !summaryProviderReady { return ("OpenAIの認証がありません", .summary) }
        if !jevCredentials.hasKey { return ("JevのAPIキーがありません", .summary) }
        return nil
    }
}

/// The recording hooks are built before the environment exists; this reaches it once it does.
@MainActor final class LiveSummaryBridge {
    weak var environment: AppEnvironment?

    /// Everything the live summary sends with must be in place, and the user must have agreed to send for summaries.
    func enabled() -> Bool {
        guard let env = environment, env.settings.settings.liveSummary else { return false }
        if env.settings.settings.summaryProvider == .apiKey { env.summaryCredentials.refresh() }
        env.jevCredentials.refresh()
        return env.liveSummaryBlocker == nil
    }

    func make() -> any LiveSummarizer {
        let env = environment
        return LiveSummaryService(
            model: env?.settings.settings.summaryModel.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            summarySource: env?.summaryTokenSource ?? SummaryAPIKey(), jevSource: env?.jevCredentials.source ?? SummaryAPIKey.jev)
    }
}
