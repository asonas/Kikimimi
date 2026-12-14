import Foundation
import Testing
@testable import RecorderCore

private let start = Date(timeIntervalSince1970: 9_000)

private func reply(_ events: [(AgentEvent, Double)]) -> AgentReply {
    var reply = AgentReply()
    for (event, seconds) in events { reply.apply(event, at: start.addingTimeInterval(seconds)) }
    return reply
}

@Test func thinkingLastsFromItsStartToItsEnd() {
    let thought = reply([(.thinkingStarted, 0), (.thinkingText(""), 1), (.thinkingEnded, 4), (.text("答えです"), 5)])

    #expect(thought.blocks == [.thinking(AgentThinking(startedAt: start, endedAt: start.addingTimeInterval(4))), .text("答えです")])
}

@Test func thinkingTheStreamNeverClosedEndsWithTheReply() {
    let finished = reply([(.thinkingStarted, 0), (.thinkingText("考え中"), 1), (.text("答え"), 2),
                          (.finished(AgentTurnEnd(model: "claude-opus", keepsInput: false)), 6)])

    #expect(finished.blocks.first == .thinking(AgentThinking(startedAt: start, endedAt: start.addingTimeInterval(6), text: "考え中")))
    #expect(finished.model == "claude-opus")
}

@Test func aToolEndsByItsIDWhereverItIs() {
    let first = AgentToolCall(id: "toolu_1", kind: .other("WebFetch"), target: "https://example.com/a")
    let second = AgentToolCall(id: "toolu_2", kind: .other("WebFetch"), target: "https://example.com/b")
    let ended = reply([(.toolStarted(first), 0), (.toolStarted(second), 1), (.toolEnded(id: "toolu_1", failure: "404"), 2),
                       (.toolEnded(id: "toolu_9", failure: nil), 3)])

    var failed = first
    failed.state = .failed("404")
    #expect(ended.blocks == [.tool(failed), .tool(second)])
}

@Test func textAfterAToolStartsANewBlockAndTheAnswerJoinsTheTextBlocks() {
    let call = AgentToolCall(id: "toolu_1", kind: .readPage, target: "https://example.com/a")
    let answered = reply([(.text("ページを"), 0), (.text("読みます"), 0), (.text(""), 1), (.toolStarted(call), 1),
                          (.text("要点は"), 2), (.text("三つです"), 3)])

    #expect(answered.blocks == [.text("ページを読みます"), .tool(call), .text("要点は三つです")])
    #expect(answered.answer == "ページを読みます\n\n要点は三つです")
}

// A stopped turn must not read as still thinking or still reading; a note being kept says how it went when its write ends
@Test func closingEndsWhatIsOpenExceptTheNotesBeingKept() {
    let reading = AgentToolCall(id: "read-a", kind: .readPage, target: "https://example.com/a")
    let keepingURL = AgentToolCall(id: "keep-url-a", kind: .keepURL, target: "https://example.com/a")
    let keepingMemo = AgentToolCall(id: "keep-memo", kind: .keepMemo, target: "メモ")
    var closed = reply([(.toolStarted(keepingURL), 0), (.toolStarted(reading), 0), (.thinkingStarted, 1), (.toolStarted(keepingMemo), 2)])
    closed.close(at: start.addingTimeInterval(3))

    var failed = reading
    failed.state = .failed(nil)
    #expect(closed.blocks == [.tool(keepingURL), .tool(failed), .thinking(AgentThinking(startedAt: start.addingTimeInterval(1),
                                                                                         endedAt: start.addingTimeInterval(3))),
                              .tool(keepingMemo)])
}
