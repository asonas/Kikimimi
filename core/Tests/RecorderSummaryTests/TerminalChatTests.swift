import Foundation
import RecorderCore
import Testing
@testable import RecorderSummary

/// Stands in for the terminal app and the Claude Code in its terminal: records what it is asked, and answers each message
/// the way the test says, by writing the reply's file or not, and by what the terminal then looks like.
private final class FakeTerminal: TerminalControl, @unchecked Sendable {
    let app: TerminalApp
    enum Answer {
        /// The turn ends with this in the reply's file.
        case writes(String)
        /// The turn ends and no file is written.
        case writesNothing
        /// The terminal waits on the person.
        case blocks(String)
        /// The turn never ends.
        case hangs
        /// The terminal asks the person about this, and once it has been looked at that often, writes the reply.
        case asksThenWrites(String, looks: Int, String)
    }

    private let lock = NSLock()
    private let folder: URL
    private var answers: [Answer]
    private var current: TerminalState?
    private var asksTrust: Bool
    private let trustScreen: String
    private let reportsTrust: Bool
    /// How many presses the terminal loses, as Claude Code loses keys sent before it reads them.
    private var dropsKeys: Int
    /// What the terminal goes on to once it has been seen asking about the folder one more time after the answer.
    private var afterTrust: String?
    /// The reply a terminal that asks writes, how many looks it still asks for, and where.
    private var afterAsking: (text: String, looks: Int, file: String)?
    private(set) var calls: [String] = []
    private(set) var launches: [[String]] = []
    private(set) var sent: [String] = []

    init(app: TerminalApp, folder: URL, answers: [Answer], asksTrust: Bool = false, trustScreen: String = noFirstScreen, reportsTrust: Bool = true,
         dropsKeys: Int = 0) {
        self.app = app; self.folder = folder; self.answers = answers; self.asksTrust = asksTrust
        self.trustScreen = trustScreen; self.reportsTrust = reportsTrust; self.dropsKeys = dropsKeys
    }

    var log: [String] { lock.withLock { calls } }
    var started: [[String]] { lock.withLock { launches } }
    var messages: [String] { lock.withLock { sent } }

    func closeTerminal() { lock.withLock { current = nil } }

    private func take(_ instruction: String) {
        // The name of the file the instruction points at: inbox/NNN.md
        let name = instruction.components(separatedBy: "inbox/").last.map { String($0.prefix(6)) } ?? ""
        let turn = (current?.turn ?? 0) + 1
        switch answers.isEmpty ? .hangs : answers.removeFirst() {
        case .writes(let text):
            try? Data(text.utf8).write(to: folder.appendingPathComponent("outbox/\(name)"))
            current = TerminalState(status: "done", turn: turn)
        case .writesNothing:
            current = TerminalState(status: "done", turn: turn)
        case .blocks(let what):
            current = TerminalState(status: "blocked", message: what, turn: turn - 1)
        case .hangs:
            current = TerminalState(status: "working", turn: turn - 1)
        case .asksThenWrites(let what, let looks, let text):
            current = TerminalState(status: "blocked", message: what, turn: turn - 1)
            afterAsking = (text, looks, name)
        }
    }

    func run(name: String, folder: URL, argv: [String]) async throws {
        lock.withLock {
            calls.append("run")
            launches.append(argv)
            if asksTrust {
                current = reportsTrust ? TerminalState(status: "blocked", message: "trust this folder", turn: 0) : TerminalState()
            } else {
                current = TerminalState()
                take(argv.last ?? "")
            }
        }
    }

    func send(_ text: String, to name: String) async throws {
        lock.withLock {
            calls.append("send")
            sent.append(text)
            take(text)
        }
    }

    func terminal(_ name: String) async throws -> TerminalState? {
        lock.withLock {
            let seen = current
            if let asking = afterAsking {
                if asking.looks > 0 {
                    afterAsking = (asking.text, asking.looks - 1, asking.file)
                } else {
                    afterAsking = nil
                    try? Data(asking.text.utf8).write(to: folder.appendingPathComponent("outbox/\(asking.file)"))
                    current = TerminalState(status: "done", turn: (current?.turn ?? 0) + 1)
                }
            }
            if let instruction = afterTrust {
                afterTrust = nil
                current = TerminalState()
                take(instruction)
            }
            return seen
        }
    }

