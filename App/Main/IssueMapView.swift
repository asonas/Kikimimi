import RecorderCore
import SwiftUI

/// How the map is scaled: so the viewport shows all of it, or by a fixed factor of the layout's own size.
enum IssueMapZoom: Equatable {
    case fit
    case scale(CGFloat)
}

/// The 論点マップ of a graph, in a scroll view that zooms by pinch and by buttons. At `.fit` the whole map is in
/// view, at a scale that follows the viewport and the map as either changes. While the map grows it keeps the newest
/// card in view, until the user scrolls, pinches or zooms; 新しい論点へ and 全体を表示 follow again.
struct IssueMapView: View {
    let graph: IssueGraph
    /// The smallest scale `.fit` draws at; a map that does not fit at it is scrolled.
    let smallestFit: CGFloat
    @State private var zoom: IssueMapZoom
    @State private var pinch: CGFloat = 1
    @State private var position = ScrollPosition()
    @State private var following = true
    @State private var layouts = LayoutCache()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let margin: CGFloat = 8
    /// Kept free under the map so the control bar, which sits over its bottom edge, can be scrolled clear of any card.
    static let controlsClearance: CGFloat = 36
    private static let zoomRange: ClosedRange<CGFloat> = 0.3...2
    private static let zoomStep: CGFloat = 1.25

    init(graph: IssueGraph, initialZoom: IssueMapZoom = .fit, smallestFit: CGFloat = IssueMapFit.smallest) {
        self.graph = graph
        self.smallestFit = smallestFit
        _zoom = State(initialValue: initialZoom)
    }

