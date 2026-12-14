import Foundation
import Testing
@testable import RecorderCore

/// The file as a JSON Canvas reader sees it.
private struct CanvasFile: Decodable {
    struct Node: Decodable {
        let id: String, type: String
        let x: Int, y: Int, width: Int, height: Int
        let text: String?, label: String?, color: String?
        func contains(_ other: Node) -> Bool {
            x <= other.x && y <= other.y && other.x + other.width <= x + width && other.y + other.height <= y + height
        }
        func overlaps(_ other: Node) -> Bool {
            x < other.x + other.width && other.x < x + width && y < other.y + other.height && other.y < y + height
        }
    }
    struct Edge: Decodable {
        let id: String, fromNode: String, toNode: String
        let fromSide: String?, toSide: String?, label: String?
    }
    let nodes: [Node]
    let edges: [Edge]
    subscript(id: String) -> Node { nodes.first { $0.id == id }! }
    var cards: [Node] { nodes.filter { $0.type == "text" } }
    var groups: [Node] { nodes.filter { $0.type == "group" } }
}

private func canvas(_ data: Data) throws -> CanvasFile { try JSONDecoder().decode(CanvasFile.self, from: data) }
private func fixtureCanvas() throws -> CanvasFile { try canvas(IssueCanvas.render(IssueGraph.parse(issueGraphFixture()))) }

@Test func theCanvasIsValidJSONCanvasWithGroupsBelowCards() throws {
    let file = try fixtureCanvas()
    let ids = file.nodes.map(\.id) + file.edges.map(\.id)
    #expect(Set(ids).count == ids.count)
    let nodeIDs = Set(file.nodes.map(\.id))
    for edge in file.edges { #expect(nodeIDs.contains(edge.fromNode) && nodeIDs.contains(edge.toNode)) }
    // JSON Canvas draws the array in order, so a group listed after a card would cover it
    let firstCard = try #require(file.nodes.firstIndex { $0.type == "text" })
    #expect(file.nodes[firstCard...].allSatisfy { $0.type == "text" })
    #expect(file.nodes.allSatisfy { $0.width > 0 && $0.height > 0 && ($0.color.map { ["1", "2", "3", "4", "5", "6"].contains($0) } ?? true) })
    let sides: Set<String> = ["top", "right", "bottom", "left"]
    #expect(file.edges.allSatisfy { ($0.fromSide.map(sides.contains) ?? true) && ($0.toSide.map(sides.contains) ?? true) })
}

@Test func eachQuestionsBlockHoldsWhatWasSaidAboutItWhatSettledItAndTheWorkThatFollows() throws {
    let file = try fixtureCanvas()
    #expect(file.groups.map(\.label) == ["リリース日", "同期機能の遅れ", "告知", "論点に結びつかない項目"])
    let blocks: [String: [String]] = [
        "topic-t1": ["node-p1", "node-q1", "node-d2"],
        "topic-t2": ["node-p2", "node-p3", "node-q2", "node-d1", "node-a2"],
        "topic-t4": ["node-p5", "node-q3", "node-a3"],
        "unlinked": ["node-p4", "node-d3", "node-a1"],
    ]
    for (group, members) in blocks {
        for card in file.cards {
            #expect(file[group].contains(card) == members.contains(card.id), "\(card.id) in \(group)")
        }
    }
    // Left to right: what was said, the question, the decision, the work
    #expect(file["node-p2"].x < file["node-q2"].x)
    #expect(file["node-q2"].x < file["node-d1"].x)
    #expect(file["node-d1"].x < file["node-a2"].x)
    #expect(file["node-q3"].x < file["node-a3"].x)
    for (index, card) in file.cards.enumerated() {
        for other in file.cards[(index + 1)...] { #expect(!card.overlaps(other), "\(card.id) overlaps \(other.id)") }
    }
}

@Test func aQuestionIsSettledOnlyWhenTheGraphSaysSo() throws {
    let file = try fixtureCanvas()
    for id in ["node-q1", "node-q2"] {
        #expect(file[id].text?.hasPrefix("解決済み") == true)
        #expect(file[id].color == nil)
    }
    #expect(file["node-q3"].text == "**未決** 延期を事前に告知するか")
    #expect(file["node-q3"].color == "1")
    #expect(file["node-d2"].color == "4")
    #expect(file["node-a2"].text == "**作業** 佐倉（2/5まで）\nv2.1 の競合解決の見積もり")
    #expect(file["node-a3"].text == "**作業** 自分\n告知方針を決めて共有")
    #expect(file["node-a2"].color == "5")
    #expect(file["node-p1"].text == "相手：当初は 2/10 予定。同期機能の遅れで厳しい")
}

/// 関連 is the plain link, so it has no label, as the prototype drew what was said about a question.
@Test func onlyTheGraphsOwnEdgesAreDrawn() throws {
    let file = try fixtureCanvas()
    let drawn = Set(file.edges.map { "\($0.fromNode) \($0.label ?? "") \($0.toNode)" })
    #expect(drawn == [
        "node-p1  node-q1", "node-q1 決着 node-d2", "node-p2 原因 node-q1", "node-p2 理由 node-q2", "node-p3  node-q2",
        "node-q2 決着 node-d1", "node-d1 理由 node-d2", "node-d2 きっかけ node-q3", "node-d1 次の作業 node-a2",
        "node-p5  node-q3", "node-q3 次の作業 node-a3",
    ])
}

