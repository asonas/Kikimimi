import Foundation
import Testing
@testable import RecorderCore

private let sentAt = Date(timeIntervalSince1970: 7_000)
private let spec = URL(string: "https://example.com/spec")!
private let gone = URL(string: "https://example.com/gone")!

private struct Failure: LocalizedError { var errorDescription: String? { "接続に失敗しました" } }

/// Holds a call until the test lets it go.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var arrivals = 0
    init(open: Bool = false) { isOpen = open }
    var reached: Int { lock.withLock { arrivals } }
    func open() { lock.withLock { isOpen = true } }
    func pass() async {
        lock.withLock { arrivals += 1 }
        while !lock.withLock({ isOpen }) { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

/// Stands in for Claude Code. Each `reply` is one stream, which the test drives by hand. `read` reads every page with a
/// text of its own, unless `unreadable` names it.
private final class FakeAgent: LiveChatAgent, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [LiveChatMessage] = []
    private var onDisk: [String] = []
    private var streams: [AsyncThrowingStream<AgentEvent, any Error>.Continuation] = []
    private var asked: [[URL]] = []
    private var cancelled = 0
    private var shutdowns = 0
    let shutdownGate: Gate
    /// Read when each message arrives: what the session folder held at that moment.
    let disk: @Sendable () -> String
    let unreadable: Set<URL>

    init(disk: @escaping @Sendable () -> String = { "" }, unreadable: Set<URL> = [], shutdownGate: Gate = Gate(open: true)) {
        self.disk = disk; self.unreadable = unreadable; self.shutdownGate = shutdownGate
    }

    var messages: [LiveChatMessage] { lock.withLock { sent } }
    var diskAtMessages: [String] { lock.withLock { onDisk } }
    var reads: [[URL]] { lock.withLock { asked } }
    /// Streams whose consumer went away, which is how the real agent learns to interrupt.
    var interrupted: Int { lock.withLock { cancelled } }
    var shutdownCount: Int { lock.withLock { shutdowns } }

    func read(_ urls: [URL]) async throws -> [ChatPage] {
        lock.withLock { asked.append(urls) }
        return urls.map { unreadable.contains($0) ? ChatPage(url: $0) : ChatPage(url: $0, title: "題", text: "本文 \($0.lastPathComponent)") }
    }

    func reply(to message: LiveChatMessage) -> AsyncThrowingStream<AgentEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<AgentEvent, any Error>.makeStream()
        continuation.onTermination = { [self] termination in
            if case .cancelled = termination { lock.withLock { cancelled += 1 } }
        }
        let held = disk()
        lock.withLock { sent.append(message); onDisk.append(held); streams.append(continuation) }
        // A reply nobody drives ends in a failure instead of keeping a test waiting for ever. Later than `waitUntil` gives up.
        Task { try? await Task.sleep(for: .seconds(10)); continuation.finish(throwing: Failure()) }
        return stream
    }

    func shutdown() async {
        lock.withLock { shutdowns += 1 }
        await shutdownGate.pass()
    }

    func emit(_ event: AgentEvent, call: Int) { stream(call).yield(event) }

    func answer(_ text: String, call: Int, keeping: Bool) {
        let stream = stream(call)
        stream.yield(.text(text))
        stream.yield(.finished(AgentTurnEnd(model: "claude-sonnet", keepsInput: keeping)))
        stream.finish()
    }

    func end(call: Int, throwing error: (any Error)? = nil) { stream(call).finish(throwing: error) }

    private func stream(_ call: Int) -> AsyncThrowingStream<AgentEvent, any Error>.Continuation { lock.withLock { streams[call] } }
}

/// Makes a new agent each time the chat asks for one, or none while `available` is false.
@MainActor private final class Agents {
    var made: [FakeAgent] = []
    var available = true
    var disk: @Sendable () -> String = { "" }
    var unreadable: Set<URL> = []
    var shutdownGate = Gate(open: true)

