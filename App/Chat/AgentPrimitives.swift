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
                // Sonnet often opens a thinking block and closes it at once with nothing in it: 「1秒考えました」 above
                // most answers would say nothing
                if thinking.text.isEmpty, let end = thinking.endedAt, end.timeIntervalSince(thinking.startedAt) < 1 {
                    continue
                }
                segments.append(.thinking(index: index, thinking))
            case .text(let text): segments.append(.text(index: index, text))
            case .tool(let call):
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

/// A run of tool calls under one header that folds them. Open while something is running or went wrong, and for a
/// short run; a long run that has finished folds away, since what it did is rarely what the user came for.
struct AgentToolGroup: View {
    let calls: [AgentToolCall]
    let live: Bool
    @State private var chosen: Bool?

    private var defaultOpen: Bool {
        calls.count <= 3 || calls.contains { call in
            switch call.state { case .running, .failed: true; case .done: false }
        }
    }
    private var open: Bool { chosen ?? defaultOpen }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.easeOut(duration: 0.2)) { chosen = !open } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 16)
                        .accessibilityHidden(true)
                    Text("操作 \(calls.count)件").kikimimiText(.small)
                }
                .foregroundStyle(KikimimiColor.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("操作 \(calls.count)件").accessibilityHint(open ? "閉じる" : "開く")
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(calls) { AgentToolRow(call: $0, live: live) }
                }
                .agentAppears()
            }
        }
    }
}

/// An icon, a verb, and what it acted on.
struct AgentToolRow: View {
    let call: AgentToolCall
    let live: Bool

    private var icon: String {
        switch call.kind {
        case .readPage: "doc.text"
        case .keepMemo: "square.and.pencil"
        case .keepURL: "link"
        case .other: "wrench.and.screwdriver"
        }
    }
    private var verb: String {
        switch call.kind {
        case .readPage: "ページを読む"
        case .keepMemo: "メモに残す"
        case .keepURL: "URLを残す"
        case .other(let name): name
        }
    }
    private var failureReason: String? {
        if case .failed(let reason) = call.state { reason } else { nil }
    }
    private var failed: Bool { if case .failed = call.state { true } else { false } }
    private var shown: String { AgentTarget.shown(call.target, kind: call.kind) }
    private var stateLabel: String {
        switch call.state {
        case .running: live ? "実行中" : "完了していません"
        case .done: "完了"
        case .failed(let reason): reason.map { "失敗、\($0)" } ?? "失敗"
        }
    }

    var body: some View {
        Group {
            if let reason = failureReason {
                // The reason follows the chip when the row has room, and goes under the row when it does not, so the
                // chip is not cut to make way for it
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        lead
                        AgentTargetChip(text: shown).fixedSize()
                        reasonText(reason)
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) { lead; AgentTargetChip(text: shown); Spacer(minLength: 0) }
                        reasonText(reason).padding(.leading, 24)
                    }
                }
            } else {
                HStack(spacing: 8) { lead; AgentTargetChip(text: shown); Spacer(minLength: 0) }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(verb)、\(shown)、\(stateLabel)")
    }

    private var lead: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 12))
                .foregroundStyle(failed ? KikimimiColor.warning : KikimimiColor.secondary)
                .frame(width: 16).accessibilityHidden(true)
            verbText.fixedSize(horizontal: true, vertical: false)
        }
    }

    private func reasonText(_ reason: String) -> some View {
        Text(reason).kikimimiText(.small).foregroundStyle(KikimimiColor.warning).lineLimit(1)
    }

    @ViewBuilder private var verbText: some View {
        let text = Text(verb).kikimimiText(.small)
        if failed { text.foregroundStyle(KikimimiColor.warning) }
        else if call.state == .running, live { text.agentShimmer() }
        else { text.foregroundStyle(KikimimiColor.ink) }
    }
}

/// How a tool call's target reads in a chip: a link as its host and path, anything else as given.
enum AgentTarget {
    static func shown(_ target: String, kind: AgentToolCall.Kind) -> String {
        switch kind {
        case .readPage, .keepURL:
            guard let url = URL(string: target), let host = url.host else { return target }
            return host + (url.path == "/" ? "" : url.path)
        case .keepMemo, .other:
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

/// The answer's text. Streamed text fades in a character at a time; once the turn is over it is drawn like every other
/// answer in the app, so a list or a bold word reads as it was written.
struct AgentAnswerText: View {
    let id: UUID
    let text: String
    let streaming: Bool
    let reveal: StreamingReveal

    var body: some View {
        if streaming {
            StreamingText(id: id, text: text, reveal: reveal).kikimimiText(.body)
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        } else {
            MarkdownLinesView(markdown: text)
        }
    }

    /// `StreamingReveal` keys by `UUID`: one per text block, derived from the turn's so it is the same on every draw.
    static func revealID(turn: UUID, block: Int) -> UUID {
        UUID(uuidString: String(turn.uuidString.dropLast(4)) + String(format: "%04X", block & 0xFFFF)) ?? turn
    }
}

/// The pages the answer drew on, each a link to the page.
struct AgentSourceChips: View {
    let pages: [URL]

    var body: some View {
        let labels = Self.labels(for: pages)
        AgentFlow(spacing: 6) {
            ForEach(Array(zip(pages, labels)), id: \.0) { url, label in
                Link(destination: url) {
                    HStack(spacing: 4) {
                        Image(systemName: "link").font(.system(size: 10)).accessibilityHidden(true)
                        Text(label).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    }
                    .foregroundStyle(KikimimiColor.ink)
                    .padding(.horizontal, 8).frame(height: 24)
                    .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(KikimimiColor.line, lineWidth: 1) }
                }
                .help(url.absoluteString)
                .accessibilityLabel("参照したページ、\(label)")
            }
        }
    }

    /// The host of each page; the host and path when another page has the same host, so two chips never read alike.
    static func labels(for pages: [URL]) -> [String] {
        let hosts = pages.map { $0.host ?? $0.absoluteString }
        return zip(pages, hosts).map { url, host in
            hosts.filter { $0 == host }.count > 1 ? AgentTarget.shown(url.absoluteString, kind: .readPage) : host
        }
    }

    /// The pages of the reply's finished reads, once each, in the order they were read.
    static func pages(of reply: AgentReply) -> [URL] {
        var seen: Set<URL> = []
        return reply.blocks.compactMap { block -> URL? in
            guard case .tool(let call) = block, call.kind == .readPage, call.state == .done,
                  let url = URL(string: call.target), url.host != nil, seen.insert(url).inserted else { return nil }
            return url
        }
    }
}

enum AgentModelName {
    /// "claude-sonnet-4-5-20250929" as "Sonnet", as the settings name it; an id of no family this knows is shown as it is.
    static func short(_ id: String) -> String {
        // Herdr's Claude Code is named with the model the user chose or typed, which may be of no family this knows
        if id.hasPrefix("Herdr") { return id }
        let lowered = id.lowercased()
        return ["opus", "sonnet", "haiku"].first { lowered.contains($0) }?.capitalized ?? id
    }
}

/// Chips that wrap onto the next line when the row is full.
struct AgentFlow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(width: bounds.width, subviews: subviews)
        for (subview, origin) in zip(subviews, arrangement.origins) {
            subview.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + rowHeight), origins)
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
