import AppKit
import Observation
import RecorderCore
import SwiftUI

// Stand-ins for the two button colours from AgendaComponents, which otherwise needs AppEnvironment.
extension KikimimiColor {
    static let agendaInk = composerColour(0x20232B, 0xF5F5F4)
    static let recordingMark = composerColour(0xEE562B, 0xFF8254)
}

private func composerColour(_ light: Int, _ dark: Int) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    })
}

@MainActor final class ComposerApplication: NSApplication {
    var composerWindow: NSWindow?
    override var keyWindow: NSWindow? { composerWindow ?? super.keyWindow }
}

// Renders LiveChatColumn to PNGs, light and dark: one state at a time at the width the column has in the widened window,
// and the widened window itself. See scripts/render-live-chat.sh.
// usage: render-live-chat <output-dir>

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: render-live-chat <output-dir>\n".utf8))
    exit(2)
}
let outputDirectory = URL(fileURLWithPath: arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

let schemes: [(name: String, scheme: ColorScheme)] = [("light", .light), ("dark", .dark)]
let columnSize = CGSize(width: 421, height: 680)
let windowSize = CGSize(width: 841, height: 680)

var failures = 0
@MainActor func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok   " : "FAIL ") + what)
    if !ok { failures += 1 }
}

// MARK: - Fixtures: a fictional meeting, 12:38 into the recording

let now = Date()
let recordingStart = now.addingTimeInterval(-(12 * 60 + 38))

/// An input typed `ago` seconds ago.
func typed(_ text: String, ago: Double) -> LiveChatInput { LiveChatInput(text: text, at: now.addingTimeInterval(-ago)) }

func tool(_ id: String, _ kind: AgentToolCall.Kind, _ target: String, _ state: AgentToolCall.State = .done) -> AgentBlock {
    .tool(AgentToolCall(id: id, kind: kind, target: target, state: state))
}

func thought(seconds: Double, ago: Double, text: String = "") -> AgentBlock {
    .thinking(AgentThinking(startedAt: now.addingTimeInterval(-ago), endedAt: now.addingTimeInterval(-ago + seconds), text: text))
}

/// A turn the agent answered: the input went at `ago` seconds ago, and the answer came `took` seconds later.
func answered(_ text: String, ago: Double, took: Double = 4, blocks: [AgentBlock], model: String = "claude-sonnet-4-5-20250929",
              basis: Double? = nil, sources: [AgentSource] = []) -> LiveChatTurn {
    LiveChatTurn(input: typed(text, ago: ago), phase: .finished, reply: AgentReply(blocks: blocks, model: model, sources: sources),
                 sentAt: now.addingTimeInterval(-ago), finishedAt: now.addingTimeInterval(-ago + took), basis: basis)
}

func pending(_ text: String, ago: Double, sentAgo: Double? = nil, phase: LiveChatTurn.Phase = .answering,
          blocks: [AgentBlock] = []) -> LiveChatTurn {
    LiveChatTurn(input: typed(text, ago: ago), phase: phase, reply: AgentReply(blocks: blocks),
                 sentAt: sentAgo.map { now.addingTimeInterval(-$0) })
}

let kinariQuestion = "さっき出てきた「kinari」は何の名前ですか。"
let kinariAnswer = "相手の会社のデザインシステムの名前です。\n\n去年の秋に導入したと話しています。"
let tokensURL = "https://docs.example.com/design-system/tokens"
let wikiURL = "https://intra.example.net/wiki/kinari/overview"

struct Scenario {
    let name: String
    var state: LiveChatColumnState = .ready
    var turns: [LiveChatTurn] = []
    var draft = ""
    var unsaved = false
    var reducedMotion = false
}