    func make() -> FakeAgent? {
        guard available else { return nil }
        let agent = FakeAgent(disk: disk, unreadable: unreadable, shutdownGate: shutdownGate)
        made.append(agent)
        return agent
    }
}

/// The recording's notes as `keep` adds them.
@MainActor private final class Notes {
    var kept: [SessionNote] = []
    var gate = Gate(open: true)
    var memos: [String] { kept.compactMap { if case .memo(let text) = $0.kind { text } else { nil } } }
    var urls: [URL] { kept.compactMap { if case .url(let url) = $0.kind { url } else { nil } } }

    func keep(_ note: SessionNote, _ ref: SessionRef) async -> Bool {
        await gate.pass()
        kept.append(note)
        return true
    }
}

@MainActor private func waitUntil(_ predicate: @MainActor () async -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition did not become true")
}

/// A recording being captured, its chat, and what stands in around it.
@MainActor private final class Rig {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store: SessionStore
    let ref: SessionRef
    let lease: CaptureLease
    let agents = Agents()
    let notes = Notes()
    var snapshot: LiveChatSnapshot
    private(set) var chat: LiveChat!

    init() async throws {
        store = SessionStore(root: root)
        (ref, lease) = try await store.create(SessionDraft(title: "定例", remote: .allSystemAudio),
            mic: .mic(deviceUID: "mic", deviceName: "Mic", channel: nil, deviceChannels: 1), remote: .allSystemAudio,
            app: .init(version: "1", build: "1", os: "test"))
        snapshot = LiveChatSnapshot(startedAt: sentAt)
        let file = ref.folder.liveChat
        agents.disk = { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }
        chat = LiveChat(store: store, agent: { [agents] in agents.make() }, keep: { [notes] in await notes.keep($0, $1) },
                        now: { sentAt })
        chat.begin(ref) { [unowned self] in self.snapshot }
    }

    var agent: FakeAgent { agents.made[0] }
    func turn(_ index: Int) -> LiveChatTurn { chat.turns[index] }

    func send(_ text: String) {
        chat.draft = text
        chat.send()
    }

    func records() async throws -> [LiveChatRecord] { try await store.liveChat(of: ref) }

    func cleanUp() {
        lease.release()
        try? FileManager.default.removeItem(at: root)
    }
}

private func steps(_ turn: LiveChatTurn) -> [AgentToolCall] {
    turn.reply.blocks.compactMap { if case .tool(let call) = $0 { call } else { nil } }
}

@Test @MainActor func anInputIsOnDiskBeforeTheAgentIsAskedAndAnAnswerKeepsNothingUnasked() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.send("  決まった事は?  ")
    #expect(rig.chat.draft.isEmpty)
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    let input = rig.turn(0).input
    #expect(input.text == "決まった事は?")
    #expect(rig.agent.diskAtMessages.first?.contains(input.id.uuidString) == true)
    #expect(rig.agent.messages.first?.input == input)
    #expect(rig.turn(0).phase == .answering)
    #expect(rig.turn(0).sentAt == sentAt)

    rig.agent.answer("来週の金曜です", call: 0, keeping: false)
    await rig.chat.settle()

    #expect(rig.turn(0).phase == .finished)
    #expect(rig.turn(0).reply.answer == "来週の金曜です")
    #expect(rig.notes.kept.isEmpty)
    let exchange = LiveChatExchange(id: input.id, input: "決まった事は?", askedAt: sentAt, answeredAt: sentAt, answer: "来週の金曜です",
                                    basis: nil, pages: [], keptInput: false, model: "claude-sonnet")
    #expect(try await rig.records() == [.input(input), .exchange(exchange)])
}

