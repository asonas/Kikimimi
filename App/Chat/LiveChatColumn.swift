import RecorderCore
import SwiftUI

/// What the column is for right now. Only `.ready` has a conversation and a composer; the other two stand in front of
/// them, and the small window keeps its own memo field meanwhile.
enum LiveChatColumnState: Equatable {
    case ready
    /// Before the first use: says what an input sends, and asks. `sends` completes 「この録音の…」.
    case needsConsent(sends: String)
    /// The agent cannot be used. `action` names a button that goes to where it is set up, when there is one.
    case unavailable(reason: String, action: String?)
}

enum LiveChatCopy {
    static func sends(_ sends: String) -> String {
        "入力のたびに、この録音の\(sends)をClaude Code経由でAnthropicへ送ります。"
    }
    static let memoFieldStays = "メモとURLは、左の入力欄から今まで通り残せます。"
    static let placeholder = "メモ、URL、質問を入力してReturn"
    static let empty = "会話について聞いたり、メモやURLを残したりできます"
}

private let liveChatEnd = "end"

/// The chat beside the recording window: the turns so far, and one input that takes a memo, a link or a question. It
/// draws its own padding and the line on its leading edge, so the caller sets its width and puts it next to the
/// recording column.
struct LiveChatColumn<Unsaved: View>: View {
    let state: LiveChatColumnState
    /// Beside the title, e.g. which agent and model answer.
    let subtitle: String
    let turns: [LiveChatTurn]
    /// Timeline seconds of an input, as the small window's timeline shows it.
    let seconds: (LiveChatInput) -> Double
    @Binding var draft: String
    /// Completes 「この録音の…」 under the composer.
    let sends: String
    /// Takes `draft` and clears it. The column only calls it for a draft that is not blank.
    let send: () -> Void
    let stop: () -> Void
    let close: () -> Void
    let consent: () -> Void
    let openSettings: () -> Void
    /// Where notes that could not be saved are shown, right above the composer.
    @ViewBuilder let unsaved: Unsaved
    @State private var reveal = StreamingReveal()
    /// The list is at its end, as the user last left it. A new turn scrolls to its end either way.
    @State private var following = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            switch state {
            case .ready:
                conversation
                unsaved
                VStack(alignment: .leading, spacing: 8) {
                    LiveChatComposer(draft: $draft, turnOpen: turns.contains { $0.isOpen }, send: send, stop: stop)
                    Text(LiveChatCopy.sends(sends)).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .needsConsent(let sends):
                LiveChatConsentCard(sends: sends, agree: consent)
                Spacer(minLength: 0)
            case .unavailable(let reason, let action):
                AgentWarningRow(title: reason, action: action.map { AgentWarningRow.Action(label: $0, perform: openSettings) })
                Text(LiveChatCopy.memoFieldStays).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
        .overlay(alignment: .leading) { Rectangle().fill(KikimimiColor.line).frame(width: 1) }
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("チャット").kikimimiText(.label).accessibilityAddTraits(.isHeader)
                Text(subtitle).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action: close) { Image(systemName: "xmark") }
                .buttonStyle(KikimimiButtonStyle.text)
                .help("チャットを閉じる").accessibilityLabel("チャットを閉じる")
        }
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        if turns.isEmpty {
                            Text(LiveChatCopy.empty).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                        }
                        ForEach(turns) { turn in
                            LiveChatTurnView(turn: turn, seconds: seconds(turn.input), reveal: reveal)
                                .id(turn.id).agentAppears()
                        }
                    }
                    .agentAnimates(turns.map(\.id))
                    // What scrolls into view to show the newest turn, with the card's padding below it
                    Color.clear.frame(height: 12).id(liveChatEnd)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding([.top, .horizontal], 12)
            }
            .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            // Short, the turns start at the top of the card; long, it opens at the newest
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .onScrollPhaseChange { old, phase, context in
                // Where the user's own scroll ended decides whether growth is followed. The list's own animated scrolls
                // end where the growth has since left them, so they do not count. A couple of lines short of the end
                // still counts as at it: a lazy list's rows are estimated until they are drawn.
                guard phase == .idle, old == .interacting || old == .decelerating else { return }
                following = context.geometry.visibleRect.maxY >= context.geometry.contentSize.height - 48
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.containerSize.height } action: { _, _ in
                // The composer growing takes height from the list; the newest stays in view
                if following { proxy.scrollTo(liveChatEnd, anchor: .bottom) }
            }
            .onChange(of: turns.count) { _, _ in
                following = true
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(liveChatEnd, anchor: .bottom) }
            }
            .onChange(of: turns.last) { _, _ in
                guard following else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(liveChatEnd, anchor: .bottom) }
            }
            .accessibilityLabel("チャットの会話")
        }
    }
}

