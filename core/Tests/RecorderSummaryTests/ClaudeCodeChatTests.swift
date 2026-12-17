import Foundation
import RecorderCore
import Testing
@testable import RecorderSummary

/// Stands in for claude: records what is written to it, and says what the test tells it to.
private final class FakeProcess: ChatProcess, @unchecked Sendable {
    let lines: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var lines_: [Data] = []
    private var exited = false
    private var inputClosed = false
    private var closes = 0
    private var terminations = 0

    init() { (lines, output) = AsyncStream<Data>.makeStream() }

    var written: [Data] { lock.withLock { lines_ } }
    var closeCount: Int { lock.withLock { closes } }
    var terminateCount: Int { lock.withLock { terminations } }
    var hasExited: Bool { lock.withLock { exited } }

    func write(_ line: Data) throws {
        try lock.withLock {
            guard !exited, !inputClosed else { throw StreamingProcessError.inputClosed }
            lines_.append(line)
        }
    }

    /// claude ends once its input is closed.
    func closeInput() {
        lock.withLock { closes += 1; inputClosed = true }
        exit()
    }

    func waitForExit(timeout: Duration) async -> Bool { hasExited }

    func terminate(grace: Duration) async {
        lock.withLock { terminations += 1 }
        exit()
    }

    func exit() {
        lock.withLock { exited = true }
        output.finish()
    }

    func say(_ lines: String...) { for line in lines { output.yield(Data(line.utf8)) } }
}

private final class Launches: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [FakeProcess] = []
    var processes: [FakeProcess] { lock.withLock { made } }
    var count: Int { processes.count }
    var last: FakeProcess { processes.last! }
    /// What the newest process was sent; nothing before the first starts.
    var written: [Data] { processes.last?.written ?? [] }
    func make() -> FakeProcess {
        let process = FakeProcess()
        lock.withLock { made.append(process) }
        return process
    }
}

private func chat(_ launches: Launches, turnTimeout: Duration = .seconds(30), pages: (any ReferenceReading)? = nil) -> ClaudeCodeChat {
    ClaudeCodeChat(pages: pages, turnTimeout: turnTimeout, interruptWait: .milliseconds(150), exitWait: .milliseconds(150)) {
        launches.make()
    }
}

private struct Outcome: Sendable {
    var events: [AgentEvent] = []
    var error: (any Error)?
    var text: String { events.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined() }
}

private func consume(_ stream: AsyncThrowingStream<AgentEvent, any Error>) -> Task<Outcome, Never> {
    Task {
        var outcome = Outcome()
        do { for try await event in stream { outcome.events.append(event) } } catch { outcome.error = error }
        return outcome
    }
}

private func eventually(_ condition: @Sendable () -> Bool) async -> Bool {
    for _ in 0..<400 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

private func json(_ line: Data) -> [String: Any]? { try? JSONSerialization.jsonObject(with: line) as? [String: Any] }
private func content(_ line: Data) -> String? { (json(line)?["message"] as? [String: Any])?["content"] as? String }
/// `{"type":"control_request","request_id":"<id>","request":{"subtype":"interrupt"}}` and nothing more, as claude reads it.
private func isInterrupt(_ line: Data) -> Bool {
    guard let object = json(line), Set(object.keys) == ["type", "request_id", "request"],
          let request = object["request"] as? [String: Any], let id = object["request_id"] as? String else { return false }
    return object["type"] as? String == "control_request" && !id.isEmpty && request.count == 1
        && request["subtype"] as? String == "interrupt"
}

// Lines as claude writes them, cut down to what the parser reads
private let initLine = #"{"type":"system","subtype":"init","model":"claude-sonnet-5-5","tools":[]}"#
private func textDelta(_ text: String) -> String {
    let escaped = text.replacingOccurrences(of: "\n", with: "\\n")
    return #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(escaped)"}},"api_message_id":"m1"}"#
}
private let success = #"{"type":"result","subtype":"success","is_error":false,"result":"","terminal_reason":"completed"}"#
private let aborted = #"{"type":"result","subtype":"error_during_execution","is_error":true,"result":null,"terminal_reason":"aborted_streaming"}"#

private let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
private let earlier = LiveChatExchange(id: UUID(), input: "担当は？", askedAt: startedAt, answeredAt: startedAt, answer: "田中さんです。",
                                       basis: nil, pages: [], keptInput: false, model: "claude-sonnet-5-5")

private let memo = SessionNote(kind: .memo("見積もりは別途"), at: startedAt.addingTimeInterval(30), clock: { 0 })

private func snapshot(_ lines: [LiveLine], exchanges: [LiveChatExchange] = [earlier]) -> LiveChatSnapshot {
    LiveChatSnapshot(startedAt: startedAt, lines: lines, outline: "- 締め切りは金曜",
                     notes: [memo],
                     exchanges: exchanges)
}

private let first = LiveLine(track: .remote, start: 10, end: 12, text: "金曜までにお願いします。")
private let second = LiveLine(track: .me, start: 20, end: 22, text: "わかりました。")

private func message(_ text: String, _ snapshot: LiveChatSnapshot) -> LiveChatMessage {
    LiveChatMessage(input: LiveChatInput(text: text, at: startedAt.addingTimeInterval(40), clock: { 0 }), pages: [], snapshot: snapshot)
}

/// What a process that has been given nothing yet is sent for `message`.
private func everything(_ message: LiveChatMessage) -> String {
    let snapshot = message.snapshot
    return LiveChatPrompt.message(LiveChatDelta(lines: snapshot.lines, outline: snapshot.outline, notes: snapshot.notes,
                                                history: snapshot.exchanges),
                                  input: message.input, pages: message.pages, snapshot: snapshot)
}

@Test func claudeCodeGetsNoToolsNoneOfTheUsersSettingsAndMessagesOnStandardInput() {
    #expect(ClaudeCodeChat.arguments(model: .opus) == [
        "-p", "--model", "opus", "--tools", "", "--safe-mode", "--strict-mcp-config", "--setting-sources", "",
        "--no-session-persistence", "--permission-prompts", "none", "--system-prompt", LiveChatPrompt.system,
        "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
    ])
}

