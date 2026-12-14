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
    private var saved: [String] = []
    private var log: [String] = []
    func append(_ request: URLRequest) {
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
        lock.withLock { bodies.append(body) }
    }
    func save(_ summary: String) { lock.withLock { saved.append(summary) } }
    func record(_ event: String) { lock.withLock { log.append(event) } }
    var requests: [[String: Any]] { lock.withLock { bodies } }
    var summaries: [String] { lock.withLock { saved } }
    var events: [String] { lock.withLock { log } }
}

private func sse(_ text: String) -> Data {
    let payload = try! JSONSerialization.data(withJSONObject: ["type": "response.output_text.delta", "delta": text])
    return Data(("data: " + String(decoding: payload, as: UTF8.self) + "\n\n"
        + "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n").utf8)
}

private let failure = Data(#"{"error":{"message":"unsupported","code":"subscription_sharing_unsupported_capability"}}"#.utf8)
private let graphJSON = #"{"nodes":[{"id":"t1","kind":"topic","text":"リリース日"},{"id":"q1","kind":"open","topic":"t1","text":"間に合うか"},{"id":"d1","kind":"decision","topic":"t1","text":"1週間延期"}],"edges":[{"from":"q1","rel":"決着","to":"d1"}]}"#

/// Answers the summary request and the issue map request, told apart by their instructions as the provider would see them.
private func client(_ sent: Sent, summary: (status: Int, body: Data) = (200, sse("## 概要\n延期した")),
                    issueMap: (status: Int, body: Data) = (200, sse(graphJSON)), summaryDelay: Duration = .zero) -> ResponsesClient {
    ResponsesClient { request in
        sent.append(request)
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
        let isMap = (body?["instructions"] as? String)?.hasPrefix(IssueMapPrompt.instructions) == true
        let (status, data) = isMap ? issueMap : summary
        sent.record(isMap ? "map sent" : "summary sent")
        guard !isMap else { return SummaryHTTPResponse(status: status, body: AsyncThrowingStream { $0.yield(data); $0.finish() }) }
        return SummaryHTTPResponse(status: status, body: AsyncThrowingStream { continuation in
            Task {
                try? await Task.sleep(for: summaryDelay)
                sent.record("summary streams")
                continuation.yield(data); continuation.finish()
            }
        })
    }
}

private let input = SummaryInput(transcript: "[00:00:01] 相手: 2/10 は厳しいので1週間延ばします",
                                 vocabulary: [VocabularyEntry(id: UUID(), term: "ホシゾラ", heard: ["星空"], note: nil, session: nil,
                                                              addedAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))])

@Test func theIssueMapRequestSendsWhatTheSummarySendsWithTheSameKeys() async throws {
    let sent = Sent()
    _ = try await client(sent).summarizeWithIssueMap(input: input, model: "gpt-test", tokenSource: Token()) { sent.save($0) }
    let requests = sent.requests
    #expect(requests.count == 2)
    let map = try #require(requests.first { ($0["instructions"] as? String)?.hasPrefix(IssueMapPrompt.instructions) == true })
    let summary = try #require(requests.first { ($0["instructions"] as? String)?.hasPrefix(SummaryPrompt.instructions) == true })
    // The ChatGPT route may refuse a capability it does not know, so neither request carries more than these
    #expect(Set(map.keys) == ["model", "instructions", "input", "store", "stream"])
    #expect(Set(summary.keys) == Set(map.keys))
    #expect(map["store"] as? Bool == false)
    #expect((map["input"] as? NSArray)?.isEqual(summary["input"]) == true)
    #expect((map["input"] as? NSArray)?.count == 1)
    #expect((map["instructions"] as? String)?.hasSuffix(SummaryPrompt.vocabularyLine) == true)
}

@Test func theSummaryIsSavedAndTheMapReturnedWhenBothSucceed() async throws {
    let sent = Sent()
    let result = try await client(sent).summarizeWithIssueMap(input: input, model: "gpt-test", tokenSource: Token()) { sent.save($0) }
    #expect(sent.summaries == ["## 概要\n延期した"])
    let graph = try result.get()
    #expect(graph.edges.map { "\($0.from.rawValue) \($0.relation.rawValue) \($0.to.rawValue)" } == ["q1 決着 d1"])
}

@Test(arguments: [(400, failure), (200, sse("論点はありません")), (200, sse(#"{"nodes":[{"id":"q1","kind":"open","text":"話題が無い"}],"edges":[]}"#))])
func aFailedMapNeverFailsTheSummary(status: Int, body: Data) async throws {
    let sent = Sent()
    let result = try await client(sent, issueMap: (status, body))
        .summarizeWithIssueMap(input: input, model: "gpt-test", tokenSource: Token()) { sent.save($0) }
    #expect(sent.summaries == ["## 概要\n延期した"])
    #expect(throws: (any Error).self) { try result.get() }
}

@Test func aFailedSummaryFailsTheCallSavesNothingAndSendsNoMap() async throws {
    let sent = Sent()
    await #expect(throws: SummaryError.self) {
        _ = try await client(sent, summary: (429, failure))
            .summarizeWithIssueMap(input: input, model: "gpt-test", tokenSource: Token()) { sent.save($0) }
    }
    #expect(sent.summaries.isEmpty)
    #expect(sent.events == ["summary sent", "summary streams"])
}

/// Sent at once, two copies of a long transcript can pass a per-minute token limit, and the one refused could be the
/// summary's. The map waits for the summary's text, however long the summary takes to begin.
@Test func theMapIsAskedForOnlyOnceTheSummaryHasBegun() async throws {
    let sent = Sent()
    _ = try await client(sent, summaryDelay: .milliseconds(200))
        .summarizeWithIssueMap(input: input, model: "gpt-test", tokenSource: Token()) { sent.save($0) }
    #expect(sent.events == ["summary sent", "summary streams", "map sent"])
    #expect(sent.summaries == ["## 概要\n延期した"])
}

@Test func aMapWrappedInACodeFenceStillParses() throws {
    let graph = try IssueMapReply.graph(from: "以下です。\n```json\n" + graphJSON + "\n```\n")
    #expect(graph.nodes.count == 3)
}