@Test @MainActor func eachLinkInAnInputIsKeptAtOnceWithTheInputsTime() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.notes.gate = Gate()
    rig.send("仕様はこちら \(spec) と \(gone)")
    // Shown the moment it is sent
    #expect(steps(rig.turn(0)).map(\.kind) == [.keepURL, .keepURL])

    // Nothing is sent while the links are being kept
    await waitUntil { rig.notes.gate.reached == 1 }
    try await Task.sleep(for: .milliseconds(100))
    #expect(rig.agents.made.first?.messages.isEmpty ?? true)
    rig.notes.gate.open()
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    let input = rig.turn(0).input
    #expect(rig.agent.diskAtMessages.first?.contains(input.id.uuidString) == true)
    #expect(rig.notes.urls == [spec, gone])
    #expect(rig.notes.kept.allSatisfy { $0.at == input.at && $0.hostSeconds == input.hostSeconds })
    #expect(steps(rig.turn(0)).filter { $0.kind == .keepURL }.map(\.state) == [.done, .done])
    #expect(steps(rig.turn(0)).filter { $0.kind == .keepURL }.map(\.target) == [spec.absoluteString, gone.absoluteString])

    rig.agent.answer("受け取りました", call: 0, keeping: false)
    await rig.chat.settle()
    #expect(rig.notes.memos.isEmpty)
}

@Test @MainActor func anInputTheAgentKeepsBecomesAMemoWordForWord() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    let text = "予算の上限は300万円\n  担当は経理チーム"
    rig.send(text)
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.agent.answer("覚えておきます", call: 0, keeping: true)
    await rig.chat.settle()

    let input = rig.turn(0).input
    #expect(rig.notes.memos == [text])
    #expect(rig.notes.kept.first?.at == input.at)
    #expect(rig.notes.kept.first?.hostSeconds == input.hostSeconds)
    let memo = try #require(steps(rig.turn(0)).first { $0.kind == .keepMemo })
    #expect(memo.target == "予算の上限は300万円")
    #expect(memo.state == .done)
    guard case .exchange(let exchange) = try await rig.records().last else { Issue.record("no exchange"); return }
    #expect(exchange.keptInput)
    #expect(exchange.input == text)
}

@Test @MainActor func aCompleteReplyIsNotStoppedWhileItsMemoIsKept() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.send("覚えておいて")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.notes.gate = Gate()
    rig.agent.answer("覚えました", call: 0, keeping: true)
    await waitUntil { rig.notes.gate.reached == 1 }

    rig.chat.stop()
    #expect(rig.turn(0).phase == .finished)
    let disconnecting = rig.chat.disconnect()
    rig.notes.gate.open()
    await disconnecting.value
    await rig.chat.settle()

    #expect(rig.turn(0).phase == .finished)
    #expect(rig.notes.memos == ["覚えておいて"])
    guard case .exchange(let exchange) = try await rig.records().last else { Issue.record("no exchange"); return }
    #expect(exchange.keptInput)
}

// The agent's stream may stay open a moment after the reply is complete; stopping then would interrupt a finished reply
@Test @MainActor func aReplyIsCompleteWhenItsEndArrivesNotWhenItsStreamCloses() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.send("覚えておいて")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.agent.emit(.text("覚えました"), call: 0)
    rig.agent.emit(.finished(AgentTurnEnd(model: "claude-sonnet", keepsInput: true)), call: 0)
    await waitUntil { rig.turn(0).phase == .finished }

    rig.chat.stop()
    #expect(rig.turn(0).phase == .finished)
    rig.agent.emit(.text("後から来た文"), call: 0)
    rig.agent.end(call: 0, throwing: Failure())
    await rig.chat.settle()

    #expect(rig.agent.interrupted == 0)
    #expect(rig.turn(0).phase == .finished)
    #expect(rig.turn(0).reply.answer == "覚えました")
    #expect(rig.notes.memos == ["覚えておいて"])
    guard case .exchange(let exchange) = try await rig.records().last else { Issue.record("no exchange"); return }
    #expect(exchange.keptInput)
}

@Test @MainActor func aBareLinkTheAgentKeepsLeavesOneURLNote() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.send(spec.absoluteString)
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.agent.answer("仕様のページですね", call: 0, keeping: true)
    await rig.chat.settle()

    #expect(rig.notes.urls == [spec])
    #expect(rig.notes.memos.isEmpty)
    guard case .exchange(let exchange) = try await rig.records().last else { Issue.record("no exchange"); return }
    #expect(!exchange.keptInput)
}