@Test func aMessageGoesInAsOneUserLineOfJSON() async throws {
    let launches = Launches()
    let agent = chat(launches)
    let sent = message("締め切りは？\n担当も知りたい", snapshot([first]))
    let reply = consume(agent.reply(to: sent))
    #expect(await eventually { launches.count == 1 && launches.written.count == 1 })
    let line = try #require(launches.written.first)

    #expect(!line.contains(0x0A), "one line, whatever the message holds")
    let object = try #require(json(line))
    #expect(Set(object.keys) == ["type", "message"])
    #expect(object["type"] as? String == "user")
    let body = try #require(object["message"] as? [String: Any])
    #expect(Set(body.keys) == ["role", "content"])
    #expect(body["role"] as? String == "user")
    #expect(body["content"] as? String == everything(sent))

    launches.last.say(success)
    #expect(await reply.value.error == nil)
}

@Test func aReplyStreamsInOrderHidesTheSectionAndEndsWithTheJudgement() async throws {
    let launches = Launches()
    let agent = chat(launches)
    let reply = consume(agent.reply(to: message("田中さんが担当", snapshot([first]))))
    #expect(await eventually { launches.count == 1 && launches.written.count == 1 })
    launches.last.say(
        initLine,
        #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}},"api_message_id":"m1"}"#,
        #"{"type":"stream_event","event":{"type":"content_block_stop","index":0},"api_message_id":"m1"}"#,
        textDelta("承知しました。"),
        textDelta("担当は田中さんですね。\n\n## 入力"),
        textDelta("の扱い\nメモとして残す"),
        success)
    let outcome = await reply.value
    #expect(outcome.error == nil)
    #expect(outcome.events == [.thinkingStarted, .thinkingEnded, .text("承知しました。"), .text("担当は田中さんですね。"),
                               .finished(AgentTurnEnd(model: "claude-sonnet-5-5", keepsInput: true))])

    let next = message("締め切りは？", snapshot([first, second]))
    let again = consume(agent.reply(to: next))
    #expect(await eventually { launches.written.count == 2 })
    #expect(content(launches.written[1])
            == LiveChatPrompt.message(LiveChatDelta(lines: [second]), input: next.input, pages: [], snapshot: next.snapshot),
            "the same process is given only what is new to it")
    launches.last.say(textDelta("金曜です。\n## 入力の扱い\n残さない"), success)
    let secondOutcome = await again.value
    #expect(secondOutcome.events.last == .finished(AgentTurnEnd(model: nil, keepsInput: false)))
    #expect(secondOutcome.text == "金曜です。")
    #expect(launches.count == 1)
}

