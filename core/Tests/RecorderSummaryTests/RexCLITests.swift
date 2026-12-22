import Foundation
import RecorderCore
import Testing
@testable import RecorderSummary

@Suite struct RexCLITests {
    private let running = Data(#"{"last_exit":null,"foreground":{"pid":1,"name":"claude"}}"#.utf8)

    @Test func theProgramsOwnRecordIsTheTerminalsStatus() {
        let status = Data(#"{"records":[{"state":"blocked","kind":"permission","app":"claude-code","msg":"Bash","updated_at":"2026-12-22T11:10:14+09:00"},{"id":"task/1","state":"working","updated_at":"2026-12-22T11:10:14+09:00"}]}"#.utf8)
        #expect(RexCLI.terminal(status: status, process: running) == TerminalState(status: "blocked", message: "Bash"))
        let booting = Data(#"{"records":[]}"#.utf8)
        #expect(RexCLI.terminal(status: booting, process: running) == TerminalState())
    }

    /// Rex keeps the tab of a program that failed at once, with the status it last reported, if any.
    @Test func aTabWhoseProgramHasEndedIsNotLive() {
        let ended = Data(#"{"last_exit":{"exit_code":3,"error":"exit status 3"}}"#.utf8)
        #expect(RexCLI.terminal(status: Data(#"{"records":[]}"#.utf8), process: ended)?.isLive == false)
    }

    @Test func aTurnEndsWhenWorkComesToRestAndNotWhileItWaitsOnThePerson() {
        var turns = RexCLI.TurnCounter()
        // Starting, the folder question, at rest before the first message is read
        #expect([nil, "blocked", "idle"].map { turns.count($0) } == [0, 0, 0])
        #expect(["working", "blocked", "working", "done", "done"].map { turns.count($0) } == [0, 0, 0, 1, 1])
        #expect(["working", "idle"].map { turns.count($0) } == [1, 2])
    }

    @Test func onlyTheBlocksWithTheChatsLabelAreFound() {
        let output = Data(#"{"blocks":[{"block_id":"block:1","label":"shell"},{"block_id":"block:2","label":"kikimimi-chat"},{"block_id":"block:3"}]}"#.utf8)
        #expect(RexCLI.blocks(named: "kikimimi-chat", in: "session:1", from: output) == [.init(session: "session:1", id: "block:2")])
    }

    @Test func theTabOpensInTheSessionTheAppOnThisMacShows() {
        let output = Data(#"""
            {"clients":[
              {"client_id":"client:0","principal":{"transport":"unix"}},
              {"info":{"kind":"cli"},"principal":{"transport":"unix"},"session_ids":["session:cli"]},
              {"info":{"kind":"app"},"principal":{"transport":"tailscale"},"session_ids":["session:phone"]},
              {"info":{"kind":"app"},"principal":{"transport":"unix"},"session_ids":["session:mac"]}
            ]}
            """#.utf8)
        #expect(RexCLI.openSession(from: output) == "session:mac")
        #expect(RexCLI.openSession(from: Data(#"{"clients":[]}"#.utf8)) == nil)
    }

    @Test func theUsersOwnRexServerIsPreferredToTheOneInTheApp() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let all = RexLocator.candidates(home: home).map(\.path)
        #expect(RexLocator.find(home: home, isExecutable: { _ in true })?.path == all.first)
        #expect(RexLocator.find(home: home, isExecutable: { $0 == all.last })?.path == all.last)
        #expect(RexLocator.find(home: home, isExecutable: { _ in false }) == nil)
    }
}
