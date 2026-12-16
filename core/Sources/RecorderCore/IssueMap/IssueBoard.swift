import Foundation

/// The live map as the recording shows it: a card per topic, and the order the talk went through them. Derived from
/// the graph, never stored, as `IssueOutline` is. The graph holds its nodes in the order the talk brought them up
/// (`LiveIssueMapPrompt` asks for that, and `IssueGraph.parse(_:extending:)` keeps a restated node in its place), so
/// that order says which topic came when.
///
/// A topic's card shows what a glance during the meeting looks for, in that order: its questions, what was decided,
/// the work, the points the model labelled, then the questions already settled, which the decisions above answer.
/// Points without a label are only counted; they are there to open.
/// Edges are not drawn: a card holds what belongs to its topic.
public struct IssueBoard: Sendable, Equatable {
    public struct Topic: Sendable, Equatable, Identifiable {
        public let id: IssueGraph.NodeID
        public let title: String
        public let summary: String?
        public let items: [Item]
        /// What was said without a label, in the order it was said.
        public let points: [Point]
        /// How many times the talk came to this topic: 2 once it came back after another.
        public let visits: Int
    }

    public struct Item: Sendable, Equatable, Identifiable {
        public enum Kind: Sendable, Equatable {
            case open(resolved: Bool)
            /// A question no decision settled that someone took on as work.
            case handedOff
            case decision
            case action(owner: String?, due: String?)
            /// A point the model labelled.
            case note(label: String)
        }
        public let id: IssueGraph.NodeID
        public let kind: Kind
        public let text: String

        /// The word in front of the text.
        public var badge: String {
            switch kind {
            case .open(let resolved): resolved ? "解決済み" : "未決"
            case .handedOff: "作業へ"
            case .decision: "決定"
            case .action(let owner, let due):
                "作業" + (owner.map { " " + $0 } ?? "") + (due.map { "（\(IssueGraph.deadline($0))）" } ?? "")
            case .note(let label): label
            }
        }
    }

    public struct Point: Sendable, Equatable, Identifiable {
        public let id: IssueGraph.NodeID
        public let speaker: IssueGraph.Speaker?
        public let text: String
    }

    /// In the order each topic first came up.
    public let topics: [Topic]
    /// The topics in the order the talk went through them, one entry for each stretch of talk on a topic.
    public let flow: [IssueGraph.NodeID]
    /// The topic of the newest node; nil for a graph with no nodes.
    public let current: IssueGraph.NodeID?

    public init(_ graph: IssueGraph) {
        let resolved = graph.resolved, handedOff = graph.handedOff
        var flow: [IssueGraph.NodeID] = []
        var members: [IssueGraph.NodeID: [IssueGraph.Node]] = [:]
        var titles: [IssueGraph.NodeID: IssueGraph.Node] = [:]
        for node in graph.nodes {
            let topic = node.item.topic ?? node.id
            if case .topic = node.item { titles[node.id] = node } else { members[topic, default: []].append(node) }
            if flow.last != topic { flow.append(topic) }
        }
        var seen = Set<IssueGraph.NodeID>()
        let order = flow.filter { seen.insert($0).inserted }
        topics = order.compactMap { id in
            guard let node = titles[id], case .topic(let summary) = node.item else { return nil }
            var items: [(rank: Int, item: Item)] = [], points: [Point] = []
            for member in members[id, default: []] {
                switch member.item {
                case .topic: break
                case .open:
                    let kind: Item.Kind = handedOff.contains(member.id) ? .handedOff : .open(resolved: resolved.contains(member.id))
                    items.append((kind == .open(resolved: false) ? 0 : 4, Item(id: member.id, kind: kind, text: member.text)))
                case .decision: items.append((1, Item(id: member.id, kind: .decision, text: member.text)))
                case .action(_, let owner, let due):
                    items.append((2, Item(id: member.id, kind: .action(owner: owner, due: due), text: member.text)))
                case .point(_, let speaker, let label):
                    if let label { items.append((3, Item(id: member.id, kind: .note(label: label), text: member.text))) }
                    else { points.append(Point(id: member.id, speaker: speaker, text: member.text)) }
                }
            }
            // Stable: within a rank, the order the talk brought them up
            let sorted = items.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element.item)
            return Topic(id: id, title: node.text, summary: summary, items: sorted, points: points,
                         visits: flow.filter { $0 == id }.count)
        }
        self.flow = flow
        current = flow.last
    }

    /// Unresolved questions in every topic but the current one: what the recording window counts beside the current card.
    public var openElsewhere: Int {
        topics.filter { $0.id != current }.flatMap(\.items).filter { $0.kind == .open(resolved: false) }.count
    }

    public var currentTopic: Topic? { topics.first { $0.id == current } }
}
