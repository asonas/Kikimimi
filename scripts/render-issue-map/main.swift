import AppKit
import Observation
import RecorderCore
import SwiftUI

// Renders IssueMapContent to PNGs: whole maps, and the viewports a user sees first. See scripts/render-issue-map.sh.
// usage: render-issue-map <fixtures-dir> <output-dir>

struct Fixture {
    let name: String
    let graph: IssueGraph
}

struct Viewport {
    let name: String
    let width: CGFloat
    let height: CGFloat
}

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: render-issue-map <fixtures-dir> <output-dir>\n".utf8))
    exit(2)
}
let fixturesDirectory = URL(fileURLWithPath: arguments[1], isDirectory: true)
let outputDirectory = URL(fileURLWithPath: arguments[2], isDirectory: true)
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

let fixtures = try ["issue-graph", "issue-graph-large"].map { name in
    Fixture(name: name == "issue-graph" ? "18" : "large",
            graph: try IssueGraph.parse(Data(contentsOf: fixturesDirectory.appendingPathComponent(name + ".json"))))
}
let schemes: [(name: String, scheme: ColorScheme)] = [("light", .light), ("dark", .dark)]
// The mini window's summary card shows about this much map; a larger window about the second.
let viewports = [Viewport(name: "mini", width: 364, height: 190), Viewport(name: "window", width: 968, height: 700)]
let margin: CGFloat = 8

@MainActor func write<Content: View>(_ content: Content, scheme: ColorScheme, to name: String) throws {
    let renderer = ImageRenderer(content: content.environment(\.colorScheme, scheme))
    renderer.scale = 2
    guard let image = renderer.cgImage,
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    try png.write(to: outputDirectory.appendingPathComponent(name + ".png"))
}

/// What a viewport shows of the map: from the top left, or scrolled to the newest topic's block. New topics land above
/// the group of what no question reaches, so the bottom of the map is not where the newest cards are.
@MainActor func viewportContent(_ layout: IssueCanvas.Layout, _ viewport: Viewport, scale: CGFloat, atNewestTopic: Bool) -> some View {
    let contentHeight = IssueMapContent.height(of: layout) * scale + 2 * margin
    let newest = CGFloat(layout.blocks.last { $0.topic != nil }?.frame.y ?? 0) * scale
    let scrolled = atNewestTopic ? min(newest, max(0, contentHeight - viewport.height)) : 0
    return IssueMapScaled(layout: layout, scale: scale)
        .padding(margin)
        .frame(width: viewport.width, height: contentHeight, alignment: .topLeading)
        .offset(y: -scrolled)
        .frame(width: viewport.width, height: viewport.height, alignment: .topLeading)
        .clipped()
        .background(KikimimiColor.paper)
}

func label(_ scale: CGFloat) -> String { String(format: "%.1f", scale) }

for fixture in fixtures {
    let layout = IssueCanvas.layout(fixture.graph, metrics: .app)
    let contentWidth = IssueMapContent.width(of: layout)
    print("\(fixture.name): \(fixture.graph.nodes.count) nodes, \(layout.cards.count) cards, content \(Int(contentWidth)) x \(Int(IssueMapContent.height(of: layout)))")
    for (schemeName, scheme) in schemes {
        try write(IssueMapContent(layout: layout).padding(margin).background(KikimimiColor.paper), scheme: scheme,
                  to: "full-\(fixture.name)-\(schemeName)")
        for viewport in viewports {
            let fit = IssueMapFit.scale(of: CGSize(width: contentWidth, height: IssueMapContent.height(of: layout)),
                                        in: CGSize(width: viewport.width, height: viewport.height),
                                        margin: IssueMapView.margin, clearance: IssueMapView.controlsClearance)
            let zooms: [(String, CGFloat)] = (viewport.name == "mini" ? [0.6, 0.8, 1.0] : [0.8, 1.0]).map { (label($0), $0) }
                + [("fit", fit)]
            for (zoomName, scale) in zooms {
                try write(viewportContent(layout, viewport, scale: scale, atNewestTopic: false), scheme: scheme,
                          to: "\(viewport.name)-\(fixture.name)-z\(zoomName)-\(schemeName)")
            }
            try write(viewportContent(layout, viewport, scale: viewport.name == "mini" ? 0.8 : 1.0, atNewestTopic: true),
                      scheme: scheme, to: "\(viewport.name)-\(fixture.name)-newest-topic-\(schemeName)")
        }
    }
}

