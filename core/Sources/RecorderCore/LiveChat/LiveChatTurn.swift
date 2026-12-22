import Foundation

/// One thing the user typed into the chat beside a recording: a memo, a URL, a question, or several at once. Written to
/// the session folder the moment it is sent, before anything else happens to it, so it survives a crash.
public struct LiveChatInput: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public let text: String
    public let at: Date
    /// The host clock when it was sent, as `SessionNote.hostSeconds`: a note made from the input later lands on the
    /// timeline where the input was typed, not where the reply finished.
    public let hostSeconds: Double

    /// `at` is cut to whole seconds, which is all the file keeps, so an input equals itself read back. Its place on the
    /// timeline comes from `hostSeconds`.
    public init(id: UUID = UUID(), text: String, at: Date = Date(),
                clock: () -> Double = { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }) {
        self.id = id; self.text = text; self.at = Date(timeIntervalSince1970: at.timeIntervalSince1970.rounded(.down))
        self.hostSeconds = clock()
    }

    /// A note of `kind` that carries this input's time, so it sits on the timeline where the input was typed.
    public func note(_ kind: SessionNote.Kind) -> SessionNote {
        SessionNote(kind: kind, at: at, clock: { hostSeconds })
    }
}

/// A page the app supplied or a document the terminal's agent reported reading. A local note need not have a public link.
public struct AgentSource: Sendable, Equatable {
    public let title: String
    public let url: URL?

    public init(title: String, url: URL?) { self.title = title; self.url = url }
}

/// What the agent and the app did in reply to one input, in the order it happened. The views draw it as it grows.
public struct AgentReply: Sendable, Equatable {
    public internal(set) var blocks: [AgentBlock] = []
    public internal(set) var sources: [AgentSource] = []
    /// The model that answered, as the agent reported it.
    public internal(set) var model: String?
    /// Questions the user could ask next. Nothing asks the model for them yet; the views have a place for them.
    public var followUps: [String] = []
    /// A question the agent asks before it acts. Nothing produces one yet: the agent has no action to ask about.
    public var approval: AgentApproval?

    public init(blocks: [AgentBlock] = [], model: String? = nil, sources: [AgentSource] = []) {
        self.blocks = blocks; self.model = model; self.sources = sources
    }

    /// The answer as the user read it: every text block, in order.
    public var answer: String {
        blocks.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n\n")
    }

    /// Folds one event into the reply. Text after a block of another kind starts a new text block; a tool event names
    /// its call by id, so a result finds its call wherever it is.
    public mutating func apply(_ event: AgentEvent, at time: Date) {
        switch event {
        case .thinkingStarted:
            blocks.append(.thinking(AgentThinking(startedAt: time)))
        case .thinkingText(let delta):
            guard let index = blocks.lastIndex(where: \.isThinking), case .thinking(var thinking) = blocks[index] else { return }
            thinking.text += delta
            blocks[index] = .thinking(thinking)
        case .thinkingEnded:
            guard let index = blocks.lastIndex(where: \.isThinking), case .thinking(var thinking) = blocks[index],
                  thinking.endedAt == nil else { return }
            thinking.endedAt = time
            blocks[index] = .thinking(thinking)
        case .toolStarted(let call):
            if let index = blocks.firstIndex(where: { $0.toolID == call.id }) { blocks[index] = .tool(call) }
            else { blocks.append(.tool(call)) }
        case .toolEnded(let id, let failure):
            endTool(id, state: failure.map { .failed($0) } ?? .done)
        case .source(let source):
            guard !sources.contains(where: { source.url != nil ? $0.url == source.url : $0 == source }) else { return }
            sources.append(source)
            let step = AgentBlock.tool(AgentToolCall(id: "terminal-source-\(sources.count)", kind: .terminalRead,
                                                     target: source.title, state: .done))
            // A failed GET can be followed by a successful read through MCP. Keep one outcome for that URL.
            if let url = source.url, let index = blocks.firstIndex(where: {
                guard case .tool(let call) = $0, call.kind == .readPage, case .pageUnavailable = call.state else { return false }
                return call.target == url.absoluteString
            }) {
                blocks[index] = step
            } else {
                blocks.append(step)
            }
        case .text(let delta):
            guard !delta.isEmpty else { return }
            if case .text(let text) = blocks.last { blocks[blocks.count - 1] = .text(text + delta) }
            else { blocks.append(.text(delta)) }
        case .finished(let end):
            if let model = end.model { self.model = model }
            close(at: time)
        }
    }

