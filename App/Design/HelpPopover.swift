import SwiftUI

/// A "?" button that opens the mechanism behind a setting, so the row itself keeps only the sentence needed to decide.
/// Each line is its own short text.
struct HelpPopover: View {
    /// What VoiceOver reads for the button.
    let label: String
    let lines: [String]
    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: { Image(systemName: "questionmark.circle") }
            .buttonStyle(KikimimiButtonStyle.text)
            .accessibilityLabel(label)
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(lines, id: \.self) { Text($0).kikimimiText(.small) }
                }
                .padding(16).frame(width: 320, alignment: .leading)
                .foregroundStyle(KikimimiColor.ink)
            }
    }
}
