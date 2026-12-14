import SwiftUI
import RecorderCore

/// The one agreement to send a recording's content, for summaries and chat alike: agreeing sets `summaryConsent`, which
/// both read. It says what both send, whichever opened it.
struct SendConsentSheet: View {
    let env: AppEnvironment
    /// What the user was doing when it opened. It names the button and the line about the next time.
    let purpose: SendPurpose
    /// False when what the user asked for cannot run now, as when the provider has gone away while the sheet was open.
    let canConfirm: Bool
    let close: () -> Void
    let confirmed: () -> Void

    var body: some View {
        let settings = env.settings.settings
        MainSheet {
            Text("録音の内容を送信して要約・チャットします").kikimimiText(.heading)
            VStack(alignment: .leading, spacing: 4) {
                Text("要約では、この録音の\(SendContents.phrase(.summary, settings))をOpenAIへ送信します。")
                Text("チャットでは、質問のたびに、この録音の\(SendContents.phrase(.chat, settings))をOpenAIへ送信します。")
                if let note = SendContents.readerNote(.summary, settings) { Text(note) }
                if let note = SendContents.readerNote(.chat, settings) { Text(note) }
                Text("音声ファイルは送信しません。")
            }
            .kikimimiText(.body)
            Text(purpose == .summary ? "次回からは「要約を作成」を押すと送信します。チャットも同じです。"
                                     : "次回からは質問を送ると送信します。「要約を作成」も同じです。")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            HStack {
                Button("キャンセル", action: close).buttonStyle(KikimimiButtonStyle.secondary)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(purpose == .summary ? "送信して要約を作成" : "送信して質問する") {
                    env.settings.settings.summaryConsent = true
                    close()
                    confirmed()
                }
                .buttonStyle(KikimimiButtonStyle.primary).disabled(!canConfirm)
            }
        }
    }
}
