import RecorderCore
import SwiftUI

/// The live map in the larger window: the order the talk went in, then a card per topic in the order they came up.
/// A card never moves sideways once placed, so a glance finds a topic where it was. The current topic's card is
/// kept in view as the map grows.
struct IssueBoardView: View {
    let graph: IssueGraph

    var body: some View {
        let board = IssueBoard(graph)
        VStack(alignment: .leading, spacing: 10) {
            if board.topics.isEmpty {
                Text("まだ論点がありません").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            } else {
                IssueFlowStrip(board: board)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 240, maximum: 320), alignment: .top)],
                                  alignment: .leading, spacing: 12) {
                            ForEach(board.topics) { topic in
                                IssueTopicCard(topic: topic, isCurrent: topic.id == board.current).id(topic.id)
                            }
                        }
                        .padding(2)
                    }
                    .onAppear { proxy.scrollTo(board.current, anchor: .center) }
                    .onChange(of: graph.nodes.count) {
                        withAnimation(.smooth(duration: 0.35)) { proxy.scrollTo(board.current, anchor: .center) }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("論点マップ")
    }
}

/// The live map in the recording window's card, which is too small for every topic: the order of the talk, the card
/// of the topic talked about now, and how many questions are still open in the others.
struct IssueBoardNow: View {
    let graph: IssueGraph

    var body: some View {
        let board = IssueBoard(graph)
        VStack(alignment: .leading, spacing: 6) {
            if let topic = board.currentTopic {
                IssueFlowStrip(board: board)
                ScrollView {
                    // A new current topic is a new card: one opened earlier does not open the next
                    IssueTopicCard(topic: topic, isCurrent: true).id(topic.id)
                }
                if board.openElsewhere > 0 {
                    Text("ほかの話題の未決 \(board.openElsewhere)件").kikimimiText(.small).foregroundStyle(KikimimiColor.danger)
                }
            } else {
                Text("まだ論点がありません").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
        }
    }
}

/// The topics in the order the talk went through them, on one line that keeps its newest end in view.
struct IssueFlowStrip: View {
    let board: IssueBoard

    var body: some View {
        let titles = Dictionary(uniqueKeysWithValues: board.topics.map { ($0.id, $0.title) })
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(board.flow.enumerated()), id: \.offset) { index, topic in
                        if index > 0 {
                            Image(systemName: "chevron.compact.right").font(.system(size: 10)).foregroundStyle(KikimimiColor.secondary)
                                .accessibilityHidden(true)
                        }
                        let isLast = index == board.flow.count - 1
                        Text(titles[topic] ?? "")
                            .font(.system(size: 11, weight: isLast ? .bold : .regular))
                            .foregroundStyle(isLast ? KikimimiColor.ink : KikimimiColor.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 7).padding(.vertical, 1)
                            .background(KikimimiColor.surface, in: Capsule())
                            .overlay { Capsule().strokeBorder(isLast ? IssueBoardPalette.current : KikimimiColor.line) }
                            .id(index)
                    }
                }
                .padding(.vertical, 1)
            }
            .defaultScrollAnchor(.trailing)
            .onChange(of: board.flow.count) { proxy.scrollTo(board.flow.count - 1, anchor: .trailing) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("話の流れ、" + board.flow.compactMap { id in board.topics.first { $0.id == id }?.title }.joined(separator: "、"))
    }
}

enum IssueBoardPalette {
    static let current = KikimimiColor.warning
    static let action = Color("Kikimimi/action")
    static let actionBg = Color("Kikimimi/actionBg")
}

/// One topic: its title, its summary, what a glance looks for, and what else was said, to open.
struct IssueTopicCard: View {
    let topic: IssueBoard.Topic
    let isCurrent: Bool
    @State private var showsPoints = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(topic.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(KikimimiColor.ink)
                    .accessibilityAddTraits(.isHeader)
                if isCurrent { tag("いま", filled: true) }
                if topic.visits > 1 { tag("\(topic.visits)回目", filled: false) }
            }
            if let summary = topic.summary {
                Text(summary).font(.system(size: 12.5)).foregroundStyle(KikimimiColor.ink).padding(.bottom, 2)
            }
            ForEach(topic.items) { IssueBoardItemRow(item: $0) }
            if !topic.points.isEmpty {
                Button {
                    showsPoints.toggle()
                } label: {
                    Text(showsPoints ? "発言 \(topic.points.count)件を閉じる" : "発言 \(topic.points.count)件")
                        .font(.system(size: 11)).underline().foregroundStyle(KikimimiColor.secondary)
                }
                .buttonStyle(.plain)
                if showsPoints {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(topic.points) { point in
                            (Text(point.speaker.map { $0.rawValue + " " } ?? "").bold() + Text(point.text))
                                .font(.system(size: 11.5)).foregroundStyle(KikimimiColor.ink)
                        }
                    }
                    .padding(.leading, 6)
                    .overlay(alignment: .leading) { Rectangle().fill(KikimimiColor.line).frame(width: 2) }
                }
            }
        }
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isCurrent ? IssueBoardPalette.current : KikimimiColor.line, lineWidth: isCurrent ? 2 : 1)
        }
        .accessibilityElement(children: .contain)
    }

    private func tag(_ text: String, filled: Bool) -> some View {
        Text(text).font(.system(size: 10, weight: .bold))
            .foregroundStyle(filled ? Color.white : IssueBoardPalette.current)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(filled ? IssueBoardPalette.current : .clear, in: RoundedRectangle(cornerRadius: 3))
            .overlay { if !filled { RoundedRectangle(cornerRadius: 3).strokeBorder(IssueBoardPalette.current) } }
    }
}

/// A question, a decision, work, or a labelled point: its word in front, tinted for the three kinds a glance looks for.
struct IssueBoardItemRow: View {
    let item: IssueBoard.Item

    var body: some View {
        let (ink, fill, border) = colors
        (Text(item.badge + " ").bold().foregroundColor(ink) + Text(item.text).foregroundColor(isResolved ? KikimimiColor.secondary : KikimimiColor.ink))
            .font(.system(size: 12.5))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: 5))
            .overlay { if let border { RoundedRectangle(cornerRadius: 5).strokeBorder(border) } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.badge + "、" + item.text)
    }

    private var isResolved: Bool { item.kind == .open(resolved: true) || item.kind == .handedOff }

    private var colors: (Color, Color, Color?) {
        switch item.kind {
        case .open(let resolved): resolved ? (KikimimiColor.secondary, .clear, nil) : (KikimimiColor.danger, KikimimiColor.dangerBg, KikimimiColor.danger)
        case .handedOff: (KikimimiColor.secondary, .clear, nil)
        case .decision: (KikimimiColor.success, KikimimiColor.successBg, KikimimiColor.success)
        case .action: (IssueBoardPalette.action, IssueBoardPalette.actionBg, IssueBoardPalette.action)
        case .note: (KikimimiColor.secondary, .clear, nil)
        }
    }
}
