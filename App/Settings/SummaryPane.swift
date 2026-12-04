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
                        Text("サインイン済み")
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
                SettingsRow("その場で要約する", description: "録音中、操作なしで送信します。その場の文字起こしで確定した文が3つたまるとOpenAIで最初の要点を作り、その後は前の要点と新しい文を20秒ごとにJev（TypeSafe）へ送ります。要点が変わったと判定された時と、判定を待つ文が約8,000字を超えた時に、前の要点と新しい文をOpenAIへ送って作り直します。通話中に会話の文字が2つのサービスへ送られます。Jevの利用料金もかかります。") {
                    Toggle("その場で要約する", isOn: Binding(
                        get: { env.settings.settings.liveSummary },
                        set: { env.settings.settings.liveSummary = $0 }))
                        .labelsHidden().toggleStyle(.switch)
                        .disabled(env.recorder.phase.isCapturing || !env.jevCredentials.hasKey
                                  || !env.settings.settings.summaryConsent)
                }
            }
            if !env.settings.settings.summaryConsent {
                Text("録音を止めた後の要約を一度作成し、送信に同意すると入れられます。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            if !env.settings.settings.liveTranscription {
                Text("「その場で文字起こしする」（文字起こしの設定）を入れた録音で動きます。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            Text("JevのAPIキー").kikimimiText(.label).padding(.top, 8)
            SecureField("保存済みのキーは表示しません。", text: $jevKey).kikimimiField()
                .accessibilityLabel("JevのAPIキー")
            Text(env.jevCredentials.hasKey ? "JevのAPIキーを保存済み" : "JevのAPIキーは未保存。キーが無い間は、その場の要約を入れられません")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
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
            Text(env.summaryCredentials.hasKey ? "APIキーを保存済み" : "APIキーは未保存")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            HStack(spacing: 12) {
                Button("キーを保存") {
                    env.summaryCredentials.save(key.trimmingCharacters(in: .whitespacesAndNewlines)); key = ""
                }
                .buttonStyle(KikimimiButtonStyle.primary)
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("保存したキーを削除") { env.summaryCredentials.delete(); key = "" }
                    .disabled(!env.summaryCredentials.hasKey)
            }.padding(.top, 16)
            if let error = env.summaryCredentials.error { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger) }
        }
    }
}
