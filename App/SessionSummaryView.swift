import SwiftUI
import RecorderCore

struct SessionSummaryView: View {
    let env: AppEnvironment
    @Environment(\.openSettings) private var openSettings
    let ref: SessionRef
    let transcriptAvailable: Bool
    @State private var summary: String?
    @State private var error: String?
    @State private var earlier: EarlierMeeting?
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if summary == nil, !isRunning {
                Text("会話の要点をまとめる").kikimimiText(.heading)
            }
            if isRunning {
                HStack {
                    ProgressView("要約を作成しています").tint(KikimimiColor.ink)
                    Button("キャンセル") { env.summaryJobs.cancel(ref: ref) }.buttonStyle(KikimimiButtonStyle.secondary)
                }
            } else if summary == nil {
                Button("要約を作成", action: requestSummary).buttonStyle(KikimimiButtonStyle.primary).disabled(unavailableReason != nil)
                Text("作成するときに、\(sendContents)をOpenAIへ送信します。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                if let note = SendContents.readerNote(.summary, env.settings.settings) {
                    Text(note).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
            }
            if let reason = unavailableReason {
                HStack(spacing: 12) {
                    Text(reason).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                    if transcriptAvailable {
                        Button("設定を開く") { openSettings(.summary) }
                            .buttonStyle(KikimimiButtonStyle.text).fixedSize()
                    }
                }
            }
            if let error { Text(error).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
            // The automatic run's notice below the tabs already leads with this reason
            if case .failed(let message) = job, !noticeShows(message) {
                Text(message).foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
            }
            if let summary {
                if let earlier { EarlierMeetingNote(meeting: earlier, env: env) }
                MarkdownLinesView(markdown: summary).frame(maxWidth: 888, alignment: .leading)
                MainDivider()
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("OpenAIのモデルが書いた要約です。文字起こしで確かめてください。")
                        // A rebuild reads the pages again, in the way chosen now
                        if let note = SendContents.readerNote(.summary, env.settings.settings) { Text(note) }
                    }
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                    Spacer()
                    Button("作り直す", action: requestSummary).buttonStyle(KikimimiButtonStyle.secondary)
                        .disabled(isRunning || unavailableReason != nil)
                }
            }
        }
        .sheet(isPresented: $confirming) {
            SendConsentSheet(env: env, purpose: .summary, canConfirm: unavailableReason == nil,
                             close: { confirming = false }, confirmed: start)
        }
        .task(id: ref) {
            env.summaryCredentials.refresh()
            await env.chatGPT.refresh()
            loadSummary()
            await loadEarlier()
        }
        .onChange(of: job) { _, job in
            switch job {
            // A run cancelled while its map was still coming back has already saved the summary
            case nil, .finished: loadSummary(); Task { await loadEarlier() }
            case .running: error = nil
            case .failed: break
            }
        }
    }

    private var sendContents: String { SendContents.phrase(.summary, env.settings.settings) }
    private var job: SummaryJob? { env.summaryJobs.jobs[ref] }
    private var isRunning: Bool { job == .running }
    /// A later manual run that fails for another reason still shows its own text here
    private func noticeShows(_ message: String) -> Bool {
        if case .summaryFailed(let reason)? = env.autoFollowUp.states[ref] { reason == message } else { false }
    }
    private var unavailableReason: String? {
        if !transcriptAvailable { return "要約には文字起こしが必要です" }
        if !env.summaryProviderReady { return "要約には設定でChatGPTにサインインするか、APIキーを保存してください" }
        if env.settings.settings.summaryModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "設定で要約モデルを選んでください" }
        return nil
    }
    private func requestSummary() {
        if env.settings.settings.summaryConsent { start() } else { confirming = true }
    }

    private func start() {
        error = nil
        env.summaryJobs.start(ref: ref)
    }

    private func loadEarlier() async {
        earlier = try? await env.store.meta(of: ref).summaryEarlier
    }

    private func loadSummary() {
        guard FileManager.default.fileExists(atPath: ref.folder.summary.path) else { summary = nil; return }
        do { summary = try String(contentsOf: ref.folder.summary, encoding: .utf8) }
        catch { self.error = "要約を読み込めませんでした: \(error.localizedDescription)" }
    }
}
