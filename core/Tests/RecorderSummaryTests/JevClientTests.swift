import Foundation
import Testing
@testable import RecorderSummary

private struct TestToken: BearerTokenSource {
    func bearerToken() async throws -> String { "test-token-never-sent" }
}

@Test func jevAsksOneYesNoQuestionAboutTheSummaryAndTheNewLines() throws {
    let request = try JevClient { _ in (200, Data()) }
        .request(previousSummary: "前の要約", newLines: "[00:00:01] 相手: 新しい発言", token: "t")
    #expect(request.url == JevClient.url)
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer t")
    let body = try #require(request.httpBody)
    let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    #expect(json["model"] as? String == "jev-latest")
    let state = try #require(json["state"] as? [String: String])
    #expect(state == ["previous_summary": "前の要約", "new_lines": "[00:00:01] 相手: 新しい発言"])
    let questions = try #require(json["questions"] as? [String: [String: Any]])
    #expect(Array(questions.keys) == ["changed"])
    #expect(questions["changed"]?["type"] as? String == "noul")
}

@Test func jevReturnsTheProbabilityAndMapsKeyAndLimitErrors() async throws {
    let answer = Data(#"{"model":"jev-1.14.0","answers":{"changed":{"type":"noul","noul":0.83}},"usage":{"input_tokens":1,"output_tokens":1}}"#.utf8)
    #expect(try await JevClient { _ in (200, answer) }.changed(previousSummary: "a", newLines: "b", tokenSource: TestToken()) == 0.83)
    await #expect(throws: JevError.invalidKey) {
        try await JevClient { _ in (401, Data()) }.changed(previousSummary: "a", newLines: "b", tokenSource: TestToken())
    }
    await #expect(throws: JevError.rateLimited) {
        try await JevClient { _ in (429, Data()) }.changed(previousSummary: "a", newLines: "b", tokenSource: TestToken())
    }
    await #expect(throws: JevError.invalidResponse) {
        try await JevClient { _ in (200, Data("{}".utf8)) }.changed(previousSummary: "a", newLines: "b", tokenSource: TestToken())
    }
}