let scenarios: [Scenario] = [
    Scenario(name: "empty"),
    Scenario(name: "loading", turns: [pending(kinariQuestion, ago: 6.4, sentAgo: 6.3)]),
    Scenario(name: "thinking", turns: [
        answered(kinariQuestion, ago: 120, took: 6, blocks: [thought(seconds: 4, ago: 118), .text(kinariAnswer)],
                 model: "claude-opus-4-7", basis: 550),
        answered("まだ答えていない質問はありますか。", ago: 60, took: 5,
                 blocks: [thought(seconds: 2, ago: 58, text: "直近の相手の質問は「その時、チームの中ではどんな役割でしたか」。自分は答え始めたところ。"),
                          .text("「その時、チームの中ではどんな役割でしたか」への答えが途中です。文言の案を出した所までを話しています。")],
                 model: "claude-sonnet-4-5-20250929", basis: 744),
    ]),
    Scenario(name: "thinking-live", turns: [
        pending(kinariQuestion, ago: 3.4, sentAgo: 3.3, blocks: [.thinking(AgentThinking(startedAt: now.addingTimeInterval(-2.5)))]),
    ]),
    Scenario(name: "loading-reduced", turns: [pending(kinariQuestion, ago: 6.4, sentAgo: 6.3)], reducedMotion: true),
    Scenario(name: "thinking-live-reduced", turns: [
        pending(kinariQuestion, ago: 3.4, sentAgo: 3.3, blocks: [.thinking(AgentThinking(startedAt: now.addingTimeInterval(-2.5)))]),
    ], reducedMotion: true),
    Scenario(name: "tools", turns: [
        pending("\(tokensURL) の色の決め方を教えて。\n\(wikiURL) も", ago: 8, sentAgo: 7.5, phase: .reading, blocks: [
            tool("t1", .readPage, tokensURL, .running),
            tool("t2", .keepURL, tokensURL),
            tool("t3", .readPage, wikiURL, .pageUnavailable(.timedOut)),
        ]),
    ]),
    Scenario(name: "login", turns: [
        answered("この記事だと、見積もりの期限はいつ？\n\(wikiURL)", ago: 30, blocks: [
            tool("url", .keepURL, wikiURL), tool("read", .readPage, wikiURL, .pageUnavailable(.loginRequired)),
            .text("会話では **来週の火曜** が期限です。\n\n記事にも同じ日付が書かれているかは未確認です。"),
        ], basis: 721),
    ]),
    Scenario(name: "permission", turns: [
        pending("esa の記事にある見積もりの条件を教えて。\n\(wikiURL)", ago: 15, sentAgo: 14, blocks: [
            tool("url", .keepURL, wikiURL), tool("read", .readPage, wikiURL, .pageUnavailable(.loginRequired)),
            tool("ask", .terminalPermission(.herdr), "mcp__esa__read_post", .running),
        ]),
    ]),
    Scenario(name: "sources", turns: [
        answered("来週の打ち合わせまでに何を用意する？", ago: 32, blocks: [
            tool("h1", .terminalRead, "見積もりの前提"), tool("h2", .terminalRead, "打ち合わせメモ"),
            .text("**見積もりと配色案** を用意します。\n\n- 見積もりは火曜までに先方へ送ります。\n- 配色案は背景色を2色に絞って、当日見せます。"),
        ], model: "Herdr（opus）", basis: 722, sources: [
            AgentSource(title: "見積もりの前提", url: URL(string: wikiURL)), AgentSource(title: "打ち合わせメモ", url: nil)
        ]),
    ]),
    Scenario(name: "many-sources", turns: [
        answered("配色のルールを教えて。", ago: 35, blocks: [
            .text("色には用途ごとに名前を付けます。\n\n背景には surface と paper、文字には ink を使います。"),
        ], sources: [AgentSource(title: "配色の決め方", url: URL(string: tokensURL)),
                     AgentSource(title: "デザインシステム", url: URL(string: wikiURL)),
                     AgentSource(title: "前回の打ち合わせメモ", url: nil)]),
    ]),
    Scenario(name: "tools-folded", turns: [
        answered("この3つのページをメモして、違いを教えて。", ago: 40, took: 9, blocks: [
            tool("a1", .readPage, tokensURL), tool("a2", .readPage, "https://docs.example.com/design-system/spacing"),
            tool("a3", .keepURL, tokensURL), tool("a4", .keepURL, "https://docs.example.com/design-system/spacing"),
            tool("a5", .other("WebSearch"), "kinari design system color tokens"),
            .text("色は意味ごとに名前が付いていて、余白は4の倍数で決まっています。"),
        ], basis: 702, sources: [
            AgentSource(title: "色", url: URL(string: tokensURL)),
            AgentSource(title: "余白", url: URL(string: "https://docs.example.com/design-system/spacing"))
        ]),
    ]),
    Scenario(name: "streaming", turns: [
        pending("\(tokensURL) の色の決め方を教えて。", ago: 9, sentAgo: 8.5, blocks: [
            tool("s1", .readPage, tokensURL), tool("s2", .keepURL, tokensURL),
            .text("色は「意味」ごとに名前が付いています。たとえば背景は surface と paper、文字は ink と secondary で、明るい画面と暗い画面で値だけが入れ替わります。ボタンの"),
        ]),
    ]),
    Scenario(name: "kept-memo", turns: [
        answered("ポートフォリオの3枚目を見せる", ago: 90, took: 3,
                 // As Sonnet sends it: an empty thinking block closed at once, the answer, then the memo the app keeps
                 blocks: [thought(seconds: 0.2, ago: 89), .text("ポートフォリオの3枚目ですね。\n\nチームでの役割の話につながります。"),
                          tool("k1", .keepMemo, "ポートフォリオの3枚目を見せる")],
                 basis: 750),
    ]),
    Scenario(name: "markdown", turns: [
        answered("ここまでの決まったことをまとめて。", ago: 90, took: 6, blocks: [
            .text("決まったことは3つです。\n\n- **来週火曜**に、デザインの案をもう一度見せる\n- 見積もりは、相手の側で先に出す\n- `kinari` の色は、まず2色で試す\n\n未定なのは、公開の日だけです。"),
        ], basis: 750),
    ]),
    Scenario(name: "failure", turns: [
        LiveChatTurn(input: typed("来週の見積もりは誰が出す？", ago: 50),
                     phase: .failed("Claude Codeの応答が時間内に終わりませんでした"),
                     reply: AgentReply(blocks: [tool("f1", .keepMemo, "来週の見積もりは誰が出す？")]),
                     sentAt: now.addingTimeInterval(-50), finishedAt: now.addingTimeInterval(-20)),
    ]),
    Scenario(name: "stopped", turns: [
        LiveChatTurn(input: typed("今までの話を5行でまとめて", ago: 30), phase: .stopped,
                     reply: AgentReply(blocks: [thought(seconds: 3, ago: 28), .text("相手の会社は去年の秋にデザインシステムを入れていて、制作でいちばん時間をかけたのは"),
                                                tool("s1", .keepMemo, "今までの話を5行でまとめて")]),
                     sentAt: now.addingTimeInterval(-30), finishedAt: now.addingTimeInterval(-22)),
    ]),
    Scenario(name: "queued", turns: [
        pending("今までの話を5行でまとめて", ago: 12, sentAgo: 11.4, blocks: [.thinking(AgentThinking(startedAt: now.addingTimeInterval(-9)))]),
        pending("あとで見せる資料: https://docs.example.com/design-system/tokens", ago: 4, phase: .queued),
    ]),
    Scenario(name: "consent", state: .needsConsent(sends: "文字起こし、要点、メモ")),
    Scenario(name: "unavailable", state: .unavailable(reason: "claudeコマンドが見つかりません", action: "設定を開く")),
    Scenario(name: "unavailable-plain", state: .unavailable(reason: "Claude Codeにログインしていません", action: nil)),
    Scenario(name: "draft", turns: [
        answered(kinariQuestion, ago: 120, took: 5, blocks: [.text(kinariAnswer)], basis: 550),
    ], draft: "来週の打ち合わせまでに確認すること\n見積もりの前提と、公開の日の候補を聞く\nあとで資料を見せてもらう"),
    Scenario(name: "unsaved", turns: [
        answered("ポートフォリオの3枚目を見せる", ago: 90, took: 3,
                 blocks: [tool("u1", .keepMemo, "ポートフォリオの3枚目を見せる", .failed("書き込めませんでした")), .text("メモに残せませんでした。")],
                 basis: 750),
    ], unsaved: true),
    Scenario(name: "long", turns: longConversation()),
]