/// A view in a window that is never shown, drawn by AppKit: the only way to draw a ScrollView, which ImageRenderer cannot.
@MainActor func hosted<Content: View>(_ content: Content, size: CGSize, scheme: ColorScheme) -> (NSHostingView<Content>, NSWindow) {
    let hosting = NSHostingView(rootView: content)
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    window.contentView = hosting
    return (hosting, window)
}

@MainActor func snapshot<Content: View>(_ hosting: NSHostingView<Content>, after seconds: Double, to name: String) throws {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    hosting.layoutSubtreeIfNeeded()
    guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { throw CocoaError(.fileWriteUnknown) }
    hosting.cacheDisplay(in: hosting.bounds, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: outputDirectory.appendingPathComponent(name + ".png"))
}

_ = NSApplication.shared
if let large = fixtures.last {
    for (schemeName, scheme) in schemes {
        for (viewport, zoom, zoomName) in [(viewports[0], IssueMapZoom.fit, "fit"), (viewports[0], .scale(0.8), "0.8"), (viewports[1], .fit, "fit")] {
            let size = CGSize(width: viewport.width, height: viewport.height)
            let (hosting, window) = hosted(IssueMapView(graph: large.graph, initialZoom: zoom).background(KikimimiColor.paper), size: size, scheme: scheme)
            try snapshot(hosting, after: 0.3, to: "view-\(large.name)-\(viewport.name)-z\(zoomName)-\(schemeName)")
            withExtendedLifetime(window) {}
        }
    }
}

/// The meeting's map as it was before two topics were added, as a live summary holds it: the same nodes in the same
/// order, without those topics and the edges that reach them.
func earlierGraph(of data: Data, without topics: Set<String>) throws -> IssueGraph {
    var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    let nodes = (object["nodes"] as! [[String: Any]]).filter {
        !topics.contains($0["id"] as! String) && !topics.contains($0["topic"] as? String ?? "")
    }
    let ids = Set(nodes.map { $0["id"] as! String })
    object["nodes"] = nodes
    object["edges"] = (object["edges"] as! [[String: Any]]).filter { ids.contains($0["from"] as! String) && ids.contains($0["to"] as! String) }
    return try IssueGraph.parse(JSONSerialization.data(withJSONObject: object))
}

/// The map growing: new blocks fade in, the group of what no question reaches slides down, and earlier cards stay.
struct Growing: View {
    let from: IssueGraph
    let to: IssueGraph
    @State private var grown = false

    var body: some View {
        IssueMapScaled(layout: IssueCanvas.layout(grown ? to : from, metrics: .app), scale: 0.5).padding(margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(KikimimiColor.paper)
            .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { grown = true } }
    }
}

if let large = fixtures.last {
    let earlier = try earlierGraph(of: Data(contentsOf: fixturesDirectory.appendingPathComponent("issue-graph-large.json")),
                                   without: ["t6", "t7"])
    let (hosting, window) = hosted(Growing(from: earlier, to: large.graph), size: CGSize(width: 420, height: 1130), scheme: .light)
    try snapshot(hosting, after: 0.1, to: "growth-before")
    try snapshot(hosting, after: 0.2, to: "growth-during")
    try snapshot(hosting, after: 1.0, to: "growth-after")
    withExtendedLifetime(window) {}
}

// MARK: - The recording window's card and the larger window

