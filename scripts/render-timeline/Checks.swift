import AppKit
import SwiftUI
import RecorderCore

@MainActor func checkButton(_ bitmap: NSBitmapImageRep, hosting: NSView, window: NSWindow, env: AppEnvironment, name: String, dark: Bool) async {
    let state = fixtureState
    let required = ["event-prepare", "manual-prepare", "event-live", "manual-live", "other-while-live", "long-title", "long-title-live", "track-failed", "live-off"].contains(state)
    guard required else { return }
    let stop = env.activeRef != nil
    var target = NSColor(stop ? KikimimiColor.stopFill : KikimimiColor.recordFill)
    NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { target = target.usingColorSpace(.deviceRGB) ?? target }
    let wanted = [target.redComponent, target.greenComponent, target.blueComponent]
    guard let bytes = bitmap.bitmapData else { return }
    let red = Int((wanted[0] * 255).rounded()), green = Int((wanted[1] * 255).rounded()), blue = Int((wanted[2] * 255).rounded())
    let width = bitmap.pixelsWide, height = bitmap.pixelsHigh, stride = bitmap.bytesPerRow, channels = bitmap.samplesPerPixel
    var box: CGRect?
    for y in 0..<height {
        var runStart: Int?
        for x in 0...width {
            let match: Bool
            if x < width {
                let offset = y * stride + x * channels
                match = abs(Int(bytes[offset]) - red) <= 3 && abs(Int(bytes[offset + 1]) - green) <= 3 && abs(Int(bytes[offset + 2]) - blue) <= 3
            } else { match = false }
            if match { if runStart == nil { runStart = x } }
            else if let start = runStart {
                if x - start >= 120 {
                    let row = CGRect(x: start, y: y, width: x - start, height: 1)
                    box = box.map { $0.union(row) } ?? row
                }
                runStart = nil
            }
        }
    }
    func result(_ ok: Bool, _ text: String) {
        print("\(ok ? "ok   " : "FAIL ")\(name): \(text)")
        if !ok { renderFailures += 1 }
    }
    guard let box else { result(false, "button fill missing"); return }
    let rect = CGRect(x: box.minX / 2, y: box.minY / 2, width: box.width / 2, height: box.height / 2)
    let valid = rect.minX >= 0 && rect.minY >= 0 && rect.maxX <= bitmap.size.width && rect.maxY <= bitmap.size.height && rect.width >= 90 && rect.height >= 24
    result(valid, "button bounds \(rect)")
    guard !dark, name.hasPrefix("menu-") || name.contains("-640-") || name.contains("-920-") else { return }
    let point = CGPoint(x: rect.midX, y: bitmap.size.height - rect.midY)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.postEvent(event, atStart: false) }
    }
    try? await Task.sleep(for: .milliseconds(300))
    if stop { result(!env.recorder.phase.isCapturing || { if case .stopping = env.recorder.phase { true } else { false } }(), "stop click changed phase") }
    else { if case .recording = env.recorder.phase { result(true, "start click changed phase") } else { result(false, "start click changed phase") } }
}