func longConversation() -> [LiveChatTurn] {
    let questions = ["さっきの「kinari」って何ですか", "相手の人の役割は何でしたか", "メモ: 見積もりは来週火曜まで",
                     "最後に決まったことは", "公開の日は決まりましたか", "https://docs.example.com/design-system/tokens を読んで",
                     "相手が言った数字を全部出して", "もう一度、まとめて"]
    var turns: [LiveChatTurn] = questions.enumerated().map { index, question in
        let ago = 600 - Double(index) * 70
        return answered(question, ago: ago, took: 5, blocks: index == 2
                        ? [tool("l\(index)", .keepMemo, "見積もりは来週火曜まで"), .text("メモに残しました。")]
                        : [.text("「\(question.prefix(8))」についての答えです。\(kinariAnswer)")],
                        basis: 100 + Double(index) * 80)
    }
    turns.append(pending("今の発言を、要点の1行にして", ago: 5, sentAgo: 4.6, blocks: [.text("相手は、デザインシステムの導入を去年の秋に決め、")]))
    return turns
}

// MARK: - Drawing

@MainActor func hosted<Content: View>(_ content: Content, size: CGSize, scheme: ColorScheme) -> (NSHostingView<Content>, NSWindow) {
    let hosting = NSHostingView(rootView: content)
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    window.contentView = hosting
    return (hosting, window)
}

