import Foundation

/// The meaning graph behind the 論点マップ (ADR-0017): what was discussed, which questions came up, what settled them and
/// what work follows. The model writes it as JSON with no coordinates; `IssueCanvas` lays it out.
///
/// `parse(_:)` is the only way in, for the model's reply and for issue-map.json alike, so every graph in the app has
/// unique ids, a topic for every item, and edges only between existing nodes of the kinds their relation joins.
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
        case topic
        case point(topic: NodeID, speaker: Speaker?)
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
            case .point(let topic, _), .open(let topic), .decision(let topic), .action(let topic, _, _): topic
            }
        }
    }

    public struct Node: Sendable, Equatable {
        public let id: NodeID
        public let item: Item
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
    static let maxText = 300, maxField = 60

    /// Node-level problems reject the whole graph: a map with a missing or doubled node would show the wrong meeting.
    /// An edge that joins unknown nodes, itself, or kinds its relation does not join is dropped instead, and so is a
    /// repeated edge, because the nodes alone still say what was discussed.
    public static func parse(_ data: Data) throws -> IssueGraph {
        let wire: Wire
        do { wire = try JSONDecoder().decode(Wire.self, from: data) } catch { throw IssueGraphError.malformed }
        guard !wire.nodes.isEmpty else { throw IssueGraphError.empty }

        var kinds: [String: Kind] = [:]
        for node in wire.nodes {
            guard node.id.count <= 40, !node.id.isEmpty,
                  node.id.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_") })
            else { throw IssueGraphError.invalidID(node.id) }
            guard let kind = Kind(rawValue: node.kind) else { throw IssueGraphError.unknownKind(node.kind) }
            guard kinds.updateValue(kind, forKey: node.id) == nil else { throw IssueGraphError.duplicateID(node.id) }
        }
        let nodes = try wire.nodes.map { node in
            guard let text = line(node.text, limit: maxText) else { throw IssueGraphError.invalidText(node.id) }
            let kind = kinds[node.id]!
            if kind == .topic { return Node(id: NodeID(rawValue: node.id), item: .topic, text: text) }
            guard let topic = node.topic, kinds[topic] == .topic else { throw IssueGraphError.invalidTopic(node.id) }
            let topicID = NodeID(rawValue: topic)
            let item: Item = switch kind {
            case .topic: .topic
            case .point: .point(topic: topicID, speaker: node.speaker.flatMap(Speaker.init(rawValue:)))
            case .open: .open(topic: topicID)
            case .decision: .decision(topic: topicID)
            case .action: .action(topic: topicID, owner: node.who.flatMap { line($0, limit: maxField) },
                                  due: node.due.flatMap { line($0, limit: maxField) })
            }
            return Node(id: NodeID(rawValue: node.id), item: item, text: text)
        }

        var seen = Set<Edge>()
        let edges: [Edge] = (wire.edges ?? []).compactMap { edge in
            guard let relation = Relation(rawValue: edge.rel), edge.from != edge.to,
                  let from = kinds[edge.from], let to = kinds[edge.to], relation.joins(from, to) else { return nil }
            let parsed = Edge(from: NodeID(rawValue: edge.from), relation: relation, to: NodeID(rawValue: edge.to))
            return seen.insert(parsed).inserted ? parsed : nil
        }
        return IssueGraph(nodes: nodes, edges: edges)
    }

    /// The JSON `parse(_:)` reads, with sorted keys, so the same graph is always the same bytes.
    public func encoded() -> Data {
        let wire = Wire(nodes: nodes.map { node in
            var entry = Wire.Node(id: node.id.rawValue, kind: node.item.kind.rawValue, text: node.text)
            entry.topic = node.item.topic?.rawValue
            if case .point(_, let speaker) = node.item { entry.speaker = speaker?.rawValue }
            if case .action(_, let owner, let due) = node.item { entry.who = owner; entry.due = due }
            return entry
        }, edges: edges.map { Wire.Edge(from: $0.from.rawValue, rel: $0.relation.rawValue, to: $0.to.rawValue) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try! encoder.encode(wire)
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
            var speaker: String?
            var who: String?
            var due: String?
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

public enum IssueGraphError: Error, Sendable, Equatable {
    case malformed
    case empty
    case invalidID(String)
    case duplicateID(String)
    case unknownKind(String)
    case invalidText(String)
    case invalidTopic(String)
}
