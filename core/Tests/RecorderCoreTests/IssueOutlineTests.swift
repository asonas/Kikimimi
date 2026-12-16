import Foundation
import Testing
@testable import RecorderCore

private func graph(_ nodes: [String], _ edges: [String] = []) throws -> IssueGraph {
    try IssueGraph.parse(Data(#"{"nodes":[\#(nodes.joined(separator: ","))],"edges":[\#(edges.joined(separator: ","))]}"#.utf8))
}

private let topic = #"{"id":"t1","kind":"topic","text":"リリース日"}"#
private let open = #"{"id":"q1","kind":"open","topic":"t1","text":"2/10 に間に合うか"}"#
private let decision = #"{"id":"d1","kind":"decision","topic":"t1","text":"2/17 に延期"}"#
private let point = #"{"id":"p1","kind":"point","topic":"t1","speaker":"相手","text":"テストが終わっていない"}"#
private func action(who: String? = nil, due: String? = nil) -> String {
    let fields = [who.map { #""who":"\#($0)""# }, due.map { #""due":"\#($0)""# }].compactMap { $0 }
    return #"{"id":"a1","kind":"action","topic":"t1",\#(fields.map { $0 + "," }.joined())"text":"見積もりを出す"}"#
}

@Test func theOutlineListsTopicsDecisionsOpenQuestionsAndWorkAndLeavesThePointsToTheMap() throws {
    let outline = IssueOutline(try graph([topic, point, open, decision, action(who: "佐倉", due: "2/5")],
                                         [#"{"from":"p1","rel":"原因","to":"q1"}"#]))
    #expect(outline.sections.map(\.title) == ["話題", "決まったこと", "未決のこと", "次の作業"])
    #expect(outline.sections.map(\.items) == [["リリース日"], ["2/17 に延期"], ["2/10 に間に合うか"], ["見積もりを出す（佐倉、2/5まで）"]])
    #expect(outline.markdown == """
        ## 話題
        - リリース日
        ## 決まったこと
        - 2/17 に延期
        ## 未決のこと
        - 2/10 に間に合うか
        ## 次の作業
        - 見積もりを出す（佐倉、2/5まで）
        """)
}

@Test func aSectionWithNothingInItSaysSoAndTheFourHeadingsAlwaysStay() throws {
    #expect(IssueOutline(.blank).markdown == """
        ## 話題
        - まだありません
        ## 決まったこと
        - まだありません
        ## 未決のこと
        - まだありません
        ## 次の作業
        - まだありません
        """)
    let topicOnly = IssueOutline(try graph([topic])).markdown
    #expect(topicOnly.contains("## 話題\n- リリース日\n## 決まったこと\n- まだありません\n"))
}

@Test(arguments: [
    (String?.some("佐倉"), String?.some("2/5"), "見積もりを出す（佐倉、2/5まで）"),
    (String?.some("佐倉"), nil, "見積もりを出す（佐倉）"),
    (nil, String?.some("2/5"), "見積もりを出す（2/5まで）"),
    (nil, nil, "見積もりを出す"),
    (String?.some("相手"), String?.some("金曜まで"), "見積もりを出す（相手、金曜まで）"),
    (String?.some("戸田"), String?.some("来週の水曜までに"), "見積もりを出す（戸田、来週の水曜までに）"),
])
func anActionSaysWhoAndByWhenOnlyWhenTheMeetingDid(who: String?, due: String?, line: String) throws {
    #expect(IssueOutline(try graph([topic, action(who: who, due: due)])).sections[3].items == [line])
}

@Test func aQuestionLeavesTheOpenListOnceADecisionSettlesIt() throws {
    let before = try graph([topic, open, point], [#"{"from":"p1","rel":"関連","to":"q1"}"#])
    #expect(IssueOutline(before).sections[2].items == ["2/10 に間に合うか"])
    #expect(IssueOutline(before).sections[1].items.isEmpty)

    let after = try IssueGraph.parse(Data(#"{"nodes":[\#(decision)],"edges":[{"from":"q1","rel":"決着","to":"d1"}]}"#.utf8), extending: before)
    #expect(IssueOutline(after).sections[2].items.isEmpty)
    #expect(IssueOutline(after).sections[1].items == ["2/17 に延期"])
}

@Test func aDecisionOrActionWithNoQuestionBehindItIsStillListed() throws {
    let outline = IssueOutline(try graph([topic, decision, action(who: "戸田")]))
    #expect(outline.sections[1].items == ["2/17 に延期"])
    #expect(outline.sections[3].items == ["見積もりを出す（戸田）"])
}

/// No cap: the old live summary's 15 items made it stop changing in a long meeting.
@Test func aLongMeetingsOutlineKeepsEveryTopicDecisionOpenQuestionAndAction() throws {
    let big = try largeIssueGraph()
    #expect(big.nodes.count == 300)
    let outline = IssueOutline(big)
    #expect(outline.sections.map(\.items.count) == [30, 60, 30, 30])
    #expect(outline.sections[1].items.first == "話題1の決定1" && outline.sections[1].items.last == "話題30の決定2")
    #expect(outline.sections[2].items == (1...30).map { "話題\($0)の問い3" })
    #expect(outline.sections[3].items.last == "話題30の作業（戸田、2/30まで）")
    #expect(outline.markdown.split(separator: "\n").count == 4 + 150)
}

// The judge's request has a size limit and the outline has none: past the limit the judge reads the newest items.
@Test func anOutlineCutToALimitKeepsEveryHeadingAndTheNewestItemsAndSaysHowManyWereLeftOut() throws {
    let outline = IssueOutline(try largeIssueGraph())
    #expect(outline.markdown(limit: outline.markdown.count) == outline.markdown)
    #expect(outline.markdown.count > 1_500)
    for limit in [1_500, 800, 400] {
        let cut = outline.markdown(limit: limit)
        let lines = cut.split(separator: "\n").map(String.init)
        #expect(cut.count <= limit)
        #expect(lines.filter { $0.hasPrefix("## ") } == ["## 話題", "## 決まったこと", "## 未決のこと", "## 次の作業"])
        #expect(lines.contains("- 話題30の決定2") && lines.contains("- 話題30の問い3"))
        #expect(lines.contains("- 話題30の作業（戸田、2/30まで）"))
        #expect(!lines.contains("- 話題1の決定1"))
        let kept = lines.filter { $0.hasPrefix("- 話題") && $0.contains("の決定") }.count
        #expect(lines.contains("- （古い\(60 - kept)件は省いた）"))
    }
}

/// A question someone took on as work has been left to that work: the outline no longer lists it as open.
@Test func aQuestionTakenOnAsWorkIsNotOpen() throws {
    let outline = IssueOutline(try graph([topic, open, action()], [#"{"from":"q1","rel":"次の作業","to":"a1"}"#]))
    #expect(outline.sections[2].items.isEmpty)
    #expect(outline.sections[3].items == ["見積もりを出す"])
}
