import Foundation
import Testing
@testable import RecorderCore

private func boardFixture() throws -> IssueGraph {
    let url = try #require(Bundle.module.url(forResource: "issue-board", withExtension: "json", subdirectory: "Fixtures"))
    return try IssueGraph.parse(Data(contentsOf: url))
}

private func graph(_ json: String) throws -> IssueGraph { try IssueGraph.parse(Data(json.utf8)) }

@Test func theBoardHasACardPerTopicInTheOrderTheyCameUp() throws {
    let board = IssueBoard(try boardFixture())
    #expect(board.topics.map(\.title) == ["ふりかえり会の現状", "進行役の手引き", "意見の集め方", "他部門の困りごと"])
    #expect(board.topics[0].summary == "4月に議題の分類は足されたが、会の評価は手順に入っていない。")
}

/// The talk went 現状, 手引き, back to 現状, 集め方, 困りごと and back to 集め方, where it is now.
@Test func theFlowFollowsTheTalkAndSaysWhichTopicIsCurrent() throws {
    let board = IssueBoard(try boardFixture())
    #expect(board.flow.map(\.rawValue) == ["t1", "t2", "t1", "t3", "t4", "t3"])
    #expect(board.current?.rawValue == "t3")
    #expect(board.topics.map(\.visits) == [2, 1, 2, 1])
}

/// What a glance looks for first: open questions, decisions, work, the labelled points, then the settled questions,
/// each in the order said. A small card shows only its top.
@Test func aCardListsQuestionsDecisionsWorkThenLabelledPointsAndCountsTheRest() throws {
    let topic = IssueBoard(try boardFixture()).topics[0]
    #expect(topic.items.map(\.badge) == ["未決", "決定", "背景", "事例", "懸念", "懸念", "解決済み"])
    #expect(topic.items.map(\.id.rawValue) == ["q1", "d2", "p3", "p4", "p6", "p9", "q3"])
    #expect(topic.points.map(\.id.rawValue) == ["p1", "p2", "p5", "p8"])
}

@Test func workSaysWhoAndByWhen() throws {
    let board = IssueBoard(try boardFixture())
    #expect(board.topics[3].items.first { $0.id.rawValue == "a2" }?.badge == "作業 自分（次回まで）")
    #expect(board.topics[1].items.first { $0.id.rawValue == "a1" }?.badge == "作業 相手")
}

/// The recording window shows only the current card, so it counts what is still open everywhere else.
@Test func theOpenQuestionsOfOtherTopicsAreCounted() throws {
    let board = IssueBoard(try boardFixture())
    #expect(board.currentTopic?.title == "意見の集め方")
    #expect(board.openElsewhere == 3)
}

/// A restated topic keeps its place in the graph, so rewriting its summary is not a return to it.
@Test func rewritingASummaryIsNotAReturnToTheTopic() throws {
    let before = try graph(#"{"nodes":[{"id":"t1","kind":"topic","text":"A"},{"id":"q1","kind":"open","topic":"t1","text":"x"},"# +
                           #"{"id":"t2","kind":"topic","text":"B"},{"id":"q2","kind":"open","topic":"t2","text":"y"}]}"#)
    let after = try IssueGraph.parse(Data(#"{"nodes":[{"id":"t1","kind":"topic","text":"A","summary":"まとめ"}]}"#.utf8), extending: before)
    let board = IssueBoard(after)
    #expect(board.flow.map(\.rawValue) == ["t1", "t2"])
    #expect(board.current?.rawValue == "t2")
    #expect(board.topics[0].summary == "まとめ")
}

@Test func aBlankGraphHasNoCardsAndNoCurrentTopic() {
    let board = IssueBoard(.blank)
    #expect(board.topics.isEmpty && board.flow.isEmpty && board.current == nil && board.openElsewhere == 0)
}

/// A topic with nothing in it yet still has a card, so the newest topic shows as soon as the model names it.
@Test func aTopicWithNothingInItYetStillHasACard() throws {
    let board = IssueBoard(try graph(#"{"nodes":[{"id":"t1","kind":"topic","text":"A","summary":"始まった"}]}"#))
    #expect(board.topics.map(\.title) == ["A"])
    #expect(board.current?.rawValue == "t1")
}

/// A question taken on as work shows as such below the rest, and is not counted among the others' open questions.
@Test func aQuestionTakenOnAsWorkIsShownAsHandedOffAndNotCounted() throws {
    let board = IssueBoard(try graph(#"""
        {"nodes":[{"id":"t1","kind":"topic","text":"A"},{"id":"q1","kind":"open","topic":"t1","text":"属性をどう分けるか"},
                  {"id":"a1","kind":"action","topic":"t1","who":"相手","text":"属性を洗い出す"},
                  {"id":"q2","kind":"open","topic":"t1","text":"契約を事業所ごとに持つか"},
                  {"id":"t2","kind":"topic","text":"B"},{"id":"p1","kind":"point","topic":"t2","text":"x"}],
         "edges":[{"from":"q1","rel":"次の作業","to":"a1"}]}
        """#))
    #expect(board.topics[0].items.map(\.badge) == ["未決", "作業 相手", "作業へ"])
    #expect(board.openElsewhere == 1)
}
