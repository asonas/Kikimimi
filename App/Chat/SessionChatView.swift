import SwiftUI
import RecorderCore

struct SessionChatView: View {
    let env: AppEnvironment
    @Environment(\.openSettings) private var openSettings
    let ref: SessionRef
    let transcriptAvailable: Bool
    let hasExport: Bool
    /// A question sent before the saved exchanges are read would go without them.
    @State private var loaded = false
    @State private var confirmingSend = false
    @State private var retrying = false
    @State private var confirmingClear = false
    @FocusState private var inputFocused: Bool

    private var chat: SessionChat { env.chats.chat(for: ref) }

    var body: some View {
        let chat = self.chat
        @Bindable var field = chat
        VStack(alignment: .leading, spacing: 14) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        history(chat)
                        Color.clear.frame(height: 1).id("end")
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: loaded) { _, ready in
                    if ready, !chat.exchanges.isEmpty { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: chat.pending?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .top) }
                }
            }
            .frame(maxHeight: .infinity)
            MainDivider()
            input(chat, draft: $field.draft)
        }
        .sheet(isPresented: $confirmingSend) {
            SendConsentSheet(env: env, purpose: .chat, canConfirm: retrying ? canRetry(chat) : canSend(chat), close: { confirmingSend = false },
                             confirmed: { retrying ? chat.retry() : chat.send() })
        }
        .sheet(isPresented: $confirmingClear) {
            ClearChatSheet(chat: chat, hasExport: hasExport, close: { confirmingClear = false })
        }
        .onChange(of: chat.exchanges.isEmpty) { _, empty in
            if empty { env.refreshAgenda() }
        }
        .task(id: ref) {
            loaded = false
            // Credentials are read only when a screen asks, so the first screen of a launch must not find them missing.
            switch env.settings.settings.summaryProvider {
            case .apiKey: env.summaryCredentials.refresh()
            case .chatGPT: await env.chatGPT.refresh()
            }
            guard !Task.isCancelled else { return }
            await chat.load()
            loaded = true
            inputFocused = unavailableReason == nil
        }
        .onChange(of: transcriptAvailable) { _, available in
            if available && loaded && unavailableReason == nil { inputFocused = true }
        }
    }

    @ViewBuilder private func history(_ chat: SessionChat) -> some View {
        if let error = chat.loadError {
            Text("チャットを読み込めませんでした: \(error)").foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
        } else if loaded, chat.exchanges.isEmpty, chat.pending == nil {
            VStack(alignment: .leading, spacing: 4) {
                Text("この録音について質問する").kikimimiText(.heading)
                Text("文字起こし、要約、メモをもとに答えます。").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
        }
        ForEach(chat.exchanges) { exchange in
            VStack(alignment: .leading, spacing: 16) {
                row("質問", at: exchange.askedAt) { questionBody(exchange.question, pages: exchange.pages) }
                row("回答") {
                    VStack(alignment: .leading, spacing: 8) {
                        if !exchange.answer.isEmpty { MarkdownLinesView(markdown: exchange.answer) }
                        Text(exchange.model).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                        if !exchange.proposals.isEmpty { proposals(exchange.proposals, chat: chat) }
                    }
                }
            }
        }
        if let pending = chat.pending {
            VStack(alignment: .leading, spacing: 16) {
                row("質問", at: pending.askedAt) { questionBody(pending.question, pages: pending.pages ?? []) }.id(pending.id)
                switch pending.phase {
                case .fetching:
                    row("回答") { ProgressView("ページを取得しています").tint(KikimimiColor.ink) }
                case .answering(let text), .saving(let text):
                    row("回答") {
                        if text.isEmpty {
                            ProgressView("回答を作成しています").tint(KikimimiColor.ink)
                        } else {
                            MarkdownLinesView(markdown: text)
                        }
                    }
                case .failed(let message):
                    row("回答") {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(message).foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
                            Button("もう一度送る") { send(chat, retry: true) }
                                .buttonStyle(KikimimiButtonStyle.secondary)
                                .disabled(!canRetry(chat))
                        }
                    }
                }
            }
        }
    }

    private func proposals(_ proposals: [VocabularyProposal], chat: SessionChat) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                Text("用語集への追加候補").kikimimiText(.label)
                Text("回答から読み取った候補です。追加するまで用語集は変わりません。表記は直してから追加できます。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            ForEach(proposals, id: \.self) { ProposalCard(chat: chat, vocabulary: env.vocabulary, proposal: $0) }
        }
        .padding(.top, 8)
    }

    private func questionBody(_ question: String, pages: [ChatPage]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question).kikimimiText(.body)
            ForEach(pages, id: \.url) { PageChip(page: $0) }
        }
    }

    private func row<Content: View>(_ label: String, at time: Date? = nil, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).kikimimiText(.label)
                if let time {
                    Text(SessionDate.formatted(time, "M/d HH:mm")).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
            }
            .frame(width: 76, alignment: .leading)
            content().textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func input(_ chat: SessionChat, draft: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Not before the credentials are read: a signed-in user would see the reason for a moment
            if loaded, let reason = unavailableReason {
                HStack(spacing: 12) {
                    Text(reason).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if transcriptAvailable, let pane = env.chatBlocker?.pane {
                        Button("設定を開く") { openSettings(pane) }.buttonStyle(KikimimiButtonStyle.text).fixedSize()
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 12) {
                TextField("この録音について質問する", text: draft, axis: .vertical)
                    .lineLimit(1...6).kikimimiField().focused($inputFocused)
                    .disabled(unavailableReason != nil)
                    .onSubmit { send(chat) }
                    .accessibilityLabel("録音への質問")
                if chat.isBusy {
                    Button("止める") { chat.stop() }.buttonStyle(KikimimiButtonStyle.secondary).disabled(!isStoppable(chat))
                } else {
                    Button("送信") { send(chat) }.buttonStyle(KikimimiButtonStyle.primary).disabled(!canSend(chat))
                }
            }
            HStack(spacing: 12) {
                // Under the field at all times, so that whoever agreed under older wording still sees what a question sends
                VStack(alignment: .leading, spacing: 4) {
                    Text("質問のたびに、\(SendContents.phrase(.chat, env.settings.settings))をOpenAIへ送信します。")
                    if let note = SendContents.readerNote(.chat, env.settings.settings) { Text(note) }
                }
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if !chat.exchanges.isEmpty || chat.pending != nil {
                    Button("チャットを消す") { confirmingClear = true }.buttonStyle(KikimimiButtonStyle.dangerText)
                        .fixedSize().disabled(!loaded || chat.isBusy)
                }
            }
        }
    }

    private var unavailableReason: String? {
        transcriptAvailable ? env.chatBlocker?.reason : "チャットには文字起こしが必要です"
    }

    private func isStoppable(_ chat: SessionChat) -> Bool {
        switch chat.pending?.phase {
        case .fetching, .answering: true
        case .saving, .failed, nil: false
        }
    }

    private func canSend(_ chat: SessionChat) -> Bool {
        loaded && chat.loadError == nil && unavailableReason == nil && !chat.isBusy
            && !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func canRetry(_ chat: SessionChat) -> Bool {
        guard case .failed = chat.pending?.phase else { return false }
        return loaded && chat.loadError == nil && unavailableReason == nil
    }

    private func send(_ chat: SessionChat, retry: Bool = false) {
        guard retry ? canRetry(chat) : canSend(chat) else { return }
        if !env.settings.settings.summaryConsent {
            retrying = retry
            confirmingSend = true
        } else if retry {
            chat.retry()
        } else {
            chat.send()
        }
    }
}

private struct ClearChatSheet: View {
    let chat: SessionChat
    let hasExport: Bool
    let close: () -> Void
    @State private var clearing = false
    @State private var error: String?

    var body: some View {
        MainSheet {
            Text("チャットを消しますか").kikimimiText(.heading)
            Text("この録音の質問と回答をすべて消します。").kikimimiText(.body)
            if hasExport {
                Text("書き出したノートの質問と回答は残ります。削除を反映するにはノートを更新してください。")
                    .kikimimiText(.body).fixedSize(horizontal: false, vertical: true)
            }
            Text("元に戻せません。").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            if let error { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
            HStack {
                Button("キャンセル", action: close).buttonStyle(KikimimiButtonStyle.secondary).disabled(clearing)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("消す", action: clear).buttonStyle(KikimimiButtonStyle.danger).disabled(clearing || chat.isBusy)
            }
        }
        .interactiveDismissDisabled(clearing)
    }

    private func clear() {
        clearing = true; error = nil
        Task {
            do {
                try await chat.clear()
                close()
            } catch {
                self.error = "消せませんでした: \(error.localizedDescription)"
                clearing = false
            }
        }
    }
}

/// A page the question linked to, as the model was given it. One that was not read is dimmed: only its URL went.
private struct PageChip: View {
    let page: ChatPage

    private var label: String {
        if let title = page.title, !title.isEmpty { return title }
        return page.url.host() ?? page.url.absoluteString
    }
    private var wasRead: Bool { page.text != nil }

    var body: some View {
        Link(destination: page.url) {
            HStack(spacing: 6) {
                Image(systemName: "link").imageScale(.small)
                Text(label).lineLimit(1).truncationMode(.tail)
            }
            .kikimimiText(.small)
            .foregroundStyle(wasRead ? KikimimiColor.ink : KikimimiColor.secondary)
            .padding(.horizontal, 10)
            .background(KikimimiColor.paper, in: Capsule())
            .overlay { Capsule().strokeBorder(KikimimiColor.line, lineWidth: 1) }
            // Outside the capsule: a frame inside it would stretch every chip to the cap, whatever its label
            .frame(maxWidth: 360, alignment: .leading)
        }
        .buttonStyle(.plain)
        .help(wasRead ? page.url.absoluteString : "ページの本文は送っていません。URLだけを送りました。\n\(page.url.absoluteString)")
    }
}