/// Written at 2x whatever screen the window is on.
@MainActor func snapshot<Content: View>(_ hosting: NSHostingView<Content>, after seconds: Double, to name: String) throws {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    hosting.layoutSubtreeIfNeeded()
    let size = hosting.bounds.size
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
    rep.size = size
    hosting.cacheDisplay(in: hosting.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: outputDirectory.appendingPathComponent(name + ".png"))
}

/// The scroll view SwiftUI draws a ScrollView with, to read where it is scrolled to.
@MainActor func scrollView(in view: NSView) -> NSScrollView? {
    if let scroll = view as? NSScrollView { return scroll }
    for child in view.subviews { if let found = scrollView(in: child) { return found } }
    return nil
}

struct ColumnHarness: View {
    let scenario: Scenario
    @State private var draft: String

    init(_ scenario: Scenario) {
        self.scenario = scenario
        _draft = State(initialValue: scenario.draft)
    }

    var body: some View {
        LiveChatColumn(state: scenario.state, subtitle: "Claude Code", turns: scenario.turns,
                       seconds: { $0.at.timeIntervalSince(recordingStart) }, draft: $draft,
                       send: {}, stop: {}, close: {}, consent: {}, openSettings: {}, openTerminal: { _ in false }) {
            if scenario.unsaved { StandInUnsavedNotes() }
        }
        .environment(\.agentReducedMotion, scenario.reducedMotion ? true : nil)
    }
}

/// Not UnsavedNotes: the same words in the same sizes, to see how a row put in the slot sits above the composer.
struct StandInUnsavedNotes: View {
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("未保存のメモ 1件。終了すると失われます。").foregroundStyle(KikimimiColor.warning)
                Text("ポートフォリオの3枚目を見せる").lineLimit(2)
            }.kikimimiText(.small)
            Spacer(minLength: 0)
            Button("再保存") {}.buttonStyle(KikimimiButtonStyle.secondary)
        }
    }
}