@Test func aLastLineHeldBackWhileStreamingShowsOnceTheReplyIsOver() async throws {
    let launches = Launches()
    let agent = chat(launches)
    let reply = consume(agent.reply(to: message("見出しは？", snapshot([first]))))
    #expect(await eventually { launches.written.count == 1 })
    launches.last.say(textDelta("答え\n##"), success)
    let outcome = await reply.value
    #expect(outcome.text == "答え\n##")
    #expect(outcome.events.last == .finished(AgentTurnEnd(model: nil, keepsInput: false)))
}

@Test func aStoppedReplyIsInterruptedAndItsLateResultNeverEndsTheNextReply() async throws {
    let launches = Launches()
    let agent = chat(launches)
    let stopped = consume(agent.reply(to: message("長い質問", snapshot([first]))))
    #expect(await eventually { launches.count == 1 && launches.written.count == 1 })
    let process = launches.last
    process.say(textDelta("途中まで"))
    stopped.cancel()
    #expect(await eventually { process.written.count == 2 })
    #expect(isInterrupt(process.written[1]))

    let next = consume(agent.reply(to: message("次の質問", snapshot([first]))))
    try await Task.sleep(for: .milliseconds(50))
    #expect(process.written.count == 2, "the next message waits for the stopped reply's result")
    process.say(aborted)
    #expect(await eventually { process.written.count == 3 })
    process.say(textDelta("次の答え"), success)

    let outcome = await next.value
    #expect(outcome.error == nil)
    #expect(outcome.text == "次の答え")
    #expect(outcome.events.last == .finished(AgentTurnEnd(model: nil, keepsInput: false)))
    #expect(launches.count == 1)
    #expect(process.terminateCount == 0)
}

@Test func aProcessThatDoesNotConfirmTheInterruptIsEndedAndTheNextReplyStartsAgainWithEverything() async throws {
    let launches = Launches()
    let agent = chat(launches)
    let stopped = consume(agent.reply(to: message("長い質問", snapshot([first]))))
    #expect(await eventually { launches.count == 1 && launches.written.count == 1 })
    let process = launches.last
    stopped.cancel()
    #expect(await eventually { process.terminateCount == 1 })
    #expect(isInterrupt(process.written[1]))

    let next = message("次の質問", snapshot([first, second]))
    let reply = consume(agent.reply(to: next))
    #expect(await eventually { launches.count == 2 && launches.written.count == 1 })
    #expect(content(launches.written[0]) == everything(next))
    launches.last.say(success)
    #expect(await reply.value.error == nil)
}

@Test func aProcessThatEndsMidReplyFailsItAndTheNextReplyStartsAgainWithEverything() async throws {
    let launches = Launches()
    let agent = chat(launches)
    let broken = consume(agent.reply(to: message("質問", snapshot([first]))))
    #expect(await eventually { launches.count == 1 && launches.written.count == 1 })
    launches.last.say(textDelta("途中"))
    launches.last.exit()
    #expect(await broken.value.error as? ClaudeCodeChatError == .ended)

    let next = message("もう一度", snapshot([first, second]))
    let reply = consume(agent.reply(to: next))
    #expect(await eventually { launches.count == 2 && launches.written.count == 1 })
    #expect(content(launches.written[0]) == everything(next))
    launches.last.say(success)
    #expect(await reply.value.error == nil)
}

@Test func aProcessThatEndedBetweenRepliesIsStartedAgain() async throws {
    let launches = Launches()
    let agent = chat(launches)
    let answered = consume(agent.reply(to: message("質問", snapshot([first]))))
    #expect(await eventually { launches.written.count == 1 })
    launches.last.say(success)
    #expect(await answered.value.error == nil)
    launches.last.exit()

    let next = message("次", snapshot([first, second]))
    let reply = consume(agent.reply(to: next))
    #expect(await eventually { launches.count == 2 && launches.written.count == 1 })
    #expect(content(launches.written[0]) == everything(next))
    launches.last.say(success)
    #expect(await reply.value.error == nil)
}

@Test func aReplyWithNoResultInTimeIsInterruptedAndTimesOut() async throws {
    let launches = Launches()
    let agent = chat(launches, turnTimeout: .milliseconds(100))
    let reply = consume(agent.reply(to: message("質問", snapshot([first]))))
    #expect(await eventually { launches.written.count == 1 })
    let outcome = await reply.value
    #expect(outcome.error as? ClaudeCodeChatError == .timedOut)
    #expect(outcome.error?.localizedDescription == "Claude Codeの応答が時間内に終わりませんでした")
    #expect(await eventually { launches.written.count == 2 })
    #expect(isInterrupt(launches.written[1]))
}