/// The scroll view SwiftUI draws a ScrollView with, to read where it is scrolled to.
@MainActor func scrollView(in view: NSView) -> NSScrollView? {
    if let scroll = view as? NSScrollView { return scroll }
    for child in view.subviews { if let found = scrollView(in: child) { return found } }
    return nil
}

var failures = 0
func near(_ a: CGPoint, _ b: CGPoint) -> Bool { abs(a.x - b.x) < 2 && abs(a.y - b.y) < 2 }
@MainActor func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok   " : "FAIL ") + what)
    if !ok { failures += 1 }
}

/// What the card holds below its header, at the size the mini window gives it, drawn the way the card draws it: on
/// `paper`, in a rounded card, on the window's `surface`.
struct CardHarness: View {
    let graph: IssueGraph
    let display: LiveSummaryDisplay
    let size: CGSize

    var body: some View {
        LiveSummaryContent(graph: graph, display: .constant(display), openLarge: {})
            .frame(width: size.width, height: size.height)
            .padding(12)
            .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
            .padding(8)
            .foregroundStyle(KikimimiColor.ink)
            .background(KikimimiColor.surface)
    }
}

let shownAt = Date(timeIntervalSince1970: 1_800_000_000)
for fixture in fixtures {
    for (schemeName, scheme) in schemes {
        for (modeName, display) in [("outline", LiveSummaryDisplay.outline), ("map", .map)] {
            // 300 is the card with room to spare; 190 is what the default window leaves the points of the card
            for height: CGFloat in [300, 190] {
                let size = CGSize(width: 364, height: height)
                let (hosting, window) = hosted(CardHarness(graph: fixture.graph, display: display, size: size),
                                               size: CGSize(width: size.width + 40, height: size.height + 40), scheme: scheme)
                try snapshot(hosting, after: 0.3, to: "card-\(modeName)-\(fixture.name)-h\(Int(height))-\(schemeName)")
                if display == .map, let scroll = scrollView(in: hosting) {
                    // The card draws the map at 0.8 and opens at its newest card
                    let layout = IssueCanvas.layout(fixture.graph, metrics: .app)
                    let content = CGSize(width: IssueMapContent.width(of: layout) * 0.8 + 2 * IssueMapView.margin,
                                         height: IssueMapContent.height(of: layout) * 0.8 + 2 * IssueMapView.margin + IssueMapView.controlsClearance)
                    if let newest = IssueMapFollow.newestCard(of: fixture.graph, in: layout) {
                        let want = IssueMapFollow.offset(centering: newest.frame, scale: 0.8, margin: IssueMapView.margin,
                                                         content: content, viewport: scroll.contentView.bounds.size)
                        check(near(scroll.contentView.bounds.origin, want),
                              "card opens at the newest card (\(newest.id.rawValue)) of \(fixture.name) at \(Int(height)): want \(want), got \(scroll.contentView.bounds.origin)")
                    }
                }
                withExtendedLifetime(window) {}
            }
        }
    }
}
// A summary that has a map without a node: both modes say so
for (modeName, display) in [("outline", LiveSummaryDisplay.outline), ("map", .map)] {
    let size = CGSize(width: 364, height: 190)
    let (hosting, window) = hosted(CardHarness(graph: .blank, display: display, size: size),
                                   size: CGSize(width: size.width + 40, height: size.height + 40), scheme: .light)
    try snapshot(hosting, after: 0.3, to: "card-\(modeName)-blank-light")
    withExtendedLifetime(window) {}
}

struct WindowHarness: View {
    let graph: IssueGraph?
    var state: LiveSummaryState = .waiting
    var body: some View {
        LiveIssueMapPanel(graph: graph, state: state, updatedAt: shownAt)
            .frame(width: 968, height: 700)
            .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
    }
}

