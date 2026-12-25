import Foundation

/// The meaning graph behind the 論点マップ (ADR-0017): what was discussed, which questions came up, what settled them and
/// what work follows. The model writes it as JSON with no coordinates; `IssueCanvas` lays it out.
///
/// `parse(_:extending:)` is the only way in, for the model's reply and for issue-map.json alike (`blank` has no nodes), so
/// every graph in the app has unique ids, a topic for every item, and edges only between existing nodes of the kinds their
/// relation joins.
public struct IssueGraph: Sendable, Equatable {
    public let nodes: [Node]
    public let edges: [Edge]

    public struct NodeID: Sendable, Hashable {
        public let rawValue: String
    }

    public enum Speaker: String, Sendable, Equatable {
        case me = "自分", them = "相手"
    }

    public enum Kind: String, Sendable, Equatable {
        case topic, point, open, decision, action
    }

    /// What a node is. Every item but a topic belongs to one topic.
    public enum Item: Sendable, Equatable {
        /// `summary`: what the topic has come to so far, in a line or two. The live map rewrites it as the talk goes on.
        case topic(summary: String? = nil)
        /// `label`: a short word the model chose for a point worth seeing at a glance, such as 懸念 or 提案. A point
        /// without one is only what someone said, and the live map counts it instead of showing it.
        case point(topic: NodeID, speaker: Speaker?, label: String? = nil)
        /// A question the meeting tried to answer, settled or not.
        case open(topic: NodeID)
        case decision(topic: NodeID)
        case action(topic: NodeID, owner: String?, due: String?)

        public var kind: Kind {
            switch self {
            case .topic: .topic
            case .point: .point
            case .open: .open
            case .decision: .decision
            case .action: .action
            }
        }

        public var topic: NodeID? {
            switch self {
            case .topic: nil
            case .point(let topic, _, _), .open(let topic), .decision(let topic), .action(let topic, _, _): topic
            }
        }
    }

    public struct Node: Sendable, Equatable {
        public let id: NodeID
        public let item: Item
        public let text: String
        public var mentions: [Mention] = []

        var outlineText: String {
            guard case .action(_, let owner, let due) = item else { return text }
            let parts = [owner, due.map(IssueGraph.deadline)].compactMap { $0 }
            return text + (parts.isEmpty ? "" : "（" + parts.joined(separator: "、") + "）")
        }
    }

    public struct Mention: Sendable, Equatable {
        public let seconds: Int
        public let text: String
    }

    public enum Relation: String, Sendable, Equatable, CaseIterable {
        case settles = "決着"
        case cause = "原因"
        case reason = "理由"
        case trigger = "きっかけ"
        case next = "次の作業"
        case related = "関連"

        /// Which kinds the relation may join. The layout reads 決着 as "this question is resolved" and puts what 次の作業
        /// points at in the action column, so those two only join the kinds that reading needs. A topic is a block's
        /// group on the canvas, not a card, and an edge to a group crosses the blocks between them, so no edge has one.
        func joins(_ from: Kind, _ to: Kind) -> Bool {
            guard from != .topic, to != .topic else { return false }
            return switch self {
            case .settles: from == .open && to == .decision
            case .next: (from == .open || from == .decision) && to == .action
            case .cause, .reason, .trigger, .related: true
            }
        }
    }

    public struct Edge: Sendable, Hashable {
        public let from: NodeID
        public let relation: Relation
        public let to: NodeID
    }

    /// How long one card's text may be. There is no limit on how many nodes or edges a map has: a cap on items makes a
    /// long meeting's map stop growing, as the 15 items of the live summary did.
    static let maxText = 300, maxField = 60, maxLabel = 12

    /// A map with nothing in it yet, for the live summary to start from when the first lines hold no question, decision or
    /// work. `parse(_:)` never returns one: a reply with no nodes is an error unless there is a map to extend.
    public static let blank = IssueGraph(nodes: [], edges: [])

    /// The questions a decision settles (a 決着 edge). The one rule for "resolved": a question with no such edge is open,
    /// however the meeting went on.
    public var resolved: Set<NodeID> { Set(edges.lazy.filter { $0.relation == .settles }.map(\.from)) }

    /// The questions no decision settles that someone took on as work (a 次の作業 edge from the question): the meeting
    /// has left them to that work, so the live map and outline do not count them as still open.
    public var handedOff: Set<NodeID> {
        let questions = Set(nodes.lazy.filter { $0.item.kind == .open }.map(\.id))
        return Set(edges.lazy.filter { $0.relation == .next && questions.contains($0.from) }.map(\.from)).subtracting(resolved)
    }

