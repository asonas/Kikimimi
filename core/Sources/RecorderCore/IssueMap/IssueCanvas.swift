import Foundation

/// Lays an `IssueGraph` out as the 論点マップ, a JSON Canvas 1.0 file (https://jsoncanvas.org/spec/1.0/) that Obsidian opens.
///
/// Every topic with at least one question is a block, a group labelled with the topic. Inside it, four columns: what was
/// said, the questions, the decisions, the work. Whatever no question reaches ends in one more group, 論点に結びつかない項目.
/// Only the graph's own edges are drawn. The same graph always gives the same bytes: nothing here reads a clock, a random
/// seed or the order of a dictionary.
public enum IssueCanvas {
    public static func render(_ graph: IssueGraph) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try! encoder.encode(layout(graph))
    }

    /// The canvas beside a note named `noteStem`. A wikilink cannot reach a file whose name has `[ ] # ^ |`, so those
    /// become "-" and the note can still embed the map.
    public static func fileName(forNoteStem noteStem: String) -> String {
        String(noteStem.map { "[]#^|".contains($0) ? "-" : $0 }) + ".canvas"
    }

    static let unlinkedLabel = "論点に結びつかない項目"

    static func layout(_ graph: IssueGraph) -> Canvas {
        let placement = Placement(graph)
        var groups: [Canvas.Node] = [], cards: [Canvas.Node] = []
        var columnOf: [IssueGraph.NodeID: Int] = [:]
        var top = Size.groupHeader
        for block in placement.blocks {
            let label: String
            switch block {
            case .topic(let id): label = placement.node[id]!.text
            case .unlinked: label = unlinkedLabel
            }
            var bottom = top
            for column in Column.allCases {
                var y = top
                for node in placement.members[block, default: []] where Column(node.item.kind) == column {
                    let text = cardText(node, resolved: placement.resolved.contains(node.id))
                    let height = Size.height(of: text)
                    cards.append(Canvas.Node(id: nodeID(node.id), type: "text", x: column.x, y: y, width: Size.cardWidth,
                                             height: height, text: text, color: color(node, placement)))
                    columnOf[node.id] = column.rawValue
                    y += height + Size.rowGap
                }
                bottom = max(bottom, y - Size.rowGap)
            }
            groups.append(Canvas.Node(id: groupID(block), type: "group", x: 0, y: top - Size.groupHeader,
                                      width: Column.action.x + Size.cardWidth + Size.groupPadding,
                                      height: bottom - top + Size.groupHeader + Size.groupPadding, label: label))
            top = bottom + Size.groupPadding + Size.blockGap + Size.groupHeader
        }

        let edges: [Canvas.Edge] = graph.edges.map { edge in
            let (from, to) = (columnOf[edge.from]!, columnOf[edge.to]!)
            let sides: (String, String)? = from == to ? nil : from < to ? ("right", "left") : ("left", "right")
            return Canvas.Edge(id: "edge-\(edge.from.rawValue)-\(code(edge.relation))-\(edge.to.rawValue)",
                               fromNode: nodeID(edge.from), fromSide: sides?.0, toNode: nodeID(edge.to), toSide: sides?.1,
                               label: edge.relation == .related ? nil : edge.relation.rawValue)
        }
        // Array order is z-order in JSON Canvas: groups first, so every card is drawn above its group.
        return Canvas(nodes: groups + cards, edges: edges)
    }

    // MARK: - Placement

    enum Block: Hashable {
        case topic(IssueGraph.NodeID)
        case unlinked
    }

    /// Which block every node but a topic lands in. An explicit link decides first: a decision goes with a question it
    /// settles, work with a question or decision it follows, a point with a question it has an edge with. Among several,
    /// one in the node's own topic wins, then the earliest. Without a link, a node goes with its topic's block, and
    /// without a block to the unlinked group.
    struct Placement {
        let node: [IssueGraph.NodeID: IssueGraph.Node]
        let blocks: [Block]
        let members: [Block: [IssueGraph.Node]]
        let resolved: Set<IssueGraph.NodeID>

        init(_ graph: IssueGraph) {
            var node: [IssueGraph.NodeID: IssueGraph.Node] = [:]
            for entry in graph.nodes { node[entry.id] = entry }
            var hasQuestion = Set<IssueGraph.NodeID>()
            for entry in graph.nodes { if case .open(let topic) = entry.item { hasQuestion.insert(topic) } }
            let order = Dictionary(uniqueKeysWithValues: graph.nodes.enumerated().map { ($0.element.id, $0.offset) })

            var block: [IssueGraph.NodeID: Block] = [:]
            func place(_ kind: IssueGraph.Kind, anchors: (IssueGraph.Edge, IssueGraph.NodeID) -> IssueGraph.NodeID?) {
                for entry in graph.nodes where entry.item.kind == kind {
                    let topic = entry.item.topic!
                    let anchor = graph.edges.compactMap { anchors($0, entry.id) }.filter { block[$0] != nil }
                        .min { a, b in
                            let (sameA, sameB) = (node[a]!.item.topic == topic, node[b]!.item.topic == topic)
                            return sameA != sameB ? sameA : order[a]! < order[b]!
                        }
                    block[entry.id] = anchor.flatMap { block[$0] } ?? (hasQuestion.contains(topic) ? .topic(topic) : .unlinked)
                }
            }
            for entry in graph.nodes { if case .open(let topic) = entry.item { block[entry.id] = .topic(topic) } }
            place(.decision) { edge, id in edge.relation == .settles && edge.to == id ? edge.from : nil }
            place(.action) { edge, id in edge.relation == .next && edge.to == id ? edge.from : nil }
            place(.point) { edge, id in
                let other = edge.from == id ? edge.to : edge.to == id ? edge.from : nil
                return other.flatMap { node[$0]?.item.kind == .open ? $0 : nil }
            }

            var members: [Block: [IssueGraph.Node]] = [:]
            for entry in graph.nodes { if let target = block[entry.id] { members[target, default: []].append(entry) } }
            var blocks: [Block] = graph.nodes.compactMap {
                guard case .topic = $0.item, hasQuestion.contains($0.id) else { return nil }
                return .topic($0.id)
            }
            if members[.unlinked] != nil { blocks.append(.unlinked) }
            self.node = node; self.blocks = blocks; self.members = members
            self.resolved = Set(graph.edges.filter { $0.relation == .settles }.map(\.from))
        }
    }

    enum Column: Int, CaseIterable {
        case point, open, decision, action

        init?(_ kind: IssueGraph.Kind) {
            switch kind {
            case .topic: return nil
            case .point: self = .point
            case .open: self = .open
            case .decision: self = .decision
            case .action: self = .action
            }
        }

        var x: Int { Size.groupPadding + rawValue * (Size.cardWidth + Size.columnGap) }
    }

    // MARK: - Cards

    static func nodeID(_ id: IssueGraph.NodeID) -> String { "node-\(id.rawValue)" }
    /// Graph ids are letters, digits and "_", so a prefix with "-" cannot collide with them, and "unlinked" has none.
    static func groupID(_ block: Block) -> String {
        switch block {
        case .topic(let id): "topic-\(id.rawValue)"
        case .unlinked: "unlinked"
        }
    }

    private static func code(_ relation: IssueGraph.Relation) -> String {
        switch relation {
        case .settles: "settles"
        case .cause: "cause"
        case .reason: "reason"
        case .trigger: "trigger"
        case .next: "next"
        case .related: "related"
        }
    }

    /// Canvas preset colors: "1" red, "4" green, "5" cyan. A settled question loses its red.
    private static func color(_ node: IssueGraph.Node, _ placement: Placement) -> String? {
        switch node.item {
        case .open: placement.resolved.contains(node.id) ? nil : "1"
        case .decision: "4"
        case .action: "5"
        case .topic, .point: nil
        }
    }

    static func cardText(_ node: IssueGraph.Node, resolved: Bool) -> String {
        let text = markdownLiteral(node.text)
        switch node.item {
        case .topic: return text
        case .point(_, let speaker): return speaker.map { "\($0.rawValue)：\(text)" } ?? text
        case .open: return resolved ? "解決済み：\(text)" : "**未決** \(text)"
        case .decision: return "**決定** \(text)"
        case .action(_, let owner, let due):
            let who = owner.map { " " + markdownLiteral($0) } ?? ""
            let when = due.map { "（\(markdownLiteral($0))まで）" } ?? ""
            return "**作業**\(who)\(when)\n\(text)"
        }
    }

    /// The model's words, shown as they are: Obsidian renders a card as Markdown, so a `![[...]]` the model wrote must
    /// not embed a file from the vault, and `#`, `%%`, `$` or `==` must not turn the card into a heading, a comment,
    /// math or a highlight. CommonMark lets a backslash escape any ASCII punctuation.
    static func markdownLiteral(_ text: String) -> String {
        var escaped = ""
        for character in text {
            if "\\`*_[]#<>|~=$^%!{}".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        // A line that starts as a list item would become one
        if let first = escaped.first, first == "-" || first == "+" { return "\\" + escaped }
        if let marker = escaped.firstIndex(where: { !$0.isASCII || !$0.isNumber }), marker != escaped.startIndex,
           escaped[marker] == "." || escaped[marker] == ")" {
            escaped.insert("\\", at: marker)
        }
        return escaped
    }

    // MARK: - Sizes

    /// Obsidian draws a card's text at the note's font size (16px by default) and does not grow the card to fit. The
    /// height is estimated from the text, counting a CJK character as two half-width columns, so Japanese wraps as
    /// often as the estimate says. Integers only, so the file does not change with floating-point rounding.
    enum Size {
        static let cardWidth = 320, columnGap = 120, rowGap = 24
        static let groupPadding = 40, groupHeader = 60, blockGap = 80
        static let lineHeight = 26, verticalPadding = 36, minHeight = 70
        /// Half-width columns on one line: 320px less about 50px of padding, at 8px for a half-width character.
        static let columns = 33

        static func height(of text: String) -> Int {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { total, line in
                let width = line.reduce(0) { $0 + (isWide($1) ? 2 : 1) }
                return total + max(1, (width + columns - 1) / columns)
            }
            return max(minHeight, lines * lineHeight + verticalPadding)
        }

        private static func isWide(_ character: Character) -> Bool {
            guard let scalar = character.unicodeScalars.first?.value else { return false }
            return scalar >= 0x1100 && !(0xFF61...0xFFDC).contains(scalar)
        }
    }

    // MARK: - File

    struct Canvas: Encodable, Equatable {
        struct Node: Encodable, Equatable {
            var id: String
            var type: String
            var x: Int
            var y: Int
            var width: Int
            var height: Int
            var text: String?
            var label: String?
            var color: String?
        }
        struct Edge: Encodable, Equatable {
            var id: String
            var fromNode: String
            var fromSide: String?
            var toNode: String
            var toSide: String?
            var label: String?
        }
        var nodes: [Node]
        var edges: [Edge]
    }
}