for fixture in fixtures {
    for (schemeName, scheme) in schemes {
        let (hosting, window) = hosted(WindowHarness(graph: fixture.graph), size: CGSize(width: 968, height: 700), scheme: scheme)
        try snapshot(hosting, after: 0.4, to: "livewindow-\(fixture.name)-\(schemeName)")
        // The window draws the map at the scale that shows all of it, and opens at the newest card
        if let scroll = scrollView(in: hosting) {
            let layout = IssueCanvas.layout(fixture.graph, metrics: .app)
            // The panel's header and failure line sit above the map, so the map's own viewport is shorter than the window
            let viewport = scroll.contentView.bounds.size
            let scale = fitScale(layout, in: viewport)
            let content = scrolledSize(layout, scale: scale)
            check(nearSize(drawnSize(scroll), content, in: viewport),
                  "window fits the map of \(fixture.name) at \(scale): want \(content), got \(drawnSize(scroll)) in \(viewport)")
            if fixture.name == "18" {
                check(content.width <= viewport.width + 1 && content.height <= viewport.height + 1,
                      "window shows all of the map of 18: \(content) in \(viewport)")
            }
            if let newest = IssueMapFollow.newestCard(of: fixture.graph, in: layout) {
                let want = IssueMapFollow.offset(centering: newest.frame, scale: scale, margin: IssueMapView.margin,
                                                 content: content, viewport: viewport)
                let got = scroll.contentView.bounds.origin
                check(near(got, want),
                      "window opens at the newest card (\(newest.id.rawValue)): want \(want), got \(got)")
            }
        }
        withExtendedLifetime(window) {}
    }
}
do {
    let large = fixtures[1].graph
    let states: [(String, IssueGraph?, LiveSummaryState)] = [
        ("empty", nil, .waiting), ("blank", .blank, .waiting),
        ("updating", large, .updating), ("failed", large, .failed("通信できませんでした")), ("failed-empty", nil, .failed("通信できませんでした")),
    ]
    for (name, graph, state) in states {
        let (hosting, window) = hosted(WindowHarness(graph: graph, state: state), size: CGSize(width: 968, height: 700), scheme: .light)
        try snapshot(hosting, after: 0.3, to: "livewindow-\(name)-light")
        withExtendedLifetime(window) {}
    }
}

// MARK: - Fitting the window

/// The scale `.fit` draws a map at in a viewport, and the size the scroll view then scrolls over.
@MainActor func fitScale(_ layout: IssueCanvas.Layout, in viewport: CGSize) -> CGFloat {
    IssueMapFit.scale(of: CGSize(width: IssueMapContent.width(of: layout), height: IssueMapContent.height(of: layout)),
                      in: viewport, margin: IssueMapView.margin, clearance: IssueMapView.controlsClearance)
}
@MainActor func scrolledSize(_ layout: IssueCanvas.Layout, scale: CGFloat) -> CGSize {
    CGSize(width: IssueMapContent.width(of: layout) * scale + 2 * IssueMapView.margin,
           height: IssueMapContent.height(of: layout) * scale + 2 * IssueMapView.margin + IssueMapView.controlsClearance)
}
@MainActor func drawnSize(_ scroll: NSScrollView) -> CGSize { scroll.documentView?.frame.size ?? .zero }
/// A map narrower than its viewport is centred in a document as wide as the viewport.
func nearSize(_ got: CGSize, _ want: CGSize, in viewport: CGSize) -> Bool {
    abs(got.width - max(want.width, viewport.width)) < 2 && abs(got.height - want.height) < 2
}

struct FittedMap: View {
    let stage: Stage
    var body: some View { IssueMapView(graph: stage.graph).background(KikimimiColor.paper) }
}

