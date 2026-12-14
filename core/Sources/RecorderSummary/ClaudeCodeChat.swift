import Foundation
import OSLog
import RecorderCore

public enum ClaudeCodeChatError: Error, Sendable, Equatable, LocalizedError {
    case launchFailed
    /// The process ended, or the chat was shut down, before the reply was complete.
    case ended
    /// Claude Code ended the turn with an error, for this short reason.
    case reported(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .launchFailed: "Claude Codeを起動できませんでした"
        case .ended: "Claude Codeが終了しました"
        case .reported(let reason): "Claude Codeが答えられませんでした（\(reason)）"
        case .timedOut: "Claude Codeの応答が時間内に終わりませんでした"
        }
    }
}

/// What the chat needs of the program it talks to: `StreamingProcess` in the app, a script in the tests.
protocol ChatProcess: AnyObject, Sendable {
    var lines: AsyncStream<Data> { get }
    var hasExited: Bool { get }
    func write(_ line: Data) throws
    func closeInput()
    func waitForExit(timeout: Duration) async -> Bool
    func terminate(grace: Duration) async
}

extension StreamingProcess: ChatProcess {}

/// The chat beside a recording, answered by Claude Code. One process runs for the whole recording and keeps the
/// conversation, so a message carries only what is new to it and the second answer starts sooner than a new process could.
///
/// Claude Code gets no tools. Its context holds the recording, so a page it read itself could steer it into fetching an
/// address with the transcript in it. The pages of the user's links are read by `pages`, which never sees the recording,
/// and given to it as data. As with `ClaudeCodeReader`, none of the user's settings, hooks, plugins, skills, CLAUDE.md or
/// MCP servers are read, nothing is left on disk, and only a few environment variables are passed on.
///
/// Replies run one at a time. A stopped reply is interrupted inside Claude Code, which keeps the conversation, and the
/// next reply waits for the stopped one's result, so that result can never end it. A process that does not answer the
/// interrupt in time is ended; the next reply starts another and gives it everything again.
public final class ClaudeCodeChat: LiveChatAgent, @unchecked Sendable {
    private let pages: (any ReferenceReading)?
    private let turnTimeout: Duration
    /// How long a stopped reply waits for Claude Code to confirm the interrupt. It took about 10 ms when measured.
    private let interruptWait: Duration
    /// How long a process is given to exit once its input is closed, and again after each signal.
    private let exitWait: Duration
    private let launch: @Sendable () throws -> any ChatProcess

    private let lock = NSLock()
    private var connection: Connection?
    private var lastTurn: Task<Void, Never>?
    private var ending: Task<Void, Never>?

    public convenience init(model: ClaudeCodeModel, executable: URL, pages: (any ReferenceReading)?,
                            turnTimeout: Duration = .seconds(180)) {
        let arguments = Self.arguments(model: model)
        let environment = ClaudeCodeReader.environment(for: executable)
        let workingDirectory = ClaudeCodeReader.defaultWorkingDirectory
        self.init(pages: pages, turnTimeout: turnTimeout) {
            try? FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
            return try StreamingProcess(executable: executable, arguments: arguments, environment: environment,
                                        workingDirectory: workingDirectory)
        }
    }

    init(pages: (any ReferenceReading)?, turnTimeout: Duration, interruptWait: Duration = .seconds(3),
         exitWait: Duration = .seconds(2), launch: @escaping @Sendable () throws -> any ChatProcess) {
        self.pages = pages; self.turnTimeout = turnTimeout; self.interruptWait = interruptWait; self.exitWait = exitWait
        self.launch = launch
    }

    /// No prompt on the command line: every message comes as a line on standard input.
    static func arguments(model: ClaudeCodeModel) -> [String] {
        ["-p",
         "--model", model.rawValue,
         "--tools", "",
         "--safe-mode",
         "--strict-mcp-config",
         "--setting-sources", "",
         "--no-session-persistence",
         "--permission-prompts", "none",
         "--system-prompt", LiveChatPrompt.system,
         "--input-format", "stream-json",
         "--output-format", "stream-json",
         "--verbose",
         "--include-partial-messages"]
    }

