import RecorderCore
import SwiftUI

// The pieces a reply to a live-chat input is drawn from. They take plain values and closures, never the app's
// environment, so `scripts/render-live-chat.sh` can draw them without building the app.

/// What a reply draws, in the order it happened. The reply keeps its blocks as the agent produced them; this joins the
/// tool calls that follow one another under one header, so the view has one case for each thing it draws.
enum AgentReplySegment: Identifiable {
    case thinking(index: Int, AgentThinking)
    case tools([AgentToolCall])
    case text(index: Int, String)

    /// Stable while the reply grows: a block keeps its index, and a group of calls keeps its first call, so a group the
    /// user folded stays folded when another call joins it.
    var id: String {
        switch self {
        case .thinking(let index, _): "thinking-\(index)"
        case .tools(let calls): "tools-\(calls.first?.id ?? "")"
        case .text(let index, _): "text-\(index)"
        }
    }

    var isText: Bool { if case .text = self { true } else { false } }

    static func segments(of reply: AgentReply) -> [AgentReplySegment] {
        var segments: [AgentReplySegment] = []
        for (index, block) in reply.blocks.enumerated() {
            switch block {
            case .thinking(let thinking):
                // Keep progress visible, but don't leave a time-only line above a finished answer.
                if thinking.text.isEmpty && thinking.endedAt != nil { continue }
                segments.append(.thinking(index: index, thinking))
            case .text(let text): segments.append(.text(index: index, text))
            case .tool(let call):
                // A permission request is transient. Its disappearance is not evidence the tool ran or was allowed.
                if case .terminalPermission = call.kind, call.state != .running { continue }
                if case .tools(let calls)? = segments.last { segments[segments.count - 1] = .tools(calls + [call]) }
                else { segments.append(.tools([call])) }
            }
        }
        return segments
    }

    /// The last thing drawn is finished and no text has followed it, so nothing on screen moves although the agent is
    /// still working. Only the user's own wait for the first block, or a gap between steps, is such a time.
    static func waitsForMore(_ segments: [AgentReplySegment]) -> Bool {
        switch segments.last {
        case nil: true
        case .thinking(_, let thinking)?: thinking.endedAt != nil
        case .tools(let calls)?: !calls.contains { $0.state == .running }
        case .text?: false
        }
    }
}

// MARK: - Motion

private struct AgentReducedMotionKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

extension EnvironmentValues {
    /// Overrides the system's Reduce Motion setting for these views, which an app cannot set for itself: the render
    /// harness uses it to draw the reduced look. nil follows the system.
    var agentReducedMotion: Bool? {
        get { self[AgentReducedMotionKey.self] }
        set { self[AgentReducedMotionKey.self] = newValue }
    }
}

private struct AgentMotion: DynamicProperty {
    @Environment(\.accessibilityReduceMotion) private var system
    @Environment(\.agentReducedMotion) private var override

    var reduced: Bool { override ?? system }
}

private struct AgentShimmerModifier: ViewModifier {
    private let motion = AgentMotion()

    func body(content: Content) -> some View {
        if motion.reduced {
            content.foregroundStyle(KikimimiColor.secondary)
        } else {
            content.foregroundStyle(KikimimiColor.secondary)
                .overlay {
                    // A band of ink moves across the secondary text, so the base stays readable at every frame
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                        let cycle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
                        let centre = -0.3 + 1.6 * cycle
                        content.foregroundStyle(KikimimiColor.ink)
                            .mask {
                                LinearGradient(colors: [.clear, .black, .clear],
                                               startPoint: UnitPoint(x: centre - 0.3, y: 0.5),
                                               endPoint: UnitPoint(x: centre + 0.3, y: 0.5))
                            }
                    }
                    .accessibilityHidden(true)
                }
        }
    }
}

private struct AgentAppearsModifier: ViewModifier {
    private let motion = AgentMotion()

    func body(content: Content) -> some View {
        content.transition(motion.reduced ? .identity : .opacity.combined(with: .offset(y: 6)))
    }
}

private struct AgentAnimatesModifier<Value: Equatable>: ViewModifier {
    private let motion = AgentMotion()
    let value: Value

    func body(content: Content) -> some View {
        content.animation(motion.reduced ? nil : .easeOut(duration: 0.2), value: value)
    }
}

extension View {
    /// Text that moves a highlight across itself, for something that is happening. Static secondary text when the user
    /// asks for less motion.
    func agentShimmer() -> some View { modifier(AgentShimmerModifier()) }
    /// A view that is inserted fades and slides in, briefly.
    func agentAppears() -> some View { modifier(AgentAppearsModifier()) }
    /// Insertions and removals under this view, caused by `value` changing, are animated.
    func agentAnimates<Value: Equatable>(_ value: Value) -> some View { modifier(AgentAnimatesModifier(value: value)) }
}

