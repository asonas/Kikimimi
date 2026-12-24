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

@Test(arguments: ["相手A", "相手Z", "相手AA", "相手a", "相手A1", "佐倉"])
func voiceLabelsInModelGraphsAreRemoteOnlyForCapitalLetters(_ label: String) throws {
    let node = #"{"id":"p1","kind":"point","topic":"t1","speaker":"\#(label)","text":"発言"}"#
    let parsed = try IssueGraph.parse(graph([topic, node]))
    let expected: IssueGraph.Speaker? = ["相手A", "相手Z", "相手AA"].contains(label) ? .them : nil
    #expect(parsed.nodes.last?.item == .point(topic: .init(rawValue: "t1"), speaker: expected))
}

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
    #expect(parsed.nodes.map(\.item) == [.topic(), .point(topic: .init(rawValue: "t1"), speaker: nil),
                                         .action(topic: .init(rawValue: "t1"), owner: nil, due: nil)])
    #expect(parsed.nodes.first?.text == "リリース 日")
}

// MARK: growing a graph (the live summary)

private func ids(_ graph: IssueGraph) -> [String] { graph.nodes.map(\.id.rawValue) }
private func edgeLines(_ graph: IssueGraph) -> [String] {
    graph.edges.map { "\($0.from.rawValue) \($0.relation.rawValue) \($0.to.rawValue)" }
}