    public func read(_ urls: [URL]) async throws -> [ChatPage] {
        guard let pages else { return urls.map { ChatPage(url: $0) } }
        let read = try await pages.fetch(urls)
        return urls.map { url in
            read.first { $0.url.absoluteString == url.absoluteString }.map { ChatPage(url: url, title: $0.title, text: $0.text) }
                ?? ChatPage(url: url)
        }
    }

    public func reply(to message: LiveChatMessage) -> AsyncThrowingStream<AgentEvent, any Error> {
        let (stream, output) = AsyncThrowingStream<AgentEvent, any Error>.makeStream()
        let turn = Turn()
        output.onTermination = { termination in
            if case .cancelled = termination { turn.stop() }
        }
        lock.withLock {
            let previous = lastTurn
            lastTurn = Task { [self] in
                await previous?.value
                await run(message, turn: turn, output: output)
                turn.close()
            }
        }
        return stream
    }

    public func shutdown() async {
        let ending = lock.withLock {
            if let ending { return ending }
            let connection = self.connection, last = lastTurn
            self.connection = nil
            let ending = Task { [exitWait] in
                if let connection {
                    connection.close()?.send(.shutDown)
                    connection.process.closeInput()
                    if !(await connection.process.waitForExit(timeout: exitWait)) {
                        await connection.process.terminate(grace: exitWait)
                    }
                }
                await last?.value
            }
            self.ending = ending
            return ending
        }
        await ending.value
    }

    // MARK: A reply

    private typealias Output = AsyncThrowingStream<AgentEvent, any Error>.Continuation

    private func run(_ message: LiveChatMessage, turn: Turn, output: Output) async {
        guard !turn.isStopped else { output.finish(throwing: CancellationError()); return }
        let connection: Connection
        do { connection = try await connect() } catch {
            output.finish(throwing: error)
            return
        }
        let delta = connection.context.delta(for: message.snapshot)
        let text = LiveChatPrompt.message(delta, input: message.input, pages: message.pages, snapshot: message.snapshot)
        guard !turn.isStopped else { output.finish(throwing: CancellationError()); return }
        // Before the write, so the reply's first line cannot arrive with nowhere to go
        guard connection.attach(turn) else { output.finish(throwing: ClaudeCodeChatError.ended); return }
        do {
            try connection.process.write(Self.line(UserMessage(text)))
        } catch {
            Logger.liveChat.notice("Claude Code took no message: \(String(describing: error), privacy: .public)")
            output.finish(throwing: ClaudeCodeChatError.ended)
            await connection.abandon(grace: exitWait)
            return
        }
        connection.context.record(delta)
        await answer(turn, on: connection, into: output)
    }

    /// The running process, or a new one when there is none or it has gone.
    private func connect() async throws -> Connection {
        if let stale = lock.withLock({ connection.flatMap { $0.isUsable ? nil : $0 } }) {
            await stale.abandon(grace: exitWait)
        }
        return try lock.withLock {
            guard ending == nil else { throw ClaudeCodeChatError.ended }
            if let connection, connection.isUsable { return connection }
            let process: any ChatProcess
            do { process = try launch() } catch {
                Logger.liveChat.error("Claude Code did not start: \(String(describing: error), privacy: .public)")
                throw ClaudeCodeChatError.launchFailed
            }
            Logger.liveChat.info("Started Claude Code for the live chat")
            let connection = Connection(process: process)
            self.connection = connection
            return connection
        }
    }