// A map that fits is redrawn smaller when it gains cards and larger when it loses them, and at a new size when the
// window changes. Two of the small meeting's topics make a map short enough to gain and lose on both sides of the limits.
do {
    let data = try Data(contentsOf: fixturesDirectory.appendingPathComponent("issue-graph.json"))
    let whole = try IssueGraph.parse(data)
    let topics = whole.nodes.filter { $0.item.kind == .topic }.map(\.id.rawValue)
    let few = try earlierGraph(of: data, without: Set(topics.dropFirst(1)))
    let stage = Stage(few)
    let size = CGSize(width: 968, height: 700)
    let (hosting, window) = hosted(FittedMap(stage: stage), size: size, scheme: .light)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    hosting.layoutSubtreeIfNeeded()
    let scale = { (graph: IssueGraph, viewport: CGSize) in fitScale(IssueCanvas.layout(graph, metrics: .app), in: viewport) }
    let wholeFits = { (graph: IssueGraph, viewport: CGSize, what: String) in
        guard let scroll = scrollView(in: hosting) else { return check(false, "\(what): no scroll view") }
        let layout = IssueCanvas.layout(graph, metrics: .app)
        let want = scrolledSize(layout, scale: scale(graph, viewport))
        check(nearSize(drawnSize(scroll), want, in: viewport) && near(scroll.contentView.bounds.origin, .zero)
                && want.width <= viewport.width + 1 && want.height <= viewport.height + 1,
              "\(what): scale \(scale(graph, viewport)), want \(want), got \(drawnSize(scroll)) at \(scroll.contentView.bounds.origin)")
    }
    check(scale(few, size) > scale(whole, size), "fewer cards fit larger: \(scale(few, size)) > \(scale(whole, size))")
    wholeFits(few, size, "a map of one topic fills the window")
    try snapshot(hosting, after: 0, to: "fit-few")
    stage.graph = whole
    RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    hosting.layoutSubtreeIfNeeded()
    wholeFits(whole, size, "the map shrinks as it gains cards")
    try snapshot(hosting, after: 0, to: "fit-grown")
    stage.graph = few
    RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    hosting.layoutSubtreeIfNeeded()
    wholeFits(few, size, "the map grows back as it loses cards")
    let smaller = CGSize(width: 640, height: 480)
    window.setContentSize(smaller)
    stage.graph = whole
    RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    hosting.layoutSubtreeIfNeeded()
    check(scale(whole, smaller) < scale(whole, size), "a smaller window fits smaller: \(scale(whole, smaller)) < \(scale(whole, size))")
    wholeFits(whole, smaller, "the map follows the window's size")
    try snapshot(hosting, after: 0, to: "fit-resized")
    withExtendedLifetime(window) {}
}

// MARK: - Following the newest card

/// The reply a live summary's model gives when `topics` are new to the map: their nodes, in the fixture's order, and the
/// edges that reach them. `IssueGraph.parse(_:extending:)` appends these at the end of the map it is given.
func reply(adding topics: Set<String>, from data: Data) throws -> Data {
    let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    let nodes = (object["nodes"] as! [[String: Any]]).filter {
        topics.contains($0["id"] as! String) || topics.contains($0["topic"] as? String ?? "")
    }
    let ids = Set(nodes.map { $0["id"] as! String })
    let edges = (object["edges"] as! [[String: Any]]).filter { ids.contains($0["from"] as! String) || ids.contains($0["to"] as! String) }
    return try JSONSerialization.data(withJSONObject: ["nodes": nodes, "edges": edges])
}

/// The graph a live summary holds, which the harness swaps for a longer one while the map is on screen.
@MainActor @Observable final class Stage {
    var graph: IssueGraph
    init(_ graph: IssueGraph) { self.graph = graph }
}

struct StagedMap: View {
    let stage: Stage
    var body: some View {
        IssueMapView(graph: stage.graph, initialZoom: .scale(0.8)).background(KikimimiColor.paper)
    }
}

/// A scroll by the trackpad, from began to ended, handed to the scroll view as AppKit would hand it.
@MainActor func userScroll(_ scroll: NSScrollView, dy: Int32) {
    for phase in [1, 2, 2, 4] as [Int64] {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: phase == 4 ? 0 : dy, wheel2: 0, wheel3: 0) else { continue }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        if let ns = NSEvent(cgEvent: event) { scroll.scrollWheel(with: ns) }
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
    }
}