/// A topic with a question and a point on it, as the first live update leaves it.
private func earlierGraph() throws -> IssueGraph {
    try IssueGraph.parse(graph([topic, open, point], [#"{"from":"p1","rel":"関連","to":"q1"}"#]))
}

@Test func aReplyThatForgetsEarlierNodesStillKeepsThemInOrderWithNewOnesAfter() throws {
    let before = try earlierGraph()
    let after = try IssueGraph.parse(graph([decision, action]), extending: before)
    #expect(ids(after) == ["t1", "q1", "p1", "d1", "a1"])
    #expect(Array(after.nodes.prefix(3)) == before.nodes)
    #expect(edgeLines(after) == ["p1 関連 q1"])
}

@Test func aRestatedNodeChangesItsTextInPlaceAndKeepsItsPlace() throws {
    let before = try earlierGraph()
    let reply = graph([#"{"id":"q1","kind":"open","topic":"t1","text":"2/17 に間に合うか"}"#, decision])
    let after = try IssueGraph.parse(reply, extending: before)
    #expect(ids(after) == ["t1", "q1", "p1", "d1"])
    #expect(after.nodes[1].text == "2/17 に間に合うか")
    #expect(after.nodes[1].item == .open(topic: .init(rawValue: "t1")))
}

// A model correcting a card's text rarely repeats who said it or who does it by when; the card must not lose them.
@Test func aRestatedNodeKeepsTheSpeakerOwnerAndDueItLeavesOutAndTakesTheOnesItGives() throws {
    let before = try IssueGraph.parse(graph([topic, point, action]))
    let leftOut = try IssueGraph.parse(graph([#"{"id":"p1","kind":"point","topic":"t1","text":"結合テストが終わっていない"}"#,
                                              #"{"id":"a1","kind":"action","topic":"t1","text":"見積もりを出す"}"#]),
                                       extending: before)
    #expect(leftOut.nodes[1].item == .point(topic: .init(rawValue: "t1"), speaker: .them))
    #expect(leftOut.nodes[1].text == "結合テストが終わっていない")
    #expect(leftOut.nodes[2].item == .action(topic: .init(rawValue: "t1"), owner: "佐倉", due: "2/5"))
    #expect(leftOut.nodes[2].text == "見積もりを出す")
    let given = try IssueGraph.parse(graph([#"{"id":"a1","kind":"action","topic":"t1","due":"金曜","text":"見積もりを出す"}"#]),
                                     extending: leftOut)
    #expect(given.nodes[2].item == .action(topic: .init(rawValue: "t1"), owner: "佐倉", due: "金曜"))
}

@Test func aRequestCarriesTheSameGraphWithoutTheLayout() throws {
    let parsed = try IssueGraph.parse(issueGraphFixture())
    let sent = parsed.encoded(pretty: false)
    #expect(!sent.contains(UInt8(ascii: "\n")))
    #expect(sent.count < parsed.encoded().count)
    #expect(try IssueGraph.parse(sent) == parsed)
}

@Test func aRestatedNodeMayMoveToAnotherTopicOfTheMap() throws {
    let before = try IssueGraph.parse(graph([topic, #"{"id":"t2","kind":"topic","text":"体制"}"#, point]))
    let after = try IssueGraph.parse(graph([#"{"id":"p1","kind":"point","topic":"t2","speaker":"相手","text":"テストが終わっていない"}"#]),
                                    extending: before)
    #expect(after.nodes[2].item == .point(topic: .init(rawValue: "t2"), speaker: .them))
}

@Test func aQuestionSettledByALaterReplyKeepsItsIdAndIsResolved() throws {
    let before = try earlierGraph()
    #expect(before.resolved.isEmpty)
    let after = try IssueGraph.parse(graph([decision], [#"{"from":"q1","rel":"決着","to":"d1"}"#]), extending: before)
    #expect(ids(after) == ["t1", "q1", "p1", "d1"])
    #expect(after.resolved == [.init(rawValue: "q1")])
    #expect(edgeLines(after) == ["p1 関連 q1", "q1 決着 d1"])
}

@Test func aReplyMayPutNewItemsOnAnEarlierTopicAndLinkThemToEarlierNodes() throws {
    let before = try earlierGraph()
    let after = try IssueGraph.parse(graph([decision, #"{"id":"p2","kind":"point","topic":"t1","text":"追加の発言"}"#], [
        #"{"from":"q1","rel":"決着","to":"d1"}"#,
        #"{"from":"p2","rel":"理由","to":"p1"}"#,
    ]), extending: before)
    #expect(after.nodes.last?.item == .point(topic: .init(rawValue: "t1"), speaker: nil))
    #expect(edgeLines(after) == ["p1 関連 q1", "q1 決着 d1", "p2 理由 p1"])
}

@Test func earlierEdgesComeFirstAndARepeatedOneIsNotAddedAgain() throws {
    let before = try earlierGraph()
    let after = try IssueGraph.parse(graph([decision], [
        #"{"from":"p1","rel":"関連","to":"q1"}"#,
        #"{"from":"q1","rel":"決着","to":"d1"}"#,
    ]), extending: before)
    #expect(edgeLines(after) == ["p1 関連 q1", "q1 決着 d1"])
}

@Test func anEdgeBetweenEarlierNodesIsStillCheckedAgainstTheirKinds() throws {
    let before = try IssueGraph.parse(graph([topic, open, decision]))
    let after = try IssueGraph.parse(graph([], [
        #"{"from":"d1","rel":"決着","to":"q1"}"#,
        #"{"from":"q1","rel":"決着","to":"d1"}"#,
    ]), extending: before)
    #expect(edgeLines(after) == ["q1 決着 d1"])
}

@Test(arguments: [
    ("q1", #"{"id":"q1","kind":"decision","topic":"t1","text":"問いを決定にしている"}"#),
    ("t1", #"{"id":"t1","kind":"open","topic":"t1","text":"話題を問いにしている"}"#),
    ("p1", #"{"id":"p1","kind":"action","topic":"t1","text":"発言を作業にしている"}"#),
])
func aReplyThatChangesWhatAnEarlierNodeIsRejectedWhole(id: String, node: String) throws {
    let before = try earlierGraph()
    #expect(throws: IssueGraphError.changedKind(id)) { try IssueGraph.parse(graph([decision, node]), extending: before) }
}

@Test func aReplyStillNeedsAnExistingTopicForEveryNewItem() throws {
    let before = try earlierGraph()
    #expect(throws: IssueGraphError.invalidTopic("q2")) {
        try IssueGraph.parse(graph([#"{"id":"q2","kind":"open","topic":"t9","text":"どの話題にも属さない"}"#]), extending: before)
    }
    // An earlier question is not a topic
    #expect(throws: IssueGraphError.invalidTopic("q2")) {
        try IssueGraph.parse(graph([#"{"id":"q2","kind":"open","topic":"q1","text":"問いの下に問い"}"#]), extending: before)
    }
}

@Test func theOtherNodeRulesStillApplyToAReplyThatExtends() throws {
    let before = try earlierGraph()
    #expect(throws: IssueGraphError.duplicateID("d1")) { try IssueGraph.parse(graph([decision, decision]), extending: before) }
    #expect(throws: IssueGraphError.invalidID("d-1")) {
        try IssueGraph.parse(graph([#"{"id":"d-1","kind":"decision","topic":"t1","text":"x"}"#]), extending: before)
    }
    #expect(throws: IssueGraphError.unknownKind("question")) {
        try IssueGraph.parse(graph([#"{"id":"x1","kind":"question","text":"x"}"#]), extending: before)
    }
    #expect(throws: IssueGraphError.malformed) { try IssueGraph.parse(Data("not json".utf8), extending: before) }
}

@Test func aReplyWithNothingNewIsTheEarlierGraphAndOnlyWhenThereIsOne() throws {
    let before = try earlierGraph()
    #expect(try IssueGraph.parse(graph([]), extending: before) == before)
    #expect(try IssueGraph.parse(Data(#"{"nodes":[]}"#.utf8), extending: before) == before)
    #expect(throws: IssueGraphError.empty) { try IssueGraph.parse(graph([]), extending: nil) }
}

@Test func extendingNothingReadsAReplyExactlyAsAReplyAlone() throws {
    let data = try issueGraphFixture()
    #expect(try IssueGraph.parse(data, extending: nil) == IssueGraph.parse(data))
    #expect(try IssueGraph.parse(data, extending: .blank) == IssueGraph.parse(data))
}

/// No item limit: a cap makes the live summary stop changing in a long meeting.
@Test func aReplyOverAMapOfHundredsOfNodesKeepsEveryNode() throws {
    let before = try largeIssueGraph()
    #expect(before.nodes.count == 300)
    let reply = graph([
        #"{"id":"d30_3","kind":"decision","topic":"t30","text":"最後に決まったこと"}"#,
        #"{"id":"q1_1","kind":"open","topic":"t1","text":"言い直した問い"}"#,
    ], [#"{"from":"q30_3","rel":"決着","to":"d30_3"}"#])
    let after = try IssueGraph.parse(reply, extending: before)
    #expect(ids(after).prefix(300) == ids(before)[...])
    #expect(ids(after).last == "d30_3")
    #expect(after.nodes.count == 301)
    #expect(after.edges.count == before.edges.count + 1)
    #expect(after.nodes.first { $0.id.rawValue == "q1_1" }?.text == "言い直した問い")
}

@Test func theErrorsSayInPlainJapaneseThatTheReplyCouldNotBeRead() {
    for error in [IssueGraphError.malformed, .empty, .changedKind("q1"), .invalidTopic("p1")] {
        #expect(error.localizedDescription == "論点マップの返事を読み取れませんでした")
    }
}

// MARK: - The live map's summary of a topic and label of a point

@Test func aTopicsSummaryAndAPointsLabelAreReadAndAreOptional() throws {
    let parsed = try IssueGraph.parse(graph([
        #"{"id":"t1","kind":"topic","text":"リリース日","summary":"2/10 は厳しく、延期を検討している"}"#,
        #"{"id":"p1","kind":"point","topic":"t1","speaker":"相手","label":"懸念","text":"テストが終わっていない"}"#,
        point.replacingOccurrences(of: "\"p1\"", with: "\"p2\""),
    ]))
    #expect(parsed.nodes[0].item == .topic(summary: "2/10 は厳しく、延期を検討している"))
    #expect(parsed.nodes[1].item == .point(topic: .init(rawValue: "t1"), speaker: .them, label: "懸念"))
    #expect(parsed.nodes[2].item == .point(topic: .init(rawValue: "t1"), speaker: .them, label: nil))
}

// A summary or label that is too long goes, as a long owner does: the rest of the reply still updates the map, and a
// whole reply thrown away twice stops the live summary.
@Test func aTooLongSummaryOrLabelIsLeftOutAndTheNodeKept() throws {
    let parsed = try IssueGraph.parse(graph([
        #"{"id":"t1","kind":"topic","text":"リリース日","summary":"\#(String(repeating: "長", count: 301))"}"#,
        #"{"id":"p1","kind":"point","topic":"t1","label":"とても長いラベルで十三文字ある","text":"x"}"#,
    ]))
    #expect(parsed.nodes[0].item == .topic(summary: nil))
    #expect(parsed.nodes[1].item == .point(topic: .init(rawValue: "t1"), speaker: nil, label: nil))
}

// The model restates a topic to rewrite its summary. A restatement that leaves the summary or label out keeps them.
@Test func aRestatedTopicTakesANewSummaryAndARestatementWithoutOneKeepsTheOld() throws {
    let before = try IssueGraph.parse(graph([#"{"id":"t1","kind":"topic","text":"リリース日","summary":"延期を検討"}"#,
                                             #"{"id":"p1","kind":"point","topic":"t1","label":"懸念","text":"x"}"#]))
    let rewritten = try IssueGraph.parse(graph([#"{"id":"t1","kind":"topic","text":"リリース日","summary":"2/17 に延期した"}"#]),
                                         extending: before)
    #expect(rewritten.nodes[0].item == .topic(summary: "2/17 に延期した"))
    let leftOut = try IssueGraph.parse(graph([topic, #"{"id":"p1","kind":"point","topic":"t1","text":"y"}"#]), extending: rewritten)
    #expect(leftOut.nodes[0].item == .topic(summary: "2/17 に延期した"))
    #expect(leftOut.nodes[1].item == .point(topic: .init(rawValue: "t1"), speaker: nil, label: "懸念"))
}

// The live map sends its graph back with every update; a summary or label left out of it would be written anew each time.
@Test func theSummaryAndLabelGoBackToTheModelAndReadBackTheSame() throws {
    let parsed = try IssueGraph.parse(graph([#"{"id":"t1","kind":"topic","text":"リリース日","summary":"延期を検討"}"#,
                                             #"{"id":"p1","kind":"point","topic":"t1","label":"懸念","text":"x"}"#]))
    let sent = String(decoding: parsed.encoded(pretty: false), as: UTF8.self)
    #expect(sent.contains(#""summary":"延期を検討""#) && sent.contains(#""label":"懸念""#))
    #expect(try IssueGraph.parse(parsed.encoded(pretty: false)) == parsed)
}
