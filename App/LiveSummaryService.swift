import Foundation
import RecorderCore
import RecorderSummary

/// Asks Jev or OpenAI's Decisions API whether the new lines change the summary, and OpenAI (API key or ChatGPT) to write it.
struct LiveSummaryService: LiveSummarizer {
    let model: String
    let summarySource: any BearerTokenSource
    let judge: LiveSummaryJudge
    /// The Jev key or the OpenAI API key, as `judge` needs.
    let judgeSource: any BearerTokenSource

    func changed(previous: String, newLines: String) async throws -> Double {
        do {
            switch judge {
            case .jev: return try await JevClient().changed(previousSummary: previous, newLines: newLines, tokenSource: judgeSource)
            case .decisions:
                return try await DecisionsClient().changed(previousSummary: previous, newLines: newLines, tokenSource: judgeSource)
            }
        }
        catch JevError.rateLimited { throw LiveSummaryError.rateLimited }
        catch DecisionsError.rateLimited { throw LiveSummaryError.rateLimited }
    }

    func summarize(previous: String?, newLines: String, earlier: EarlierSummary?) async throws -> String {
        do {
            return try await ResponsesClient().summarize(
                transcript: LiveSummaryPrompt.input(previousSummary: previous, newLines: newLines, earlier: earlier), model: model,
                tokenSource: summarySource, instructions: LiveSummaryPrompt.instructions(earlier: earlier))
        } catch SummaryError.rateLimited { throw LiveSummaryError.rateLimited }
    }
}

extension AppEnvironment {
    /// The first thing keeping the live summary from running, and where to set it; nil when nothing is.
    var liveSummaryBlocker: (reason: String, pane: SettingsPane)? {
        let settings = settings.settings
        if !settings.liveSummary { return ("「その場で要約する」が切になっています", .summary) }
        guard case .model(let liveModel) = settings.liveModel else {
            return ("録音中の文字起こしが「使わない」になっています", .transcription)
        }
        if transcription.status(of: liveModel) != .ready { return ("録音中のモデルの準備ができていません", .transcription) }
        if !settings.summaryConsent { return ("送信に同意していません", .summary) }
        if settings.summaryModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ("要約のモデルが決まっていません", .summary) }
        if !summaryProviderReady { return ("OpenAIの認証がありません", .summary) }
        if !liveSummaryJudgeReady {
            return (settings.liveSummaryJudge == .jev ? "JevのAPIキーがありません" : "Decisions APIに使うOpenAIのAPIキーがありません", .summary)
        }
        return nil
    }

    /// The key the chosen judge sends with is saved.
    var liveSummaryJudgeReady: Bool {
        switch settings.settings.liveSummaryJudge {
        case .jev: jevCredentials.hasKey
        case .decisions: summaryCredentials.hasKey
        }
    }
}

/// The recording hooks are built before the environment exists; this reaches it once it does.
@MainActor final class LiveSummaryBridge {
    weak var environment: AppEnvironment?

    /// Everything the live summary sends with must be in place, and the user must have agreed to send for summaries.
    func enabled() -> Bool {
        guard let env = environment, env.settings.settings.liveSummary else { return false }
        if env.settings.settings.summaryProvider == .apiKey || env.settings.settings.liveSummaryJudge == .decisions {
            env.summaryCredentials.refresh()
        }
        if env.settings.settings.liveSummaryJudge == .jev { env.jevCredentials.refresh() }
        return env.liveSummaryBlocker == nil
    }

    func make() -> any LiveSummarizer {
        let env = environment
        let judge = env?.settings.settings.liveSummaryJudge ?? .jev
        return LiveSummaryService(
            model: env?.settings.settings.summaryModel.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            summarySource: env?.summaryTokenSource ?? SummaryAPIKey(), judge: judge,
            judgeSource: judge == .jev ? env?.jevCredentials.source ?? SummaryAPIKey.jev : env?.summaryCredentials.source ?? SummaryAPIKey())
    }
}