    mutating func endTool(_ id: String, state: AgentToolCall.State) {
        guard let index = blocks.firstIndex(where: { $0.toolID == id }), case .tool(var call) = blocks[index] else { return }
        call.state = state
        blocks[index] = .tool(call)
    }

    /// The turn is over, finished or not: a thinking block the stream never closed ends now, and a step still running
    /// never will. A step that keeps a note is left as it is: its write goes on and says how it went.
    mutating func close(at time: Date) {
        for index in blocks.indices {
            switch blocks[index] {
            case .thinking(var thinking) where thinking.endedAt == nil:
                thinking.endedAt = time
                blocks[index] = .thinking(thinking)
            case .tool(var call) where call.state == .running && call.kind != .keepMemo && call.kind != .keepURL:
                call.state = .failed(nil)
                blocks[index] = .tool(call)
            default: break
            }
        }
    }
}

public enum AgentBlock: Sendable, Equatable {
    case thinking(AgentThinking)
    case tool(AgentToolCall)
    /// Visible answer text. The part of the model's reply that tells the app what to keep never reaches here.
    case text(String)

    var isThinking: Bool { if case .thinking = self { true } else { false } }
    var toolID: String? { if case .tool(let call) = self { call.id } else { nil } }
}

/// The model thought before it answered. Claude Code streams the block but, for the models tried, not its text: what is
/// known for certain is how long it took.
public struct AgentThinking: Sendable, Equatable {
    public let startedAt: Date
    public internal(set) var endedAt: Date?
    public internal(set) var text = ""

    public init(startedAt: Date, endedAt: Date? = nil, text: String = "") {
        self.startedAt = startedAt; self.endedAt = endedAt; self.text = text
    }
}

/// One step the agent or the app took on the way to the reply: reading a page, keeping a note, or a tool the model
/// called. Drawn as a row of an icon, a verb and a target.
public struct AgentToolCall: Sendable, Equatable, Identifiable {
    /// The name Claude Code reports while waiting for permission, or when it starts a tool.
    public static func displayName(_ name: String) -> String {
        switch name {
        case "mcp__esa__read_post": return "esa の記事を読む"
        case "mcp__qmd__search": return "Obsidian を探す"
        case "WebFetch": return "ページを読む"
        case "WebSearch": return "ウェブを検索する"
        default:
            let parts = name.components(separatedBy: "__")
            guard parts.count >= 3, parts[0] == "mcp" else { return name }
            return parts[1] + ": " + parts.dropFirst(2).joined(separator: " ")
        }
    }

    public enum Kind: Sendable, Equatable {
        /// The app read the page of a link in the input before sending it.
        case readPage
        /// A document read by the terminal's agent, or a request for the person to review in its tab.
        case terminalRead, terminalPermission(TerminalApp)
        /// The app kept the input as a memo of the recording.
        case keepMemo
        /// The app kept a link in the input as a URL of the recording.
        case keepURL
        /// A tool the model called, by the name Claude Code gives it.
        case other(String)
    }
    public enum State: Sendable, Equatable {
        case running, done
        case pageUnavailable(PageReadFailure)
        /// Carries why, when there is something to say.
        case failed(String?)
    }

    public let id: String
    public let kind: Kind
    /// What it acted on, as the row shows it: a URL, the start of a memo, a tool's main argument.
    public let target: String
    public internal(set) var state: State

    public init(id: String, kind: Kind, target: String, state: State = .running) {
        self.id = id; self.kind = kind; self.target = target; self.state = state
    }
}

/// A question the agent would ask before acting, with the choices it offers.
public struct AgentApproval: Sendable, Equatable {
    public let question: String
    public let options: [String]
    public init(question: String, options: [String]) { self.question = question; self.options = options }
}

/// What an agent streams back for one message, in a form that does not depend on the agent.
public enum AgentEvent: Sendable, Equatable {
    case thinkingStarted
    case thinkingText(String)
    case thinkingEnded
    case toolStarted(AgentToolCall)
    /// nil: done.
    case toolEnded(id: String, failure: String?)
    /// A source reported separately from the visible answer, never part of the memo or the next prompt.
    case source(AgentSource)
    /// More of the visible answer, to append.
    case text(String)
    /// The reply is complete. Exactly one ends a reply that was not stopped or failed.
    case finished(AgentTurnEnd)
}