    /// Node-level problems reject the whole graph: a map with a missing or doubled node would show the wrong meeting.
    /// An edge that joins unknown nodes, itself, or kinds its relation does not join is dropped instead, and so is a
    /// repeated edge, because the nodes alone still say what was discussed.
    ///
    /// With `previous`, the data is what a meeting's next lines add: new nodes and edges, and nodes of `previous` said
    /// again. The result is `previous` and the data together, and nothing in `previous` is lost, so a model that forgets
    /// an old item cannot shrink the map. A node of `previous` said again keeps its place and takes the new text and
    /// topic, but not a new kind, which would leave edges that join kinds they no longer do. A speaker, owner or due it
    /// leaves out is kept: a model correcting the text rarely repeats them, and the map has no way to remove anything.
    /// New nodes follow in the order given, and a topic or an edge may name nodes of `previous`. `nodes` may be empty
    /// then: there is nothing new.
    public static func parse(_ data: Data, extending previous: IssueGraph? = nil,
                             saidAt times: TranscriptTimes? = nil) throws -> IssueGraph {
        let wire: Wire
        do { wire = try JSONDecoder().decode(Wire.self, from: data) } catch { throw IssueGraphError.malformed }
        guard !wire.nodes.isEmpty || previous != nil else { throw IssueGraphError.empty }

        let earlier = previous?.nodes ?? []
        var kinds = Dictionary(uniqueKeysWithValues: earlier.map { ($0.id.rawValue, $0.item.kind) })
        var said = Set<String>()
        for node in wire.nodes {
            guard node.id.count <= 40, !node.id.isEmpty,
                  node.id.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_") })
            else { throw IssueGraphError.invalidID(node.id) }
            guard let kind = Kind(rawValue: node.kind) else { throw IssueGraphError.unknownKind(node.kind) }
            guard said.insert(node.id).inserted else { throw IssueGraphError.duplicateID(node.id) }
            if let before = kinds[node.id], before != kind { throw IssueGraphError.changedKind(node.id) }
            kinds[node.id] = kind
        }
        let parsed = try wire.nodes.map { node in
            guard let text = line(node.text, limit: maxText) else { throw IssueGraphError.invalidText(node.id) }
            let kind = kinds[node.id]!
            if kind == .topic {
                return Node(id: NodeID(rawValue: node.id), item: .topic(summary: node.summary.flatMap { line($0, limit: maxText) }),
                            text: text)
            }
            guard let topic = node.topic, kinds[topic] == .topic else { throw IssueGraphError.invalidTopic(node.id) }
            let topicID = NodeID(rawValue: topic)
            let item: Item = switch kind {
            case .topic: .topic()
            case .point: .point(topic: topicID, speaker: node.speaker.flatMap { value in
                value.range(of: #"\A相手[A-Z]+\z"#, options: .regularExpression) != nil ? .them : Speaker(rawValue: value)
            },
                                label: node.label.flatMap { line($0, limit: maxLabel) })
            case .open: .open(topic: topicID)
            case .decision: .decision(topic: topicID)
            case .action: .action(topic: topicID, owner: node.who.flatMap { line($0, limit: maxField) },
                                  due: node.due.flatMap { line($0, limit: maxField) })
            }
            return Node(id: NodeID(rawValue: node.id), item: item, text: text)
        }

        var nodes = earlier
        var place = Dictionary(uniqueKeysWithValues: earlier.enumerated().map { ($0.element.id, $0.offset) })
        var lastTime: Int?
        for (offset, parsedNode) in parsed.enumerated() {
            let index = place[parsedNode.id]
            let before = index.map { nodes[$0] }
            var node = before.map { parsedNode.keeping($0) } ?? parsedNode
            node.mentions = before?.mentions ?? []
            if let times, let first = times.seconds.first {
                let seconds = wire.nodes[offset].at.flatMap { TranscriptTimestamp.seconds($0) }
                    .flatMap { times.contains($0) ? $0 : nil } ?? lastTime ?? first
                lastTime = seconds
                if node.mentions.isEmpty || (node.item.kind != .topic && node.mentions.last?.text != node.outlineText) {
                    node.mentions.append(Mention(seconds: seconds, text: node.outlineText))
                }
            }
            if let index { nodes[index] = node }
            else { place[node.id] = nodes.count; nodes.append(node) }
        }

        var edges = previous?.edges ?? []
        var seen = Set(edges)
        for edge in wire.edges ?? [] {
            guard let relation = Relation(rawValue: edge.rel), edge.from != edge.to,
                  let from = kinds[edge.from], let to = kinds[edge.to], relation.joins(from, to) else { continue }
            let parsed = Edge(from: NodeID(rawValue: edge.from), relation: relation, to: NodeID(rawValue: edge.to))
            if seen.insert(parsed).inserted { edges.append(parsed) }
        }
        return IssueGraph(nodes: nodes, edges: edges)
    }

    /// The JSON `parse(_:)` reads, with sorted keys, so the same graph is always the same bytes. `pretty: false` is for a
    /// request, which sends the whole map with every live update.
    public func encoded(pretty: Bool = true) -> Data {
        let wire = Wire(nodes: nodes.map { node in
            var entry = Wire.Node(id: node.id.rawValue, kind: node.item.kind.rawValue, text: node.text)
            entry.topic = node.item.topic?.rawValue
            if case .topic(let summary) = node.item { entry.summary = summary }
            if case .point(_, let speaker, let label) = node.item { entry.speaker = speaker?.rawValue; entry.label = label }
            if case .action(_, let owner, let due) = node.item { entry.who = owner; entry.due = due }
            return entry
        }, edges: edges.map { Wire.Edge(from: $0.from.rawValue, rel: $0.relation.rawValue, to: $0.to.rawValue) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return try! encoder.encode(wire)
    }

    /// A due date as it reads after a name: in the speaker's words, so one that already says "まで" gets no second one.
    static func deadline(_ due: String) -> String {
        due.hasSuffix("まで") || due.hasSuffix("までに") ? due : due + "まで"
    }

    /// One line of text: the canvas and the note show each field on its own line, so breaks inside it go.
    private static func line(_ text: String, limit: Int) -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let joined = words.joined(separator: " ")
        guard !joined.isEmpty, joined.count <= limit else { return nil }
        return joined
    }

    private struct Wire: Codable {
        struct Node: Codable {
            var id: String
            var kind: String
            var text: String
            var topic: String?
            var summary: String?
            var speaker: String?
            var label: String?
            var who: String?
            var due: String?
            var at: String?

            init(id: String, kind: String, text: String) {
                self.id = id; self.kind = kind; self.text = text
            }

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                id = try fields.decode(String.self, forKey: .id)
                kind = try fields.decode(String.self, forKey: .kind)
                text = try fields.decode(String.self, forKey: .text)
                topic = try fields.decodeIfPresent(String.self, forKey: .topic)
                summary = try fields.decodeIfPresent(String.self, forKey: .summary)
                speaker = try fields.decodeIfPresent(String.self, forKey: .speaker)
                label = try fields.decodeIfPresent(String.self, forKey: .label)
                who = try fields.decodeIfPresent(String.self, forKey: .who)
                due = try fields.decodeIfPresent(String.self, forKey: .due)
                // Invalid timing metadata must not reject otherwise valid graph content.
                at = try? fields.decode(String.self, forKey: .at)
            }
        }
        struct Edge: Codable {
            var from: String
            var rel: String
            var to: String
        }
        var nodes: [Node]
        // A reply without edges still names what was discussed, as one whose edges are all dropped does
        var edges: [Edge]?
    }
}

private extension IssueGraph.Node {
    /// This node said again in place of `earlier`, with the fields it left out taken from `earlier`.
    func keeping(_ earlier: IssueGraph.Node) -> IssueGraph.Node {
        let item: IssueGraph.Item = switch (item, earlier.item) {
        case (.topic(let summary), .topic(let before)): .topic(summary: summary ?? before)
        case (.point(let topic, let speaker, let label), .point(_, let before, let labelBefore)):
            .point(topic: topic, speaker: speaker ?? before, label: label ?? labelBefore)
        case (.action(let topic, let owner, let due), .action(_, let ownerBefore, let dueBefore)):
            .action(topic: topic, owner: owner ?? ownerBefore, due: due ?? dueBefore)
        default: item
        }
        return IssueGraph.Node(id: id, item: item, text: text)
    }
}

public enum IssueGraphError: Error, Sendable, Equatable, LocalizedError {
    case malformed
    case empty
    case invalidID(String)
    case duplicateID(String)
    case unknownKind(String)
    case invalidText(String)
    case invalidTopic(String)
    /// A node of the map said again as another kind.
    case changedKind(String)

    /// Shown when the live summary stops because the model's reply could not be read; the case is for the log and tests.
    public var errorDescription: String? { "論点マップの返事を読み取れませんでした" }
}