// MARK: - The widened window

/// NOT MiniRecorderView. The left half of the widened window drawn from plain shapes and text after Figma frame 21c, so
/// the chat column can be looked at beside something of the size and density of the column it will sit next to. As in
/// the app while the chat answers, the memo field is gone: the chat's composer is the one input.
struct StandInRecordingColumn: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                StatusIndicator(text: "録音中", tone: .recording)
                Text("00:12:38").kikimimiText(.heading).monospacedDigit()
                Spacer(minLength: 0)
                Button {} label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }.buttonStyle(KikimimiButtonStyle.text)
                Button("チャット") {}.buttonStyle(KikimimiButtonStyle.text)
                Button("停止") {}.buttonStyle(KikimimiButtonStyle.danger)
            }
            HStack(spacing: 8) {
                pill("相手", KikimimiColor.speakerRemote)
                pill("自分", KikimimiColor.speakerMe)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.down").font(.caption)
                    Text("ここまでの要点").kikimimiText(.label)
                    Spacer(minLength: 0)
                    Text("14:07").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
                Text("前回（12月3日 週次定例）の要約を参考にしました").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                Text("話していること").kikimimiText(.label)
                ForEach(["制作でいちばん時間をかけた所を聞いている", "文言を直した経緯とチームでの役割を話している"], id: \.self) { point in
                    HStack(alignment: .firstTextBaseline, spacing: 8) { Text("・"); Text(point) }.kikimimiText(.body)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 12) {
                row("相手", "00:12:10", "その時、チームの中ではどんな役割でしたか。", KikimimiColor.speakerRemote)
                row("自分", "00:12:24", "文言の案を出して、開発の人と一緒に確かめていました。", KikimimiColor.speakerMe)
                row("メモ", "00:12:31", "ポートフォリオの3枚目を見せる", KikimimiColor.secondary)
                row("相手", "00:12:36", "その案は、どうやって", KikimimiColor.speakerRemote)
            }
            .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
    }

    private func pill(_ name: String, _ colour: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(colour).frame(width: 8, height: 8)
            Text(name).kikimimiText(.small)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).frame(height: 28)
        .background { Capsule().fill(LinearGradient(colors: [colour.opacity(0.3), colour.opacity(0.06)], startPoint: .leading, endPoint: .trailing)) }
        .overlay { Capsule().strokeBorder(KikimimiColor.line) }
    }

    private func row(_ who: String, _ time: String, _ text: String, _ colour: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(who).fontWeight(.semibold).foregroundStyle(colour)
                Text(time).monospacedDigit().foregroundStyle(KikimimiColor.secondary)
            }.kikimimiText(.small)
            Text(text).kikimimiText(.body)
        }
    }
}

struct WindowHarness: View {
    let scenario: Scenario
    var body: some View {
        HStack(spacing: 0) {
            StandInRecordingColumn().frame(width: 420)
            ColumnHarness(scenario).frame(width: 421)
        }
        .frame(width: windowSize.width, height: windowSize.height)
    }
}

// MARK: - Run

