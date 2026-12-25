import Foundation
import Testing
@testable import RecorderCore

private func timeline(_ nodes: String, edges: String = "", times: String = "[00:00:00] 相手: 開始\n[00:01:00] 相手: 続き\n[00:05:00] 相手: 次") throws -> IssueGraph {
    try IssueGraph.parse(Data("{\"nodes\":[\(nodes)],\"edges\":[\(edges)]}".utf8), saidAt: TranscriptTimes(times))
}
private let topic = #"{"id":"t","kind":"topic","text":"公開"}"#

@Test func outlineSortsMentionsAndStartsANewSectionWhenReturningToATopic() throws {
    let graph = try timeline("""
    \(topic),
    {"id":"u","kind":"topic","text":"運用"},
    {"id":"c","kind":"point","topic":"t","text":"続報","at":"00:05:00"},
    {"id":"a","kind":"point","topic":"t","text":"準備","at":"00:00:00"},
    {"id":"b","kind":"decision","topic":"u","text":"当番を置く","at":"00:01:00"}
    """)
    let outline = IssueOutline(graph)
    #expect(outline.sections.map(\.title) == ["00:00:00 公開", "00:01:00 運用", "00:05:00 公開"])
    #expect(outline.sections.map(\.items) == [["準備"], ["当番を置く"], ["続報"]])
}

@Test func fiveMinutesSplitASectionAndEqualTimesKeepNodeThenMentionOrder() throws {
    let graph = try timeline("""
    \(topic),
    {"id":"a","kind":"point","topic":"t","text":"先"},
    {"id":"b","kind":"open","topic":"t","text":"後"},
    {"id":"c","kind":"decision","topic":"t","text":"五分後","at":"00:05:00"}
    """)
    #expect(IssueOutline(graph).sections.map(\.items) == [["先", "後"], ["五分後"]])
    #expect(IssueOutline(graph).sections.map(\.seconds) == [0, 300])
}

@Test(arguments: ["00:01:00", "00:05:00"])
func onlyQuestionsSettledInTheSameSectionAreHidden(at: String) throws {
    let graph = try timeline("""
    \(topic),
    {"id":"q","kind":"open","topic":"t","text":"いつ公開するか","at":"00:00:00"},
    {"id":"d","kind":"decision","topic":"t","text":"来月公開","at":"\(at)"}
    """, edges: #"{"from":"q","rel":"決着","to":"d"}"#)
    let outline = IssueOutline(graph)
    #expect(outline.markdown.contains("- いつ公開するか") == (at == "00:05:00"))
    #expect(outline.markdown.contains("- 来月公開"))
}

@Test func emptyTopicsHaveAHeadingAndAnEmptyGraphHasOnlyThePlaceholder() throws {
    #expect(IssueOutline(.blank).markdown == "まだありません")
    #expect(IssueOutline(try timeline(topic)).markdown == "## 00:00:00 公開")
    #expect(IssueOutline(try timeline(topic)).sections[0].items.isEmpty)
}

@Test func outlineLimitsKeepTheNewestWholeItemsAndTheirHeadings() throws {
    let graph = try timeline("""
    \(topic),
    {"id":"a","kind":"point","topic":"t","text":"\(String(repeating: "古", count: 100))"},
    {"id":"b","kind":"decision","topic":"t","text":"最新","at":"00:05:00"}
    """)
    let outline = IssueOutline(graph)
    #expect(outline.markdown(limit: outline.markdown.count) == outline.markdown)
    #expect(outline.markdown(limit: 60) == "（これより前の1件は省いた）\n## 00:05:00 公開\n- 最新")
    #expect(outline.markdown(limit: 10).count <= 10)
}

@Test func outlineBinarySearchMatchesLinearTrimmingAtEveryLengthBoundary() throws {
    let nodes = (0..<120).map { index in
        #"{"id":"p\#(index)","kind":"point","topic":"t","text":"要点\#(index)","at":"00:00:00"}"#
    }
    let outline = IssueOutline(try timeline(([topic] + nodes).joined(separator: ",")))
    let items = outline.sections[0].items
    // The original linear search's candidates, including the count-only result after every item is omitted.
    let candidates = [outline.markdown] + (1...items.count).map { dropped in
        let notice = "（これより前の\(dropped)件は省いた）"
        let suffix = items.dropFirst(dropped)
        return suffix.isEmpty ? notice : notice + "\n## \(outline.sections[0].title)" + suffix.map { "\n- \($0)" }.joined()
    }
    let limits = Set(candidates.flatMap { [$0.count - 1, $0.count, $0.count + 1] } + [-1, 0])
    for limit in limits {
        #expect(outline.markdown(limit: limit) == (candidates.first { $0.count <= limit } ?? ""))
    }
}

@Test(arguments: [
    (String?.some("森"), String?.some("金曜"), "依頼する（森、金曜まで）"),
    (nil, String?.some("金曜までに"), "依頼する（金曜までに）"),
    (String?.some("自分"), nil, "依頼する（自分）"),
    (nil, nil, "依頼する")
])
func actionMentionsIncludeOnlyKnownAttribution(owner: String?, due: String?, expected: String) throws {
    var node: [String: String] = ["id": "a", "kind": "action", "topic": "t", "text": "依頼する"]
    node["who"] = owner; node["due"] = due
    let json = String(decoding: try JSONSerialization.data(withJSONObject: node), as: UTF8.self)
    #expect(IssueOutline(try timeline(topic + "," + json)).sections[0].items == [expected])
}