@Test @MainActor func stoppingKeepsTheInputAndTheNextInputGoesOn() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.send("いまの話の要点は?")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.agent.emit(.thinkingStarted, call: 0)
    rig.agent.emit(.text("要点は"), call: 0)
    await waitUntil { rig.turn(0).reply.answer == "要点は" }
    rig.send("次の議題は?")
    #expect(rig.turn(1).phase == .queued)

    rig.chat.stop()

    #expect(rig.turn(0).phase == .stopped)
    // A thinking block the stream never closed ends with the turn, so it does not read as still thinking
    guard case .thinking(let thinking) = rig.turn(0).reply.blocks.first else { Issue.record("no thinking"); return }
    #expect(thinking.endedAt != nil)
    // The reply is interrupted, not only ignored
    await waitUntil { rig.agent.interrupted == 1 }
    await waitUntil { rig.agent.messages.count == 2 }
    #expect(rig.agent.messages.last?.input.text == "次の議題は?")
    #expect(rig.notes.memos == ["いまの話の要点は?"])

    // What the agent still sends for the stopped input is not read
    rig.agent.answer("要点は予算です", call: 0, keeping: true)
    rig.agent.answer("日程です", call: 1, keeping: false)
    await rig.chat.settle()

    #expect(rig.turn(0).phase == .stopped)
    #expect(rig.turn(0).reply.answer == "要点は")
    #expect(rig.turn(1).phase == .finished)
    #expect(rig.notes.memos == ["いまの話の要点は?"])
    let exchanges = try await rig.records().compactMap { if case .exchange(let exchange) = $0 { exchange } else { nil } }
    #expect(exchanges.map(\.input) == ["次の議題は?"])
}

enum LiveChatBreakdown: CaseIterable, Sendable {
    case thrown, endedEarly, noAgent

    var reason: String {
        switch self {
        case .thrown: "接続に失敗しました"
        case .endedEarly: "応答が途中で終わりました"
        case .noAgent: "Claude Codeを使えません"
        }
    }
}

@Test(arguments: LiveChatBreakdown.allCases)
@MainActor func anInputTheAgentCannotAnswerIsKeptAsAMemoAndTheNextGoesOn(_ breakdown: LiveChatBreakdown) async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.agents.available = breakdown != .noAgent
    rig.send("質問です")
    rig.send("もう一つ")
    if breakdown != .noAgent {
        await waitUntil { rig.agents.made.first?.messages.count == 1 }
        rig.agent.emit(.text("途中"), call: 0)
        rig.agent.end(call: 0, throwing: breakdown == .thrown ? Failure() : nil)
        await waitUntil { rig.agent.messages.count == 2 }
        rig.agent.answer("はい", call: 1, keeping: false)
    }
    await rig.chat.settle()

    #expect(rig.turn(0).phase == .failed(breakdown.reason))
    #expect(rig.notes.memos.first == "質問です")
    #expect(rig.turn(1).phase == (breakdown == .noAgent ? .failed(breakdown.reason) : .finished))
    let records = try await rig.records()
    #expect(!records.contains { if case .exchange(let exchange) = $0 { exchange.input == "質問です" } else { false } })
}

@Test @MainActor func anInputSentWhileAnotherIsAnsweredWaitsItsTurn() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.send("一つ目")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.send("二つ目")

    // On disk at once, sent only once the first is answered
    await waitUntil { (try? await rig.records().count) == 2 }
    #expect(rig.turn(1).phase == .queued)
    #expect(rig.agent.messages.count == 1)

    rig.agent.answer("一つ目の回答", call: 0, keeping: false)
    await waitUntil { rig.agent.messages.count == 2 }
    #expect(rig.turn(0).phase == .finished)
    #expect(rig.turn(1).phase == .answering)
    rig.agent.answer("二つ目の回答", call: 1, keeping: false)
    await rig.chat.settle()

    #expect(rig.agents.made.count == 1)
    #expect(rig.chat.turns.map(\.reply.answer) == ["一つ目の回答", "二つ目の回答"])
}

