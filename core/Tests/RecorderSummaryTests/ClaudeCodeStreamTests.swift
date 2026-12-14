import Foundation
import Testing
@testable import RecorderSummary

/// Feeds lines in order to one parser, as one process's output would.
private func items(_ lines: [String]) -> [ClaudeCodeStream.Item] {
    var stream = ClaudeCodeStream()
    return lines.flatMap { stream.items(from: Data($0.utf8)) }
}

private func start(_ message: String, model: String = "claude-sonnet-5-5") -> String {
    #"{"type":"stream_event","event":{"type":"message_start","message":{"id":"\#(message)","model":"\#(model)","usage":{"input_tokens":2}}},"api_message_id":"\#(message)","session_id":"s1"}"#
}

private func blockStart(_ message: String, _ index: Int, _ block: String) -> String {
    #"{"type":"stream_event","event":{"type":"content_block_start","index":\#(index),"content_block":\#(block)},"api_message_id":"\#(message)","uuid":"u1"}"#
}

private func delta(_ message: String, _ index: Int, _ delta: String) -> String {
    #"{"type":"stream_event","event":{"type":"content_block_delta","index":\#(index),"delta":\#(delta)},"api_message_id":"\#(message)","uuid":"u2"}"#
}

private func blockStop(_ message: String, _ index: Int) -> String {
    #"{"type":"stream_event","event":{"type":"content_block_stop","index":\#(index)},"api_message_id":"\#(message)","uuid":"u3"}"#
}

private func text(_ message: String, _ index: Int, _ text: String) -> String {
    delta(message, index, #"{"type":"text_delta","text":"\#(text)"}"#)
}

private let initLine = #"{"type":"system","subtype":"init","model":"claude-sonnet-5-5","tools":[],"session_id":"s1"}"#
private let success = #"{"type":"result","subtype":"success","is_error":false,"result":"来週の木曜です。","terminal_reason":"completed","total_cost_usd":0.003}"#

@Test func textComesFromTheDeltasAndTheTurnEndsWithTheResult() {
    let lines = [
        initLine,
        #"{"type":"system","subtype":"status","status":"requesting","session_id":"s1"}"#,
        start("m1"),
        blockStart("m1", 0, #"{"type":"text","text":""}"#),
        text("m1", 0, "来週の"),
        text("m1", 0, "木曜です。"),
        #"{"type":"assistant","message":{"id":"m1","model":"claude-sonnet-5-5","content":[{"type":"text","text":"来週の木曜です。"}]}}"#,
        blockStop("m1", 0),
        #"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"end_turn"}},"api_message_id":"m1"}"#,
        #"{"type":"stream_event","event":{"type":"message_stop"},"api_message_id":"m1"}"#,
        success,
    ]
    #expect(items(lines) == [.model("claude-sonnet-5-5"), .model("claude-sonnet-5-5"), .text("来週の"), .text("木曜です。"),
                             .result(.answered("来週の木曜です。"))])
}

