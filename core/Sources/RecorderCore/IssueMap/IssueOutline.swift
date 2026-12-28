import Foundation

/// The live graph's mentions in conversation order, grouped by topic and time. The judge reads a recent suffix;
/// live-summary.md retains the full outline. This projection never changes the map.
public struct IssueOutline: Sendable, Equatable {
    public struct Section: Sendable, Equatable {
        public let seconds: Int
        public let topic: String
        public let items: [String]
        public var title: String { "\(TranscriptTimestamp.format(Double(seconds))) \(topic)" }
    }
    public let sections: [Section]

    public init(_ graph: IssueGraph) {
        struct Entry {
            let node: IssueGraph.Node
            let mention: IssueGraph.Mention
            let topic: IssueGraph.NodeID
            let order: Int
        }
        let topics = Dictionary(uniqueKeysWithValues: graph.nodes.filter { $0.item.kind == .topic }.map { ($0.id, $0.text) })
        let occupied = Set(graph.nodes.compactMap { $0.item.topic })
        var entries: [Entry] = []
        for node in graph.nodes {
            if node.item.kind == .topic && occupied.contains(node.id) { continue }
            for mention in node.mentions {
                entries.append(Entry(node: node, mention: mention, topic: node.item.topic ?? node.id, order: entries.count))
            }
        }
        entries.sort {
            $0.mention.seconds == $1.mention.seconds ? $0.order < $1.order : $0.mention.seconds < $1.mention.seconds
        }
        var groups: [[Entry]] = []
        for entry in entries {
            if let first = groups.last?.first, first.topic == entry.topic,
               entry.mention.seconds - first.mention.seconds < 300 {
                groups[groups.count - 1].append(entry)
            } else { groups.append([entry]) }
        }
        sections = groups.map { group in
            let first = group[0]
            let decisions = Set(group.filter { $0.node.item.kind == .decision }.map { $0.node.id })
            let settled = Set(graph.edges.filter { $0.relation == .settles && decisions.contains($0.to) }.map { $0.from })
            return Section(seconds: first.mention.seconds, topic: topics[first.topic] ?? "",
                           items: group.filter { $0.node.item.kind != .topic && !settled.contains($0.node.id) }.map { $0.mention.text })
        }
    }

    public var markdown: String { render(dropping: 0) }

    /// Keep the newest whole items with their headings and a single count of omitted older items.
    public func markdown(limit: Int) -> String {
        let full = markdown
        if full.count <= limit { return full }
        let count = sections.reduce(0) { $0 + $1.items.count }
        guard count > 0 else { return "" }
        var lower = 1
        var upper = count
        var result = ""
        while lower <= upper {
            let dropped = lower + (upper - lower) / 2
            let text = render(dropping: dropped)
            if text.count <= limit {
                result = text
                upper = dropped - 1
            } else {
                lower = dropped + 1
            }
        }
        return result
    }

    private func render(dropping count: Int) -> String {
        var remaining = count
        var blocks: [String] = count > 0 ? ["（これより前の\(count)件は省いた）"] : []
        for section in sections {
            let drop = min(remaining, section.items.count)
            remaining -= drop
            let items = Array(section.items.dropFirst(drop))
            if count > 0 && items.isEmpty { continue }
            blocks.append("## \(section.title)" + items.map { "\n- \($0)" }.joined())
        }
        return blocks.isEmpty ? "まだありません" : blocks.joined(separator: "\n")
    }
}