    private func answer(_ turn: Turn, on connection: Connection, into output: Output) async {
        let timer = Task { [turnTimeout] in
            guard (try? await Task.sleep(for: turnTimeout)) != nil else { return }
            turn.send(.timedOut)
        }
        defer { timer.cancel() }
        var text = ReplyText()
        var model: String?
        var signals = turn.signals.makeAsyncIterator()
        while let signal = await signals.next() {
            switch signal {
            case .item(.model(let name)): model = name
            case .item(.thinkingStarted): output.yield(.thinkingStarted)
            case .item(.thinkingText(let delta)): output.yield(.thinkingText(delta))
            case .item(.thinkingEnded): output.yield(.thinkingEnded)
            case .item(.toolStarted(let id, let name, let target)):
                output.yield(.toolStarted(AgentToolCall(id: id, kind: .other(name), target: target)))
            case .item(.toolEnded(let id, let failure)): output.yield(.toolEnded(id: id, failure: failure))
            case .item(.text(let delta)):
                if let growth = text.append(delta) { output.yield(.text(growth)) }
            case .item(.result(.answered(let copy))):
                connection.detach(turn)
                // Claude Code's own copy stands in only when no text streamed
                let final = text.raw.isEmpty ? copy ?? "" : text.raw
                if let growth = text.finish(final) { output.yield(.text(growth)) }
                output.yield(.finished(AgentTurnEnd(model: model, keepsInput: LiveChatReplyTail.keepsInput(final))))
                output.finish()
                return
            case .item(.result(.failed(let reason))):
                connection.detach(turn)
                Logger.liveChat.notice("Claude Code could not answer: \(reason, privacy: .private)")
                output.finish(throwing: ClaudeCodeChatError.reported(reason))
                return
            case .outputEnded:
                Logger.liveChat.notice("Claude Code ended in the middle of a reply")
                output.finish(throwing: ClaudeCodeChatError.ended)
                await connection.abandon(grace: exitWait)
                return
            case .shutDown:
                output.finish(throwing: ClaudeCodeChatError.ended)
                return
            case .stop, .timedOut:
                output.finish(throwing: signal == .timedOut ? ClaudeCodeChatError.timedOut : CancellationError())
                await interrupt(turn, on: connection, signals: &signals)
                return
            case .interruptExpired:
                continue
            }
        }
    }

    /// Stops the reply inside Claude Code and takes the result that ends it, dropping what comes before. A process that
    /// does not answer in time is ended, so no late result can reach the next reply. A reply whose result is already on
    /// its way is not interrupted: Claude Code would have no turn to stop, and what it said to that could reach the next.
    private func interrupt(_ turn: Turn, on connection: Connection, signals: inout AsyncStream<Turn.Signal>.Iterator) async {
        if !turn.hasResult {
            guard (try? connection.process.write(Self.line(InterruptRequest()))) != nil else {
                await connection.abandon(grace: exitWait)
                return
            }
        }
        let deadline = Task { [interruptWait] in
            guard (try? await Task.sleep(for: interruptWait)) != nil else { return }
            turn.send(.interruptExpired)
        }
        defer { deadline.cancel() }
        while let signal = await signals.next() {
            switch signal {
            case .item(.result):
                connection.detach(turn)
                return
            case .item, .stop, .timedOut:
                continue
            case .shutDown:
                return
            case .outputEnded:
                await connection.abandon(grace: exitWait)
                return
            case .interruptExpired:
                Logger.liveChat.notice("Claude Code did not confirm the interrupt; ending it")
                await connection.abandon(grace: exitWait)
                return
            }
        }
    }

    // MARK: Lines in

    private struct UserMessage: Encodable {
        struct Message: Encodable {
            let role = "user"
            let content: String
        }
        let type = "user"
        let message: Message
        init(_ text: String) { message = Message(content: text) }
    }

    private struct InterruptRequest: Encodable {
        struct Request: Encodable { let subtype = "interrupt" }
        let type = "control_request"
        let requestId = UUID().uuidString.lowercased()
        let request = Request()
    }

