import Observation
import RecorderCore
import RecorderSummary
import SwiftUI

@MainActor @Observable
final class SummaryModelLists {
    private(set) var lists: [SummaryProvider: [SummaryModel]] = [:]
    private(set) var errors: [SummaryProvider: String] = [:]
    private var requests: [SummaryProvider: UUID] = [:]
    private let client = SummaryModelsClient()

    func isLoading(_ provider: SummaryProvider) -> Bool { requests[provider] != nil }

    func reload(provider: SummaryProvider, source: any BearerTokenSource) async {
        let id = UUID()
        requests[provider] = id; errors[provider] = nil
        defer { if requests[provider] == id { requests[provider] = nil } }
        do {
            let models = try await client.models(provider: provider, tokenSource: source)
            guard !Task.isCancelled, requests[provider] == id else { return }
            lists[provider] = models
        } catch is CancellationError { }
        catch {
            if !Task.isCancelled, requests[provider] == id { errors[provider] = error.localizedDescription }
        }
    }
}

/// One model setting of the summary pane. The pane shows it once for each thing the model is used for.
struct SummaryModelPicker: View {
    let env: AppEnvironment
    /// Names the picker for VoiceOver, since the row label is the same in every section.
    let title: String
    @Binding var selection: String
    /// False for all but one picker of a pane: the lists are shared, and each picker would fetch them again.
    var loadsList = true

    private struct RequestKey: Equatable {
        let provider: SummaryProvider
        let ready: Bool
        let revision: Int
    }

    private var requestKey: RequestKey {
        let provider = env.settings.settings.summaryProvider
        return RequestKey(provider: provider, ready: env.summaryProviderReady,
                          revision: provider == .apiKey ? env.summaryCredentials.revision : env.chatGPT.revision)
    }

    var body: some View {
        let provider = env.settings.settings.summaryProvider
        let models = env.summaryModels.lists[provider] ?? []
        VStack(alignment: .leading, spacing: 8) {
            SettingsRow("モデル") {
            HStack(spacing: 12) {
                if env.summaryModels.errors[provider] != nil || !env.summaryProviderReady {
                    TextField(title, text: $selection).kikimimiField().frame(minWidth: 160)
                } else {
                    Picker(title, selection: $selection) {
                        if !models.contains(where: { $0.id == selection }) {
                            Text("\(selection)（一覧にありません）").tag(selection)
                        }
                        ForEach(models) { model in Text(model.displayName ?? model.id).tag(model.id) }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden().frame(minHeight: 40)
                }
                if env.summaryModels.isLoading(provider) {
                    ProgressView().controlSize(.small).accessibilityLabel("モデル一覧を取得中")
                }
                Button("一覧を更新") { Task { await reload() } }
                    .disabled(!env.summaryProviderReady || env.summaryModels.isLoading(provider))
            }
            }
            if let error = env.summaryModels.errors[provider] { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).padding(16) }
        }
        .task(id: requestKey) {
            guard loadsList, env.summaryProviderReady else { return }
            await reload()
        }
    }

    private func reload() async {
        await env.summaryModels.reload(provider: env.settings.settings.summaryProvider, source: env.summaryTokenSource)
        await env.chatGPT.refresh()
    }
}
