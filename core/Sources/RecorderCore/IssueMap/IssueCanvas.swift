import Foundation

/// Lays an `IssueGraph` out as the 論点マップ, a JSON Canvas 1.0 file (https://jsoncanvas.org/spec/1.0/) that Obsidian opens,
/// and as plain data (`layout`) that the app draws itself.
///
/// Every topic with at least one question is a block, a group labelled with the topic. Inside it, four columns: what was
/// said, the questions, the decisions, the work. Whatever no question reaches ends in one more group, 論点に結びつかない項目.
/// Only the graph's own edges are drawn. The same graph always gives the same bytes: nothing here reads a clock, a random
/// seed or the order of a dictionary.
public enum IssueCanvas {
    public static func render(_ graph: IssueGraph) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try! encoder.encode(file(graph))
    }

    /// The canvas beside a note named `noteStem`. A wikilink cannot reach a file whose name has `[ ] # ^ |`, so those
    /// become "-" and the note can still embed the map.
    public static func fileName(forNoteStem noteStem: String) -> String {
        String(noteStem.map { "[]#^|".contains($0) ? "-" : $0 }) + ".canvas"
    }

    static let unlinkedLabel = "論点に結びつかない項目"

    /// The file is the `.canvas` layout, with each card's Markdown, and a link's sides only where its cards are in
    /// different columns: a reader of the file picks the sides of a link inside one column.
    static func file(_ graph: IssueGraph) -> Canvas {
        let placed = layout(graph, metrics: .canvas)
        let columnOf = Dictionary(uniqueKeysWithValues: placed.cards.map { ($0.id, $0.column) })
        let groups = placed.blocks.map {
            Canvas.Node(id: $0.id, type: "group", x: $0.frame.x, y: $0.frame.y, width: $0.frame.width,
                        height: $0.frame.height, label: $0.label)
        }
        let cards = placed.cards.map {
            Canvas.Node(id: nodeID($0.id), type: "text", x: $0.frame.x, y: $0.frame.y, width: $0.frame.width,
                        height: $0.frame.height, text: $0.markdown, color: $0.tint.canvasColor)
        }
        let edges = placed.links.map { link in
            let sides = columnOf[link.from] == columnOf[link.to] ? nil : (link.fromSide.rawValue, link.toSide.rawValue)
            return Canvas.Edge(id: link.id, fromNode: nodeID(link.from), fromSide: sides?.0, toNode: nodeID(link.to),
                               toSide: sides?.1, label: link.label)
        }
        // Array order is z-order in JSON Canvas: groups first, so every card is drawn above its group.
        return Canvas(nodes: groups + cards, edges: edges)
    }

    // MARK: - Layout

    /// Where everything goes, in whole units of `metrics`. A block holds one question's cards from the top, a column at
    /// a time, in the order of the graph's nodes. So a node added to the graph never moves a card above or beside it:
    /// it takes the next place of its column in its block, and only what lies below it moves down.
    public static func layout(_ graph: IssueGraph, metrics: Metrics = .canvas) -> Layout {
        let placement = Placement(graph)
        var blocks: [Block] = [], cards: [Card] = []
        var top = metrics.groupHeader
        for key in placement.blocks {
            let label: String, topic: IssueGraph.NodeID?
            switch key {
            case .topic(let id): (label, topic) = (placement.node[id]!.text, id)
            case .unlinked: (label, topic) = (unlinkedLabel, nil)
            }
            var bottom = top
            for column in Column.allCases {
                var y = top
                for node in placement.members[key, default: []] where Column(node.item.kind) == column {
                    let resolved = placement.resolved.contains(node.id)
                    let card = Card(node, resolved: resolved, column: column, y: y, metrics: metrics)
                    cards.append(card)
                    y += card.frame.height + metrics.rowGap
                }
                bottom = max(bottom, y - metrics.rowGap)
            }
            blocks.append(Block(id: groupID(key), topic: topic, label: label,
                                frame: Frame(x: 0, y: top - metrics.groupHeader,
                                             width: Column.action.x(metrics) + metrics.cardWidth + metrics.groupPadding,
                                             height: bottom - top + metrics.groupHeader + metrics.groupPadding)))
            top = bottom + metrics.groupPadding + metrics.blockGap + metrics.groupHeader
        }

        let columnOf = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0.column) })
        let links = graph.edges.map { edge in
            let (from, to) = (columnOf[edge.from]!.rawValue, columnOf[edge.to]!.rawValue)
            // Across columns the line leaves the side that faces the other column. Inside one column nothing faces:
            // both ends take the right side, so the line bends out into the gap beside the column instead of running
            // over the cards between the two.
            let sides: (Side, Side) = from == to ? (.right, .right) : from < to ? (.right, .left) : (.left, .right)
            return Link(id: "edge-\(edge.from.rawValue)-\(code(edge.relation))-\(edge.to.rawValue)", from: edge.from,
                        to: edge.to, relation: edge.relation, label: edge.relation == .related ? nil : edge.relation.rawValue,
                        fromSide: sides.0, toSide: sides.1)
        }
        return Layout(blocks: blocks, cards: cards, links: links, width: blocks.map(\.frame.maxX).max() ?? 0,
                      height: blocks.last?.frame.maxY ?? 0)
    }

    public struct Layout: Sendable, Equatable {
        public let blocks: [Block]
        /// In reading order: block by block, column by column, top to bottom.
        public let cards: [Card]
        public let links: [Link]
        /// The right and bottom edges of the blocks, so the size of the whole map. Zero for a graph without a block.
        public let width: Int
        public let height: Int
    }

    public struct Frame: Sendable, Hashable {
        public let x: Int
        public let y: Int
        public let width: Int
        public let height: Int
        public var maxX: Int { x + width }
        public var maxY: Int { y + height }
    }

    /// A topic with a question, or the group of what no question reaches.
    public struct Block: Sendable, Equatable, Identifiable {
        public let id: String
        /// The topic's node; nil for the group of what no question reaches.
        public let topic: IssueGraph.NodeID?
        public let label: String
        public let frame: Frame
    }

    public enum Column: Int, Sendable, CaseIterable {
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

        func x(_ metrics: Metrics) -> Int { metrics.groupPadding + rawValue * (metrics.cardWidth + metrics.columnGap) }
    }

    /// The canvas preset colours a card has: "1" red, "4" green, "5" cyan. A settled question loses its red.
    public enum Tint: Sendable {
        case none, red, green, cyan

        var canvasColor: String? {
            switch self {
            case .none: nil
            case .red: "1"
            case .green: "4"
            case .cyan: "5"
            }
        }
    }

    public struct Card: Sendable, Equatable, Identifiable {
        public let id: IssueGraph.NodeID
        public let kind: IssueGraph.Kind
        public let column: Column
        public let frame: Frame
        /// What the card is, in the words of the canvas: 未決, 解決済み, 決定, 作業 with its owner and （dueまで）, or the
        /// speaker, 自分 or 相手. Nil for a point nobody is known to have said.
        public let badge: String?
        /// The model's words, as they are (the file escapes them as Markdown, this does not).
        public let text: String
        public let tint: Tint
        /// What follows the badge on the card: a new line for work, whose badge can be long, else a space.
        public var afterBadge: String { Self.afterBadge(badge: badge, kind: kind, text: text) }
        /// The text as the file holds it, which is also what the file's card heights were estimated from.
        let markdown: String

        init(_ node: IssueGraph.Node, resolved: Bool, column: Column, y: Int, metrics: Metrics) {
            let kind = node.item.kind, badge = Self.badge(node, resolved: resolved)
            let markdown = IssueCanvas.cardText(node, resolved: resolved)
            let shown = (badge ?? "") + Self.afterBadge(badge: badge, kind: kind, text: node.text)
            self.id = node.id
            self.kind = kind
            self.column = column
            self.text = node.text
            self.badge = badge
            self.tint = Self.tint(node, resolved: resolved)
            self.markdown = markdown
            self.frame = Frame(x: column.x(metrics), y: y, width: metrics.cardWidth,
                               height: metrics.height(of: metrics.measuresMarkdown ? markdown : shown))
        }

        private static func afterBadge(badge: String?, kind: IssueGraph.Kind, text: String) -> String {
            (badge == nil ? "" : kind == .action ? "\n" : " ") + text
        }

        private static func badge(_ node: IssueGraph.Node, resolved: Bool) -> String? {
            switch node.item {
            case .topic: nil
            case .point(_, let speaker): speaker?.rawValue
            case .open: resolved ? "解決済み" : "未決"
            case .decision: "決定"
            case .action(_, let owner, let due): "作業" + (owner.map { " " + $0 } ?? "") + (due.map { "（\($0)まで）" } ?? "")
            }
        }

        private static func tint(_ node: IssueGraph.Node, resolved: Bool) -> Tint {
            switch node.item {
            case .open: resolved ? .none : .red
            case .decision: .green
            case .action: .cyan
            case .topic, .point: .none
            }
        }
    }

    public enum Side: String, Sendable {
        case left, right
    }

    /// One of the graph's edges. Both ends always have a side; `Column` explains which.
    public struct Link: Sendable, Equatable, Identifiable {
        public let id: String
        public let from: IssueGraph.NodeID
        public let to: IssueGraph.NodeID
        public let relation: IssueGraph.Relation
        /// The relation's word, except for 関連, the plain link, which has none.
        public let label: String?
        public let fromSide: Side
        public let toSide: Side
    }

    // MARK: - Placement

    enum BlockKey: Hashable {
        case topic(IssueGraph.NodeID)
        case unlinked
    }

    /// Which block every node but a topic lands in. An explicit link decides first: a decision goes with a question it
    /// settles, work with a question or decision it follows, a point with a question it has an edge with. Among several,
    /// one in the node's own topic wins, then the earliest. Without a link, a node goes with its topic's block, and
    /// without a block to the unlinked group.
    struct Placement {
        let node: [IssueGraph.NodeID: IssueGraph.Node]
        let blocks: [BlockKey]
        let members: [BlockKey: [IssueGraph.Node]]
        let resolved: Set<IssueGraph.NodeID>

        init(_ graph: IssueGraph) {
            var node: [IssueGraph.NodeID: IssueGraph.Node] = [:]
            for entry in graph.nodes { node[entry.id] = entry }
            var hasQuestion = Set<IssueGraph.NodeID>()
            for entry in graph.nodes { if case .open(let topic) = entry.item { hasQuestion.insert(topic) } }
            let order = Dictionary(uniqueKeysWithValues: graph.nodes.enumerated().map { ($0.element.id, $0.offset) })

            var block: [IssueGraph.NodeID: BlockKey] = [:]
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

            var members: [BlockKey: [IssueGraph.Node]] = [:]
            for entry in graph.nodes { if let target = block[entry.id] { members[target, default: []].append(entry) } }
            var blocks: [BlockKey] = graph.nodes.compactMap {
                guard case .topic = $0.item, hasQuestion.contains($0.id) else { return nil }
                return .topic($0.id)
            }
            if members[.unlinked] != nil { blocks.append(.unlinked) }
            self.node = node; self.blocks = blocks; self.members = members
            self.resolved = Set(graph.edges.filter { $0.relation == .settles }.map(\.from))
        }
    }

    // MARK: - Cards

    static func nodeID(_ id: IssueGraph.NodeID) -> String { "node-\(id.rawValue)" }
    /// Graph ids are letters, digits and "_", so a prefix with "-" cannot collide with them, and "unlinked" has none.
    static func groupID(_ block: BlockKey) -> String {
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

    /// Sizes in the unit of the surface that draws them: pixels of a canvas, points of the app.
    public struct Metrics: Sendable, Equatable {
        public let cardWidth: Int
        public let columnGap: Int
        public let rowGap: Int
        public let groupPadding: Int
        public let groupHeader: Int
        public let blockGap: Int
        /// The size of a card's text and the height of a line of it.
        public let textSize: Int
        public let lineHeight: Int
        public let horizontalPadding: Int
        /// Above and below the text together.
        public let verticalPadding: Int
        public let minHeight: Int
        /// Half-width columns left unused on a line: proportional text and line-break rules wrap before the estimate does.
        public let wrapSlack: Int
        /// Whether a card's height is estimated from its Markdown, as the file's always was, or from the text as drawn.
        let measuresMarkdown: Bool

        /// Half-width columns on one line, counting a CJK character as two: a half-width character is half a `textSize`.
        public var columns: Int { (cardWidth - 2 * horizontalPadding) / (textSize / 2) - wrapSlack }

        /// Obsidian draws a card's text at the note's font size (16px by default) and does not grow the card to fit.
        /// The height is estimated from the text, so Japanese wraps as often as the estimate says. Integers only, so
        /// the file does not change with floating-point rounding.
        public static let canvas = Metrics(cardWidth: 320, columnGap: 120, rowGap: 24, groupPadding: 40, groupHeader: 60,
                                           blockGap: 80, textSize: 16, lineHeight: 26, horizontalPadding: 25,
                                           verticalPadding: 36, minHeight: 70, wrapSlack: 0, measuresMarkdown: true)

        /// For a small window: cards 136 wide hold ten CJK characters a line, and the gap beside a column holds the
        /// longest relation label (4 characters) at the label size the view uses.
        public static let app = Metrics(cardWidth: 136, columnGap: 56, rowGap: 8, groupPadding: 20, groupHeader: 28,
                                        blockGap: 20, textSize: 12, lineHeight: 17, horizontalPadding: 8,
                                        verticalPadding: 12, minHeight: 28, wrapSlack: 1, measuresMarkdown: false)

        public func height(of text: String) -> Int {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { total, line in
                let width = line.reduce(0) { $0 + (Self.isWide($1) ? 2 : 1) }
                return total + max(1, (width + columns - 1) / columns)
            }
            return max(minHeight, lines * lineHeight + verticalPadding)
        }

        private static func isWide(_ character: Character) -> Bool {
            guard let scalar = character.unicodeScalars.first?.value else { return false }
            return scalar >= 0x1100 && !(0xFF61...0xFFDC).contains(scalar)
        }
    }

    /// The height of one canvas card's text, for a test that checks the estimate on its own.
    enum Size {
        static func height(of text: String) -> Int { Metrics.canvas.height(of: text) }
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