@Test func anErrorClaudeCodeReportsFailsTheReplyAndKeepsTheProcess() async throws {
    let launches = Launches()
    let agent = chat(launches)
    let failed = consume(agent.reply(to: message("質問", snapshot([first]))))
    #expect(await eventually { launches.written.count == 1 })
    launches.last.say(#"{"type":"result","subtype":"success","is_error":true,"result":"API Error: 529 Overloaded"}"#)
    let error = await failed.value.error
    #expect(error as? ClaudeCodeChatError == .reported("API Error: 529 Overloaded"))
    #expect(error?.localizedDescription == "Claude Codeが答えられませんでした（API Error: 529 Overloaded）")

    let next = consume(agent.reply(to: message("もう一度", snapshot([first]))))
    #expect(await eventually { launches.written.count == 2 })
    launches.last.say(success)
    #expect(await next.value.error == nil)
    #expect(launches.count == 1)
}

@Test func shutdownClosesTheInputEndsTheReplyInFlightAndIsSafeToRepeat() async throws {
    let launches = Launches()
    let agent = chat(launches)
    let inFlight = consume(agent.reply(to: message("質問", snapshot([first]))))
    #expect(await eventually { launches.written.count == 1 })
    let process = launches.last

    async let one: Void = agent.shutdown()
    async let two: Void = agent.shutdown()
    _ = await (one, two)
    await agent.shutdown()

    #expect(await inFlight.value.error as? ClaudeCodeChatError == .ended)
    #expect(process.closeCount == 1)
    #expect(process.hasExited)
    #expect(process.terminateCount == 0, "claude ends on its own once its input is closed")

    let late = await consume(agent.reply(to: message("後から", snapshot([first])))).value
    #expect(late.error as? ClaudeCodeChatError == .ended)
    #expect(launches.count == 1, "a reply after shutdown never starts Claude Code again")
}

@Test func aProgramThatCannotStartFailsTheReply() async {
    let agent = ClaudeCodeChat(pages: nil, turnTimeout: .seconds(5)) { throw StreamingProcessError.launchFailed }
    let outcome = await consume(agent.reply(to: message("質問", snapshot([first])))).value
    #expect(outcome.error as? ClaudeCodeChatError == .launchFailed)
    #expect(outcome.error?.localizedDescription == "Claude Codeを起動できませんでした")
}

private struct Reader: ReferenceReading {
    func fetch(_ urls: [URL]) async throws -> [ReferencePage] {
        ReferenceURLs.distinct(urls).map {
            $0.path == "/plan" ? ReferencePage(url: $0, title: "計画", text: "12月から") : ReferencePage(url: $0, failure: .loginRequired)
        }
    }
}

@Test func pagesComeFromTheReaderOnePerLinkInOrder() async throws {
    let plan = URL(string: "https://example.com/plan")!, closed = URL(string: "https://example.com/closed")!
    let launches = Launches()
    #expect(try await chat(launches, pages: Reader()).read([closed, plan]) == [
        ChatPage(url: closed, failure: .loginRequired), ChatPage(url: plan, title: "計画", text: "12月から")
    ])
    #expect(try await chat(launches, pages: nil).read([plan]) == [ChatPage(url: plan, failure: .disabled)])
    #expect(launches.count == 0, "reading a page never starts Claude Code")
}

@Test func aScriptThatSpeaksLikeClaudeAnswersTwoMessagesInOneProcessAndEndsWhenItsInputCloses() async throws {
    // Reads a line, answers it, and ends at the end of its input, as claude -p --input-format stream-json does
    let script = #"""
        while IFS= read -r line; do
          printf '%s\n' '{"type":"system","subtype":"init","model":"claude-haiku-5-5"}'
          printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"はい。\n\n## 入力の扱い\n残さない"}},"api_message_id":"m1"}'
          printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"はい。"}'
        done
        """#
    let agent = ClaudeCodeChat(pages: nil, turnTimeout: .seconds(10), exitWait: .seconds(2)) {
        try StreamingProcess(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], environment: [:],
                             workingDirectory: FileManager.default.temporaryDirectory)
    }
    for question in ["一つ目", "二つ目"] {
        let outcome = await consume(agent.reply(to: message(question, snapshot([first])))).value
        #expect(outcome.error == nil)
        #expect(outcome.events == [.text("はい。"), .finished(AgentTurnEnd(model: "claude-haiku-5-5", keepsInput: false))])
    }
    let started = ContinuousClock.now
    await agent.shutdown()
    #expect(ContinuousClock.now - started < .milliseconds(1500), "it ended when its input closed, before any signal")
}