let application = ComposerApplication.shared as! ComposerApplication
for state in [AgentToolCall.State.done, .failed(nil)] {
    let reply = AgentReply(blocks: [tool("asked", .terminalPermission(.herdr), "mcp__esa__read_post", state)])
    check(AgentReplySegment.segments(of: reply).isEmpty, "a closed request leaves no permission button")
}
let settle = 0.6
for (schemeName, scheme) in schemes {
    for scenario in scenarios {
        let (hosting, window) = hosted(ColumnHarness(scenario).frame(width: columnSize.width, height: columnSize.height),
                                       size: columnSize, scheme: scheme)
        try snapshot(hosting, after: settle, to: "column-\(scenario.name)-\(schemeName)")
        if scenario.name == "long", let scroll = scrollView(in: hosting), let document = scroll.documentView {
            let bottom = scroll.contentView.bounds.maxY
            check(document.frame.height > scroll.contentView.bounds.height + 100, "the long conversation is taller than the list (\(Int(document.frame.height)) vs \(Int(scroll.contentView.bounds.height)))")
            check(bottom >= document.frame.height - 2, "the long conversation opens at the newest turn: bottom \(Int(bottom)) of \(Int(document.frame.height))")
        } else if scenario.name == "long" {
            check(false, "found the list's scroll view")
        }
        withExtendedLifetime(window) {}
    }
    let (hosting, window) = hosted(WindowHarness(scenario: scenarios.first { $0.name == "kept-memo" }!), size: windowSize, scheme: scheme)
    try snapshot(hosting, after: settle, to: "window-kept-memo-\(schemeName)")
    withExtendedLifetime(window) {}
    let (busy, busyWindow) = hosted(WindowHarness(scenario: scenarios.first { $0.name == "long" }!), size: windowSize, scheme: scheme)
    try snapshot(busy, after: settle, to: "window-long-\(schemeName)")
    withExtendedLifetime(busyWindow) {}
}

// MARK: - The shimmer moving

do {
    let loading = scenarios.first { $0.name == "loading" }!
    let (hosting, window) = hosted(ColumnHarness(loading).frame(width: columnSize.width, height: columnSize.height), size: columnSize, scheme: .light)
    for frame in 1...3 { try snapshot(hosting, after: frame == 1 ? settle : 0.3, to: "column-loading-motion-\(frame)-light") }
    withExtendedLifetime(window) {}
}

// MARK: - Following the newest turn

/// The turns a live chat holds, which the harness changes while the column is on screen.
@MainActor @Observable final class Stage {
    var turns: [LiveChatTurn]
    init(_ turns: [LiveChatTurn]) { self.turns = turns }

    /// The last turn with `text` more in its answer, as the agent's stream adds it.
    func stream(_ text: String) {
        guard let last = turns.last else { return }
        var reply = last.reply
        reply.apply(.text(text), at: Date())
        turns[turns.count - 1] = LiveChatTurn(input: last.input, phase: last.phase, reply: reply, sentAt: last.sentAt,
                                              finishedAt: last.finishedAt, basis: last.basis)
    }
}

struct StagedColumn: View {
    let stage: Stage
    @State private var draft = ""

    var body: some View {
        LiveChatColumn(state: .ready, subtitle: "Claude Code", turns: stage.turns,
                       seconds: { $0.at.timeIntervalSince(recordingStart) }, draft: $draft,
                       send: {}, stop: {}, close: {}, consent: {}, openSettings: {}, openTerminal: { _ in false }) { EmptyView() }
            .frame(width: columnSize.width, height: columnSize.height)
    }
}

/// A scroll by the trackpad, from began to ended, handed to the scroll view as AppKit would hand it.
@MainActor func userScroll(_ scroll: NSScrollView, dy: Int32) {
    for phase in [1, 2, 2, 4] as [Int64] {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: phase == 4 ? 0 : dy, wheel2: 0, wheel3: 0) else { continue }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        if let ns = NSEvent(cgEvent: event) { scroll.scrollWheel(with: ns) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
    }
}

/// A display that is asleep or a session that is locked takes no scroll events: the checks below would fail with nothing
/// wrong in the column.
let canScroll: Bool = {
    let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    return CGDisplayIsAsleep(CGMainDisplayID()) == 0 && !locked
}()