// MARK: - Waiting and thinking

/// The reply has nothing to show yet: a shimmering word and how long it has been since the input went to the agent.
struct AgentWaitingLine: View {
    let since: Date

    var body: some View {
        HStack(spacing: 8) {
            Text("考えています").kikimimiText(.small).agentShimmer()
            TimelineView(.periodic(from: since, by: 0.1)) { context in
                Text(Self.elapsed(max(0, context.date.timeIntervalSince(since))))
                    .font(.system(size: 12, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(KikimimiColor.secondary)
            }
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }

    static func elapsed(_ seconds: Double) -> String {
        seconds < 60 ? String(format: "%.1f秒", seconds) : String(format: "%d分%02d秒", Int(seconds) / 60, Int(seconds) % 60)
    }
}

/// "4秒考えました", with a chevron that opens the text only when the model sent some.
struct AgentThinkingLine: View {
    let thinking: AgentThinking
    /// The turn is still being answered, so a block that has not ended is still going.
    let live: Bool
    /// When the turn ended, for a thinking block the stream never closed.
    var turnEndedAt: Date?
    @State private var open = false

    private var hasText: Bool { !thinking.text.isEmpty }
    private var running: Bool { live && thinking.endedAt == nil }

    private var label: String {
        guard !running else { return "考えています" }
        guard let end = thinking.endedAt ?? turnEndedAt else { return "考えました" }
        return "\(max(1, Int(end.timeIntervalSince(thinking.startedAt).rounded())))秒考えました"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if hasText {
                Button { withAnimation(.easeOut(duration: 0.2)) { open.toggle() } } label: { line }
                    .buttonStyle(.plain)
                    .accessibilityLabel(label).accessibilityHint(open ? "思考を閉じる" : "思考を開く")
            } else {
                line.accessibilityElement(children: .combine)
            }
            if open, hasText {
                Text(thinking.text).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                    .textSelection(.enabled)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) { Rectangle().fill(KikimimiColor.line).frame(width: 2) }
                    .agentAppears()
            }
        }
    }

    private var line: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkle").font(.system(size: 12)).foregroundStyle(KikimimiColor.secondary)
                .accessibilityHidden(true)
            if running { Text(label).kikimimiText(.small).agentShimmer() }
            else { Text(label).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary) }
            if hasText {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0)).foregroundStyle(KikimimiColor.secondary)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Tool calls

/// Completed operations can be inspected without hiding an outstanding request or a recovery step.
struct AgentToolGroup: View {
    let calls: [AgentToolCall]
    let live: Bool
    let openTerminal: @MainActor (TerminalApp) async -> Bool

    private func summary(_ done: [AgentToolCall]) -> String {
        if done.allSatisfy({ $0.kind == .keepMemo }) { return "メモを保存しました" }
        if done.allSatisfy({ $0.kind == .keepURL }) { return "URLを保存しました" }
        if done.allSatisfy({ $0.kind == .readPage || $0.kind == .terminalRead }) {
            return "資料を\(done.count)件読みました"
        }
        return "完了した操作 \(done.count)件"
    }

    var body: some View {
        let done = calls.filter { $0.state == .done }
        VStack(alignment: .leading, spacing: 8) {
            if !done.isEmpty {
                DisclosureGroup {
                    ForEach(done) { AgentToolRow(call: $0, live: live) }
                } label: {
                    Text(summary(done)).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
            }
            let asking = calls.contains {
                if case .terminalPermission = $0.kind { $0.state == .running } else { false }
            }
            ForEach(calls.filter { $0.state != .done }) { call in
                if case .terminalPermission(let app) = call.kind {
                    AgentPermissionRow(app: app, tool: AgentToolCall.displayName(call.target), openTerminal: openTerminal).id(call.target)
                } else if case .pageUnavailable(let reason) = call.state {
                    // The terminal may still recover the page. Don't ask the user to paste it while they can grant access.
                    if !asking { AgentPageNotice(reason: reason, target: call.target) }
                } else {
                    AgentToolRow(call: call, live: live)
                }
            }
        }
    }
}

private struct AgentPermissionRow: View {
    let app: TerminalApp
    let tool: String
    let openTerminal: @MainActor (TerminalApp) async -> Bool
    @State private var opening = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("\(app.name) のタブで許可を待っています", systemImage: "hand.raised")
                .kikimimiText(.label)
            Text(tool).kikimimiText(.small).fixedSize(horizontal: false, vertical: true)
            Button("\(app.name) で確認する") { opening = true }
                .buttonStyle(KikimimiButtonStyle.compactSecondary)
                .disabled(opening)
                .accessibilityHint("タブを開きます。許可するかどうかは \(app.name) で選べます。")
            if failed {
                Text("タブを開けませんでした。\(app.name) で kikimimi-chat を確認してください。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(KikimimiColor.selected, in: RoundedRectangle(cornerRadius: 8))
        .task(id: opening) {
            guard opening else { return }
            failed = !(await openTerminal(app))
            opening = false
        }
    }
}

private struct AgentPageNotice: View {
    let reason: PageReadFailure
    let target: String

