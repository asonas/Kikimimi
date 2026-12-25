import Foundation
import RecorderCore
import Testing
@testable import RecorderSummary

private struct Token: BearerTokenSource {
    func bearerToken() async throws -> String { "test-token-never-sent" }
}

private final class Sent: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [[String: Any]] = []
    func append(_ request: URLRequest) {
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        lock.withLock { bodies.append(body) }
    }
    var requests: [[String: Any]] { lock.withLock { bodies } }
}

private func sse(_ text: String) -> Data {
    let payload = try! JSONSerialization.data(withJSONObject: ["type": "response.output_text.delta", "delta": text])
    return Data(("data: " + String(decoding: payload, as: UTF8.self) + "\n\n"
        + "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n").utf8)
}

private func client(_ sent: Sent, replying text: String, status: Int = 200) -> ResponsesClient {
    ResponsesClient { request in
        sent.append(request)
        let body = status == 200 ? sse(text) : Data(#"{"error":{"message":"slow down","code":"rate_limit_exceeded"}}"#.utf8)
        return SummaryHTTPResponse(status: status, body: AsyncThrowingStream { $0.yield(body); $0.finish() })
    }
}

private func parse(_ json: String, extending previous: IssueGraph? = nil) throws -> IssueGraph {
    try IssueGraph.parse(Data(json.utf8), extending: previous)
}

private let topic = #"{"id":"t1","kind":"topic","text":"リリース日"}"#
private let open = #"{"id":"q1","kind":"open","topic":"t1","text":"2/10 に間に合うか"}"#
private let decision = #"{"id":"d1","kind":"decision","topic":"t1","text":"2/17 に延期"}"#
private let before = try! parse(#"{"nodes":[\#(topic),\#(open)],"edges":[]}"#)
private let settled = #"{"nodes":[\#(decision)],"edges":[{"from":"q1","rel":"決着","to":"d1"}]}"#

private let earlierMeeting = EarlierSummary(
    meeting: EarlierMeeting(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_796_313_600), title: "週次定例"),
    text: "## 未決のこと\n- 料金プラン")

@Test func theLiveMapRequestHasTheSummarysFiveKeysAndNoMore() async throws {
    let sent = Sent()
    _ = try await client(sent, replying: settled).updateIssueMap(previous: before, newLines: "[00:01:00] 相手: 延期します", earlier: nil,
                                                                 model: "gpt-test", tokenSource: Token())
    let request = try #require(sent.requests.first)
    // The ChatGPT route may refuse a capability it does not know (ADR-0012)
    #expect(Set(request.keys) == ["model", "instructions", "input", "store", "stream"])
    #expect(request["model"] as? String == "gpt-test")
    #expect(request["store"] as? Bool == false)
    #expect(request["stream"] as? Bool == true)
    #expect((request["input"] as? [[String: Any]])?.count == 1)
}

@Test func theLiveReplyUsesOnlyTimesFromTheSentLinesAndOmitsThemFromTheNextRequest() async throws {
    let sent = Sent()
    let lines = "[00:01:00] 相手: 延期します"
    let merged = try await client(sent, replying: settled).updateIssueMap(previous: before, newLines: lines, earlier: nil,
                                                                        model: "m", tokenSource: Token())
    #expect(merged.nodes.last?.mentions.map(\.seconds) == [60])
    #expect(IssueOutline(merged).markdown == "## 00:01:00 リリース日\n- 2/17 に延期")
    #expect(!LiveIssueMapPrompt.input(previous: merged, newLines: lines).contains("\"at\""))
    let instructions = try #require(sent.requests.first?["instructions"] as? String)
    #expect(instructions.contains("1行は「[時:分:秒] 話者: 発言」です。"))
    #expect(instructions.contains("計算や推測で時刻を作らないでください。"))
}

@Test func theInputIsThePreviousGraphAndTheNewLinesAndTheEarlierSummaryLeadsWhenThereIsOne() async throws {
    let sent = Sent()
    let lines = "[00:01:00] 相手: 延期します"
    _ = try await client(sent, replying: settled).updateIssueMap(previous: before, newLines: lines, earlier: nil,
                                                                 model: "m", tokenSource: Token())
    _ = try await client(sent, replying: settled).updateIssueMap(previous: before, newLines: lines, earlier: earlierMeeting,
                                                                 model: "m", tokenSource: Token())
    func text(_ request: [String: Any]) -> String? {
        ((request["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first?["text"] as? String
    }
    let graph = String(decoding: before.encoded(pretty: false), as: UTF8.self)
    let plain = "<previous_graph>\n\(graph)\n</previous_graph>\n<new_lines>\n\(lines)\n</new_lines>"
    #expect(text(sent.requests[0]) == plain)
    #expect(text(sent.requests[1]) == PromptText.previousMeetingBlock(earlierMeeting) + "\n" + plain)
}

@Test func theEarlierSummaryIsExplainedInTheInstructionsOnlyWhenItIsSent() async throws {
    let sent = Sent()
    _ = try await client(sent, replying: settled).updateIssueMap(previous: before, newLines: "発言", earlier: nil, model: "m", tokenSource: Token())
    _ = try await client(sent, replying: settled).updateIssueMap(previous: before, newLines: "発言", earlier: earlierMeeting, model: "m", tokenSource: Token())
    let instructions = sent.requests.compactMap { $0["instructions"] as? String }
    #expect(instructions.count == 2)
    #expect(instructions[1] == instructions[0] + "\n" + PromptText.previousMeetingLine)
    #expect(!instructions[0].contains(PromptText.previousMeetingLine))
}

@Test func theFirstRequestHasNoGraphYet() async throws {
    let sent = Sent()
    _ = try await client(sent, replying: "{\"nodes\":[\(topic)],\"edges\":[]}").updateIssueMap(
        previous: nil, newLines: "発言", earlier: nil, model: "m", tokenSource: Token())
    let text = ((sent.requests.first?["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first?["text"] as? String
    #expect(text == "<previous_graph>\n\n</previous_graph>\n<new_lines>\n発言\n</new_lines>")
}

@Test func whatTheModelAddsIsMergedIntoThePreviousGraph() async throws {
    let merged = try await client(Sent(), replying: settled).updateIssueMap(previous: before, newLines: "発言", earlier: nil,
                                                                           model: "m", tokenSource: Token())
    #expect(merged == (try parse(settled, extending: before)))
    #expect(merged.nodes.map(\.id.rawValue) == ["t1", "q1", "d1"])
    #expect(merged.resolved.map(\.rawValue) == ["q1"])
}

@Test func aReplyInACodeFenceIsMergedToo() async throws {
    let merged = try await client(Sent(), replying: "追加は次の通りです。\n```json\n" + settled + "\n```").updateIssueMap(
        previous: before, newLines: "発言", earlier: nil, model: "m", tokenSource: Token())
    #expect(merged == (try parse(settled, extending: before)))
}

@Test func aReplyWithNothingNewKeepsThePreviousGraphAndAFirstOneWithNothingIsAnEmptyMap() async throws {
    let nothing = #"{"nodes":[],"edges":[]}"#
    let kept = try await client(Sent(), replying: nothing).updateIssueMap(previous: before, newLines: "相づち", earlier: nil,
                                                                         model: "m", tokenSource: Token())
    #expect(kept == before)
    let first = try await client(Sent(), replying: nothing).updateIssueMap(previous: nil, newLines: "もしもし", earlier: nil,
                                                                          model: "m", tokenSource: Token())
    #expect(first.nodes.isEmpty && first.edges.isEmpty)
}

@Test(arguments: [
    ("論点はありません", IssueGraphError.malformed),
    (#"{"nodes":[{"id":"q1","kind":"decision","topic":"t1","text":"問いを決定にしている"}]}"#, .changedKind("q1")),
    (#"{"nodes":[{"id":"q2","kind":"open","text":"話題が無い"}]}"#, .invalidTopic("q2")),
])
func aReplyTheMapCannotReadIsAnErrorTheLiveSummaryRetries(reply: String, error: IssueGraphError) async throws {
    await #expect(throws: error) {
        _ = try await client(Sent(), replying: reply).updateIssueMap(previous: before, newLines: "発言", earlier: nil,
                                                                     model: "m", tokenSource: Token())
    }
}

@Test func aRateLimitIsStillTheSummaryErrorTheAppMapsToItsOwnRetry() async throws {
    await #expect(throws: SummaryError.rateLimited(code: "rate_limit_exceeded")) {
        _ = try await client(Sent(), replying: "", status: 429).updateIssueMap(previous: before, newLines: "発言", earlier: nil,
                                                                              model: "m", tokenSource: Token())
    }
}

// The model imitates the example in the instructions, so the example has to be a reply the map accepts.
@Test func theExampleReplyInTheInstructionsIsOneTheMapAccepts() throws {
    let example = try #require(LiveIssueMapPrompt.instructions.split(separator: "\n").first { $0.hasPrefix(#"{"nodes":[{"id":"t1","kind":"topic""#) })
    let graph = try parse(#"{"nodes":[\#(topic),\#(open)]}"#)
    let merged = try IssueMapReply.graph(from: String(example), extending: graph,
                                        saidAt: TranscriptTimes("[00:12:30] 相手: 懸念\n[00:13:05] 自分: 決定"))
    #expect(merged.nodes.map(\.id.rawValue) == ["t1", "q1", "p4", "d3"])
    #expect(merged.resolved.map(\.rawValue) == ["q1"])
    #expect(merged.nodes.suffix(2).map { $0.mentions.first?.seconds } == [750, 785])
    // The example restates the topic to rewrite its summary, so it shows the model how
    guard case .topic(let summary) = merged.nodes[0].item else { Issue.record("t1 is not a topic"); return }
    #expect(summary != nil)
}

/// The map during the recording and the one after it decide alike which questions are open and how large a topic is.
@Test func bothMapsAskForTheSameOpenQuestionsAndTopics() {
    #expect(LiveIssueMapPrompt.instructions.contains(IssueMapRules.questionsAndTopics))
    #expect(IssueMapPrompt.instructions.contains(IssueMapRules.questionsAndTopics))
}