if canScroll {
    let stage = Stage(longConversation())
    let (hosting, window) = hosted(StagedColumn(stage: stage), size: columnSize, scheme: .light)
    RunLoop.current.run(until: Date().addingTimeInterval(settle))
    if let scroll = scrollView(in: hosting), let document = scroll.documentView {
        func wait(_ seconds: Double = 0.8) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)); hosting.layoutSubtreeIfNeeded() }
        func atNewest() -> Bool { scroll.contentView.bounds.maxY >= document.frame.height - 2 }
        func offset() -> CGFloat { scroll.contentView.bounds.origin.y }
        let paragraph = String(repeating: "相手は、デザインシステムの導入を去年の秋に決めたと話しています。", count: 3)

        check(atNewest(), "the list opens at the newest turn")
        stage.stream(paragraph)
        wait()
        check(atNewest(), "an answer growing at the end is followed")

        let before = offset()
        userScroll(scroll, dy: 300)
        wait(0.6)
        check(offset() < before - 50, "a scroll by the user moved the list: from \(Int(before)) to \(Int(offset()))")
        let placed = offset()
        stage.stream(paragraph)
        wait()
        check(abs(offset() - placed) < 2, "a list the user scrolled away from is not followed: stayed at \(Int(placed)), now \(Int(offset()))")
        try snapshot(hosting, after: 0.1, to: "follow-scrolled-away-light")

        stage.turns.append(pending("もう一つ聞きたい", ago: 1, sentAgo: 0.8))
        wait()
        check(atNewest(), "a new input scrolls to the newest turn however the list was left")
        stage.stream(paragraph)
        wait()
        check(atNewest(), "and its answer is followed as it grows")

        userScroll(scroll, dy: 300)
        wait(0.6)
        check(!atNewest(), "scrolled away again")
        // Down in steps, as a hand does, until the end
        for _ in 0..<12 where !atNewest() {
            userScroll(scroll, dy: -300)
            wait(0.2)
        }
        wait(0.4)
        check(atNewest(), "scrolled back to the end by the user")
        stage.stream(paragraph)
        wait()
        check(atNewest(), "growth is followed again after the user returns to the end")
        // An answer arrives in many small pieces, each scrolling the list before the last has finished
        for _ in 0..<10 {
            stage.stream("それから、公開の日の候補も出ています。")
            wait(0.07)
        }
        wait()
        stage.stream(paragraph)
        wait()
        check(atNewest(), "growth is still followed after a run of small pieces")
        // Large pieces, the next arriving while the list's own animated scroll to the last one is still running
        let big = String(repeating: paragraph, count: 4)
        for _ in 0..<4 {
            stage.stream(big)
            wait(0.05)
        }
        wait()
        stage.stream(paragraph)
        wait()
        check(atNewest(), "growth is still followed after large pieces that outran the list's own scrolling")
    } else {
        check(false, "found the list's scroll view")
    }
    withExtendedLifetime(window) {}
} else {
    print("skip following checks: the display is asleep or the screen is locked")
}

// MARK: - Composer key events

@MainActor final class ComposerWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var isKeyWindow: Bool { true }
}

@MainActor @Observable final class ComposerModel {
    var draft = ""
    var sends = 0
}

struct ComposerHarness: View {
    let model: ComposerModel
    var body: some View {
        LiveChatComposer(draft: Binding(get: { model.draft }, set: { model.draft = $0 }), turnOpen: false,
                         send: { model.sends += 1; model.draft = "" }, stop: {})
            .padding(12).frame(width: columnSize.width, height: 160)
    }
}

@MainActor func textField(in view: NSView) -> NSTextField? {
    if let field = view as? NSTextField { return field }
    for child in view.subviews { if let found = textField(in: child) { return found } }
    return nil
}

struct ComposerCase {
    let name: String
    let text: String
    let caret: Int
    var length = 0
    var marked: String? = nil
    var external: String? = nil
    var repeats = 1
    let expected: String
    let after: Int
}

