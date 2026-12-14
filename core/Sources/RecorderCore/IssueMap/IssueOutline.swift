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
        let resolved = graph.resolved
        var topics: [String] = [], decisions: [String] = [], questions: [String] = [], actions: [String] = []
        for node in graph.nodes {
            switch node.item {
            case .topic: topics.append(node.text)
            case .point: break
            case .open: if !resolved.contains(node.id) { questions.append(node.text) }
            case .decision: decisions.append(node.text)
            case .action(_, let owner, let due): actions.append(node.text + Self.attribution(owner: owner, due: due))
            }
        }
        sections = [Section(title: "話題", items: topics), Section(title: "決まったこと", items: decisions),
                    Section(title: "未決のこと", items: questions), Section(title: "次の作業", items: actions)]
    }

    /// "## 話題" and "- " items only. A section with nothing says so, so the headings never disappear.
    public var markdown: String {
        sections.map { section in
            "## \(section.title)\n" + (section.items.isEmpty ? ["まだありません"] : section.items).map { "- \($0)" }.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    /// The due date is in the speaker's words, so one that already says "まで" is not given another.
    private static func attribution(owner: String?, due: String?) -> String {
        let until = due.map { $0.hasSuffix("まで") || $0.hasSuffix("までに") ? $0 : $0 + "まで" }
        let parts = [owner, until].compactMap { $0 }
        return parts.isEmpty ? "" : "（" + parts.joined(separator: "、") + "）"
    }
}
