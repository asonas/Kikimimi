import RecorderCore
import RecorderSummary
import SwiftUI

struct SummaryPane: View {
    let env: AppEnvironment
    @AppStorage(SettingsPane.selectionKey) private var selectedPane: SettingsPane = .recording
    @State private var key = ""
    @State private var jevKey = ""
    /// Where `claude` is, looked for when the pane opens and when asked: an app has no shell to search a PATH with.
    @State private var claudeCode = ClaudeCodeLocator.find()
    /// The terminal apps found on this Mac, which can run the chat beside a recording.
    @State private var terminals = Self.findTerminals()
    private var sendContents: String { SendContents.phrase(.summary, env.settings.settings) }
    private var chatContents: String { SendContents.phrase(.chat, env.settings.settings) }
    /// The line under the settings names the main things a summary sends; the earlier summary is another recording's.
    private var summaryHeadline: String {
        env.settings.settings.includeEarlierSummary ? "文字起こしとメモ、同じ予定の前回の要約" : "文字起こしとメモ"
    }
    private var usesChatGPT: Bool { env.settings.settings.summaryProvider == .chatGPT }

    var body: some View {
        SettingsPage(description: "OpenAIへの接続、モデル、録音内容の送信と、録音中のClaude Codeとのチャットを設定します。") {
            KikimimiSegmentedChoice(options: [(SummaryProvider.chatGPT, "ChatGPTでサインイン"), (.apiKey, "APIキーを使う")],
                                    selection: Binding(get: { env.settings.settings.summaryProvider }, set: {
                env.setSummaryProvider($0); key = ""
                if $0 == .apiKey { env.chatGPT.cancel() }
            }))
            .accessibilityLabel("使う方法")
            if usesChatGPT { chatGPTSection } else { apiKeySection }
            SettingsSection("要約に使うモデル") {
                SummaryModelPicker(env: env, title: "要約のモデル", selection: Binding(
                    get: { env.settings.settings.summaryModel }, set: { env.settings.settings.summaryModel = $0 }))
            }
            SettingsSection("チャットに使うモデル") {
                SummaryModelPicker(env: env, title: "チャットのモデル", selection: Binding(
                    get: { env.settings.settings.chatModel }, set: { env.settings.settings.chatModel = $0 }), loadsList: false)
            }
            consentSection
            liveSummarySection
            liveChatSection
            SettingsSection("前回の要約") {
                SettingsRow("同じ予定の前回の要約も送る", description: earlierDescription) {
                    Toggle("同じ予定の前回の要約も送る", isOn: Binding(
                        get: { env.settings.settings.includeEarlierSummary },
                        set: { env.settings.settings.includeEarlierSummary = $0 }))
                        .labelsHidden().toggleStyle(.switch)
                }
            }
            SettingsSection("参照URL", accessory: {
                HelpPopover(label: "参照URLの説明", lines: [
                    "収録中に入力したURLのページを、要約の直前に取得します。",
                    "チャットでは、質問に貼ったURLのページを、質問を送る前に取得します。",
                    "ログインが必要なページは取得できません。",
                    "「ページの読み方」でClaude Codeを選ぶと、claudeコマンドをヘッドレスで動かして読みます。使える道具はWebFetchだけで、利用者の設定やCLAUDE.mdは読み込ませません。",
                ])
            }) {
                SettingsRow("URLの内容を取得する", description: "要約では入力したURL、チャットでは質問に貼ったURLのページも、内容を送ります。") {
                    Toggle("URLの内容を取得する", isOn: Binding(
                        get: { env.settings.settings.fetchReferenceURLs },
                        set: { env.settings.settings.fetchReferenceURLs = $0 }))
                        .labelsHidden().toggleStyle(.switch)
                }
                if env.settings.settings.fetchReferenceURLs { referenceReaderRows }
            }
            Text(env.settings.settings.autoSummarizeAndExport
                 ? "文字起こしが終わると、\(summaryHeadline)をOpenAIへ送ります。"
                 : "「要約を作成」を押すと、\(summaryHeadline)をOpenAIへ送ります。")
                .kikimimiText(.body).foregroundStyle(KikimimiColor.secondary)
            Text(costNote)
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
        }
        .task {
            claudeCode = ClaudeCodeLocator.find()
            terminals = Self.findTerminals()
            env.summaryCredentials.refresh(); env.jevCredentials.refresh(); await env.chatGPT.refresh()
        }
        .onDisappear { key = ""; jevKey = "" }
    }

