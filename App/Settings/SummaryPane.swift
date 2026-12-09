import RecorderCore
import SwiftUI

struct SummaryPane: View {
    let env: AppEnvironment
    @State private var key = ""
    @State private var jevKey = ""
    private var sendContents: String { SummarySendContents.phrase(fetchesPages: env.settings.settings.fetchReferenceURLs) }
    private var usesChatGPT: Bool { env.settings.settings.summaryProvider == .chatGPT }

    var body: some View {
        SettingsPage(usesChatGPT ? "要約" : "APIキーで要約する",
                     description: usesChatGPT ? "\(sendContents)をOpenAIへ送り、会話の要点をまとめます。" : "OpenAI APIで使用するキーとモデルを設定します。") {
            KikimimiSegmentedChoice(options: [(SummaryProvider.chatGPT, "ChatGPTでサインイン"), (.apiKey, "APIキーを使う")],
                                    selection: Binding(get: { env.settings.settings.summaryProvider }, set: {
                env.setSummaryProvider($0); key = ""
                if $0 == .apiKey { env.chatGPT.cancel() }
            }))
            .accessibilityLabel("使う方法")
            if usesChatGPT { chatGPTSection } else { apiKeySection }
            SettingsSection("要約に使うモデル") { SummaryModelPicker(env: env) }
            liveSummarySection
            SettingsSection("参照URL") {
                SettingsRow("要約のときにURLの内容を取得する", description: "収録中に入力したURLのページを要約の直前に取得し、参照資料として送信します。ログインが必要なページは取得できません。") {
                    Toggle("要約のときにURLの内容を取得する", isOn: Binding(
                        get: { env.settings.settings.fetchReferenceURLs },
                        set: { env.settings.settings.fetchReferenceURLs = $0 }))
                        .labelsHidden().toggleStyle(.switch)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(env.settings.settings.autoSummarizeAndExport
                     ? "録音を止めた後、新しい録音の文字起こしが終わると、\(sendContents)を自動で送信します。"
                     : "録音を止めた後は、「要約を作成」を押したときだけ、\(sendContents)を送信します。").kikimimiText(.body)
                if env.settings.settings.liveSummary {
                    Text("録音中は、「その場で要約する」により操作なしで送信します。").kikimimiText(.body)
                }
                Text("音声ファイルは送信しません。").kikimimiText(.body)
                if env.settings.settings.fetchReferenceURLs {
                    Text("入力したURLのページは、要約の直前に取得します。").kikimimiText(.body)
                }
            }.foregroundStyle(KikimimiColor.secondary)
            Text(usesChatGPT ? "ChatGPTの利用上限は、ほかのアプリと共有します。" : "OpenAI APIの利用料金がかかります。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
        }
        .task { env.summaryCredentials.refresh(); env.jevCredentials.refresh(); await env.chatGPT.refresh() }
        .onDisappear { key = ""; jevKey = "" }
    }

    private var chatGPTSection: some View {
        SettingsSection("ChatGPT") {
            SettingsRow("アカウント", description: env.chatGPT.email ?? "未サインイン") {
                HStack(spacing: 12) {
                    if env.chatGPT.waiting {
                        ProgressView("ブラウザーでのサインインを待っています")
                        Button("キャンセル") { env.chatGPT.cancel() }
                    } else if !env.chatGPT.signedIn {
                        Button("サインイン") { env.chatGPT.signIn() }.disabled(env.chatGPT.signingOut)
                    }
                    if env.chatGPT.signedIn {
                        StatusIndicator(text: "サインイン済み", tone: .ready, subject: "ChatGPT")
                        Button(env.chatGPT.signingOut ? "サインアウト中…" : "サインアウト") { Task { await env.chatGPT.signOut() } }
                            .disabled(env.chatGPT.waiting || env.chatGPT.signingOut)
                    }
                }
            }
            if let error = env.chatGPT.error {
                Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).padding(16)
            }
        }
    }

    private var liveSummarySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSection("録音中") {
                SettingsRow("その場で要約する", description: liveSummaryDescription) {
                    VStack(alignment: .trailing, spacing: 4) {
                        Toggle("その場で要約する", isOn: Binding(
                            get: { env.settings.settings.liveSummary },
                            set: { env.settings.settings.liveSummary = $0 }))
                            .labelsHidden().toggleStyle(.switch)
                            .disabled(liveSummaryLockedReason != nil)
                        if let liveSummaryLockedReason {
                            Text(liveSummaryLockedReason).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                                .multilineTextAlignment(.trailing).frame(maxWidth: 240, alignment: .trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if env.settings.settings.liveModel == .off {
                Text("録音中のモデル（文字起こしの設定）を選んだ録音で動きます。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            Text("要点が変わったかの判定").kikimimiText(.label).padding(.top, 8)
            KikimimiSegmentedChoice(options: [(LiveSummaryJudge.jev, "Jev（TypeSafe）"), (.decisions, "OpenAI Decisions API")],
                                    selection: Binding(get: { env.settings.settings.liveSummaryJudge }, set: {
                env.settings.settings.liveSummaryJudge = $0
                env.summaryCredentials.refresh(); env.jevCredentials.refresh()
            }))
            .disabled(env.recorder.phase.isCapturing)
            .accessibilityLabel("要点が変わったかの判定に使うサービス")
            if env.recorder.phase.isCapturing {
                Text("録音中は変更できません。").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            if env.settings.settings.liveSummaryJudge == .jev { jevKeySection } else { decisionsKeySection }
        }
    }

    /// Why the switch cannot be turned on or off now, in the order the user would fix it. Nil while it can be.
    private var liveSummaryLockedReason: String? {
        let settings = env.settings.settings
        if env.recorder.phase.isCapturing { return "録音中は変更できません。" }
        if settings.liveSummary { return nil }
        if !settings.summaryConsent { return "録音後の要約を一度作成し、送信に同意すると入れられます。" }
        if !env.liveSummaryJudgeReady {
            return settings.liveSummaryJudge == .jev ? "下でJevのAPIキーを保存すると入れられます。" : "OpenAIのAPIキーを保存すると入れられます。"
        }
        return nil
    }

    private var liveSummaryDescription: String {
        let judge = env.settings.settings.liveSummaryJudge == .jev ? "Jev（TypeSafe）" : "OpenAI Decisions API"
        let sending = env.settings.settings.liveSummaryJudge == .jev
            ? "通話中に会話の文字が2つのサービスへ送られます。Jevの利用料金もかかります。"
            : "通話中に会話の文字がOpenAIへ送られます。Decisions APIの利用料金もかかります。"
        return "録音中、操作なしで送信します。その場の文字起こしで確定した文が3つたまるとOpenAIで最初の要点を作り、その後は前の要点と新しい文を20秒ごとに\(judge)へ送ります。要点が変わったと判定された時と、判定を待つ文が約8,000字を超えた時に、前の要点と新しい文をOpenAIへ送って作り直します。\(sending)"
    }

    /// The Decisions API takes the OpenAI API key, so it is the same key as 「APIキーを使う」.
    @ViewBuilder private var decisionsKeySection: some View {
        if usesChatGPT {
            Text(env.summaryCredentials.hasKey
                 ? "Decisions APIは、保存したOpenAIのAPIキーで呼び出します。要約はこれまで通りChatGPTで作ります。"
                 : "Decisions APIはOpenAIのAPIキーで呼び出します。キーを保存してください。要約はこれまで通りChatGPTで作ります。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            apiKeySection
        } else {
            Text(env.summaryCredentials.hasKey ? "上で保存したOpenAIのAPIキーを使います。" : "上でOpenAIのAPIキーを保存すると使えます。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        }
    }

    private var jevKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("JevのAPIキー").kikimimiText(.label).padding(.top, 8)
            SecureField("保存済みのキーは表示しません。", text: $jevKey).kikimimiField()
                .accessibilityLabel("JevのAPIキー")
            StatusIndicator(text: env.jevCredentials.hasKey ? "保存済み" : "未保存", tone: env.jevCredentials.hasKey ? .ready : .idle,
                            subject: "JevのAPIキー")
            HStack(spacing: 12) {
                Button("キーを保存") {
                    env.jevCredentials.save(jevKey.trimmingCharacters(in: .whitespacesAndNewlines)); jevKey = ""
                }
                .disabled(jevKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("保存したキーを削除") {
                    env.jevCredentials.delete(); jevKey = ""
                    env.settings.settings.liveSummary = false
                    env.liveSummary.end()
                }
                .disabled(!env.jevCredentials.hasKey)
            }
            if let error = env.jevCredentials.error { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger) }
        }
    }

    private var apiKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("APIキー").kikimimiText(.label)
            SecureField("保存済みのキーは表示しません。", text: $key).kikimimiField()
                .accessibilityLabel("OpenAI APIキー")
            Text("キーはmacOSのキーチェーンに保存します。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            StatusIndicator(text: env.summaryCredentials.hasKey ? "保存済み" : "未保存",
                            tone: env.summaryCredentials.hasKey ? .ready : .idle, subject: "OpenAIのAPIキー")
            HStack(spacing: 12) {
                Button("キーを保存") {
                    env.summaryCredentials.save(key.trimmingCharacters(in: .whitespacesAndNewlines)); key = ""
                }
                .buttonStyle(KikimimiButtonStyle.primary)
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("保存したキーを削除") {
                    env.summaryCredentials.delete(); key = ""
                    if env.settings.settings.liveSummaryJudge == .decisions {
                        env.settings.settings.liveSummary = false
                        env.liveSummary.end()
                    }
                }
                .disabled(!env.summaryCredentials.hasKey)
            }.padding(.top, 16)
            if let error = env.summaryCredentials.error { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger) }
        }
    }
}
