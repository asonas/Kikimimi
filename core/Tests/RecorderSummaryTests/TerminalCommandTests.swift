import Foundation
import RecorderCore
import Testing
@testable import RecorderSummary

/// `hc` in a folder of its own, whose `hung` command never returns.
private struct HungHerdr {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var command: HerdrCLI { HerdrCLI(executable: folder.appendingPathComponent("hc"), limit: .milliseconds(200)) }

    init(hung: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            if [ "$1" = "\(hung)" ]; then exec sleep 60; fi
            if [ "$1" = get ]; then echo '{"state":"live","status":{"state":"working"},"turn":0}'; fi
            """
        let file = folder.appendingPathComponent("hc")
        try Data(script.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

@Suite struct TerminalCommandTests {
    @Test func aCommandThatNeverReturnsIsEnded() async {
        await #expect(throws: ChildProcessError.timedOut) {
            _ = try await TerminalCommand.run(URL(fileURLWithPath: "/bin/sleep"), ["60"], limit: .milliseconds(100))
        }
    }

    @Test func whatACommandWritesIsReadPastWhatAPipeHolds() async throws {
        let (status, output) = try await TerminalCommand.run(URL(fileURLWithPath: "/usr/bin/head"), ["-c", "300000", "/dev/zero"])
        #expect(status == 0)
        #expect(output.count == 300_000)
    }

    /// Whichever command hangs, the reply ends with an error and the chat can be ended.
    @Test(.timeLimit(.minutes(1)), arguments: ["kill", "run", "get", "wait", "interrupt"])
    func aHungCommandNeitherHoldsUpTheReplyNorTheEnd(_ hung: String) async throws {
        let herdr = try HungHerdr(hung: hung); defer { herdr.remove() }
        let chat = TerminalChat(model: nil, claude: URL(fileURLWithPath: "/x/claude"), control: herdr.command,
                                folder: herdr.folder.appendingPathComponent("chat"), pages: nil,
                                turnTimeout: .milliseconds(300), poll: .milliseconds(20))
        let message = LiveChatMessage(input: LiveChatInput(text: "締め切りは？"), pages: [], snapshot: LiveChatSnapshot(startedAt: Date()))
        await #expect(throws: TerminalChatError.self) { for try await _ in chat.reply(to: message) {} }
        await chat.shutdown()
    }

    /// Quitting ends the command a reply waits on, rather than waiting for its limit.
    @Test(.timeLimit(.minutes(1))) func endingTheChatDoesNotWaitForAHungCommand() async throws {
        let herdr = try HungHerdr(hung: "run"); defer { herdr.remove() }
        let control = HerdrCLI(executable: herdr.folder.appendingPathComponent("hc"), limit: .seconds(40))
        let chat = TerminalChat(model: nil, claude: URL(fileURLWithPath: "/x/claude"), control: control,
                                folder: herdr.folder.appendingPathComponent("chat"), pages: nil)
        let message = LiveChatMessage(input: LiveChatInput(text: "締め切りは？"), pages: [], snapshot: LiveChatSnapshot(startedAt: Date()))
        let reply = Task { for try await _ in chat.reply(to: message) {} }
        try await Task.sleep(for: .milliseconds(500))
        let started = ContinuousClock.now
        await chat.shutdown()
        #expect(ContinuousClock.now - started < .seconds(5))
        await #expect(throws: TerminalChatError.self) { try await reply.value }
    }
}