    func wait(for name: String, seconds: Int) async {}

    func press(_ keys: [String], in name: String) async throws {
        lock.withLock {
            calls.append("press " + keys.joined(separator: " "))
            guard asksTrust else { return }
            if dropsKeys > 0 { dropsKeys -= 1; return }
            asksTrust = false
            // The real terminal still says it is asked when it is looked at right after the keys
            afterTrust = launches.last?.last ?? ""
        }
    }

    func show(_ name: String) async { lock.withLock { calls.append("show") } }

    func screen(_ name: String) async -> String? { lock.withLock { asksTrust ? trustScreen : "> " } }

    /// Whether the terminal goes on asking after the stop key.
    var keepsAsking = false

    func interrupt(_ name: String) async {
        lock.withLock {
            calls.append("interrupt")
            if keepsAsking { return }
            if let terminal = current { current = TerminalState(status: "idle", turn: terminal.turn + 1) }
        }
    }

    func end(_ name: String) async { lock.withLock { calls.append("end"); current = nil } }
}

/// Claude Code 2.1.347, as `hc read` gave it.
private let noFirstScreen = """
 Accessing workspace:
 /tmp/chat
 Quick safety check: Is this a project you created or one you trust? (Like your own code, a well-known open source
 project, or work from your team). If not, take a moment to review what's in this folder first.
 Claude Code'll be able to read, edit, and execute files here.
 ❯ No, exit
   Yes, I trust this folder
 enter to confirm · esc to cancel
"""
private let yesFirstScreen = """
 Do you trust the files in this folder?
 /tmp/chat
 ❯ 1. Yes, proceed
   2. No, exit
 Enter to confirm · Esc to exit
"""

private let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
private let first = LiveLine(track: .remote, start: 10, end: 12, text: "金曜までにお願いします。")
private let second = LiveLine(track: .me, start: 20, end: 22, text: "わかりました。")

private func message(_ text: String, lines: [LiveLine]) -> LiveChatMessage {
    LiveChatMessage(input: LiveChatInput(text: text, at: startedAt.addingTimeInterval(40), clock: { 0 }), pages: [],
                    snapshot: LiveChatSnapshot(startedAt: startedAt, lines: lines))
}

private func events(_ stream: AsyncThrowingStream<AgentEvent, any Error>) async throws -> [AgentEvent] {
    var all: [AgentEvent] = []
    for try await event in stream { all.append(event) }
    return all
}

private struct Setup {
    let folder: URL
    let terminal: FakeTerminal
    let chat: TerminalChat

    init(_ answers: [FakeTerminal.Answer], asksTrust: Bool = false, trustScreen: String = noFirstScreen, reportsTrust: Bool = true,
         dropsKeys: Int = 0, turnTimeout: Duration = .seconds(5), model: String? = "sonnet",
         app: TerminalApp = .herdr) {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("herdr-chat-\(UUID().uuidString)")
        terminal = FakeTerminal(app: app, folder: folder, answers: answers, asksTrust: asksTrust, trustScreen: trustScreen, reportsTrust: reportsTrust,
                          dropsKeys: dropsKeys)
        chat = TerminalChat(model: model, claude: URL(fileURLWithPath: "/usr/local/bin/claude"), control: terminal, folder: folder,
                         pages: nil, turnTimeout: turnTimeout, poll: .milliseconds(5), trustSettle: .milliseconds(1),
                         trustRetry: .milliseconds(20), trustWait: .milliseconds(200))
    }

    func inbox(_ name: String) -> String {
        (try? String(contentsOf: folder.appendingPathComponent("inbox/\(name)"), encoding: .utf8)) ?? ""
    }
}

private let kept = "金曜です。[00:00:10]\n\n\(LiveChatReplyTail.heading)\n\(LiveChatReplyTail.keep)\n"
private let skipped = "相手です。\n\n\(LiveChatReplyTail.heading)\n\(LiveChatReplyTail.skip)\n"

