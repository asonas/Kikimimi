import AppKit
import RecorderCore
import SwiftUI

// The standalone renderer does not compile the app's other color extensions.
extension KikimimiColor {
    static let agendaInk = harnessColor(0x20232B, 0xF5F5F4)
    static let recordingMark = harnessColor(0xEE562B, 0xFF8254)
}

// Match AgendaComponents.swift without pulling its unrelated app views into the renderer.
private func harnessColor(_ light: Int, _ dark: Int) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    })
}

// Renders the live 論点マップ to PNGs: the recording window's card (the current topic) and the larger window (every
// topic), in light and dark. See scripts/render-issue-map.sh.
// usage: render-issue-map <fixtures-dir> <output-dir>

struct Fixture {
    let name: String
    let graph: IssueGraph
}

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: render-issue-map <fixtures-dir> <output-dir>\n".utf8))
    exit(2)
}
let fixturesDirectory = URL(fileURLWithPath: arguments[1], isDirectory: true)
let outputDirectory = URL(fileURLWithPath: arguments[2], isDirectory: true)
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

func load(_ name: String) throws -> IssueGraph {
    try timedGraph(Data(contentsOf: fixturesDirectory.appendingPathComponent(name + ".json")))
}

/// Fixtures have no transcript: give each node a deterministic line time, only for the outline rendering.
func timedGraph(_ data: Data) throws -> IssueGraph {
    var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    let nodes = object["nodes"] as! [[String: Any]]
    var lines: [String] = []
    object["nodes"] = nodes.enumerated().map { index, node in
        var node = node
        let at = TranscriptTimestamp.format(Double(index * 40))
        node["at"] = at
        lines.append("[\(at)] 話者: 発言")
        return node
    }
    return try IssueGraph.parse(JSONSerialization.data(withJSONObject: object), saidAt: TranscriptTimes(lines.joined(separator: "\n")))
}
/// The same meeting earlier on: its first `count` nodes and the edges between them.
func prefix(_ graph: IssueGraph, _ count: Int) throws -> IssueGraph {
    var object = try JSONSerialization.jsonObject(with: graph.encoded()) as! [String: Any]
    let nodes = Array((object["nodes"] as! [[String: Any]]).prefix(count))
    let ids = Set(nodes.map { $0["id"] as! String })
    object["nodes"] = nodes
    object["edges"] = (object["edges"] as! [[String: Any]]).filter { ids.contains($0["from"] as! String) && ids.contains($0["to"] as! String) }
    return try timedGraph(JSONSerialization.data(withJSONObject: object))
}

// The board fixture has summaries, labels and two returns to an earlier topic; the others are maps the model wrote
// without either, as a summary made before them would be.
let board = try load("issue-board")
let fixtures = [Fixture(name: "board", graph: board), Fixture(name: "board-early", graph: try prefix(board, 16)),
                Fixture(name: "18", graph: try load("issue-graph")), Fixture(name: "large", graph: try load("issue-graph-large"))]
let schemes: [(name: String, scheme: ColorScheme)] = [("light", .light), ("dark", .dark)]
let shownAt = Date(timeIntervalSince1970: 1_800_000_000)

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

/// What the card holds below its header, at the size the recording window gives it, drawn the way the card draws it:
/// on `paper`, in a rounded card, on the window's `surface`.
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

struct WindowHarness: View {
    let graph: IssueGraph?
    var state: LiveSummaryState = .waiting
    var body: some View {
        LiveIssueMapPanel(graph: graph, state: state, updatedAt: shownAt)
            .frame(width: 968, height: 700)
            .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
    }
}

_ = NSApplication.shared
for fixture in fixtures {
    for (schemeName, scheme) in schemes {
        for (modeName, display) in [("outline", LiveSummaryDisplay.outline), ("map", .map)] {
            // 300 is the card with room to spare; 190 is what the default window leaves the points of the card
            for height: CGFloat in [300, 190] {
                let size = CGSize(width: 364, height: height)
                // Reuse the early meeting for a genuinely short outline; maps keep their existing fixture.
                let graph = display == .outline && fixture.name == "board-early" ? try prefix(fixture.graph, 3) : fixture.graph
                let (hosting, window) = hosted(CardHarness(graph: graph, display: display, size: size),
                                               size: CGSize(width: size.width + 40, height: size.height + 40), scheme: scheme)
                try snapshot(hosting, after: 0.3, to: "card-\(modeName)-\(fixture.name)-h\(Int(height))-\(schemeName)")
                withExtendedLifetime(window) {}
            }
        }
        let (hosting, window) = hosted(WindowHarness(graph: fixture.graph), size: CGSize(width: 968, height: 700), scheme: scheme)
        try snapshot(hosting, after: 0.6, to: "livewindow-\(fixture.name)-\(schemeName)")
        withExtendedLifetime(window) {}
    }
}
// A summary that has a map without a node, and a window before the first map: both say so
for (modeName, display) in [("outline", LiveSummaryDisplay.outline), ("map", .map)] {
    let size = CGSize(width: 364, height: 190)
    let (hosting, window) = hosted(CardHarness(graph: .blank, display: display, size: size),
                                   size: CGSize(width: size.width + 40, height: size.height + 40), scheme: .light)
    try snapshot(hosting, after: 0.3, to: "card-\(modeName)-blank-light")
    withExtendedLifetime(window) {}
}
for (name, graph, state) in [("waiting", IssueGraph?.none, LiveSummaryState.waiting), ("failed", nil, .failed("APIキーがありません"))] {
    let (hosting, window) = hosted(WindowHarness(graph: graph, state: state), size: CGSize(width: 968, height: 700), scheme: .light)
    try snapshot(hosting, after: 0.3, to: "livewindow-\(name)-light")
    withExtendedLifetime(window) {}
}
print("PNGs for \(fixtures.map(\.name).joined(separator: ", "))")