// MARK: - A turn

/// One input and what became of it: the user's bubble, then the reply under it.
struct LiveChatTurnView: View {
    let turn: LiveChatTurn
    let seconds: Double
    let reveal: StreamingReveal

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LiveChatBubble(text: turn.input.text, seconds: seconds, queued: turn.phase == .queued)
            LiveChatReply(turn: turn, reveal: reveal)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What the user typed, at the trailing edge, with when on the timeline it was typed.
struct LiveChatBubble: View {
    let text: String
    let seconds: Double
    let queued: Bool

    var body: some View {
        LiveChatTrailingShare(fraction: 0.8) {
            VStack(alignment: .trailing, spacing: 4) {
                Text(text).kikimimiText(.body)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(KikimimiColor.selected, in: RoundedRectangle(cornerRadius: 14))
                HStack(spacing: 6) {
                    Text(TranscriptTimestamp.format(seconds)).monospacedDigit()
                    if queued { Text("待っています") }
                }
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("あなた、\(TranscriptTimestamp.format(seconds))、\(text)\(queued ? "、待っています" : "")")
    }
}

/// Gives its one child at most `fraction` of the width it is offered, at the trailing edge of that width.
private struct LiveChatTrailingShare: Layout {
    let fraction: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let width = proposal.width ?? child.sizeThatFits(.unspecified).width
        return CGSize(width: width, height: child.sizeThatFits(ProposedViewSize(width: width * fraction, height: proposal.height)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let size = child.sizeThatFits(ProposedViewSize(width: bounds.width * fraction, height: bounds.height))
        child.place(at: CGPoint(x: bounds.maxX, y: bounds.minY), anchor: .topTrailing, proposal: ProposedViewSize(size))
    }
}

// MARK: - A reply

private struct LiveChatReply: View {
    let turn: LiveChatTurn
    let reveal: StreamingReveal

    var body: some View {
        let segments = AgentReplySegment.segments(of: turn.reply)
        let sources = AgentSourceChips.pages(of: turn.reply)
        // 4 between rows, and 4 more above and below each part of the reply, so parts are 12 apart and the lines that
        // belong to the answer (sources, footer) sit 4 under it
        VStack(alignment: .leading, spacing: 4) {
            ForEach(segments) { segment in
                view(of: segment).padding(.vertical, 4).agentAppears()
            }
            if segments.contains(where: \.isText), !sources.isEmpty {
                AgentSourceChips(pages: sources).padding(.top, 4).agentAppears()
            }
            ending(segments)
        }
        .agentAnimates(segments.map(\.id))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func view(of segment: AgentReplySegment) -> some View {
        switch segment {
        case .thinking(_, let thinking):
            AgentThinkingLine(thinking: thinking, live: turn.isOpen, turnEndedAt: turn.finishedAt)
        case .tools(let calls):
            AgentToolGroup(calls: calls, live: turn.isOpen)
        case .text(let index, let text):
            AgentAnswerText(id: AgentAnswerText.revealID(turn: turn.id, block: index), text: text,
                            streaming: turn.isOpen, reveal: reveal)
        }
    }

    @ViewBuilder private func ending(_ segments: [AgentReplySegment]) -> some View {
        switch turn.phase {
        case .queued:
            EmptyView()
        case .reading, .answering:
            if AgentReplySegment.waitsForMore(segments) {
                AgentWaitingLine(since: turn.sentAt ?? turn.input.at).padding(.vertical, 4).agentAppears()
            }
        case .finished:
            if segments.isEmpty {
                Text("回答はありませんでした").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            if let footer { Text(footer).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).textSelection(.enabled) }
        case .stopped:
            Text("止めました。入力はメモに残しました").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        case .failed(let reason):
            AgentWarningRow(title: "回答できませんでした。入力はメモに残しました", detail: reason).padding(.top, 4)
        }
    }

    /// 「00:12:24 までの会話から · sonnet」: what the answer was made from, and by what.
    private var footer: String? {
        let parts = [turn.basis.map { "\(TranscriptTimestamp.format($0)) までの会話から" },
                     turn.reply.model.map(AgentModelName.short)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Composer

/// One field for a memo, a link or a question. Return sends, Shift+Return and Option+Return start a new line, and while
/// an input is being answered an empty field's button stops the answer.
struct LiveChatComposer: View {
    @Binding var draft: String
    /// An input is queued, being read or being answered.
    let turnOpen: Bool
    let send: () -> Void
    let stop: () -> Void
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool

    private static let corner: CGFloat = 12
    private static let buttonSize: CGFloat = 28

    private var blank: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var stops: Bool { blank && turnOpen }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            TextField(LiveChatCopy.placeholder, text: $draft, selection: $selection, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...5).kikimimiText(.body)
                .focused($focused)
                .onSubmit { if !blank { send() } }
                .onKeyPress(.return, phases: .down) { press in
                    // A plain Return is the field's own submit, and Option+Return its own newline; Shift+Return is
                    // the one the field would send, so it breaks the line at the caret instead
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    insertNewline()
                    return .handled
                }
                .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 8 + Self.buttonSize + 8))
            button.padding(8)
        }
        .background {
            // Behind the field, so a click on the padding focuses it and a click on the text is the field's own
            RoundedRectangle(cornerRadius: Self.corner).fill(KikimimiColor.surface).onTapGesture { focused = true }
        }
        .overlay { RoundedRectangle(cornerRadius: Self.corner).strokeBorder(KikimimiColor.control, lineWidth: 1) }
        .liveChatFocusRing(focused, corner: Self.corner)
    }

    private var button: some View {
        Button(action: stops ? stop : send) {
            Image(systemName: stops ? "stop.fill" : "arrow.up").font(.system(size: 13, weight: .bold))
                .foregroundStyle(KikimimiColor.surface)
                .frame(width: Self.buttonSize, height: Self.buttonSize)
                .background(KikimimiColor.ink, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(blank && !turnOpen)
        .opacity(blank && !turnOpen ? 0.4 : 1)
        .help(stops ? "回答を止める" : "送る")
        .accessibilityLabel(stops ? "回答を止める" : "送る")
    }

    private func insertNewline() {
        guard case .selection(let range)? = selection?.indices else { draft += "\n"; return }
        let offset = draft.distance(from: draft.startIndex, to: range.lowerBound)
        draft.replaceSubrange(range, with: "\n")
        selection = TextSelection(insertionPoint: draft.index(draft.startIndex, offsetBy: offset + 1))
    }
}

/// The two rings `KikimimiButtonStyle` draws around a focused button, around a field.
private extension View {
    func liveChatFocusRing(_ focused: Bool, corner: CGFloat) -> some View {
        overlay {
            if focused {
                RoundedRectangle(cornerRadius: corner).stroke(KikimimiColor.ink, lineWidth: 2).padding(-2)
                RoundedRectangle(cornerRadius: corner + 2).stroke(KikimimiColor.focus, lineWidth: 2).padding(-5)
            }
        }
        .focusEffectDisabled()
    }
}

// MARK: - Before the first use

private struct LiveChatConsentCard: View {
    let sends: String
    let agree: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("チャットを使う前に").kikimimiText(.label)
            Text(LiveChatCopy.sends(sends)).kikimimiText(.body).fixedSize(horizontal: false, vertical: true)
            Button("同意して使う", action: agree).buttonStyle(KikimimiButtonStyle.primary)
            Text(LiveChatCopy.memoFieldStays).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
    }
}
