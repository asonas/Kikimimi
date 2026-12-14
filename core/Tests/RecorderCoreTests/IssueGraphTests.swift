import Foundation
import Testing
@testable import RecorderCore

func issueGraphFixture() throws -> Data {
    let url = try #require(Bundle.module.url(forResource: "issue-graph", withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

/// A graph as the model would write it, from node and edge lines.
private func graph(_ nodes: [String], _ edges: [String] = []) -> Data {
    Data(#"{"nodes":[\#(nodes.joined(separator: ","))],"edges":[\#(edges.joined(separator: ","))]}"#.utf8)
}

private let topic = #"{"id":"t1","kind":"topic","text":"リリース日"}"#
private let open = #"{"id":"q1","kind":"open","topic":"t1","text":"2/10 に間に合うか"}"#
private let decision = #"{"id":"d1","kind":"decision","topic":"t1","text":"2/17 に延期"}"#
private let point = #"{"id":"p1","kind":"point","topic":"t1","speaker":"相手","text":"テストが終わっていない"}"#
private let action = #"{"id":"a1","kind":"action","topic":"t1","who":"佐倉","due":"2/5","text":"見積もり"}"#

@Test func aModelGraphParsesIntoTypedNodesAndEdges() throws {
    let parsed = try IssueGraph.parse(issueGraphFixture())
    #expect(parsed.nodes.count == 18)
    #expect(parsed.edges.count == 11)
    let a1 = try #require(parsed.nodes.first { $0.id.rawValue == "a1" })
    #expect(a1.item == .action(topic: .init(rawValue: "t3"), owner: "戸田", due: "2/3"))
    #expect(parsed.edges.first == .init(from: .init(rawValue: "p1"), relation: .related, to: .init(rawValue: "q1")))
}

@Test func whatIsSavedReadsBackAsTheSameGraphAndTheSameBytes() throws {
    let parsed = try IssueGraph.parse(issueGraphFixture())
    let saved = parsed.encoded()
    #expect(try IssueGraph.parse(saved) == parsed)
    #expect(try IssueGraph.parse(saved).encoded() == saved)
}

@Test(arguments: [
    (Data("not json".utf8), IssueGraphError.malformed),
    (Data(#"{"edges":[]}"#.utf8), .malformed),
    (graph([]), .empty),
    (graph([topic, topic]), .duplicateID("t1")),
    (graph([#"{"id":"q-1","kind":"topic","text":"x"}"#]), .invalidID("q-1")),
    (graph([#"{"id":"","kind":"topic","text":"x"}"#]), .invalidID("")),
    (graph([#"{"id":"x1","kind":"question","text":"x"}"#]), .unknownKind("question")),
    (graph([#"{"id":"t1","kind":"topic","text":" \n "}"#]), .invalidText("t1")),
    (graph([topic, #"{"id":"q1","kind":"open","text":"topic が無い"}"#]), .invalidTopic("q1")),
    (graph([topic, open, #"{"id":"p1","kind":"point","topic":"q1","text":"論点を話題にしている"}"#]), .invalidTopic("p1")),
])
func aGraphWithABrokenNodeIsRejectedWhole(data: Data, error: IssueGraphError) {
    #expect(throws: error) { try IssueGraph.parse(data) }
}

/// No item limit: a cap would make a long meeting's map stop growing.
@Test func aGraphHasNoLimitOnHowManyItemsItHolds() throws {
    let points = (1...600).map { #"{"id":"p\#($0)","kind":"point","topic":"t1","text":"発言\#($0)"}"# }
    let edges = (2...600).map { #"{"from":"p\#($0 - 1)","rel":"関連","to":"p\#($0)"}"# }
    let parsed = try IssueGraph.parse(graph([topic] + points, edges))
    #expect(parsed.nodes.count == 601)
    #expect(parsed.edges.count == 599)
}

@Test func aReplyWithoutEdgesKeepsItsNodes() throws {
    let parsed = try IssueGraph.parse(Data(#"{"nodes":[\#(topic),\#(open)]}"#.utf8))
    #expect(parsed.nodes.map(\.id.rawValue) == ["t1", "q1"])
    #expect(parsed.edges.isEmpty)
}

@Test func anEdgeTheLayoutCannotTrustIsDroppedAndTheRestKept() throws {
    let parsed = try IssueGraph.parse(graph([topic, open, decision, point, action], [
        #"{"from":"q1","rel":"決着","to":"d1"}"#,
        #"{"from":"q1","rel":"決着","to":"d1"}"#,
        #"{"from":"d1","rel":"決着","to":"q1"}"#,
        #"{"from":"q1","rel":"決着","to":"a1"}"#,
        #"{"from":"d1","rel":"次の作業","to":"p1"}"#,
        #"{"from":"p1","rel":"次の作業","to":"a1"}"#,
        #"{"from":"q1","rel":"関連","to":"q1"}"#,
        #"{"from":"q1","rel":"関連","to":"x9"}"#,
        #"{"from":"q1","rel":"賛成","to":"p1"}"#,
        #"{"from":"t1","rel":"原因","to":"q1"}"#,
        #"{"from":"d1","rel":"きっかけ","to":"t1"}"#,
        #"{"from":"d1","rel":"次の作業","to":"a1"}"#,
        #"{"from":"p1","rel":"理由","to":"q1"}"#,
    ]))
    #expect(parsed.nodes.count == 5)
    #expect(parsed.edges.map { "\($0.from.rawValue) \($0.relation.rawValue) \($0.to.rawValue)" }
        == ["q1 決着 d1", "d1 次の作業 a1", "p1 理由 q1"])
}

@Test func textBecomesOneLineAndAnUnknownSpeakerOrLongOwnerIsLeftOut() throws {
    let parsed = try IssueGraph.parse(graph([
        #"{"id":"t1","kind":"topic","text":"  リリース\n 日  "}"#,
        #"{"id":"p1","kind":"point","topic":"t1","speaker":"佐倉","text":"x"}"#,
        #"{"id":"a1","kind":"action","topic":"t1","who":"\#(String(repeating: "長", count: 61))","due":" ","text":"x"}"#,
    ]))
    #expect(parsed.nodes.map(\.item) == [.topic, .point(topic: .init(rawValue: "t1"), speaker: nil),
                                         .action(topic: .init(rawValue: "t1"), owner: nil, due: nil)])
    #expect(parsed.nodes.first?.text == "リリース 日")
}