/// A side is fixed only between columns, pointing the way the columns lie, so no edge leaves a card away from its target.
@Test func anEdgeWithSidesRunsFromTheNearSideToTheNearSide() throws {
    let file = try fixtureCanvas()
    for edge in file.edges where edge.fromSide != nil || edge.toSide != nil {
        let from = file[edge.fromNode], to = file[edge.toNode]
        if edge.fromSide == "right" {
            #expect(edge.toSide == "left" && from.x + from.width < to.x, "\(edge.id)")
        } else {
            #expect(edge.fromSide == "left" && edge.toSide == "right" && to.x + to.width < from.x, "\(edge.id)")
        }
    }
    // A decision and the decision it explains share a column: the reader picks the sides
    let reason = try #require(file.edges.first { $0.fromNode == "node-d1" && $0.toNode == "node-d2" })
    #expect(reason.fromSide == nil && reason.toSide == nil)
}

/// A long meeting: twelve topics, each with what was said, two questions, a decision, work, and links across topics.
/// The map has no item limit, so every one of them must get its own place.
@Test func aLongMeetingStillGivesEveryItemItsOwnPlaceInsideItsBlock() throws {
    var nodes: [String] = [], edges: [String] = []
    for t in 1...12 {
        nodes.append(#"{"id":"t\#(t)","kind":"topic","text":"話題\#(t)"}"#)
        for p in 1...3 {
            nodes.append(#"{"id":"p\#(t)_\#(p)","kind":"point","topic":"t\#(t)","speaker":"相手","text":"\#(String(repeating: "発言の要点", count: p * 4))"}"#)
            edges.append(#"{"from":"p\#(t)_\#(p)","rel":"関連","to":"q\#(t)_1"}"#)
        }
        for q in 1...2 { nodes.append(#"{"id":"q\#(t)_\#(q)","kind":"open","topic":"t\#(t)","text":"問い\#(t)の\#(q)"}"#) }
        nodes.append(#"{"id":"d\#(t)","kind":"decision","topic":"t\#(t)","text":"決定\#(t)"}"#)
        nodes.append(#"{"id":"a\#(t)","kind":"action","topic":"t\#(t)","who":"戸田","text":"作業\#(t)"}"#)
        edges += [#"{"from":"q\#(t)_1","rel":"決着","to":"d\#(t)"}"#, #"{"from":"d\#(t)","rel":"次の作業","to":"a\#(t)"}"#]
        if t > 1 { edges.append(#"{"from":"d\#(t - 1)","rel":"きっかけ","to":"q\#(t)_2"}"#) }
    }
    let parsed = try IssueGraph.parse(Data(#"{"nodes":[\#(nodes.joined(separator: ","))],"edges":[\#(edges.joined(separator: ","))]}"#.utf8))
    #expect(parsed.nodes.count == 96)
    let file = try canvas(IssueCanvas.render(parsed))
    #expect(file.cards.count == 84)
    #expect(file.groups.count == 12)
    #expect(file.edges.count == parsed.edges.count)
    for (index, card) in file.cards.enumerated() {
        for other in file.cards[(index + 1)...] { #expect(!card.overlaps(other), "\(card.id) overlaps \(other.id)") }
        // node-p3_2, node-q3_1, node-d3 and node-a3 all belong to topic t3
        let topic = card.id.dropFirst("node-".count + 1).prefix { $0.isNumber }
        #expect(file["topic-t\(topic)"].contains(card), "\(card.id) outside its block")
    }
    for (index, group) in file.groups.enumerated() {
        for other in file.groups[(index + 1)...] { #expect(!group.overlaps(other), "\(group.id) overlaps \(other.id)") }
    }
}

/// issue-map.canvas was rendered by another process. Hashing is seeded per process, so a layout that followed a
/// dictionary's order would differ from it here even when two renders in one process agree.
@Test func theSameGraphGivesTheSameBytes() throws {
    let url = try #require(Bundle.module.url(forResource: "issue-map", withExtension: "canvas", subdirectory: "Fixtures"))
    let expected = try Data(contentsOf: url)
    let parsed = try IssueGraph.parse(issueGraphFixture())
    #expect(IssueCanvas.render(parsed) == expected)
    #expect(IssueCanvas.render(try IssueGraph.parse(parsed.encoded())) == expected)
}

@Test func theModelsWordsCannotEmbedAFileOrBecomeAHeading() throws {
    let parsed = try IssueGraph.parse(Data(#"""
        {"nodes":[{"id":"t1","kind":"topic","text":"x"},
                  {"id":"p1","kind":"point","topic":"t1","text":"# ![[秘密]] %%隠す%% $x$ ==強調=="},
                  {"id":"p2","kind":"point","topic":"t1","text":"1. 一つ目"},
                  {"id":"p3","kind":"point","topic":"t1","text":"- 箇条"}],
         "edges":[]}
        """#.utf8))
    let file = try canvas(IssueCanvas.render(parsed))
    #expect(file["node-p1"].text == ##"\# \!\[\[秘密\]\] \%\%隠す\%\% \$x\$ \=\=強調\=\="##)
    #expect(file["node-p2"].text == #"1\. 一つ目"#)
    #expect(file["node-p3"].text == #"\- 箇条"#)
}

@Test func aCardIsTallEnoughForItsJapaneseText() throws {
    // Obsidian's default card text: 16px, 1.5 line height (24px), with padding above and below. A 320px card holds
    // about 16 CJK characters a line, so 80 of them take five lines.
    let long = IssueCanvas.Size.height(of: String(repeating: "競合解決", count: 20))
    #expect(long >= 5 * 24 + 24)
    #expect(IssueCanvas.Size.height(of: "延期") >= 24 + 24)
}

@Test func aNoteNameThatAWikilinkCannotReachGivesACanvasNameThatItCan() {
    #expect(IssueCanvas.fileName(forNoteStem: "2026-11-09_2330_定例_#12") == "2026-11-09_2330_定例_-12.canvas")
    #expect(IssueCanvas.fileName(forNoteStem: "a[b]c^d|e") == "a-b-c-d-e.canvas")
}
