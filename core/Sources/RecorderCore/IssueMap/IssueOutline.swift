import Foundation

/// The map as the four lists the live summary has always shown: what was discussed, what was decided, what is still
/// open and what work follows. Derived from the graph, never stored, so the list and the map cannot disagree. It is
/// what the judge reads, what `live-summary.md` holds and what the mini window lists. Points stay out of it: the map
/// shows them. There is no cap, for the reason `IssueGraph.maxText` gives.
public struct IssueOutline: Sendable, Equatable {
    public struct Section: Sendable, Equatable {
        public let title: String
        public let items: [String]
    }

    /// Always these four, in this order.
    public let sections: [Section]

    public init(_ graph: IssueGraph) {
        let closed = graph.resolved.union(graph.handedOff)
        var topics: [String] = [], decisions: [String] = [], questions: [String] = [], actions: [String] = []
        for node in graph.nodes {
            switch node.item {
            case .topic: topics.append(node.text)
            case .point: break
            case .open: if !closed.contains(node.id) { questions.append(node.text) }
            case .decision: decisions.append(node.text)
            case .action(_, let owner, let due): actions.append(node.text + Self.attribution(owner: owner, due: due))
            }
        }
        sections = [Section(title: "話題", items: topics), Section(title: "決まったこと", items: decisions),
                    Section(title: "未決のこと", items: questions), Section(title: "次の作業", items: actions)]
    }

    /// "## 話題" and "- " items only. A section with nothing says so, so the headings never disappear.
    public var markdown: String { markdown(newest: nil) }

    /// The markdown in at most `limit` characters, for a request that has a size limit: every heading stays, each section
    /// keeps the same number of its newest items, and a line says how many older ones were left out. A limit shorter than
    /// the headings and those lines alone is not met: they are what is left.
    public func markdown(limit: Int) -> String {
        guard markdown.count > limit else { return markdown }
        // Keeping every item is too long, and keeping none is taken to fit: four headings and four short lines
        var fits = 0, tooMany = sections.map(\.items.count).max() ?? 0
        while tooMany - fits > 1 {
            let middle = (fits + tooMany) / 2
            if markdown(newest: middle).count <= limit { fits = middle } else { tooMany = middle }
        }
        return markdown(newest: fits)
    }

    private func markdown(newest: Int?) -> String {
        sections.map { section in
            let kept = newest.map { Array(section.items.suffix($0)) } ?? section.items
            let left = section.items.count - kept.count
            let lines = (left > 0 ? ["（古い\(left)件は省いた）"] : []) + (section.items.isEmpty ? ["まだありません"] : kept)
            return "## \(section.title)\n" + lines.map { "- \($0)" }.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    private static func attribution(owner: String?, due: String?) -> String {
        let parts = [owner, due.map(IssueGraph.deadline)].compactMap { $0 }
        return parts.isEmpty ? "" : "（" + parts.joined(separator: "、") + "）"
    }
}