    var body: some View {
        let layout = layouts.layout(for: graph)
        GeometryReader { geometry in
            let fit = IssueMapFit.scale(of: CGSize(width: IssueMapContent.width(of: layout), height: IssueMapContent.height(of: layout)),
                                        in: geometry.size, margin: Self.margin, clearance: Self.controlsClearance,
                                        smallest: smallestFit)
            let base = zoom.factor ?? fit
            let follow = { (animated: Bool) in
                Self.follow(graph, in: layout, scale: Self.clamp(base * pinch), viewport: geometry.size,
                            position: $position, animated: animated && !reduceMotion)
            }
            ScrollView([.horizontal, .vertical]) {
                if layout.cards.isEmpty {
                    Text("まだ論点がありません").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                        .padding(Self.margin)
                } else {
                    IssueMapScaled(layout: layout, scale: base, pinch: Self.clamp(base * pinch) / base)
                        // A map that grows or shrinks is rescaled in the same move as its cards; a resized window
                        // and a pinch are not eased.
                        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: layout)
                        .padding(EdgeInsets(top: Self.margin, leading: Self.margin, bottom: Self.margin + Self.controlsClearance,
                                            trailing: Self.margin))
                        // A map narrower than the viewport sits in its middle
                        .frame(minWidth: geometry.size.width)
                }
            }
            .scrollPosition($position)
            // Only the user's own scrolling ends the following; the scroll the map makes itself is `.animating`.
            .onScrollPhaseChange { _, phase in
                if phase == .tracking || phase == .interacting || phase == .decelerating { following = false }
            }
            .onAppear { follow(false) }
            .onChange(of: graph.nodes.count) { old, new in
                if new > old, following { follow(true) }
            }
            // A resized window moves the newest card, and at .fit rescales the map, so a following map is sent again
            .onChange(of: geometry.size) { if following { follow(false) } }
            .gesture(
                MagnifyGesture()
                    .onChanged {
                        following = false
                        pinch = $0.magnification
                    }
                    .onEnded { value in
                        zoom = .scale(Self.clamp(base * value.magnification))
                        pinch = 1
                    }
            )
            .overlay(alignment: .bottomTrailing) {
                controls(base: base) {
                    following = true
                    follow(true)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("論点マップ")
    }

    private func controls(base: CGFloat, jump: @escaping () -> Void) -> some View {
        HStack(spacing: 2) {
            if !following {
                Button(action: jump) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down.to.line").accessibilityHidden(true)
                        Text("新しい論点へ")
                    }
                    .font(.system(size: 12)).padding(.horizontal, 4).frame(height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("新しい論点へ")
            }
            zoomButton("縮小", "minus.magnifyingglass") { zoom = .scale(Self.clamp(base / Self.zoomStep)) }
            zoomButton("拡大", "plus.magnifyingglass") { zoom = .scale(Self.clamp(base * Self.zoomStep)) }
            // The fitted map is the one that looks after itself, so it follows again as well
            Button {
                zoom = .fit
                jump()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 22, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("全体を表示")
            .accessibilityLabel("全体を表示")
        }
        .padding(2)
        .background(KikimimiColor.surface.opacity(0.92), in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(KikimimiColor.line) }
        .padding(6)
    }

    private func zoomButton(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            following = false
            action()
        } label: {
            Image(systemName: symbol).frame(width: 22, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }

    /// Scrolls to the newest card by point: the content is drawn at `scale` inside a frame of the scaled size, so an
    /// id would be looked up at the unscaled place.
    private static func follow(_ graph: IssueGraph, in layout: IssueCanvas.Layout, scale: CGFloat, viewport: CGSize,
                               position: Binding<ScrollPosition>, animated: Bool) {
        guard let card = IssueMapFollow.newestCard(of: graph, in: layout) else { return }
        let content = CGSize(width: IssueMapContent.width(of: layout) * scale + 2 * margin,
                             height: IssueMapContent.height(of: layout) * scale + 2 * margin + controlsClearance)
        let point = IssueMapFollow.offset(centering: card.frame, scale: scale, margin: margin, content: content, viewport: viewport)
        if animated {
            withAnimation(.smooth(duration: 0.35)) { position.wrappedValue.scrollTo(point: point) }
        } else {
            position.wrappedValue.scrollTo(point: point)
        }
    }

    private static func clamp(_ scale: CGFloat) -> CGFloat {
        scale.isFinite ? min(max(scale, zoomRange.lowerBound), zoomRange.upperBound) : 1
    }

    /// The layout of the last graph asked for. Scrolling and pinching write state, so `body` runs for every frame of
    /// them, far more often than the graph changes. A class, so the cache survives the view being made again.
    private final class LayoutCache {
        private var graph: IssueGraph?
        private var made: IssueCanvas.Layout?

        func layout(for graph: IssueGraph) -> IssueCanvas.Layout {
            if let made, self.graph == graph { return made }
            let fresh = IssueCanvas.layout(graph, metrics: .app)
            (self.graph, made) = (graph, fresh)
            return fresh
        }
    }
}

/// The scale at which a viewport shows all of a map. Pure, so the harness can check it against what a viewport shows.
enum IssueMapFit {
    /// A map with many cards stops shrinking where the shape of the map can still be made out, and scrolls from there.
    static let smallest: CGFloat = 0.5
    /// A map with few cards stops growing where a card is no larger than it needs to be.
    static let largest: CGFloat = 1.5

    /// `content` is the map in the layout's own units. `clearance` is kept free under the map, as `margin` is around it.
    static func scale(of content: CGSize, in viewport: CGSize, margin: CGFloat, clearance: CGFloat,
                      smallest: CGFloat = smallest) -> CGFloat {
        guard content.width > 0, content.height > 0 else { return 1 }
        let whole = min((viewport.width - 2 * margin) / content.width, (viewport.height - 2 * margin - clearance) / content.height)
        return whole.isFinite ? min(max(whole, smallest), largest) : 1
    }
}

/// Where a growing map is scrolled to. Pure, so the harness can check it against what a viewport shows.
enum IssueMapFollow {
    /// The card of the graph's newest node: the last node that has one. A topic no question belongs to has none.
    static func newestCard(of graph: IssueGraph, in layout: IssueCanvas.Layout) -> IssueCanvas.Card? {
        let cards = Dictionary(uniqueKeysWithValues: layout.cards.map { ($0.id, $0) })
        return graph.nodes.reversed().lazy.compactMap { cards[$0.id] }.first
    }

    /// The scroll offset that puts `frame` (in the layout's own units, drawn at `scale` inside `margin`) in the middle
    /// of the viewport, or as near as the map allows. `content` is the scrolled size, margins included.
    static func offset(centering frame: IssueCanvas.Frame, scale: CGFloat, margin: CGFloat, content: CGSize, viewport: CGSize) -> CGPoint {
        func axis(_ origin: Int, _ length: Int, content: CGFloat, viewport: CGFloat) -> CGFloat {
            let middle = margin + (CGFloat(origin) + CGFloat(length) / 2) * scale
            return min(max(middle - viewport / 2, 0), max(content - viewport, 0))
        }
        return CGPoint(x: axis(frame.x, frame.width, content: content.width, viewport: viewport.width),
                       y: axis(frame.y, frame.height, content: content.height, viewport: viewport.height))
    }
}

private extension IssueMapZoom {
    var factor: CGFloat? {
        if case .scale(let factor) = self { factor } else { nil }
    }
}

/// The map at a scale, in a frame of the scaled size, so a scroll view around it scrolls over that size. The content
/// draws itself at `scale`, so its text and lines are sharp at any size: a transform would stretch what was drawn at
/// the layout's own size. Only a pinch in progress is a transform, so each frame of it changes no more than that; when
/// it ends the content is drawn again at the scale it reached.
struct IssueMapScaled: View {
    let layout: IssueCanvas.Layout
    let scale: CGFloat
    var pinch: CGFloat = 1

    /// The smallest scale the content draws itself at. A font's line is a whole number of points high, so under
    /// this a card's lines are taller than the card's share of the layout and its text is cut off. A smaller map is
    /// drawn at this scale and shrunk, which loses nothing to see.
    static let smallestDrawn: CGFloat = 0.75

    var body: some View {
        let drawn = max(scale, Self.smallestDrawn)
        IssueMapContent(layout: layout, scale: drawn).equatable()
            .scaleEffect(scale * pinch / drawn, anchor: .topLeading)
            .frame(width: IssueMapContent.width(of: layout) * scale * pinch,
                   height: IssueMapContent.height(of: layout) * scale * pinch, alignment: .topLeading)
    }
}

/// The map as shapes and text only, so `ImageRenderer` can draw it, with every length of the layout multiplied by
/// `scale`. Its only inputs are the layout and the scale, so SwiftUI skips it for as long as both are the same:
/// building the routes and the label stacking is the costly part of a frame.
struct IssueMapContent: View, Equatable {
    let layout: IssueCanvas.Layout
    var scale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (a: Self, b: Self) -> Bool { a.layout == b.layout && a.scale == b.scale }

    private static let metrics = IssueCanvas.Metrics.app

    /// The size in the layout's own units. A line inside the last column and its label bend out past the blocks' right edge.
    static func width(of layout: IssueCanvas.Layout) -> CGFloat { CGFloat(layout.width + metrics.columnGap / 2 + 4) }
    static func height(of layout: IssueCanvas.Layout) -> CGFloat { CGFloat(layout.height) }

    /// Each block's label, then its cards, so VoiceOver's header navigation lands on a block and the next item is the
    /// first card in it. Higher reads first. Not heard in a headless run.
    private var readingOrder: [String: Double] {
        var order: [String: Double] = [:]
        var next = Double(layout.blocks.count + layout.cards.count)
        for block in layout.blocks {
            order["block-" + block.id] = next
            next -= 1
            for card in layout.cards where card.frame.y >= block.frame.y && card.frame.y < block.frame.maxY {
                order["card-" + card.id.rawValue] = next
                next -= 1
            }
        }
        return order
    }

    var body: some View {
        let cards = Dictionary(uniqueKeysWithValues: layout.cards.map { ($0.id, $0) })
        let width = Self.width(of: layout) * scale, height = Self.height(of: layout) * scale
        let edges: [IssueRoutedLink] = layout.links.compactMap { link in
            guard let from = cards[link.from], let to = cards[link.to] else { return nil }
            return IssueRoutedLink(link: link, route: IssueEdgeRoute(link: link, from: from, to: to, metrics: Self.metrics))
        }
        let labels = IssueEdgeLabel.positions(of: edges)
        let order = readingOrder
        ZStack(alignment: .topLeading) {
            ForEach(layout.blocks) { block in
                IssueBlockView(block: block, order: order["block-" + block.id] ?? 0, scale: scale).transition(.opacity)
            }
            ForEach(edges) { edge in
                IssueEdgeView(route: edge.route.scaled(by: scale), scale: scale, size: CGSize(width: width, height: height))
                    .transition(.opacity)
            }
            ForEach(layout.cards) { card in
                IssueCardView(card: card, order: order["card-" + card.id.rawValue] ?? 0, scale: scale).transition(.opacity)
            }
            ForEach(edges) { edge in
                if let text = edge.link.label, let position = labels[edge.id] {
                    IssueEdgeLabel(text: text, position: CGPoint(x: position.x * scale, y: position.y * scale), scale: scale)
                        .transition(.opacity)
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: layout)
    }
}

// MARK: - Blocks and cards

private enum IssueMapPalette {
    static let action = Color("Kikimimi/action")
    static let actionBg = Color("Kikimimi/actionBg")
}

private extension IssueCanvas.Tint {
    var border: Color {
        switch self {
        case .none: KikimimiColor.line
        case .red: KikimimiColor.danger
        case .green: KikimimiColor.success
        case .cyan: IssueMapPalette.action
        }
    }

    var fill: Color {
        switch self {
        case .none: KikimimiColor.surface
        case .red: KikimimiColor.dangerBg
        case .green: KikimimiColor.successBg
        case .cyan: IssueMapPalette.actionBg
        }
    }

    /// The badge reads in the card's own colour; a plain card has no colour to read in.
    var badge: Color { self == .none ? KikimimiColor.secondary : border }
}

private struct IssueBlockView: View {
    let block: IssueCanvas.Block
    let order: Double
    let scale: CGFloat
    private static let metrics = IssueCanvas.Metrics.app

    var body: some View {
        let frame = block.frame
        RoundedRectangle(cornerRadius: 10 * scale)
            .fill(KikimimiColor.line.opacity(0.3))
            .overlay { RoundedRectangle(cornerRadius: 10 * scale).strokeBorder(KikimimiColor.line, lineWidth: 1) }
            .overlay(alignment: .topLeading) {
                Text(block.label)
                    .font(.system(size: CGFloat(Self.metrics.textSize + 1) * scale, weight: .semibold))
                    .foregroundStyle(block.topic == nil ? KikimimiColor.secondary : KikimimiColor.ink)
                    .lineLimit(1)
                    .padding(.horizontal, CGFloat(Self.metrics.groupPadding) * scale)
                    .frame(height: CGFloat(Self.metrics.groupHeader) * scale, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilitySortPriority(order)
            }
            .frame(width: CGFloat(frame.width) * scale, height: CGFloat(frame.height) * scale)
            .offset(x: CGFloat(frame.x) * scale, y: CGFloat(frame.y) * scale)
    }
}

/// The text of a card: the badge in bold, then the words. A view of its own so the card and the harness that checks
/// the layout's heights draw the same text.
struct IssueCardText: View {
    let card: IssueCanvas.Card
    var scale: CGFloat = 1
    private static let metrics = IssueCanvas.Metrics.app

    var body: some View {
        Text(attributed)
            .font(.system(size: CGFloat(Self.metrics.textSize) * scale))
            .lineSpacing((CGFloat(Self.metrics.lineHeight) - CGFloat(Self.metrics.textSize) * 1.25) * scale)
            .foregroundStyle(KikimimiColor.ink)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var attributed: AttributedString {
        var text = AttributedString(card.afterBadge)
        if let badge = card.badge {
            var lead = AttributedString(badge)
            lead.font = .system(size: CGFloat(Self.metrics.textSize) * scale, weight: .bold)
            lead.foregroundColor = card.tint.badge
            text = lead + text
        }
        return text
    }
}

private struct IssueCardView: View {
    let card: IssueCanvas.Card
    let order: Double
    let scale: CGFloat
    private static let metrics = IssueCanvas.Metrics.app

    var body: some View {
        let frame = card.frame
        let shape = RoundedRectangle(cornerRadius: 6 * scale)
        IssueCardText(card: card, scale: scale)
            .padding(.horizontal, CGFloat(Self.metrics.horizontalPadding) * scale)
            .padding(.top, CGFloat(Self.metrics.verticalPadding / 2) * scale)
            .frame(width: CGFloat(frame.width) * scale, height: CGFloat(frame.height) * scale, alignment: .topLeading)
            .background(card.tint.fill, in: shape)
            .overlay { shape.strokeBorder(card.tint.border, lineWidth: 1) }
            .offset(x: CGFloat(frame.x) * scale, y: CGFloat(frame.y) * scale)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel((card.badge.map { $0 + "、" } ?? "") + card.text)
            .accessibilitySortPriority(order)
    }
}

// MARK: - Edges

/// The curve of one link, from the side of its first card to the side of its second. Across columns the curve leaves
/// and enters horizontally. Inside a column both ends are on the right side, so the curve loops out into the gap.
struct IssueEdgeRoute: Equatable {
    var start: CGPoint
    var end: CGPoint
    var control1: CGPoint
    var control2: CGPoint
    /// Where the relation's label sits: in the gap before the second card, where no card is, and a little before the
    /// arrowhead. At the middle of a line that crosses several blocks it would read as the label of the pair beside it.
    var label: CGPoint

    init(link: IssueCanvas.Link, from: IssueCanvas.Card, to: IssueCanvas.Card, metrics: IssueCanvas.Metrics) {
        func anchor(_ card: IssueCanvas.Card, _ side: IssueCanvas.Side) -> CGPoint {
            CGPoint(x: CGFloat(side == .right ? card.frame.maxX : card.frame.x), y: CGFloat(card.frame.y) + CGFloat(card.frame.height) / 2)
        }
        let (start, end) = (anchor(from, link.fromSide), anchor(to, link.toSide))
        let gap = CGFloat(metrics.columnGap)
        let reach = link.fromSide == link.toSide ? gap * 2 / 3 : min(max(abs(end.x - start.x) / 2, gap / 2), 120)
        let out = { (side: IssueCanvas.Side) in side == .right ? reach : -reach }
        self.start = start
        self.end = end
        control1 = CGPoint(x: start.x + out(link.fromSide), y: start.y)
        control2 = CGPoint(x: end.x + out(link.toSide), y: end.y)
        let rise = start.y - end.y
        label = CGPoint(x: end.x + (link.toSide == .left ? -gap / 2 : gap / 2),
                        y: end.y + min(Self.labelDistance, abs(rise) / 2) * (rise < 0 ? -1 : 1))
    }

    /// How far above or below the arrowhead the label sits, when the line is longer than twice that.
    private static let labelDistance: CGFloat = 20

    /// The same curve where the map is drawn at `scale`.
    func scaled(by scale: CGFloat) -> IssueEdgeRoute {
        var route = self
        let at = { (point: CGPoint) in CGPoint(x: point.x * scale, y: point.y * scale) }
        (route.start, route.end, route.control1, route.control2, route.label) = (at(start), at(end), at(control1), at(control2), at(label))
        return route
    }
}

private struct IssueEdgeShape: Shape {
    var route: IssueEdgeRoute
    /// The arrowhead's size follows the map's; the line's width does not.
    var scale: CGFloat

    typealias Pair = AnimatablePair<CGFloat, CGFloat>
    var animatableData: AnimatablePair<AnimatablePair<Pair, Pair>, AnimatablePair<Pair, Pair>> {
        get {
            .init(.init(.init(route.start.x, route.start.y), .init(route.end.x, route.end.y)),
                  .init(.init(route.control1.x, route.control1.y), .init(route.control2.x, route.control2.y)))
        }
        set {
            route.start = CGPoint(x: newValue.first.first.first, y: newValue.first.first.second)
            route.end = CGPoint(x: newValue.first.second.first, y: newValue.first.second.second)
            route.control1 = CGPoint(x: newValue.second.first.first, y: newValue.second.first.second)
            route.control2 = CGPoint(x: newValue.second.second.first, y: newValue.second.second.second)
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: route.start)
        path.addCurve(to: route.end, control1: route.control1, control2: route.control2)
        let (dx, dy) = (route.end.x - route.control2.x, route.end.y - route.control2.y)
        let length = max(hypot(dx, dy), 0.001)
        let (ux, uy) = (dx / length, dy / length)
        let (long, half) = (6 * scale, 3.5 * scale)
        let back = CGPoint(x: route.end.x - ux * long, y: route.end.y - uy * long)
        path.move(to: CGPoint(x: back.x - uy * half, y: back.y + ux * half))
        path.addLine(to: route.end)
        path.addLine(to: CGPoint(x: back.x + uy * half, y: back.y - ux * half))
        return path
    }
}

private struct IssueRoutedLink: Identifiable {
    let link: IssueCanvas.Link
    let route: IssueEdgeRoute
    var id: String { link.id }
}

private struct IssueEdgeView: View {
    let route: IssueEdgeRoute
    let scale: CGFloat
    let size: CGSize

    var body: some View {
        IssueEdgeShape(route: route, scale: scale)
            .stroke(KikimimiColor.control, style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
            .frame(width: size.width, height: size.height)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The relation's word on a small chip, so the line does not strike through it. The gap beside a column holds one of
/// four characters at this size.
private struct IssueEdgeLabel: View {
    let text: String
    let position: CGPoint
    let scale: CGFloat

    private static let size: CGFloat = 10

    var body: some View {
        Text(text)
            .font(.system(size: Self.size * scale))
            .foregroundStyle(KikimimiColor.secondary)
            .padding(.horizontal, 3 * scale).padding(.vertical, scale)
            .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 3 * scale))
            .overlay { RoundedRectangle(cornerRadius: 3 * scale).strokeBorder(KikimimiColor.line, lineWidth: 0.5) }
            .fixedSize()
            .position(position)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// Edges that meet at one card, or loop beside one column, put their labels in the same gap at about the same
    /// height. From the top down, a label that would cover one already placed moves down past it. In the layout's
    /// own units.
    static func positions(of edges: [IssueRoutedLink]) -> [String: CGPoint] {
        let labelled = edges.filter { $0.link.label != nil }
            .sorted { ($0.route.label.y, $0.route.label.x, $0.id) < ($1.route.label.y, $1.route.label.x, $1.id) }
        var placed: [CGRect] = [], positions: [String: CGPoint] = [:]
        for edge in labelled {
            let chip = CGSize(width: CGFloat(edge.link.label!.count) * size + 7, height: size + 5)
            var center = edge.route.label
            for _ in 0..<8 {
                let rect = CGRect(x: center.x - chip.width / 2, y: center.y - chip.height / 2, width: chip.width, height: chip.height)
                guard let covered = placed.first(where: { $0.intersects(rect) }) else { break }
                center.y = covered.maxY + chip.height / 2
            }
            placed.append(CGRect(x: center.x - chip.width / 2, y: center.y - chip.height / 2, width: chip.width, height: chip.height))
            positions[edge.id] = center
        }
        return positions
    }
}