@Suite struct TerminalChatTests {
    @Test func theFirstMessageStartsClaudeCodeInATerminalAndTheReplyIsReadFromItsFile() async throws {
        let setup = Setup([.writes(kept)])
        let got = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        #expect(got == [.text("金曜です。[00:00:10]"), .finished(AgentTurnEnd(model: "Herdr（sonnet）", keepsInput: true))])
        let argv = try #require(setup.terminal.started.first)
        #expect(argv.dropLast() == ["/usr/local/bin/claude", "--model", "sonnet", "--allowedTools=Edit(outbox/**)"])
        #expect(argv.last?.hasPrefix(LiveChatPrompt.system) == true)
        #expect(argv.last?.contains("inbox/001.md") == true)
        #expect(setup.inbox("001.md").contains("金曜までにお願いします。"))
        #expect(setup.inbox("001.md").contains("締め切りは？"))
        // A terminal a crashed app left under the same name is ended before the new one starts, and the new one is
        // shown in Herdr
        #expect(setup.terminal.log == ["end", "run", "show"])
        await setup.chat.shutdown()
    }

    @Test func theNextMessageGoesToTheSameTerminalWithOnlyWhatIsNew() async throws {
        let setup = Setup([.writes(kept), .writes(skipped)])
        _ = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        let got = try await events(setup.chat.reply(to: message("誰が言った？", lines: [first, second])))
        #expect(got == [.text("相手です。"), .finished(AgentTurnEnd(model: "Herdr（sonnet）", keepsInput: false))])
        #expect(setup.terminal.started.count == 1)
        #expect(setup.terminal.messages == [TerminalChatPrompt.next(file: "002.md")])
        #expect(setup.inbox("002.md").contains("わかりました。"))
        #expect(!setup.inbox("002.md").contains("金曜までにお願いします。"))
        await setup.chat.shutdown()
    }

    @Test func theQuestionAboutTheAppsOwnFolderIsAnswered() async throws {
        let setup = Setup([.writes(kept)], asksTrust: true)
        let got = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        #expect(got.first == .text("金曜です。[00:00:10]"))
        #expect(setup.terminal.log == ["end", "run", "show", "press down enter"])
        await setup.chat.shutdown()
    }

    /// Claude Code loses keys sent the moment the question shows, so the answer is sent again while the question stays.
    @Test func anAnswerTheTerminalLostIsSentAgain() async throws {
        let setup = Setup([.writes(kept)], asksTrust: true, dropsKeys: 1)
        let got = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        #expect(got.first == .text("金曜です。[00:00:10]"))
        #expect(setup.terminal.log == ["end", "run", "show", "press down enter", "press down enter"])
        await setup.chat.shutdown()
    }