@Test func permissionPromptsNameTheActionAndKeepUnknownToolsIdentifiable() {
    #expect(AgentToolCall.displayName("mcp__esa__read_post") == "esa の記事を読む")
    #expect(AgentToolCall.displayName("mcp__qmd__search") == "Obsidian を探す")
    #expect(AgentToolCall.displayName("mcp__docs__list_pages") == "docs: list_pages")
    #expect(AgentToolCall.displayName("Bash") == "Bash")
}

@Test @MainActor func aPageIsReadOncePerRecordingAndOneThatCouldNotBeReadIsTriedAgain() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.agents.unreadable = [gone]
    rig.send("\(spec) と \(gone) を見て")
    #expect(rig.turn(0).phase == .reading)
    await waitUntil { rig.agents.made.first?.messages.count == 1 }

    let first = try #require(rig.agent.messages.first)
    #expect(first.pages == [ChatPage(url: spec, title: "題", text: "本文 spec"), ChatPage(url: gone)])
    let reads = steps(rig.turn(0)).filter { $0.kind == .readPage }
    #expect(reads.map(\.target) == [spec.absoluteString, gone.absoluteString])
    #expect(reads.map(\.state) == [.done, .pageUnavailable(.unknown)])
    #expect(rig.turn(0).reply.sources == [AgentSource(title: "題", url: spec)])
    rig.agent.answer("読みました", call: 0, keeping: false)
    await waitUntil { rig.turn(0).phase == .finished }

    rig.send("\(spec) の続きと \(gone)")
    await waitUntil { rig.agent.messages.count == 2 }

    #expect(rig.agent.reads == [[spec, gone], [gone]])
    #expect(rig.agent.messages.last?.pages == [ChatPage(url: spec, title: "題", text: "本文 spec"), ChatPage(url: gone)])
    #expect(steps(rig.turn(1)).filter { $0.kind == .readPage }.map(\.target) == [gone.absoluteString])
    #expect(rig.turn(1).reply.sources == [AgentSource(title: "題", url: spec)])
    rig.agent.answer("はい", call: 1, keeping: false)
    await rig.chat.settle()
    guard case .exchange(let exchange) = try await rig.records().last else { Issue.record("no exchange"); return }
    #expect(exchange.pages == [ChatPage(url: spec, title: "題", text: "本文 spec"), ChatPage(url: gone)])
}

@Test @MainActor func aHerdrSourceResolvesOnlyTheMatchingReadAndStaysOutOfTheAnswerAndNotes() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.agents.unreadable = [spec, gone]
    rig.send("\(spec) と \(gone) の違いは？")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    let read = AgentSource(title: "仕様書", url: spec)
    rig.agent.emit(.source(read), call: 0)
    rig.agent.emit(.source(AgentSource(title: "別の題", url: spec)), call: 0)
    rig.agent.answer("一方は仕様書です。", call: 0, keeping: false)
    await rig.chat.settle()
    let turn = rig.turn(0)
    #expect(turn.reply.sources == [read])
    #expect(steps(turn).filter { $0.kind == .terminalRead }.map(\.target) == ["仕様書"])
    #expect(steps(turn).filter { $0.kind == .readPage }.map(\.target) == [gone.absoluteString])
    #expect(rig.notes.urls == [spec, gone])
    #expect(rig.notes.memos.isEmpty)
    guard case .exchange(let saved) = try await rig.records().last else { Issue.record("no exchange"); return }
    #expect(saved.answer == "一方は仕様書です。")
    #expect(saved.pages.allSatisfy { $0.text == nil })
}

