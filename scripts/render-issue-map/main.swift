import AppKit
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
    return IssueMapContent(layout: layout, scale: scale)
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
            let fit = (viewport.width - 2 * margin) / contentWidth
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
        IssueMapContent(layout: IssueCanvas.layout(grown ? to : from, metrics: .app), scale: 0.5).padding(margin)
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

// The card's own text, at the width the card gives it, against the height the layout estimated. A card whose text is
// taller than its frame clips it; one much shorter wastes a viewport's few lines.
var overflowing = 0
var slack: [Int] = []
for fixture in fixtures {
    let metrics = IssueCanvas.Metrics.app
    for card in IssueCanvas.layout(fixture.graph, metrics: .app).cards {
        let width = CGFloat(card.frame.width - 2 * metrics.horizontalPadding)
        let renderer = ImageRenderer(content: IssueCardText(card: card).frame(width: width, alignment: .topLeading)
            .environment(\.colorScheme, .light))
        renderer.scale = 1
        guard let natural = renderer.cgImage?.height else { continue }
        let available = card.frame.height - metrics.verticalPadding
        slack.append(available - natural)
        if natural > available {
            overflowing += 1
            print("OVERFLOW \(fixture.name) \(card.id.rawValue): text \(natural) pt, room \(available) pt, \(card.badge ?? "") \(card.text)")
        }
    }
}
print("cards: \(slack.count), overflowing: \(overflowing), spare height min \(slack.min() ?? 0) max \(slack.max() ?? 0) pt")
exit(overflowing == 0 ? 0 : 1)
