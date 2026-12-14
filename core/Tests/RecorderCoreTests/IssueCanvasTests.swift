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

/// Twelve topics, each with what was said, two questions, a decision, work, and links across topics.
private func longMeetingGraph() throws -> IssueGraph {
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
    return try IssueGraph.parse(Data(#"{"nodes":[\#(nodes.joined(separator: ","))],"edges":[\#(edges.joined(separator: ","))]}"#.utf8))
}

/// A long meeting. The map has no item limit, so every item must get its own place.
@Test func aLongMeetingStillGivesEveryItemItsOwnPlaceInsideItsBlock() throws {
    let parsed = try longMeetingGraph()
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

// MARK: - The layout as plain data

private extension IssueCanvas.Frame {
    func contains(_ other: IssueCanvas.Frame) -> Bool {
        x <= other.x && y <= other.y && other.maxX <= maxX && other.maxY <= maxY
    }
    func overlaps(_ other: IssueCanvas.Frame) -> Bool {
        x < other.maxX && other.x < maxX && y < other.maxY && other.y < maxY
    }
}

private extension IssueCanvas.Layout {
    func card(_ id: String) -> IssueCanvas.Card { cards.first { $0.id.rawValue == id }! }
}

private func largeFixture() throws -> Data {
    let url = try #require(Bundle.module.url(forResource: "issue-graph-large", withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

/// The graphs every layout rule is checked on: the small fixture, the 96-node meeting and the 62-node fixture.
private let mapGraphNames = ["18 nodes", "96 nodes", "62 nodes"]
private func mapGraph(_ name: String) throws -> IssueGraph {
    switch name {
    case "96 nodes": try longMeetingGraph()
    case "62 nodes": try IssueGraph.parse(largeFixture())
    default: try IssueGraph.parse(issueGraphFixture())
    }
}

private func adding(_ item: IssueGraph.Item, to graph: IssueGraph) -> IssueGraph {
    IssueGraph(nodes: graph.nodes + [IssueGraph.Node(id: .init(rawValue: "added"), item: item, text: "あとから足した項目")],
               edges: graph.edges)
}

@Test func theLayoutSaysWhatEachCardIsInPlainWords() throws {
    let layout = IssueCanvas.layout(try IssueGraph.parse(issueGraphFixture()), metrics: .app)
    #expect(layout.cards.count == 14)
    let open = layout.card("q3"), settled = layout.card("q1"), work = layout.card("a2")
    #expect(open.badge == "未決" && open.tint == .red && open.text == "延期を事前に告知するか")
    #expect(settled.badge == "解決済み" && settled.tint == .none)
    #expect(layout.card("d2").badge == "決定" && layout.card("d2").tint == .green)
    #expect(work.badge == "作業 佐倉（2/5まで）" && work.tint == .cyan && work.text == "v2.1 の競合解決の見積もり")
    #expect(layout.card("a3").badge == "作業 自分")
    #expect(layout.card("p1").badge == "相手" && layout.card("p1").kind == .point && layout.card("p1").column == .point)
    #expect(open.afterBadge == " 延期を事前に告知するか")
    // The badge of work can be long, so its words start on the next line
    #expect(work.afterBadge == "\nv2.1 の競合解決の見積もり")
}

@Test func aCardWithoutSpeakerOwnerOrDateHasLessToSayAndNothingIsEscaped() throws {
    let parsed = try IssueGraph.parse(Data(#"""
        {"nodes":[{"id":"t1","kind":"topic","text":"x"},
                  {"id":"p1","kind":"point","topic":"t1","text":"# ![[秘密]] 1. 一つ目"},
                  {"id":"q1","kind":"open","topic":"t1","text":"問い"},
                  {"id":"a1","kind":"action","topic":"t1","text":"- 見積もり"},
                  {"id":"a2","kind":"action","topic":"t1","who":"佐倉","text":"整理"},
                  {"id":"a3","kind":"action","topic":"t1","due":"2/5","text":"整理"}],
         "edges":[{"from":"p1","rel":"関連","to":"q1"}]}
        """#.utf8))
    let layout = IssueCanvas.layout(parsed, metrics: .app)
    #expect(layout.card("p1").badge == nil)
    #expect(layout.card("p1").afterBadge == layout.card("p1").text)
    #expect(layout.card("p1").text == "# ![[秘密]] 1. 一つ目")
    #expect(layout.card("a1").badge == "作業")
    #expect(layout.card("a1").text == "- 見積もり")
    #expect(layout.card("a2").badge == "作業 佐倉")
    #expect(layout.card("a3").badge == "作業（2/5まで）")
}

// The due date is in the speaker's words, which often already say まで.
@Test(arguments: [("2/5", "（2/5まで）"), ("金曜まで", "（金曜まで）"), ("来週の水曜までに", "（来週の水曜までに）")])
func aDueDateThatAlreadySaysUntilIsNotSaidTwice(due: String, shown: String) throws {
    let parsed = try IssueGraph.parse(Data(#"""
        {"nodes":[{"id":"t1","kind":"topic","text":"x"},
                  {"id":"a1","kind":"action","topic":"t1","who":"佐倉","due":"\#(due)","text":"整理"}]}
        """#.utf8))
    #expect(IssueCanvas.layout(parsed, metrics: .app).card("a1").badge == "作業 佐倉" + shown)
    #expect(try canvas(IssueCanvas.render(parsed)).cards.first?.text == "**作業** 佐倉\(shown)\n整理")
}

/// The file is the layout at the canvas metrics: the same frames, colours and links, with Markdown in the card text.
@Test(arguments: mapGraphNames) func theCanvasFileIsTheLayoutAtCanvasMetrics(name: String) throws {
    let parsed = try mapGraph(name)
    let layout = IssueCanvas.layout(parsed, metrics: .canvas)
    let file = try canvas(IssueCanvas.render(parsed))
    #expect(file.groups.map(\.id) == layout.blocks.map(\.id))
    #expect(file.groups.map(\.label) == layout.blocks.map(\.label))
    for block in layout.blocks {
        let group = file[block.id]
        #expect((group.x, group.y, group.width, group.height) == (block.frame.x, block.frame.y, block.frame.width, block.frame.height))
    }
    #expect(file.cards.map(\.id) == layout.cards.map { "node-\($0.id.rawValue)" })
    for card in layout.cards {
        let node = file["node-\(card.id.rawValue)"]
        #expect((node.x, node.y, node.width, node.height) == (card.frame.x, card.frame.y, card.frame.width, card.frame.height))
        #expect(node.color == card.tint.canvasColor)
    }
    #expect(file.edges.map(\.id) == layout.links.map(\.id))
    #expect(file.edges.map(\.label) == layout.links.map(\.label))
}

@Test func theMapForTheAppIsMuchNarrowerThanTheCanvasAndEachMetricsEstimatesWithItsOwnNumbers() throws {
    let parsed = try IssueGraph.parse(issueGraphFixture())
    #expect(IssueCanvas.layout(parsed).width == 1720)
    #expect(IssueCanvas.layout(parsed, metrics: .app).width < 860)
    // 20 CJK characters are 40 half-width columns; a line holds 33 on the canvas and 19 in the app
    let text = String(repeating: "競合解決", count: 5)
    #expect(IssueCanvas.Metrics.canvas.height(of: text) == 2 * 26 + 36)
    #expect(IssueCanvas.Metrics.app.height(of: text) == 3 * 17 + 12)
    #expect(IssueCanvas.Metrics.app.height(of: "延期") == 1 * 17 + 12)
}

/// In the app a card is as tall as the words are, as drawn: the badge, then what follows it.
@Test func aCardsHeightInTheAppIsEstimatedFromWhatIsDrawn() throws {
    let layout = IssueCanvas.layout(try IssueGraph.parse(issueGraphFixture()), metrics: .app)
    for card in layout.cards {
        #expect(card.frame.height == IssueCanvas.Metrics.app.height(of: (card.badge ?? "") + card.afterBadge), "\(card.id)")
    }
}

@Test(arguments: mapGraphNames, [IssueCanvas.Metrics.canvas, .app])
func noTwoCardsOverlapAndEveryCardSitsInsideItsBlock(name: String, metrics: IssueCanvas.Metrics) throws {
    let layout = IssueCanvas.layout(try mapGraph(name), metrics: metrics)
    for (index, card) in layout.cards.enumerated() {
        for other in layout.cards[(index + 1)...] { #expect(!card.frame.overlaps(other.frame), "\(card.id) overlaps \(other.id)") }
        #expect(layout.blocks.filter { $0.frame.contains(card.frame) }.count == 1, "\(card.id) is not inside exactly one block")
    }
    for (index, block) in layout.blocks.enumerated() {
        for other in layout.blocks[(index + 1)...] { #expect(!block.frame.overlaps(other.frame), "\(block.id) overlaps \(other.id)") }
    }
    #expect(layout.width == layout.blocks.map(\.frame.maxX).max())
    #expect(layout.height == layout.blocks.last?.frame.maxY)
}

/// Across columns a link leaves the side that faces its target. Inside one column nothing faces, so both ends take the
/// right side and the line bends out into the gap, instead of running over the cards between the two.
@Test(arguments: mapGraphNames, [IssueCanvas.Metrics.canvas, .app])
func aLinkLeavesTheSideThatFacesItsTargetAndAnEdgeInOneColumnBendsOutOnTheRight(name: String, metrics: IssueCanvas.Metrics) throws {
    let parsed = try mapGraph(name)
    let layout = IssueCanvas.layout(parsed, metrics: metrics)
    #expect(layout.links.count == parsed.edges.count)
    for link in layout.links {
        let from = layout.card(link.from.rawValue), to = layout.card(link.to.rawValue)
        if from.column == to.column {
            #expect(link.fromSide == .right && link.toSide == .right, "\(link.id)")
        } else if from.column.rawValue < to.column.rawValue {
            #expect(link.fromSide == .right && link.toSide == .left && from.frame.maxX < to.frame.x, "\(link.id)")
        } else {
            #expect(link.fromSide == .left && link.toSide == .right && to.frame.maxX < from.frame.x, "\(link.id)")
        }
    }
}

/// A reader of the file picks the sides of a link inside one column, so the file leaves them out.
@Test func theFileLeavesLinksInsideOneColumnWithoutSides() throws {
    let parsed = try IssueGraph.parse(issueGraphFixture())
    let layout = IssueCanvas.layout(parsed, metrics: .canvas)
    let file = try canvas(IssueCanvas.render(parsed))
    let inside = layout.links.filter { layout.card($0.from.rawValue).column == layout.card($0.to.rawValue).column }
    #expect(inside.map(\.id) == ["edge-d1-reason-d2"])
    for link in inside {
        let edge = try #require(file.edges.first { $0.id == link.id })
        #expect(edge.fromSide == nil && edge.toSide == nil)
    }
    #expect(layout.links.filter { !inside.contains($0) }.allSatisfy { link in file.edges.first { $0.id == link.id }?.fromSide != nil })
}

/// A node added to the last topic takes the next place of its column, so nothing above or beside it moves.
@Test(arguments: mapGraphNames) func aNodeAddedToTheLastTopicMovesNothingBeforeIt(name: String) throws {
    let parsed = try mapGraph(name)
    let before = IssueCanvas.layout(parsed, metrics: .app)
    let lastIndex = try #require(before.blocks.lastIndex { $0.topic != nil })
    let last = before.blocks[lastIndex]
    let topic = try #require(last.topic)
    for item in [IssueGraph.Item.point(topic: topic, speaker: nil), .open(topic: topic), .decision(topic: topic),
                 .action(topic: topic, owner: "戸田", due: nil)] {
        let after = IssueCanvas.layout(adding(item, to: parsed), metrics: .app)
        #expect(after.cards.count == before.cards.count + 1)
        #expect(after.blocks[..<lastIndex] == before.blocks[..<lastIndex])
        let grown = after.blocks[lastIndex]
        #expect(grown.id == last.id && grown.frame.y == last.frame.y && grown.frame.height >= last.frame.height)
        #expect(grown.frame.contains(after.card("added").frame))
        // The group of what no question reaches follows the last topic, so it may move down, and only down
        let delta = grown.frame.maxY - last.frame.maxY
        for card in before.cards {
            let now = after.card(card.id.rawValue).frame
            if before.blocks[...lastIndex].contains(where: { $0.frame.contains(card.frame) }) {
                #expect(now == card.frame, "\(card.id) moved")
            } else {
                #expect(now.x == card.frame.x && now.y == card.frame.y + delta, "\(card.id) did not follow the last topic down")
            }
        }
    }
}

/// A node added to an earlier block pushes what lies below it down, and nothing else.
@Test(arguments: mapGraphNames) func aNodeAddedToAnEarlierBlockKeepsEveryColumnAndEveryOrder(name: String) throws {
    let parsed = try mapGraph(name)
    let before = IssueCanvas.layout(parsed, metrics: .app)
    let topic = try #require(before.blocks[0].topic)
    for item in [IssueGraph.Item.point(topic: topic, speaker: .me), .decision(topic: topic)] {
        let after = IssueCanvas.layout(adding(item, to: parsed), metrics: .app)
        #expect(after.blocks.map(\.id) == before.blocks.map(\.id))
        #expect(after.blocks.map(\.frame.y) == after.blocks.map(\.frame.y).sorted())
        #expect(after.blocks[0].frame.contains(after.card("added").frame))
        for card in before.cards {
            let now = after.card(card.id.rawValue).frame
            #expect(now.x == card.frame.x && now.width == card.frame.width, "\(card.id) changed column")
            #expect(now.y >= card.frame.y, "\(card.id) moved up")
        }
        // Cards of one column keep their order from top to bottom, whichever block they are in
        for a in before.cards {
            for b in before.cards where a.frame.x == b.frame.x && a.frame.y < b.frame.y {
                #expect(after.card(a.id.rawValue).frame.y < after.card(b.id.rawValue).frame.y, "\(a.id) and \(b.id) changed order")
            }
        }
    }
}

/// The fixture the app's map is looked at with: a fictional meeting long enough that the map has to scroll.
@Test func theLargeFixtureIsAMeetingThatUsesEveryKindOfNodeAndLink() throws {
    let data = try largeFixture()
    let parsed = try IssueGraph.parse(data)
    #expect(parsed.nodes.count == 62)
    #expect(parsed.edges.count == 46)
    // parse drops an edge it cannot place without a word, so compare with what the file says
    let written = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(parsed.edges.count == (written["edges"] as? [Any])?.count)
    #expect(Dictionary(grouping: parsed.nodes, by: \.item.kind).mapValues(\.count)
            == [.topic: 8, .point: 17, .open: 14, .decision: 10, .action: 13])
    #expect(Set(parsed.edges.map(\.relation)) == Set(IssueGraph.Relation.allCases))
    #expect(parsed.nodes.map(\.text.count).max()! >= 55)

    let layout = IssueCanvas.layout(parsed, metrics: .app)
    let questions = layout.cards.filter { $0.kind == .open }
    #expect(questions.filter { $0.tint == .none }.count == 8)
    #expect(questions.filter { $0.tint == .red }.count == 6)
    let work = layout.cards.filter { $0.kind == .action }.compactMap(\.badge)
    #expect(work.contains("作業") && work.contains("作業 戸田") && work.contains("作業 佐倉（4/15まで）"))
    #expect(Set(parsed.nodes.compactMap { node -> String? in
        if case .action(_, let owner, _) = node.item { owner } else { nil }
    }) == ["佐倉", "戸田", "宮下", "自分"])

    // Seven topics with a question, and one with none whose items reach no question
    #expect(layout.blocks.count == 8)
    let unlinked = try #require(layout.blocks.last)
    #expect(unlinked.topic == nil)
    #expect(layout.cards.filter { unlinked.frame.contains($0.frame) }.map(\.id.rawValue) == ["p16", "p17", "d10", "a13"])

    func block(of id: String) -> String { layout.blocks.first { $0.frame.contains(layout.card(id).frame) }!.id }
    let across = layout.links.filter { block(of: $0.from.rawValue) != block(of: $0.to.rawValue) }
    #expect(across.count >= 4)
    let inside = layout.links.filter { layout.card($0.from.rawValue).column == layout.card($0.to.rawValue).column }
    #expect(inside.count >= 5)
    #expect(inside.contains { block(of: $0.from.rawValue) != block(of: $0.to.rawValue) } && inside.contains { $0.label == nil })
}

/// A link inside one column that spans blocks still leaves and enters on the right, over no card.
@Test func aLinkInsideOneColumnAcrossBlocksStaysBesideTheColumn() throws {
    let layout = IssueCanvas.layout(try IssueGraph.parse(largeFixture()), metrics: .app)
    let link = try #require(layout.links.first { $0.id == "edge-d4-reason-d1" })
    let (from, to) = (layout.card("d4"), layout.card("d1"))
    #expect(from.column == .decision && to.column == .decision && from.frame.y > to.frame.y)
    #expect(link.fromSide == .right && link.toSide == .right)
    // Between the two ends sit more cards of the same column: the line passes them on the right, not over them
    #expect(layout.cards.contains { $0.column == .decision && $0.frame.y > to.frame.y && $0.frame.y < from.frame.y })
}