    private var message: (title: String, next: String) {
        switch reason {
        case .loginRequired: ("ログインが必要です", "ブラウザで開き、必要な部分を貼り付けてください。")
        case .accessDenied: ("アクセスが拒否されました", "ページの共有範囲を確認してください。")
        case .notFound: ("ページが見つかりません", "URL が正しいか確認してください。")
        case .timedOut: ("読み込みが時間切れになりました", "少し待ってから URL をもう一度送ってください。")
        case .unsupportedFormat: ("この形式は読み取れません", "必要な部分をテキストで貼り付けてください。")
        case .tooLarge: ("ページが大きすぎます", "必要な部分だけを貼り付けてください。")
        case .unavailable: ("Claude Code を起動できません", "設定の「要約」でページの読み方を確認してください。")
        case .disabled: ("URL の内容は取得していません", "取得するには設定の「要約」で「URLの内容を取得する」をオンにしてください。")
        case .unknown: ("本文を読み取れませんでした", "ブラウザで開けるか確認してください。")
        }
    }

    var body: some View {
        let info = reason == .disabled
        VStack(alignment: .leading, spacing: 2) {
            Label(message.title, systemImage: info ? "info.circle" : "exclamationmark.triangle")
                .kikimimiText(.label).foregroundStyle(info ? KikimimiColor.ink : KikimimiColor.warning)
            if let url = URL(string: target), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) {
                let address = AgentTarget.shown(target, kind: .readPage)
                Link(destination: url) {
                    HStack(spacing: 4) {
                        Text(verbatim: address).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "arrow.up.right").font(.caption).accessibilityHidden(true)
                    }
                    .kikimimiText(.small)
                }
                .help("ブラウザで開く").accessibilityLabel("\(address) をブラウザで開く")
            }
            Text(message.next).kikimimiText(.small).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(info ? KikimimiColor.selected : KikimimiColor.warningBg, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }
}

private struct AgentToolRow: View {
    let call: AgentToolCall
    let live: Bool

    private var action: (icon: String, verb: String) {
        switch call.kind {
        case .readPage: ("doc.text", "ページを読む")
        case .terminalRead: ("doc.text", "端末で読む")
        case .terminalPermission: ("hand.raised", "許可を確認する")
        case .keepMemo: ("square.and.pencil", "メモに残す")
        case .keepURL: ("link", "URLを残す")
        case .other(let name): ("wrench.and.screwdriver", AgentToolCall.displayName(name))
        }
    }

    var body: some View {
        let shown = AgentTarget.shown(call.target, kind: call.kind)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Image(systemName: action.icon).font(.system(size: 12)).frame(width: 16)
                    .foregroundStyle(KikimimiColor.secondary).accessibilityHidden(true)
                Text(action.verb).kikimimiText(.small).layoutPriority(1)
                AgentTargetChip(text: shown).help(shown)
            }
            switch call.state {
            case .failed(let reason):
                Text(reason ?? "完了しませんでした").kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
                    .padding(.leading, 24)
            case .running:
                Text(live ? "実行中" : "保存中").kikimimiText(.small).agentShimmer().padding(.leading, 24)
            case .done, .pageUnavailable: EmptyView()
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// How a tool call's target reads in a chip: a link as its host and path, anything else as given.
enum AgentTarget {
    static func shown(_ target: String, kind: AgentToolCall.Kind) -> String {
        switch kind {
        case .readPage, .keepURL:
            guard let url = URL(string: target), let host = url.host else { return target }
            return host + (url.path == "/" ? "" : url.path)
        case .keepMemo, .other, .terminalRead, .terminalPermission:
            return target
        }
    }
}

/// A monospaced one-line label with a border: a page, a memo's first words, a tool's argument.
struct AgentTargetChip: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 12, design: .monospaced))
            .foregroundStyle(KikimimiColor.ink)
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 8).frame(height: 24)
            .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(KikimimiColor.line, lineWidth: 1) }
    }
}