@Test @MainActor func aMessageCarriesTheRecordingWithThisRecordingsExchanges() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    let lines = [LiveLine(track: .remote, start: 12, end: 14, text: "予算の話です"), LiveLine(track: .me, start: 3, end: 5, text: "始めます")]
    rig.snapshot = LiveChatSnapshot(startedAt: sentAt, lines: lines, outline: "## 話題\n- 予算")
    rig.send("予算は?")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }

    #expect(rig.agent.messages.first?.snapshot == rig.snapshot)
    #expect(rig.turn(0).basis == 12)
    rig.agent.answer("上限があります", call: 0, keeping: false)
    await waitUntil { rig.turn(0).phase == .finished }

    rig.send("日程は?")
    await waitUntil { rig.agent.messages.count == 2 }
    let saved = try await rig.records().compactMap { if case .exchange(let exchange) = $0 { exchange } else { nil } }
    #expect(saved.count == 1)
    #expect(rig.agent.messages.last?.snapshot.exchanges == saved)
    #expect(saved.first?.basis == 12)
    rig.agent.answer("来週です", call: 1, keeping: false)
    await rig.chat.settle()
}

@Test @MainActor func disconnectingKeepsEveryOpenInputAndTheNextInputMakesANewAgent() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.send("一つ目")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.send("二つ目")

    let first = rig.chat.disconnect()
    let reason = "Claude Codeとのチャットを終えました"
    // Cut before it returns: nothing in between can ask the agent again
    #expect(rig.chat.turns.map(\.phase) == [.failed(reason), .failed(reason)])
    await first.value
    await rig.chat.disconnect().value

    #expect(rig.notes.memos == ["一つ目", "二つ目"])
    #expect(rig.agent.shutdownCount == 1)
    #expect(rig.agent.messages.count == 1)

    rig.send("三つ目")
    await waitUntil { rig.agents.made.count == 2 && rig.agents.made[1].messages.count == 1 }
    #expect(rig.agents.made[1].messages.first?.input.text == "三つ目")
    rig.agents.made[1].answer("はい", call: 0, keeping: false)
    await rig.chat.settle()
    #expect(rig.chat.turns.count == 3)
}

@Test @MainActor func endingWaitsForTheNotesAndTheAgentThenForgetsTheRecording() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.agents.shutdownGate = Gate()
    rig.send("終わる前の質問")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.notes.gate = Gate()
    rig.chat.draft = "書きかけ"

    var ended = 0
    let first = Task { await rig.chat.end(); ended += 1 }
    let second = Task { await rig.chat.end(); ended += 1 }
    await waitUntil { rig.notes.gate.reached == 1 }
    // Nothing is sent once the recording is stopping
    rig.chat.send()
    #expect(rig.chat.turns.count == 1)
    #expect(ended == 0)
    rig.notes.gate.open()
    await waitUntil { rig.agent.shutdownCount == 1 }
    #expect(rig.notes.memos == ["終わる前の質問"])
    #expect(ended == 0)
    rig.agents.shutdownGate.open()
    await first.value
    await second.value

    #expect(ended == 2)
    #expect(rig.agent.shutdownCount == 1)
    #expect(rig.chat.ref == nil)
    #expect(rig.chat.turns.isEmpty)
    #expect(rig.chat.draft.isEmpty)
    let records = try await rig.records()

    // What the agent still sends after the end is not read, and nothing more is written
    rig.agent.answer("遅れた回答", call: 0, keeping: true)
    rig.send("終わった後")
    await rig.chat.settle()
    await rig.chat.end()
    #expect(try await rig.records() == records)
    #expect(rig.notes.memos == ["終わる前の質問"])
    #expect(rig.chat.turns.isEmpty)
}

@Test @MainActor func endingWaitsForAnAgentADisconnectIsStillShuttingDown() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.agents.shutdownGate = Gate()
    rig.send("同意を取り消す前の質問")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.chat.disconnect()
    await waitUntil { rig.agent.shutdownCount == 1 }

    var ended = false
    let ending = Task { await rig.chat.end(); ended = true }
    try await Task.sleep(for: .milliseconds(50))
    // The app would quit here with Claude Code still running
    #expect(!ended)
    rig.agents.shutdownGate.open()
    await ending.value
    #expect(ended)
    #expect(rig.chat.ref == nil)
}

