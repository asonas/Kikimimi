import SwiftUI

/// What a status says, by its symbol as well as its color: the shapes differ, so a reader who cannot tell the colors
/// apart still reads the state.
enum StatusTone {
    case ready, progress, idle, attention, failed, recording

    var symbol: String {
        switch self {
        case .ready: "circle.fill"
        case .progress: "circle.lefthalf.filled"
        case .idle: "circle"
        case .attention: "exclamationmark.triangle.fill"
        case .failed: "xmark.circle.fill"
        case .recording: "record.circle"
        }
    }

    var color: Color {
        switch self {
        case .ready: KikimimiColor.success
        case .progress: KikimimiColor.ink
        case .idle: KikimimiColor.secondary
        case .attention: KikimimiColor.warning
        case .failed, .recording: KikimimiColor.danger
        }
    }
}

/// A short word with a symbol in front of it. The word is the status; the symbol and its color only repeat it.
struct StatusIndicator: View {
    let text: String
    let tone: StatusTone
    /// What the status belongs to. VoiceOver reads it before the word, as the symbol and the layout say it for sighted users.
    var subject: String?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: tone.symbol).font(.system(size: 10)).frame(width: 14)
            Text(text).monospacedDigit().kikimimiText(.label)
        }
        .foregroundStyle(tone.color)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(subject.map { "\($0)、\(text)" } ?? text)
    }
}