    /// JSON escapes every newline in a string, so a message of many lines is still one line.
    private static func line(_ value: some Encodable) -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try! encoder.encode(value)
    }
}

/// One process and what belongs to it: what it has been given so far, and the reply its output goes to. A process
/// started again is a new connection, so the last lines of the old one reach no reply of the new one.
private final class Connection: @unchecked Sendable {
    let process: any ChatProcess
    /// Read and written only by the reply in progress, and replies run one at a time.
    var context = LiveChatContext()

    private let lock = NSLock()
    private var turn: Turn?
    private var outputEnded = false
    private var closed = false

    init(process: any ChatProcess) {
        self.process = process
        Task { [self] in
            var stream = ClaudeCodeStream()
            for await line in process.lines {
                let items = stream.items(from: line)
                guard !items.isEmpty, let turn = lock.withLock({ turn }) else { continue }
                for item in items { turn.send(.item(item)) }
            }
            let turn: Turn? = lock.withLock {
                outputEnded = true
                return self.turn
            }
            turn?.send(.outputEnded)
        }
    }

    var isUsable: Bool { lock.withLock { !outputEnded && !closed } && !process.hasExited }

    /// false when the connection can take no more replies.
    func attach(_ turn: Turn) -> Bool {
        lock.withLock {
            guard !outputEnded, !closed else { return false }
            self.turn = turn
            return true
        }
    }

    func detach(_ turn: Turn) {
        lock.withLock { if self.turn === turn { self.turn = nil } }
    }

    /// No reply uses it after this. Returns the reply it was serving.
    func close() -> Turn? {
        lock.withLock {
            closed = true
            defer { turn = nil }
            return turn
        }
    }

    func abandon(grace: Duration) async {
        _ = close()
        await process.terminate(grace: grace)
    }
}

/// One reply's mailbox. Everything that can happen to a reply arrives here and the reply's task takes it in order, so
/// what the reply does next is decided in one place.
private final class Turn: @unchecked Sendable {
    enum Signal: Sendable, Equatable {
        case item(ClaudeCodeStream.Item)
        case outputEnded
        /// The consumer went away.
        case stop
        case timedOut
        case interruptExpired
        case shutDown
    }

    let signals: AsyncStream<Signal>
    private let inbox: AsyncStream<Signal>.Continuation
    private let lock = NSLock()
    private var stopped = false
    private var resultSent = false

    init() { (signals, inbox) = AsyncStream<Signal>.makeStream() }

    /// The consumer went away. A reply stopped before it was sent is never sent.
    var isStopped: Bool { lock.withLock { stopped } }

    /// Claude Code has ended this turn, though the reply may not have taken the result from its mailbox yet.
    var hasResult: Bool { lock.withLock { resultSent } }

    func send(_ signal: Signal) {
        if case .item(.result) = signal { lock.withLock { resultSent = true } }
        inbox.yield(signal)
    }

    func stop() {
        lock.withLock { stopped = true }
        inbox.yield(.stop)
    }

    func close() { inbox.finish() }
}

/// What the model has written of a reply and how much of it the user has been shown. Shown text only grows: a change
/// that is not an extension shows nothing more. Compared by Unicode scalars, so a mark that combines with the last
/// character shown is still an extension.
private struct ReplyText {
    private(set) var raw = ""
    private var shown = ""

    mutating func append(_ delta: String) -> String? {
        raw += delta
        return show(LiveChatReplyTail.visible(streaming: raw))
    }

    mutating func finish(_ final: String) -> String? { show(LiveChatReplyTail.answer(final)) }

    private mutating func show(_ visible: String) -> String? {
        let old = shown.unicodeScalars, new = visible.unicodeScalars
        guard new.count > old.count, new.starts(with: old) else { return nil }
        shown = visible
        return String(String.UnicodeScalarView(new.dropFirst(old.count)))
    }
}

extension Logger {
    static let liveChat = Logger(subsystem: "as.ason.Kikimimi", category: "liveChat")
}