let composerCases: [ComposerCase] = [
    ComposerCase(name: "empty", text: "", caret: 0, expected: "\n", after: 1),
    ComposerCase(name: "end", text: "abc", caret: 3, expected: "abc\n", after: 4),
    ComposerCase(name: "middle", text: "abc", caret: 1, expected: "a\nbc", after: 2),
    ComposerCase(name: "selected middle", text: "abcde", caret: 1, length: 3, expected: "a\ne", after: 2),
    ComposerCase(name: "selected all", text: "abc", caret: 0, length: 3, expected: "\n", after: 1),
    ComposerCase(name: "Japanese", text: "日本語", caret: 3, expected: "日本語\n", after: 4),
    ComposerCase(name: "emoji end", text: "👨‍👩‍👧", caret: 8, expected: "👨‍👩‍👧\n", after: 9),
    ComposerCase(name: "emoji middle", text: "👨‍👩‍👧b", caret: 8, expected: "👨‍👩‍👧\nb", after: 9),
    ComposerCase(name: "twice", text: "abc", caret: 3, repeats: 2, expected: "abc\n\n", after: 5),
    ComposerCase(name: "marked middle", text: "abc", caret: 1, marked: "へんかん", expected: "aへんかん\nbc", after: 6),
    ComposerCase(name: "marked end", text: "abc", caret: 3, marked: "へんかん", expected: "abcへんかん\n", after: 8),
    ComposerCase(name: "marked empty", text: "", caret: 0, marked: "へんかん", expected: "へんかん\n", after: 5),
    ComposerCase(name: "shortened", text: "abcdef", caret: 5, external: "a", expected: "a\n", after: 2),
    ComposerCase(name: "cleared", text: "abcdef", caret: 5, external: "", expected: "\n", after: 1),
]

@MainActor func checkComposer(_ scenario: ComposerCase) {
    func wait() { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
    let model = ComposerModel()
    let hosting = NSHostingView(rootView: ComposerHarness(model: model))
    let window = ComposerWindow(contentRect: CGRect(x: -10000, y: -10000, width: columnSize.width, height: 160),
                                styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = hosting
    application.composerWindow = window
    window.orderFrontRegardless()
    defer {
        application.composerWindow = nil
        window.close()
    }
    wait()
    guard let field = textField(in: hosting) else { check(false, "\(scenario.name): found composer field"); return }
    check(window.makeFirstResponder(field), "\(scenario.name): focused composer")
    wait()
    guard let editor = window.firstResponder as? NSTextView else { check(false, "\(scenario.name): found editor"); return }
    editor.insertText(scenario.text, replacementRange: NSRange(location: NSNotFound, length: 0))
    wait()
    editor.setSelectedRange(NSRange(location: scenario.caret, length: scenario.length))
    wait()
    if let marked = scenario.marked {
        editor.setMarkedText(marked, selectedRange: NSRange(location: (marked as NSString).length, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        wait()
        check(editor.hasMarkedText(), "\(scenario.name): composing before Return")
    }
    if let external = scenario.external { model.draft = external; wait() }
    func pressReturn(_ modifiers: NSEvent.ModifierFlags) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                              isARepeat: false, keyCode: 36) else {
                check(false, "\(scenario.name): created Return event"); return
            }
            window.sendEvent(event)
        }
        wait()
    }
    for _ in 0..<scenario.repeats { pressReturn(.shift) }
    check(model.draft == scenario.expected, "\(scenario.name): draft after Shift+Return")
    check(editor.string == scenario.expected, "\(scenario.name): editor after Shift+Return")
    check(editor.selectedRange() == NSRange(location: scenario.after, length: 0), "\(scenario.name): caret after newline")
    check(!editor.hasMarkedText(), "\(scenario.name): no marked text")
    check(model.sends == 0, "\(scenario.name): Shift+Return never sends")
    if scenario.name == "end" {
        pressReturn([])
        check(model.sends == 1, "plain Return after Shift+Return sends exactly once")
    }
}

for scenario in composerCases { checkComposer(scenario) }

print("PNGs: \(outputDirectory.path)")
exit(failures == 0 ? 0 : 1)