public struct AgentTurnEnd: Sendable, Equatable {
    public let model: String?
    /// The agent judged that the input holds something to remember, so the app keeps it as a memo, word for word.
    public let keepsInput: Bool
    public init(model: String?, keepsInput: Bool) { self.model = model; self.keepsInput = keepsInput }
}

/// One input and what became of it, for the view. In memory only; the session folder keeps the input when it is sent
/// and the exchange when it finishes.
public struct LiveChatTurn: Sendable, Equatable, Identifiable {
    public enum Phase: Sendable, Equatable {
        /// Sent while an earlier input was being answered. It goes when that one ends.
        case queued
        /// The pages of the links in the input are being read.
        case reading
        /// Sent to the agent. The reply grows in `reply`; until its first block, the view shows that it waits.
        case answering
        case finished
        /// The user stopped it. The input was kept as a note instead.
        case stopped
        /// The agent could not answer, for this reason. The input was kept as a note instead.
        case failed(String)
    }

    public var id: UUID { input.id }
    public let input: LiveChatInput
    public internal(set) var phase: Phase
    public internal(set) var reply = AgentReply()
    /// When it went to the agent, for the time the view counts while it waits.
    public internal(set) var sentAt: Date?
    public internal(set) var finishedAt: Date?
    /// Timeline seconds of the last line of the conversation the agent had been given when it answered ("00:12:24 まで
    /// の会話から"). nil when no line had been given.
    public internal(set) var basis: Double?

    public init(input: LiveChatInput, phase: Phase = .queued, reply: AgentReply = AgentReply(), sentAt: Date? = nil,
                finishedAt: Date? = nil, basis: Double? = nil) {
        self.input = input; self.phase = phase; self.reply = reply; self.sentAt = sentAt; self.finishedAt = finishedAt
        self.basis = basis
    }

    /// Still being worked on: what the stop button stops, and what keeps the next input waiting.
    public var isOpen: Bool {
        switch phase {
        case .queued, .reading, .answering: true
        case .finished, .stopped, .failed: false
        }
    }
}

/// One line of live-chat.jsonl. The input goes in when it is sent, and the exchange when its reply is complete, so a
/// crash in between leaves the input on disk. Lines carry no schema version, as chat.jsonl: a line this build cannot
/// read is skipped, and a key added later is read with `decodeIfPresent`.
public enum LiveChatRecord: Sendable, Equatable, Codable {
    case input(LiveChatInput)
    case exchange(LiveChatExchange)

    private enum Keys: String, CodingKey { case kind, input, exchange }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        switch try values.decode(String.self, forKey: .kind) {
        case "input": self = .input(try values.decode(LiveChatInput.self, forKey: .input))
        case "exchange": self = .exchange(try values.decode(LiveChatExchange.self, forKey: .exchange))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: values, debugDescription: "Unknown record kind")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        switch self {
        case .input(let input): try values.encode("input", forKey: .kind); try values.encode(input, forKey: .input)
        case .exchange(let exchange): try values.encode("exchange", forKey: .kind); try values.encode(exchange, forKey: .exchange)
        }
    }
}

/// An input and the reply that was received to the end. Its id is the input's.
public struct LiveChatExchange: Sendable, Equatable, Codable, Identifiable {
    public let id: UUID
    public let input: String
    public let askedAt: Date
    public let answeredAt: Date
    /// The visible answer.
    public let answer: String
    /// See `LiveChatTurn.basis`.
    public let basis: Double?
    /// The pages of the input's links as they were given to the agent.
    public let pages: [ChatPage]
    /// The input was kept as a memo because the agent said so.
    public let keptInput: Bool
    public let model: String?

    /// The dates are cut to whole seconds, as `ChatExchange`'s are.
    public init(id: UUID, input: String, askedAt: Date, answeredAt: Date, answer: String, basis: Double?, pages: [ChatPage],
                keptInput: Bool, model: String?) {
        self.id = id; self.input = input
        self.askedAt = Date(timeIntervalSince1970: askedAt.timeIntervalSince1970.rounded(.down))
        self.answeredAt = Date(timeIntervalSince1970: answeredAt.timeIntervalSince1970.rounded(.down))
        self.answer = answer; self.basis = basis; self.pages = pages; self.keptInput = keptInput; self.model = model
    }
}
