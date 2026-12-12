import SwiftUI

/// Remembers, per line id, how far its text has been revealed, so a row rebuilt by a lazy stack or a line replacing
/// its text in progress does not fade in again from the start. Not observable: `StreamingText` reads and updates it
/// while drawing.
final class StreamingReveal {
    static let interval = 1.0 / 40
    static let fade = 0.25
    private struct Entry { var text: [Character]; var stable: Int; var start: TimeInterval }
    private var entries: [UUID: Entry] = [:]
    /// Lines whose later changes appear at once: a line transcribed again or edited by hand is read as a whole.
    var whole: Set<UUID> = []
    /// Lines already there when the view appears are shown whole.
    private let quietUntil = ProcessInfo.processInfo.systemUptime + 0.3

    /// Characters before `stable` are shown; the rest fade in one after another from `start`. A changed text keeps the
    /// revealed part it shares with the previous text.
    func reveal(_ id: UUID, _ text: String, now: TimeInterval) -> (stable: Int, start: TimeInterval) {
        let chars = Array(text)
        guard let entry = entries[id] else {
            let entry = Entry(text: chars, stable: now < quietUntil || whole.contains(id) ? chars.count : 0, start: now)
            entries[id] = entry
            return (entry.stable, entry.start)
        }
        guard entry.text != chars else { return (entry.stable, entry.start) }
        if whole.contains(id) {
            entries[id] = Entry(text: chars, stable: chars.count, start: now)
            return (chars.count, now)
        }
        let revealed = min(entry.text.count, entry.stable + Int(max(0, now - entry.start) / Self.interval))
        let shared = zip(entry.text, chars).prefix { $0 == $1 }.count
        let next = Entry(text: chars, stable: min(shared, revealed), start: now)
        entries[id] = next
        return (next.stable, next.start)
    }
}

/// Text that appears a character at a time, each fading in, like a streamed answer.
struct StreamingText: View {
    let id: UUID
    let text: String
    let reveal: StreamingReveal
    var color: Color = KikimimiColor.ink
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The text whose reveal is over. Read by `body`, so setting it drops the timeline.
    @State private var revealed: String?

    var body: some View {
        let now = ProcessInfo.processInfo.systemUptime
        let (stable, start) = reveal.reveal(id, text, now: now)
        let end = start + Double(max(0, text.count - stable)) * StreamingReveal.interval + StreamingReveal.fade
        if reduceMotion || revealed == text || now >= end {
            Text(text).foregroundStyle(color)
        } else {
            TimelineView(.animation) { context in
                let _ = context.date
                Text(Self.attributed(text, stable: stable, start: start, now: ProcessInfo.processInfo.systemUptime, color: color))
            }
            .accessibilityLabel(text)
            .task(id: text) {
                do { try await Task.sleep(for: .seconds(max(0, end - now))) } catch { return }
                revealed = text
            }
        }
    }

    // Characters not yet revealed are drawn transparent, so the line breaks do not move while the text appears
    private static func attributed(_ text: String, stable: Int, start: TimeInterval, now: TimeInterval,
                                   color: Color) -> AttributedString {
        var out = AttributedString()
        for (index, character) in text.enumerated() {
            var piece = AttributedString(String(character))
            let alpha = index < stable ? 1 : min(1, max(0, (now - start - Double(index - stable) * StreamingReveal.interval) / StreamingReveal.fade))
            piece.foregroundColor = color.opacity(alpha)
            out += piece
        }
        return out
    }
}