@Test func aThinkingBlockWithoutTextIsStillAThinkingBlock() {
    let lines = [
        start("m1", model: "claude-opus-5-5"),
        blockStart("m1", 0, #"{"type":"thinking","thinking":"","signature":""}"#),
        delta("m1", 0, #"{"type":"thinking_delta","thinking":"","estimated_tokens":null}"#),
        delta("m1", 0, #"{"type":"signature_delta","signature":"c2lnbmF0dXJl"}"#),
        #"{"type":"assistant","message":{"id":"m1","content":[{"type":"thinking","thinking":"","signature":"c2lnbmF0dXJl"}]}}"#,
        blockStop("m1", 0),
        blockStart("m1", 1, #"{"type":"text","text":""}"#),
        text("m1", 1, "A→C→B"),
        blockStop("m1", 1),
    ]
    #expect(items(lines) == [.model("claude-opus-5-5"), .thinkingStarted, .thinkingEnded, .text("A→C→B")])

    let withText = [blockStart("m1", 0, #"{"type":"thinking","thinking":""}"#),
                    delta("m1", 0, #"{"type":"thinking_delta","thinking":"順番を考える"}"#), blockStop("m1", 0)]
    #expect(items(withText) == [.thinkingStarted, .thinkingText("順番を考える"), .thinkingEnded])
}

@Test func aToolCallStartsBareGetsItsTargetFromTheMessageAndEndsWithItsResult() {
    let lines = [
        start("m1"),
        blockStart("m1", 0, #"{"type":"tool_use","id":"toolu_1","name":"WebFetch","input":{}}"#),
        delta("m1", 0, #"{"type":"input_json_delta","partial_json":"{\"url\": \"https://exa"}"#),
        #"{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"toolu_1","name":"WebFetch","input":{"url":"https://example.com/spec","prompt":"要約して"}}]}}"#,
        blockStop("m1", 0),
        #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed"}}"#,
        #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"仕様の要約"}]},"parent_tool_use_id":null}"#,
        start("m2"),
        blockStart("m2", 0, #"{"type":"text","text":""}"#),
        text("m2", 0, "ノードは4種類です。"),
        blockStop("m2", 0),
    ]
    #expect(items(lines) == [
        .model("claude-sonnet-5-5"),
        .toolStarted(id: "toolu_1", name: "WebFetch", target: ""),
        .toolStarted(id: "toolu_1", name: "WebFetch", target: "https://example.com/spec"),
        .toolEnded(id: "toolu_1", failure: nil),
        .model("claude-sonnet-5-5"),
        .text("ノードは4種類です。"),
    ])
}

@Test func aToolTargetIsItsMainArgumentElseItsFirstTextArgument() {
    func target(_ input: String) -> String? {
        let line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"X","input":\#(input)}]}}"#
        guard case .toolStarted(_, _, let target) = items([line]).first else { return nil }
        return target
    }
    #expect(target(#"{"file_path":"/notes/a.md","limit":10}"#) == "/notes/a.md")
    #expect(target(#"{"description":"一覧","command":"ls"}"#) == "ls")
    #expect(target(#"{"pattern":"TODO","path":"src"}"#) == "TODO")
    #expect(target(#"{"query":"天気"}"#) == "天気")
    #expect(target(#"{"limit":3,"zeta":"z","alpha":"a"}"#) == "a")
    #expect(target(#"{"limit":3}"#) == "")
}

@Test func aFailedToolKeepsTheFirstLineOfWhatItSaidAsTheReason() {
    let string = #"{"type":"user","message":{"content":[{"type":"tool_result","content":"getaddrinfo ENOTFOUND no-such-host.invalid","is_error":true,"tool_use_id":"toolu_1"}]},"tool_use_result":"Error"}"#
    let array = #"{"type":"user","message":{"content":[{"type":"tool_result","content":[{"type":"text","text":"\n  ページを読めませんでした  \n詳細"}],"is_error":true,"tool_use_id":"toolu_2"}]}}"#
    let long = String(repeating: "あ", count: 200)
    let longLine = #"{"type":"user","message":{"content":[{"type":"tool_result","content":"\#(long)","is_error":true,"tool_use_id":"toolu_3"}]}}"#
    let silent = #"{"type":"user","message":{"content":[{"type":"tool_result","content":[],"is_error":true,"tool_use_id":"toolu_4"}]}}"#
    #expect(items([string, array, longLine, silent]) == [
        .toolEnded(id: "toolu_1", failure: "getaddrinfo ENOTFOUND no-such-host.invalid"),
        .toolEnded(id: "toolu_2", failure: "ページを読めませんでした"),
        .toolEnded(id: "toolu_3", failure: String(repeating: "あ", count: ClaudeCodeStream.reasonLimit - 1) + "…"),
        .toolEnded(id: "toolu_4", failure: ""),
    ])
}

@Test func aTurnThatEndsInErrorSaysWhy() {
    let interrupted = #"{"type":"result","subtype":"error_during_execution","is_error":true,"result":null,"terminal_reason":"aborted_streaming","errors":["[ede_diagnostic] result_type=user"]}"#
    let apiError = #"{"type":"result","subtype":"success","is_error":true,"result":"API Error: 529 Overloaded\n{\"type\":\"error\"}","terminal_reason":"completed"}"#
    let bare = #"{"type":"result","subtype":"error_max_turns","is_error":true}"#
    #expect(items([interrupted, apiError, bare]) == [
        .result(.failed("aborted_streaming")), .result(.failed("API Error: 529 Overloaded")), .result(.failed("error_max_turns")),
    ])
}

@Test func linesThatSayNothingAboutTheTurnAreIgnored() {
    let lines = [
        #"{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","rateLimitType":"seven_day"}}"#,
        #"{"type":"system","subtype":"status","status":"requesting"}"#,
        #"{"type":"control_response","response":{"subtype":"success","request_id":"r1","response":{"still_queued":[]}}}"#,
        #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#,
        #"{"type":"user","message":{"role":"user","content":"質問です"}}"#,
        #"{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":null}},"api_message_id":"m1"}"#,
        #"{"type":"stream_event","event":{"type":"message_stop"},"api_message_id":"m1","abandoned_blocks":{"from_block_index":2}}"#,
        #"{"type":"stream_event","event":{"type":"ping"}}"#,
        #"{"type":"something_new","payload":{"a":1}}"#,
    ]
    #expect(items(lines).isEmpty)
}

@Test func aLineThatIsNotAnObjectWithATypeIsIgnored() {
    #expect(items(["", "{not json", "[1,2]", #"{"no":"type"}"#, #"{"type":1}"#, #"{"type":"stream_event","event":"x"}"#]).isEmpty)
    // And it does not stop the lines after it
    #expect(items(["{\"type\":\"result\"", success]) == [.result(.answered("来週の木曜です。"))])
}

@Test func blocksAreKnownByTheirMessageAsWellAsTheirNumber() {
    // Both messages number their first block 0. The thinking block of m1 ends while m2's text block 0 is open, and the
    // end of that text block is not the end of a thinking block
    let lines = [
        blockStart("m1", 0, #"{"type":"thinking","thinking":""}"#),
        blockStart("m2", 0, #"{"type":"text","text":""}"#),
        blockStop("m1", 0),
        text("m2", 0, "回答"),
        blockStop("m2", 0),
    ]
    #expect(items(lines) == [.thinkingStarted, .thinkingEnded, .text("回答")])
}

@Test func aLaterTextBlockOfTheSameTurnStartsWithABlankLine() {
    let lines = [
        start("m1"),
        blockStart("m1", 0, #"{"type":"text","text":""}"#),
        text("m1", 0, "調べます。"),
        blockStop("m1", 0),
        blockStart("m1", 1, #"{"type":"tool_use","id":"toolu_1","name":"WebFetch","input":{}}"#),
        blockStop("m1", 1),
        start("m2"),
        blockStart("m2", 0, #"{"type":"text","text":""}"#),
        text("m2", 0, "4種類です。"),
        text("m2", 0, "以上です。"),
        blockStop("m2", 0),
        success,
        // The next turn's first text starts with no blank line
        start("m3"),
        blockStart("m3", 0, #"{"type":"text","text":""}"#),
        text("m3", 0, "はい。"),
    ]
    let texts = items(lines).compactMap { if case .text(let text) = $0 { text } else { nil } }
    #expect(texts == ["調べます。", "\n\n4種類です。", "以上です。", "はい。"])
}
