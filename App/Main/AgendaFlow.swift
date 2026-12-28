import SwiftUI

/// Wrap controls without replacing their identity or moving keyboard focus on resize.
struct AgendaFlow: Layout {
    var spacing: CGFloat = 8
    var trailingLast = false

    private func positions(width: CGFloat, subviews: Subviews) -> (CGSize, [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            let ideal = view.sizeThatFits(.unspecified)
            let size = view.sizeThatFits(ProposedViewSize(width: min(width, ideal.width), height: nil))
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        let rowOrigins = Set(frames.map { $0.minY })
        for origin in rowOrigins {
            let indices = frames.indices.filter { frames[$0].minY == origin }
            let height = indices.map { frames[$0].height }.max() ?? 0
            for index in indices { frames[index].origin.y += (height - frames[index].height) / 2 }
        }
        if trailingLast, let last = frames.indices.last {
            frames[last].origin.x = max(frames[last].origin.x, width - frames[last].width)
        }
        return (CGSize(width: width, height: y + rowHeight), frames)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let idealWidth = subviews.reduce(CGFloat(0)) { $0 + $1.sizeThatFits(.unspecified).width }
            + CGFloat(max(0, subviews.count - 1)) * spacing
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? idealWidth
        return positions(width: max(0, width), subviews: subviews).0
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = positions(width: bounds.width, subviews: subviews).1
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }
}

/// The breakpoint follows the available detail width, independent of device names.
struct AgendaColumns: Layout {
    let minimumWidth: CGFloat
    var spacing: CGFloat = 12
    var verticalSpacing: CGFloat? = nil

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        let horizontal = width >= minimumWidth
        let count = CGFloat(max(1, subviews.count))
        let columnWidth = horizontal ? max(0, (width - spacing * (count - 1)) / count) : width
        var y: CGFloat = 0
        return subviews.enumerated().map { index, view in
            let size = view.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil))
            let frame = CGRect(x: horizontal ? CGFloat(index) * (columnWidth + spacing) : 0,
                               y: horizontal ? 0 : y, width: columnWidth, height: size.height)
            y += size.height + (verticalSpacing ?? spacing)
            return frame
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? minimumWidth
        let rows = frames(width: max(0, width), subviews: subviews)
        return CGSize(width: max(0, width), height: rows.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       proposal: ProposedViewSize(frame.size))
        }
    }
}