/// The map after one more piece of work on the last topic, as a later update adds it.
func adding(work id: String, to graph: IssueGraph) throws -> IssueGraph {
    let topic = graph.nodes.last { $0.item.kind == .topic }?.id.rawValue ?? ""
    return try IssueGraph.parse(Data(#"{"nodes":[{"id":"\#(id)","kind":"action","topic":"\#(topic)","text":"追加の作業"}]}"#.utf8),
                                extending: graph)
}

/// A display that is asleep or a session that is locked runs no scroll animation and takes no scroll events, so the
/// map cannot be seen to follow: its checks would fail with nothing wrong in the map.
let canScroll: Bool = {
    let locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    return CGDisplayIsAsleep(CGMainDisplayID()) == 0 && !locked
}()
if fixtures.count > 1, !canScroll {
    print("skip following checks: the display is asleep or the screen is locked")
}

if fixtures.count > 1, canScroll {
    let data = try Data(contentsOf: fixturesDirectory.appendingPathComponent("issue-graph-large.json"))
    // The map without two topics, then the map the live merge makes of it: the two topics' nodes come last, so the newest
    // card is in a topic's block, in the middle of the map, and not in the group of what no question reaches at its foot.
    let earlier = try earlierGraph(of: data, without: ["t6", "t7"])
    let grown = try IssueGraph.parse(reply(adding: ["t6", "t7"], from: data), extending: earlier)
    let size = CGSize(width: 364, height: 190)
    func expected(_ graph: IssueGraph, viewport: CGSize) -> (id: String, point: CGPoint)? {
        let layout = IssueCanvas.layout(graph, metrics: .app)
        guard let card = IssueMapFollow.newestCard(of: graph, in: layout) else { return nil }
        let content = CGSize(width: IssueMapContent.width(of: layout) * 0.8 + 2 * IssueMapView.margin,
                             height: IssueMapContent.height(of: layout) * 0.8 + 2 * IssueMapView.margin + IssueMapView.controlsClearance)
        return (card.id.rawValue, IssueMapFollow.offset(centering: card.frame, scale: 0.8, margin: IssueMapView.margin,
                                                         content: content, viewport: viewport))
    }
    for (schemeName, scheme) in schemes {
        let stage = Stage(earlier)
        let (hosting, window) = hosted(StagedMap(stage: stage), size: size, scheme: scheme)
        try snapshot(hosting, after: 0.5, to: "follow-1-first-\(schemeName)")
        guard let scroll = scrollView(in: hosting) else { check(false, "found the map's scroll view"); continue }
        let viewport = scroll.contentView.bounds.size
        func at(_ graph: IssueGraph, _ what: String) {
            guard let want = expected(graph, viewport: viewport) else { return check(false, "\(what): the graph has a card") }
            let got = scroll.contentView.bounds.origin
            check(near(got, want.point), "\(what) (\(want.id)): want \(want.point), got \(got)")
            // Not only where the formula says: the card itself is on screen
            let layout = IssueCanvas.layout(graph, metrics: .app)
            if let card = layout.cards.first(where: { $0.id.rawValue == want.id }) {
                let shown = CGRect(x: IssueMapView.margin + CGFloat(card.frame.x) * 0.8, y: IssueMapView.margin + CGFloat(card.frame.y) * 0.8,
                                   width: CGFloat(card.frame.width) * 0.8, height: CGFloat(card.frame.height) * 0.8)
                check(scroll.contentView.bounds.insetBy(dx: -2, dy: -2).contains(shown), "\(what): the card \(want.id) is in view")
            }
        }
        at(earlier, "first appearance is at the newest card")

        stage.graph = grown
        try snapshot(hosting, after: 1.2, to: "follow-2-grown-\(schemeName)")
        at(grown, "a new card is followed")
        let layout = IssueCanvas.layout(grown, metrics: .app)
        if let newest = IssueMapFollow.newestCard(of: grown, in: layout), let unlinked = layout.blocks.last(where: { $0.topic == nil }) {
            check(newest.frame.y < unlinked.frame.y, "the newest card (\(newest.id.rawValue)) is in a topic's block, above the group of what no question reaches")
        }

        // The map's own scroll does not count as the user's: it still follows the next card
        let grownAgain = try adding(work: "a98", to: grown)
        stage.graph = grownAgain
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        at(grownAgain, "a card after the map's own scroll is followed too")

        // The user takes over: scrolls up, and the map stays where they put it when it grows again (the map as it was,
        // then the map as it is: a shrink is not followed either way, so the grow is what shows)
        let before = scroll.contentView.bounds.origin
        userScroll(scroll, dy: 120)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let moved = scroll.contentView.bounds.origin
        check(!near(moved, before), "a scroll by the user moved the map: from \(before) to \(moved)")
        stage.graph = earlier
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let shorter = scroll.contentView.bounds.origin
        stage.graph = grown
        try snapshot(hosting, after: 1.2, to: "follow-3-scrolled-away-\(schemeName)")
        let after = scroll.contentView.bounds.origin
        check(near(after, shorter), "a map the user scrolled is not followed: stayed at \(shorter), now \(after)")

        // 新しい論点へ is the left end of the control bar, which sits in the bottom right corner: click a little left of
        // the three zoom buttons (22 wide, 2 apart) and the bar's padding
        let click = CGPoint(x: size.width - 6 - 2 - 3 * 22 - 3 * 2 - 20, y: size.height - 6 - 2 - 10)
        // A click reaches a SwiftUI button only in a window that is key: put it far off the screens first
        window.setFrameOrigin(CGPoint(x: -30000, y: -30000))
        window.makeKeyAndOrderFront(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: CGPoint(x: click.x, y: size.height - click.y), modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                window.sendEvent(event)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        try snapshot(hosting, after: 1.2, to: "follow-4-jumped-\(schemeName)")
        at(grown, "新しい論点へ jumps to the newest card")
        let grownAfterJump = try adding(work: "a99", to: grown)
        stage.graph = grownAfterJump
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        at(grownAfterJump, "after 新しい論点へ the map follows again")
        withExtendedLifetime(window) {}
    }
}

// The card's own text, at the width the card gives it, against the height the layout estimated. A card whose text is
// taller than its frame clips it; one much shorter wastes a viewport's few lines. The map draws its text at the size
// of its scale, and a font does not wrap alike at every size, so scales from the smallest it draws at to the largest are measured. The
// spare height is reported at the layout's own size.
var overflowing = 0
var slack: [Int] = []
for fixture in fixtures {
    let metrics = IssueCanvas.Metrics.app
    for card in IssueCanvas.layout(fixture.graph, metrics: .app).cards {
        for scale: CGFloat in [IssueMapScaled.smallestDrawn, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2] {
            let width = CGFloat(card.frame.width - 2 * metrics.horizontalPadding) * scale
            let renderer = ImageRenderer(content: IssueCardText(card: card, scale: scale).frame(width: width, alignment: .topLeading)
                .environment(\.colorScheme, .light))
            renderer.scale = 1
            guard let natural = renderer.cgImage?.height else { continue }
            let available = Int((CGFloat(card.frame.height - metrics.verticalPadding) * scale).rounded(.up))
            if scale == 1 { slack.append(available - natural) }
            if natural > available {
                overflowing += 1
                print("OVERFLOW \(fixture.name) \(card.id.rawValue) at \(scale): text \(natural) pt, room \(available) pt, \(card.badge ?? "") \(card.text)")
            }
        }
    }
}
print("cards: \(slack.count), overflowing: \(overflowing), spare height min \(slack.min() ?? 0) max \(slack.max() ?? 0) pt")
exit(overflowing == 0 && failures == 0 ? 0 : 1)
