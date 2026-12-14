import Foundation

/// The chat's agent side. Reading pages and answering both leave the machine.
public protocol LiveChatAgent: AnyObject, Sendable {
    /// One page per URL, in order. A page that cannot be read comes back with its URL only; only cancellation throws.
    func read(_ urls: [URL]) async throws -> [ChatPage]
    /// Sends one message and streams the reply, ending with `.finished` unless it fails. Cancelling the task that consumes
    /// the stream stops the reply; the agent keeps what it was given and goes on with the next message.
    func reply(to message: LiveChatMessage) -> AsyncThrowingStream<AgentEvent, any Error>
    /// Ends the agent and returns once it has gone, within a bound of its own. Safe to call more than once.
    func shutdown() async
}

/// Everything the recording has so far, read right before a message is sent. The agent decides how much of it is new
/// to it (`LiveChatContext`).
public struct LiveChatSnapshot: Sendable, Equatable {
    public var startedAt: Date
    public var meta: SessionMeta?
    /// Closed live transcript lines, in the order the live transcription keeps them.
    public var lines: [LiveLine]
    /// The live summary's outline as Markdown. nil until it has one.
    public var outline: String?
    public var notes: [SessionNote]
    /// This recording's finished exchanges, oldest first. `LiveChat` fills it from its own turns.
    public var exchanges: [LiveChatExchange]

    public init(startedAt: Date, meta: SessionMeta? = nil, lines: [LiveLine] = [], outline: String? = nil,
                notes: [SessionNote] = [], exchanges: [LiveChatExchange] = []) {
        self.startedAt = startedAt; self.meta = meta; self.lines = lines; self.outline = outline; self.notes = notes
        self.exchanges = exchanges
    }

    /// Timeline seconds, as the small window shows them. Before meta.json is read, a line's track position and a note's
    /// distance from the start.
    public func seconds(of line: LiveLine) -> Double { meta.map { line.timelineSeconds(in: $0) } ?? line.start }
    public func seconds(of note: SessionNote) -> Double {
        meta.map { note.timelineSeconds(in: $0) } ?? max(0, note.at.timeIntervalSince(startedAt))
    }
    public func seconds(of input: LiveChatInput) -> Double { seconds(of: input.note(.memo(input.text))) }

    /// The latest timeline position among the lines: how far the conversation goes.
    public var through: Double? { lines.map(seconds(of:)).max() }
}

/// One message to the agent: the input, the pages of its links, and the recording as it is now.
public struct LiveChatMessage: Sendable, Equatable {
    public let input: LiveChatInput
    public let pages: [ChatPage]
    public let snapshot: LiveChatSnapshot

    public init(input: LiveChatInput, pages: [ChatPage], snapshot: LiveChatSnapshot) {
        self.input = input; self.pages = pages; self.snapshot = snapshot
    }
}

/// What one agent has been given so far, so each message carries only what is new to it. It belongs to the agent's
/// process: a process that is started again starts from nothing and is given everything once more.
public struct LiveChatContext: Sendable, Equatable {
    /// The text each line had when it was given.
    private var lines: [UUID: String] = [:]
    private var outline: String?
    private var notes: Set<UUID> = []
    public private(set) var isFresh = true

    public init() {}

    /// What `snapshot` holds that this context has not been given. Pure: `record` it once the message was written.
    public func delta(for snapshot: LiveChatSnapshot) -> LiveChatDelta {
        var delta = LiveChatDelta()
        for line in snapshot.lines {
            switch lines[line.id] {
            case nil: delta.lines.append(line)
            case let given? where given != line.text: delta.rewritten.append(line)
            default: break
            }
        }
        if snapshot.outline != outline { delta.outline = snapshot.outline }
        delta.notes = snapshot.notes.filter { !notes.contains($0.id) }
        if isFresh { delta.history = snapshot.exchanges }
        return delta
    }

    /// Notes `delta` as given.
    public mutating func record(_ delta: LiveChatDelta) {
        for line in delta.lines + delta.rewritten { lines[line.id] = line.text }
        // nil means unchanged: an outline is never taken back
        if let given = delta.outline { outline = given }
        notes.formUnion(delta.notes.map(\.id))
        isFresh = false
    }
}

/// The part of a snapshot an agent has not been given yet.
public struct LiveChatDelta: Sendable, Equatable {
    /// Lines never given, in snapshot order.
    public var lines: [LiveLine]
    /// Lines given before whose text has changed since: the live transcription wrote them again, or the user edited them.
    public var rewritten: [LiveLine]
    /// The outline, when it differs from the one last given. nil when unchanged or still absent.
    public var outline: String?
    public var notes: [SessionNote]
    /// Every finished exchange, for a fresh context only: a running agent has its own exchanges in its context already.
    public var history: [LiveChatExchange]

    public init(lines: [LiveLine] = [], rewritten: [LiveLine] = [], outline: String? = nil, notes: [SessionNote] = [],
                history: [LiveChatExchange] = []) {
        self.lines = lines; self.rewritten = rewritten; self.outline = outline; self.notes = notes; self.history = history
    }
}