// MARK: - Answer

/// Preserve Markdown within each paragraph. Only the live chat distinguishes the lead from supporting details.
struct AgentAnswerText: View {
    let id: UUID
    let text: String
    let streaming: Bool
    let reveal: StreamingReveal
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if streaming {
            StreamingText(id: id, text: text, reveal: reveal).kikimimiText(.body)
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        } else {
            let paragraphs = text.replacingOccurrences(of: "\r\n", with: "\n")
                .trimmingCharacters(in: .newlines).components(separatedBy: "\n\n")
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { index, paragraph in
                    if !paragraph.isEmpty {
                        MarkdownLinesView(markdown: paragraph)
                            .foregroundStyle(index == 0 || contrast == .increased ? KikimimiColor.ink : KikimimiColor.secondary)
                    }
                }
            }
        }
    }

    /// `StreamingReveal` keys by `UUID`: one per text block, derived from the turn's so it is the same on every draw.
    static func revealID(turn: UUID, block: Int) -> UUID {
        UUID(uuidString: String(turn.uuidString.dropLast(4)) + String(format: "%04X", block & 0xFFFF)) ?? turn
    }
}

/// One or two references remain a click away. Longer lists open in place, without growing every turn by default.
struct AgentSourceChips: View {
    let sources: [AgentSource]

    var body: some View {
        if sources.count > 2 {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 6) {
                    rows(expanded: true)
                }
            } label: {
                Text("出典 \(sources.count)件").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { rows(expanded: false) }
                VStack(alignment: .leading, spacing: 6) { rows(expanded: false) }
            }
        }
    }

    private func rows(expanded: Bool) -> some View {
        ForEach(Array(sources.enumerated()), id: \.offset) { _, source in
            if let url = source.url {
                Link(destination: url) { label(source, expanded: expanded) }
                    .help([source.title, url.absoluteString].filter { !$0.isEmpty }.joined(separator: "\n"))
                    .accessibilityLabel("出典、\(source.title)、\(url.host ?? url.absoluteString)")
            } else {
                label(source, expanded: expanded).help(source.title)
                    .accessibilityLabel("出典、\(source.title)")
            }
        }
    }

    private func label(_ source: AgentSource, expanded: Bool) -> some View {
        let host = source.url?.host
        let sameHost = sources.filter { $0.url?.host == host }.count > 1
        let address = source.url.map { AgentTarget.shown($0.absoluteString, kind: .readPage) }
        let title = source.title.isEmpty ? (address ?? "") : source.title
        let chip = sameHost && !expanded ? (address ?? title) : (host ?? title)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: source.url == nil ? "doc.text" : "link")
                .font(.system(size: 11)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: expanded ? title : chip).lineLimit(expanded ? nil : 1).truncationMode(.middle)
                if expanded, let url = source.url {
                    Text(verbatim: url.absoluteString).foregroundStyle(KikimimiColor.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
        }
        .font(KikimimiFont.small.font).foregroundStyle(KikimimiColor.ink)
        .padding(.horizontal, 8).padding(.vertical, expanded ? 8 : 4)
        .frame(maxWidth: expanded ? .infinity : nil, alignment: .leading)
        .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(KikimimiColor.line, lineWidth: 1) }
    }
}

enum AgentModelName {
    /// "claude-sonnet-4-5-20250929" as "Sonnet", as the settings name it; an id of no family this knows is shown as it is.
    static func short(_ id: String) -> String {
        // A terminal's Claude Code is named with the model the user chose or typed, which may be of no family this knows
        if TerminalApp.allCases.contains(where: { id.hasPrefix($0.name) }) { return id }
        let lowered = id.lowercased()
        return ["opus", "sonnet", "haiku"].first { lowered.contains($0) }?.capitalized ?? id
    }
}

// MARK: - Warning

/// A compact warning: what went wrong, why, and optionally one thing to do about it. Narrower in padding than `Notice`,
/// which is made for a page and not for a row among a conversation's turns.
struct AgentWarningRow: View {
    struct Action {
        let label: String
        let perform: () -> Void
    }
    let title: String
    var detail: String?
    var action: Action?

    var body: some View {
        HStack(alignment: action == nil ? .firstTextBaseline : .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(KikimimiFont.small.font)
                .foregroundStyle(KikimimiColor.warning).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
                if let detail { Text(detail).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            if let action {
                Button(action.label, action: action.perform).buttonStyle(KikimimiButtonStyle.compactSecondary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(KikimimiColor.warningBg, in: RoundedRectangle(cornerRadius: 8))
    }
}
