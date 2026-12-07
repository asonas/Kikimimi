import Foundation
import Testing
@testable import RecorderSummary

private struct TestToken: BearerTokenSource {
    func bearerToken() async throws -> String { "test-token-never-sent" }
}

@Test func decisionsAsksOnePredicateAboutTheSummaryAndTheNewLines() throws {
    let request = try DecisionsClient { _ in (200, Data()) }
        .request(previousSummary: "前の要約", newLines: "[00:00:01] 相手: 新しい発言", token: "t")
    #expect(request.url == DecisionsClient.url)
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer t")
    let body = try #require(request.httpBody)
    let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(json["model"] as? String == "gpt-6-luna")
    let input = try #require(json["input"] as? String)
    #expect(input.contains("前の要約") && input.contains("[00:00:01] 相手: 新しい発言"))
    let questions = try #require(json["questions"] as? [[String: Any]])
    #expect(questions.count == 1)
    #expect(questions.first?["type"] as? String == "predicate")
    #expect(questions.first?["name"] as? String == "changed")
}

@Test func decisionsReturnsTheProbabilityAndMapsKeyAndLimitErrors() async throws {
    let answer = Data(#"{"model":"gpt-6-luna","answers":[{"type":"predicate","name":"changed","probability":0.83}],"usage":{"input_tokens":1,"output_tokens":0}}"#.utf8)
    #expect(try await DecisionsClient { _ in (200, answer) }.changed(previousSummary: "a", newLines: "b", tokenSource: TestToken()) == 0.83)
    await #expect(throws: DecisionsError.invalidKey) {
        try await DecisionsClient { _ in (401, Data()) }.changed(previousSummary: "a", newLines: "b", tokenSource: TestToken())
    }
    await #expect(throws: DecisionsError.rateLimited) {
        try await DecisionsClient { _ in (429, Data()) }.changed(previousSummary: "a", newLines: "b", tokenSource: TestToken())
    }
    await #expect(throws: DecisionsError.http(status: 500, message: "x")) {
        try await DecisionsClient { _ in (500, Data(#"{"error":{"message":"x"}}"#.utf8)) }
            .changed(previousSummary: "a", newLines: "b", tokenSource: TestToken())
    }
    await #expect(throws: DecisionsError.invalidResponse) {
        try await DecisionsClient { _ in (200, Data("{}".utf8)) }.changed(previousSummary: "a", newLines: "b", tokenSource: TestToken())
    }
}

@Test func decisionsCountsARefusalAsNoChange() async throws {
    let refusal = Data(#"{"model":"gpt-6-luna","answers":[{"type":"refusal","name":"changed"}],"usage":{"input_tokens":1,"output_tokens":0}}"#.utf8)
    #expect(try await DecisionsClient { _ in (200, refusal) }.changed(previousSummary: "a", newLines: "b", tokenSource: TestToken()) == 0)
}