@Test @MainActor func quittingDuringTheNextRecordingWaitsForTheLastRecordingsAgent() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.agents.shutdownGate = Gate()
    rig.send("前の録音の質問")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    let stopping = Task { await rig.chat.end() }
    await waitUntil { rig.agent.shutdownCount == 1 }
    let (next, lease) = try await rig.store.create(SessionDraft(title: "次の定例", remote: .allSystemAudio),
        mic: .mic(deviceUID: "mic", deviceName: "Mic", channel: nil, deviceChannels: 1), remote: .allSystemAudio,
        app: .init(version: "1", build: "1", os: "test"))
    defer { lease.release() }
    rig.chat.begin(next) { LiveChatSnapshot(startedAt: sentAt) }

    var ended = false
    let quitting = Task { await rig.chat.end(); ended = true }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!ended)
    rig.agents.shutdownGate.open()
    await quitting.value
    await stopping.value
    #expect(ended)
}

@Test @MainActor func everyLinkInALongInputIsKeptThoughOnlyTheFirstTenAreRead() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    let links = (1...12).map { URL(string: "https://example.com/page\($0)")! }
    rig.send(links.map(\.absoluteString).joined(separator: " ") + " を比べて")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }

    #expect(rig.agent.reads.first == Array(links.prefix(ChatURLs.limit)))
    await waitUntil { rig.notes.urls.count == 12 }
    #expect(rig.notes.urls == links)
    rig.agent.answer("比べました", call: 0, keeping: false)
    await rig.chat.settle()
}

@Test @MainActor func anInputThatCannotBeWrittenIsKeptAsAMemoWhateverTheAgentSays() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    try FileManager.default.removeItem(at: rig.ref.folder.url)
    rig.send("書き込めない時の入力")
    await waitUntil { rig.agents.made.first?.messages.count == 1 }
    rig.agent.answer("はい", call: 0, keeping: false)
    await rig.chat.settle()

    #expect(rig.turn(0).phase == .finished)
    #expect(rig.notes.memos == ["書き込めない時の入力"])
}

@Test @MainActor func aBlankDraftOrNoRecordingSendsNothing() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    rig.send("  \n ")
    #expect(rig.chat.turns.isEmpty)
    #expect(rig.chat.draft == "  \n ")

    let idle = LiveChat(store: rig.store, agent: { nil }, keep: { _, _ in true })
    idle.draft = "録音していない"
    idle.send()
    #expect(idle.turns.isEmpty)
    #expect(idle.draft == "録音していない")
}

@Test @MainActor func theRecordingHooksBeginTheChatOnceAndEndItWhenStopping() async throws {
    let rig = try await Rig(); defer { rig.cleanUp() }
    await rig.chat.end()
    var seenByEarlierHook: [SessionRef?] = []
    var hooks = RecordingController.Hooks()
    hooks.phaseChanged = { _ in seenByEarlierHook.append(rig.chat.ref) }
    hooks = hooks.chattingLive(with: rig.chat) { recording in { LiveChatSnapshot(startedAt: recording.startedAt) } }

    let recording = RecordingPhase.Recording(ref: rig.ref, startedAt: sentAt, health: .init(both: .waitingForAudio))
    hooks.phaseChanged(.recording(recording))
    #expect(rig.chat.ref == rig.ref)
    rig.send("最初の入力")
    // A track's health changing sends the phase again
    hooks.phaseChanged(.recording(.init(ref: rig.ref, startedAt: sentAt, health: .init(both: .live))))
    #expect(rig.chat.turns.count == 1)

    hooks.phaseChanged(.stopping(.init(ref: rig.ref, reason: .user)))
    await waitUntil { rig.chat.ref == nil }
    #expect(rig.notes.memos == ["最初の入力"])
    #expect(seenByEarlierHook == [nil, rig.ref, rig.ref])
}