    @Test func anAnswerLostEveryTimeLeavesTheQuestionToThePerson() async throws {
        let setup = Setup([.writes(kept)], asksTrust: true, dropsKeys: 9)
        await #expect(throws: TerminalChatError.blocked(.herdr, "trust this folder")) {
            _ = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        }
        #expect(setup.terminal.log.filter { $0.hasPrefix("press") }.count == 3)
        await setup.chat.shutdown()
    }

    @Test func theAnswerIsChosenWhereTheScreenShowsIt() async throws {
        let setup = Setup([.writes(kept)], asksTrust: true, trustScreen: yesFirstScreen)
        let got = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        #expect(got.first == .text("金曜です。[00:00:10]"))
        #expect(setup.terminal.log == ["end", "run", "show", "press enter"])
        await setup.chat.shutdown()
    }

    @Test func theQuestionIsAnsweredWhenTheTerminalReportsNothing() async throws {
        let setup = Setup([.writes(kept)], asksTrust: true, reportsTrust: false)
        let got = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        #expect(got.first == .text("金曜です。[00:00:10]"))
        #expect(setup.terminal.log == ["end", "run", "show", "press down enter"])
        await setup.chat.shutdown()
    }

    @Test func aQuestionTheScreenDoesNotShowIsLeftToThePerson() async throws {
        let setup = Setup([.writes(kept)], asksTrust: true, trustScreen: "Is this a folder you trust?\n  (y/n)")
        await #expect(throws: TerminalChatError.blocked(.herdr, "trust this folder")) {
            _ = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        }
        #expect(!setup.terminal.log.contains { $0.hasPrefix("press") })
        await setup.chat.shutdown()
    }

    @Test func trustQuestionKeysFollowTheChosenLine() {
        #expect(FolderTrustQuestion.keys(on: noFirstScreen) == ["down", "enter"])
        #expect(FolderTrustQuestion.keys(on: yesFirstScreen) == ["enter"])
        #expect(FolderTrustQuestion.keys(on: "   1. Yes, proceed\n ❯ 2. No, exit\n trust") == ["up", "enter"])
        #expect(FolderTrustQuestion.keys(on: "❯ Yes, allow Bash\n  No, and tell Claude what to do") == nil)
        #expect(FolderTrustQuestion.keys(on: "> ") == nil)
    }

    /// A tool Claude Code asks to use is the person's to allow in Herdr: the reply says so and waits for them.
    @Test func aQuestionInTheTerminalIsShownAndTheReplyWaitsForThePerson() async throws {
        let setup = Setup([.asksThenWrites("mcp__esa__read_post", looks: 3, kept)])
        let got = try await events(setup.chat.reply(to: message("この記事は？", lines: [first])))
        let row = AgentToolCall(id: "terminal-ask-0", kind: .terminalPermission(.herdr), target: "mcp__esa__read_post")
        #expect(got.prefix(2) == [.toolStarted(row), .toolEnded(id: "terminal-ask-0", failure: nil)])
        #expect(got.contains(.text("金曜です。[00:00:10]")))
        await setup.chat.shutdown()
    }

    @Test func aToolPromptRightAfterFolderTrustIsLeftToThePersonAndSourcesAreSeparate() async throws {
        let setup = Setup([.asksThenWrites("mcp__esa__read_post", looks: 3, """
            金曜です。

            ## 読んだ資料
            {"title":"予定","url":"https://example.org/posts/1"}

            ## 入力の扱い
            メモとして残す
            """)], asksTrust: true)
        let got = try await events(setup.chat.reply(to: message("この記事の締め切りは？", lines: [first])))
        let row = AgentToolCall(id: "terminal-ask-0", kind: .terminalPermission(.herdr), target: "mcp__esa__read_post")
        #expect(got == [.toolStarted(row), .toolEnded(id: row.id, failure: nil),
                        .source(AgentSource(title: "予定", url: URL(string: "https://example.org/posts/1"))),
                        .text("金曜です。"), .finished(AgentTurnEnd(model: "Herdr（sonnet）", keepsInput: true))])
        #expect(setup.terminal.log.filter { $0.hasPrefix("press") } == ["press down enter"])
        #expect(setup.terminal.started.first?.last?.contains(TerminalReply.instructions) == true)
        await setup.chat.shutdown()
    }

    @Test func aToolWhoseNameIncludesTrustStillWaitsForThePerson() async throws {
        let tool = "mcp__trusted_docs__read"
        let setup = Setup([.asksThenWrites(tool, looks: 1, skipped)])
        let got = try await events(setup.chat.reply(to: message("この記事は？", lines: [first])))
        #expect(got.first == .toolStarted(AgentToolCall(id: "terminal-ask-0", kind: .terminalPermission(.herdr), target: tool)))
        #expect(!setup.terminal.log.contains { $0.hasPrefix("press") })
        await setup.chat.shutdown()
    }

    @Test func aTerminalThatWaitsOnThePersonTooLongFailsTheReplyAndSaysWhy() async throws {
        let setup = Setup([.blocks("Bash")], turnTimeout: .milliseconds(200))
        var got: [AgentEvent] = []
        await #expect(throws: TerminalChatError.unanswered(.herdr, "Bash")) {
            for try await event in setup.chat.reply(to: message("締め切りは？", lines: [first])) { got.append(event) }
        }
        #expect(got.last == .toolEnded(id: "terminal-ask-0", failure: "時間内に答えがありませんでした"))
        #expect(!setup.terminal.log.contains { $0.hasPrefix("press") })
        await setup.chat.shutdown()
    }

    /// A message is pasted and followed by enter, which would answer a question that is still on the screen.
    @Test func aQuestionNobodyAnsweredIsTakenBackBeforeTheNextMessage() async throws {
        let setup = Setup([.blocks("Bash"), .writes(skipped)], turnTimeout: .milliseconds(200))
        await #expect(throws: TerminalChatError.unanswered(.herdr, "Bash")) {
            _ = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        }
        _ = try await events(setup.chat.reply(to: message("相手は？", lines: [first])))
        #expect(setup.terminal.log == ["end", "run", "show", "interrupt", "send"])
        await setup.chat.shutdown()
    }

    @Test func nothingIsSentToATerminalThatStillAsks() async throws {
        let setup = Setup([.blocks("Bash"), .writes(skipped)], turnTimeout: .milliseconds(200))
        setup.terminal.keepsAsking = true
        await #expect(throws: TerminalChatError.unanswered(.herdr, "Bash")) {
            _ = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        }
        await #expect(throws: TerminalChatError.blocked(.herdr, "Bash")) {
            _ = try await events(setup.chat.reply(to: message("相手は？", lines: [first])))
        }
        #expect(setup.terminal.messages.isEmpty)
        // The person answers in the terminal, and the same terminal goes on with everything given again
        setup.terminal.keepsAsking = false
        await setup.terminal.interrupt(TerminalChat.terminalName)
        _ = try await events(setup.chat.reply(to: message("決定は？", lines: [first])))
        #expect(setup.terminal.messages.count == 1)
        #expect(setup.terminal.started.count == 1)
        #expect(setup.inbox("002.md").contains("金曜までにお願いします。"))
        await setup.chat.shutdown()
    }

    @Test func aTurnThatWritesNoReplyFails() async throws {
        let setup = Setup([.writesNothing])
        await #expect(throws: TerminalChatError.noAnswer(.herdr)) {
            _ = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        }
        await setup.chat.shutdown()
    }

    @Test func aReplyThatTakesTooLongIsInterruptedAndTheNextMessageGivesEverythingAgain() async throws {
        let setup = Setup([.hangs, .writes(skipped)], turnTimeout: .milliseconds(60))
        await #expect(throws: TerminalChatError.timedOut(.herdr)) {
            _ = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        }
        #expect(setup.terminal.log.last == "interrupt")
        _ = try await events(setup.chat.reply(to: message("誰が言った？", lines: [first, second])))
        #expect(setup.terminal.started.count == 1)
        #expect(setup.inbox("002.md").contains("金曜までにお願いします。"))
        await setup.chat.shutdown()
    }

    @Test func aStoppedReplyIsInterrupted() async throws {
        let setup = Setup([.hangs])
        let stream = setup.chat.reply(to: message("締め切りは？", lines: [first]))
        let reading = Task { try await events(stream) }
        while !setup.terminal.log.contains("run") { try await Task.sleep(for: .milliseconds(5)) }
        reading.cancel()
        _ = await reading.result
        while !setup.terminal.log.contains("interrupt") { try await Task.sleep(for: .milliseconds(5)) }
        await setup.chat.shutdown()
    }

    @Test func aTerminalThePersonClosedIsStartedAgainAndGivenEverything() async throws {
        let setup = Setup([.writes(kept), .writes(skipped)])
        _ = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        setup.terminal.closeTerminal()
        _ = try await events(setup.chat.reply(to: message("誰が言った？", lines: [first, second])))
        #expect(setup.terminal.started.count == 2)
        #expect(setup.terminal.started.last?.last?.contains("inbox/001.md") == true)
        #expect(setup.inbox("001.md").contains("金曜までにお願いします。"))
        #expect(setup.inbox("001.md").contains("誰が言った？"))
        await setup.chat.shutdown()
    }

    @Test func shuttingDownEndsTheTerminalAndRemovesWhatTheRecordingSaid() async throws {
        let setup = Setup([.writes(kept)])
        _ = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        await setup.chat.shutdown()
        #expect(setup.terminal.log.last == "end")
        #expect(!FileManager.default.fileExists(atPath: setup.folder.path))
        await #expect(throws: TerminalChatError.ended(.herdr)) {
            _ = try await events(setup.chat.reply(to: message("もう一度", lines: [first])))
        }
    }

    @Test func withNoModelChosenClaudeCodeStartsWithItsOwn() async throws {
        let setup = Setup([.writes(kept)], model: nil)
        let got = try await events(setup.chat.reply(to: message("締め切りは？", lines: [first])))
        #expect(got.last == .finished(AgentTurnEnd(model: "Herdr", keepsInput: true)))
        #expect(setup.terminal.started.first?.dropLast() == ["/usr/local/bin/claude", "--allowedTools=Edit(outbox/**)"])
        await setup.chat.shutdown()
    }

    @Test(arguments: [("fable", "fable"), (" claude-opus-5-5 ", "claude-opus-5-5"), ("sonnet[1m]", "sonnet[1m]")])
    func aModelsNameBecomesTheArgument(stored: String, argument: String) {
        #expect(TerminalModel.argument(stored) == argument)
    }

    @Test(arguments: [nil, "", "  ", "--dangerously-skip-permissions", "opus --resume", "opus\n--x", String(repeating: "a", count: 81)])
    func whatIsNotAModelsNameNamesNothing(stored: String?) {
        #expect(TerminalModel.argument(stored) == nil)
    }

    /// herdr-app is given the terminal's address, which `hc get` says.
    @Test func theAddressOfATerminalIsRead() {
        #expect(HerdrCLI.address(from: Data(#"{"address":"t6j","name":"kikimimi-chat","state":"live"}"#.utf8)) == "t6j")
        #expect(HerdrCLI.address(from: Data(#"{"error":{"kind":"not_found"}}"#.utf8)) == nil)
    }

    @Test func whatHcSaysOfATerminalIsRead() {
        let live = Data(#"{"address":"t1","state":"live","status":{"app":"claude-code","kind":"permission","msg":"trust this folder","state":"blocked"},"turn":2}"#.utf8)
        #expect(HerdrCLI.terminal(from: live) == TerminalState(isLive: true, status: "blocked", message: "trust this folder", turn: 2))
        let booting = Data(#"{"address":"t1","state":"live","status":null,"turn":0}"#.utf8)
        #expect(HerdrCLI.terminal(from: booting) == TerminalState())
        #expect(HerdrCLI.terminal(from: Data(#"{"error":{"kind":"not_found"}}"#.utf8)) == nil)
    }

    @Test func aSettingsBlobFromBeforeTheChoiceRunsTheChatInTheApp() throws {
        var settings = Settings()
        #expect(settings.liveChatHost == .headless)
        #expect(settings.liveChatTerminalModel == nil)
        settings.liveChatHost = .herdr
        settings.liveChatTerminalModel = "fable"
        let read = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        #expect(read.liveChatHost == .herdr)
        #expect(read.liveChatTerminalModel == "fable")
    }

    @Test func aPendingChatOpensTheTerminalsTabWithoutAnswering() {
        let output = Data(#"{"address":"t6j","name":"kikimimi-chat","state":"live","status":{"state":"blocked","msg":"mcp__esa__read_post"}}"#.utf8)
        #expect(HerdrCLI.focusArguments(from: output) == ["do", "agent.focus", "--terminal", "t6j"])
    }

    @Test(arguments: [
        #"{"address":"t6j","state":"live","status":{"state":"working"}}"#,
        #"{"address":"t6j","state":"exited","status":{"state":"blocked"}}"#,
        #"{"address":"t6j","state":"live","status":null}"#,
        #"{"address":"  ","state":"live","status":{"state":"blocked"}}"#,
        #"{"state":"live","status":{"state":"blocked"}}"#,
        #"{"error":{"kind":"not_found"}}"#,
    ])
    func focusRequiresALiveBlockedTerminalWithAnAddress(_ output: String) {
        #expect(HerdrCLI.focusArguments(from: Data(output.utf8)) == nil)
    }
}
