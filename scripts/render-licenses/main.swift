import AppKit
import RecorderCore
import SwiftUI

@MainActor final class AppEnvironment {
    let readiness = Readiness()
    final class Readiness { func relaunchApp() {} }
}

extension KikimimiColor {
    static let agendaInk = Color.primary
    static let recordingMark = Color.orange
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])
let catalog = try LicenseCatalog(resources: root, licenses: root.appendingPathComponent("App/Licenses"))
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.finishLaunching()
var failures = 0

@MainActor func check(_ condition: Bool, _ message: String) {
    print((condition ? "ok: " : "FAIL: ") + message)
    if !condition { failures += 1 }
}

@MainActor func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
func wait() { RunLoop.main.run(until: Date().addingTimeInterval(0.25)) }

@MainActor func draw(_ content: AnyView, name: String, dark: Bool, size: NSSize = NSSize(width: 1000, height: 700), end: Bool = false) throws {
    let host = NSHostingView(rootView: content.environment(\.colorScheme, dark ? .dark : .light))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    window.setContentSize(size)
    window.orderFrontRegardless()
    wait()
    host.layoutSubtreeIfNeeded()
    if let text = descendants(host).compactMap({ $0 as? NSTextView }).first(where: { $0.isSelectable && !$0.string.isEmpty }) {
        check(text.isSelectable && !text.isEditable, "\(name): selectable, read-only")
        let original = text.string
        text.selectAll(nil)
        let board = NSPasteboard(name: .init("as.ason.Kikimimi.license-render.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.declareTypes([.string], owner: nil)
        let written = text.writeSelection(to: board, types: text.writablePasteboardTypes)
        let copied = board.string(forType: .string)
        if !written || copied != original {
            print("copy diagnostic: written=\(written), selection=\(text.selectedRange()), expected=\((original as NSString).length), got=\(copied.map { ($0 as NSString).length } ?? -1), writable=\(text.writablePasteboardTypes), actual=\(board.types ?? [])")
        }
        check(written && copied == original,
              "\(name): private pasteboard contains the whole file")
        text.setSelectedRange(NSRange(location: 0, length: 0))
        if end {
            text.layoutManager?.ensureLayout(for: text.textContainer!)
            text.scrollToEndOfDocument(nil)
            wait()
            let range = NSRange(location: max(0, (original as NSString).length - 2), length: 1)
            let rect = text.layoutManager!.boundingRect(forGlyphRange: text.layoutManager!.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: text.textContainer!)
                .offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y)
            check(text.visibleRect.intersects(rect), "\(name): last line visible")
        }
    } else if end { check(false, "\(name): text view exists") }
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    host.cacheDisplay(in: host.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(name + (dark ? "-dark" : "-light") + ".png"))
    window.orderOut(nil)
}

let longest = try catalog.documents.max { try $0.readText().count < $1.readText().count }!
for dark in [false, true] {
    for (name, id, end) in [("notice", "NOTICE", false), ("whisperkit", "Licenses/whisperkit/LICENSE", false),
                            ("metal-cpp-end", "Licenses/mlx-swift/Source/Cmlx/metal-cpp/LICENSE.txt", true),
                            ("longest-end", longest.id, true)] {
        try draw(AnyView(LicensesView(catalog: .success(catalog), selection: .constant(id))), name: name, dark: dark, end: end)
    }
    let missing = Result { try LicenseCatalog(resources: root, licenses: root.appendingPathComponent("missing-catalog")) }
    try draw(AnyView(LicensesView(catalog: missing, selection: .constant("NOTICE"))), name: "catalog-error", dark: dark)
    try draw(AnyView(HelpPopoverContent(lines: ["一つの区間に二人の発言が入ると、長く話した方の名前になります。Cohereは区間が長いため、録音後のモデルにはWhisperを勧めます。", "モデル: SpeakerKit（Argmax）、pyannote、WeSpeaker、VBx。CC BY 4.0 などのライセンスです。詳しくは NOTICE をご覧ください。"], action: .init(label: "NOTICE を開く", perform: {}))
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(KikimimiColor.paper)),
        name: "voices-help", dark: dark, size: NSSize(width: 360, height: 600))
}
print("PNGs: \(output.path)")
exit(failures == 0 ? 0 : 1)