    private var referenceReaderRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsDivider()
            SettingsRow("ページの読み方", description: referenceReaderDescription) {
                Picker("ページの読み方", selection: Binding(
                    get: { env.settings.settings.referenceReader }, set: { env.settings.settings.referenceReader = $0 })) {
                    ForEach(ReferenceReader.choices, id: \.self) { reader in
                        Text(Self.name(of: reader)).tag(reader).disabled(reader.claudeCodeModel != nil && claudeCode == nil)
                    }
                }
                .pickerStyle(.menu).labelsHidden().frame(minHeight: 40).fixedSize()
            }
            if let status = claudeCodeStatus {
                HStack(spacing: 12) {
                    Text(status.text).kikimimiText(.small)
                        .foregroundStyle(status.problem ? KikimimiColor.danger : KikimimiColor.secondary)
                        .textSelection(.enabled)
                    Button("もう一度探す") { claudeCode = ClaudeCodeLocator.find() }.buttonStyle(KikimimiButtonStyle.text).fixedSize()
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
    }

    private static func name(of reader: ReferenceReader) -> String {
        switch reader {
        case .direct: "そのまま取得"
        case .claudeCode(.haiku): "Claude Code（Haiku）"
        case .claudeCode(.sonnet): "Claude Code（Sonnet）"
        case .claudeCode(.opus): "Claude Code（Opus）"
        }
    }

    private var referenceReaderDescription: String {
        switch env.settings.settings.referenceReader {
        case .direct: "このMacからURLへ直接アクセスし、ページの文字の先頭約6,000字を使います。"
        case .claudeCode:
            "Claude Codeがページを読み、日本語の要約を作ります。URLとページの内容はAnthropicへ送られ、録音の内容は送られません。"
                + "ページの内容やモデルによって、1ページに数十秒かかることがあります。Haiku、Sonnet、Opusの順に、費用が増えます。"
        }
    }

    /// What to say about `claude` while it matters: when it is chosen, or when there is none to choose. Nil otherwise.
    private var claudeCodeStatus: (text: String, problem: Bool)? {
        let chosen = env.settings.settings.referenceReader.claudeCodeModel != nil
        if let claudeCode { return chosen ? ("claudeコマンド: \(claudeCode.path)", false) : nil }
        let searched = "~/.local/bin、miseのインストール先、Homebrewを探しました。"
        return chosen ? ("claudeコマンドが見つからないため、URLのページは読めません。「そのまま取得」に戻すか、Claude Codeをインストールしてください。\(searched)", true)
                      : ("Claude Codeを選ぶには、claudeコマンドが必要です。\(searched)", false)
    }

    private var consentSection: some View {
        let settings = env.settings.settings
        return SettingsSection("録音内容の送信", accessory: {
            HelpPopover(label: "送信する内容", lines: sendingLines)
        }) {
            SettingsRow(settings.summaryConsent ? "要約とチャットの送信に同意済み" : "初回の送信前に確認します",
                        description: settings.summaryConsent ? "同意を取り消すと送信中の処理を停止し、録音中と録音後の自動送信もオフになります。" : "要約とチャットで共通の設定です。") {
                if settings.summaryConsent {
                    Button("同意を取り消す") { env.revokeSendConsent() }.fixedSize()
                }
            }
            SettingsDivider()
            SettingsRow("録音後の自動送信", description: settings.autoSummarizeAndExport ? "オン。文字起こし後に要約して書き出します。" : "オフ") {
                Button("書き出し設定を開く") { selectedPane = .export }.fixedSize()
            }
        }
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

    private var costNote: String {
        let settings = env.settings.settings
        let base = usesChatGPT ? "ChatGPTの利用上限は、ほかのアプリと共有します。" : "OpenAI APIの利用料金がかかります。"
        var note = base + "\n要約は、論点マップのために同じ内容をもう一度送るため、使う量が増えます。"
            + "\nチャットは、質問のたびに録音の内容を送るため、使う量が増えます。"
        if settings.fetchReferenceURLs, settings.referenceReader != .direct {
            note += "\nURLをClaude Codeで読むと、Claude Codeの利用上限も使います。"
        }
        guard settings.liveSummary else { return note }
        return note + "\n" + (settings.liveSummaryJudge == .jev ? "録音中の要約には、Jevの利用料金もかかります。" : "録音中の要約には、Decisions APIの利用料金もかかります。")
    }

    private var sendingLines: [String] {
        let settings = env.settings.settings
        return ["送るのは\(sendContents)です。", "チャットでは、質問のたびに\(chatContents)を送ります。"]
            + [SendContents.readerNote(.summary, settings), SendContents.readerNote(.chat, settings)].compactMap { $0 }
            + (settings.liveSummary ? ["録音中は「その場で要約する」で、操作なしで送ります。"] : [])
            + (settings.fetchReferenceURLs
               ? ["入力したURLのページは、要約の直前に取得します。", "質問に貼ったURLのページは、質問を送る前に取得します。"] : [])
            + ["音声ファイルは送信しません。"]
    }

    private var liveSummarySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSection("録音中", accessory: {
                HelpPopover(label: "その場で要約する仕組み", lines: liveSummaryMechanism)
            }) {
                SettingsRow("その場で要約する", description: liveSummaryDescription) {
                    Toggle("その場で要約する", isOn: Binding(
                        get: { env.settings.settings.liveSummary },
                        set: { env.settings.settings.liveSummary = $0 }))
                        .labelsHidden().toggleStyle(.switch)
                        .disabled(liveSummaryLockedReason != nil)
                }
            }
            if let liveSummaryLockedReason {
                Text(liveSummaryLockedReason).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            if env.settings.settings.liveModel == .off {
                Text("録音中のモデル（文字起こしの設定）を選んだ録音で動きます。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            HStack(spacing: 0) {
                Text("要点が変わったかの判定").kikimimiText(.label)
                HelpPopover(label: "要点が変わったかの判定の説明", lines: [
                    "20秒ごとに、要点を作り直すかを決めるサービスです。",
                    "Decisions APIは、OpenAIのAPIキーで呼び出します。",
                    "どちらを選んでも、要約に使う方法は変わりません。",
                ])
            }
            .padding(.top, 8)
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

    /// What the terminal model's menu holds: Claude Code's own model, each alias, or a name typed below the menu.
    private enum TerminalModelChoice: Hashable {
        case own, alias(String), other

        init(_ stored: String?) {
            guard let stored else { self = .own; return }
            self = TerminalModel.aliases.contains(stored) ? .alias(stored) : .other
        }
    }

    private static func findTerminals() -> Set<TerminalApp> {
        TerminalApp.allCases.reduce(into: []) { found, app in
            let command = switch app {
            case .herdr: HerdrLocator.find()
            case .rex: RexLocator.find()
            }
            if command != nil { found.insert(app) }
        }
    }

    /// Where the chat runs in effect: an app that is not installed leaves it in this one.
    private var chatHost: LiveChatHost {
        let host = env.settings.settings.liveChatHost
        return host.terminal.map(terminals.contains) == false ? .headless : host
    }

    private var chatHostDescription: String {
        if let app = chatHost.terminal {
            return "録音ごとに\(app.name)でClaude Codeを起動します。調査を頼んだ時やアプリがページを読めなかった時に、自分の設定でMCPやウェブ検索などを使います。許可を求められたら\(app.name)のタブで確認してください。回答は書き終わってから届きます。"
        }
        if let missing = env.settings.settings.liveChatHost.terminal {
            return "\(missing.name)が見つからないので、アプリの中で動かします。"
        }
        return terminals.isEmpty
            ? "HerdrかRexを入れると、その端末でも動かせます。"
            : "端末を選ぶと、録音ごとにその端末でClaude Codeを起動し、やり取りを見たり直接話しかけたりできます。"
    }

    private func terminalModelRow(_ app: TerminalApp) -> some View {
        let stored = env.settings.settings.liveChatTerminalModel
        let choice = TerminalModelChoice(stored)
        let typedNothingUsable = choice == .other && TerminalModel.argument(stored) == nil
        return VStack(alignment: .leading, spacing: 8) {
            SettingsRow("\(app.name)で使うモデル", description: "\(app.name)のClaude Codeは自分のアカウントで動くので、使えるモデルを自由に選べます。「Claude Codeの既定」は、モデルを指定せずに起動します。変えたモデルは、次の録音か、チャットを切って入れ直した後から使います。") {
                Picker("\(app.name)で使うモデル", selection: Binding(
                    get: { choice },
                    set: { new in
                        switch new {
                        case .own: env.settings.settings.liveChatTerminalModel = nil
                        case .alias(let name): env.settings.settings.liveChatTerminalModel = name
                        // An empty name: the field below is shown, and until it holds one the model is Claude Code's own
                        case .other: if choice != .other { env.settings.settings.liveChatTerminalModel = "" }
                        }
                    })) {
                    Text("Claude Codeの既定").tag(TerminalModelChoice.own)
                    ForEach(TerminalModel.aliases, id: \.self) { Text($0.capitalized).tag(TerminalModelChoice.alias($0)) }
                    Text("名前を入力").tag(TerminalModelChoice.other)
                }
                .pickerStyle(.menu).labelsHidden().frame(minHeight: 40).fixedSize()
            }
            if choice == .other {
                TextField("claude-opus-5-5 や sonnet[1m] など", text: Binding(
                    get: { stored ?? "" }, set: { env.settings.settings.liveChatTerminalModel = $0 }))
                    .labelsHidden().kikimimiField().accessibilityLabel("モデルの名前")
                    .autocorrectionDisabled()
                if typedNothingUsable {
                    Text((stored ?? "").trimmingCharacters(in: .whitespaces).isEmpty
                         ? "名前が空の間は、Claude Codeの既定のモデルで起動します。"
                         : "モデルの名前として使えない文字があります。このままだと、Claude Codeの既定のモデルで起動します。")
                        .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
            }
        }
    }

    private var liveChatSection: some View {
        let settings = env.settings.settings
        return SettingsSection("録音中のチャット", accessory: {
            HelpPopover(label: "録音中のチャットの仕組み", lines: [
                "録音のウィンドウの「チャット」で開きます。メモ、URL、質問を1つの欄に書きます。",
                "録音ごとにClaude Code（claudeコマンド）を1つ起動し、入力のたびに、前の入力から増えた会話、要点、メモを送ります。",
                "Claude Codeには道具を渡しません。入力に貼ったURLのページは、「ページの読み方」の設定で読んでから渡します。",
                "Claude Codeが残すと答えた入力と、答えられなかった入力は、書いた通りの文でメモに残します。URLはすぐにメモに残します。",
                "Claude Codeの利用上限を使います。",
            ])
        }) {
            SettingsRow("録音のウィンドウにチャットを出す", description: "オフにすると、録音のウィンドウは「URLかメモ」の入力欄だけになります。") {
                Toggle("録音のウィンドウにチャットを出す", isOn: Binding(
                    get: { env.settings.settings.liveChat },
                    set: { on in
                        env.settings.settings.liveChat = on
                        if !on { env.liveChat.disconnect() }
                    }))
                    .labelsHidden().toggleStyle(.switch)
            }
            SettingsDivider()
            if let app = chatHost.terminal {
                terminalModelRow(app)
            } else {
                SettingsRow("Claude Codeのモデル", description: "録音中のチャットは、最初に答えた時のモデルで答え続けます。変えたモデルは、次の録音か、チャットを切って入れ直した後から使います。Haiku、Sonnet、Opusの順に、答えは確かになり、遅く、費用は増えます。") {
                    Picker("Claude Codeのモデル", selection: Binding(
                        get: { env.settings.settings.liveChatModel }, set: { env.settings.settings.liveChatModel = $0 })) {
                        ForEach(ClaudeCodeModel.allCases, id: \.self) { Text(Self.name(of: $0)).tag($0) }
                    }
                    .pickerStyle(.menu).labelsHidden().frame(minHeight: 40).fixedSize()
                }
            }
            SettingsDivider()
            SettingsRow("Claude Codeを動かす場所", description: chatHostDescription) {
                Picker("Claude Codeを動かす場所", selection: Binding(
                    get: { chatHost },
                    set: { host in
                        guard host != env.settings.settings.liveChatHost else { return }
                        env.settings.settings.liveChatHost = host
                        // The running chat is the other kind; the next input starts the chosen one
                        env.liveChat.disconnect()
                    })) {
                    Text("アプリの中").tag(LiveChatHost.headless)
                    ForEach(LiveChatHost.allCases, id: \.self) { host in
                        if let app = host.terminal {
                            Text("\(app.name)の端末").tag(host).disabled(!terminals.contains(app))
                        }
                    }
                }
                .pickerStyle(.menu).labelsHidden().frame(minHeight: 40).fixedSize()
            }
            SettingsDivider()
            SettingsRow(settings.liveChatConsent ? "録音の内容をAnthropicへ送ることに同意済み" : "初めて使う前に確認します",
                        description: settings.liveChatConsent
                            ? "同意を取り消すと、答えている入力を止めてメモに残し、Claude Codeを終了します。"
                            : "録音中のチャットの欄で、送る内容を確かめてから同意します。要約とチャットの同意とは別です。") {
                if settings.liveChatConsent {
                    Button("同意を取り消す") { env.revokeLiveChatConsent() }.fixedSize()
                }
            }
            if claudeCode == nil {
                HStack(spacing: 12) {
                    Text("claudeコマンドが見つからないため、録音中のチャットは使えません。~/.local/bin、miseのインストール先、Homebrewを探しました。")
                        .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).textSelection(.enabled)
                    Button("もう一度探す") { claudeCode = ClaudeCodeLocator.find() }.buttonStyle(KikimimiButtonStyle.text).fixedSize()
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
    }

    static func name(of model: ClaudeCodeModel) -> String {
        switch model {
        case .haiku: "Haiku"
        case .sonnet: "Sonnet"
        case .opus: "Opus"
        }
    }

    /// Why the switch cannot be turned on or off now, in the order the user would fix it. Nil while it can be.
    private var liveSummaryLockedReason: String? {
        let settings = env.settings.settings
        if env.recorder.phase.isCapturing { return "録音中は変更できません。" }
        if settings.liveSummary { return nil }
        if !settings.summaryConsent { return "要約かチャットで一度、送信に同意すると入れられます。" }
        if !env.liveSummaryJudgeReady {
            return settings.liveSummaryJudge == .jev ? "下でJevのAPIキーを保存すると入れられます。" : "OpenAIのAPIキーを保存すると入れられます。"
        }
        return nil
    }

    /// The live summary's points go to the judge as they are, so points written from the earlier summary go there too.
    private var earlierDescription: String {
        let base = "予定から始めた録音で、同じ予定の前回の要約を、日付と題名も添えて、参考資料としてOpenAIへ送ります。"
        let settings = env.settings.settings
        guard settings.liveSummary else { return base }
        let judge = settings.liveSummaryJudge == .jev ? "Jev" : "Decisions API"
        return base + "録音中の要約では、前回の要約をもとに書いた要点も、判定のため\(judge)へ送ります。"
    }

    private var liveSummaryDescription: String {
        env.settings.settings.liveSummaryJudge == .jev
            ? "録音中も会話の文字をOpenAIとJevへ送り、要点を更新します。" : "録音中も会話の文字をOpenAIへ送り、要点を更新します。"
    }

    private var liveSummaryMechanism: [String] {
        let jev = env.settings.settings.liveSummaryJudge == .jev
        return [
            "その場の文字起こしで確定した文が3つたまると、最初の要点を作ります。",
            "その後は20秒ごとに、前の要点と新しい文を\(jev ? "Jev（TypeSafe）" : "OpenAI Decisions API")へ送ります。",
            "要点が変わったと判定された時に、OpenAIで作り直します。",
            "判定を待つ文が増えた時も作り直します。上限は約8,000字で、要点が長くなるほど短くなります。",
            jev ? "Jevの利用料金もかかります。" : "Decisions APIの利用料金もかかります。",
        ]
    }

    /// The Decisions API takes the OpenAI API key, so it is the same key as 「APIキーを使う」.
    @ViewBuilder private var decisionsKeySection: some View {
        if usesChatGPT {
            Text(env.summaryCredentials.hasKey ? "Decisions APIには、保存したOpenAIのAPIキーを使います。"
                 : "Decisions APIには、OpenAIのAPIキーを保存してください。")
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
