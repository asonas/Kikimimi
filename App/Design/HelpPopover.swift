import SwiftUI

/// A "?" button that opens the mechanism behind a setting, so the row itself keeps only the sentence needed to decide.
/// Each line is its own short text.
struct HelpPopover: View {
    /// What VoiceOver reads for the button.
    let label: String
    let lines: [String]
    var action: HelpPopoverContent.Action? = nil
    @State private var shown = false

    var body: some View {
        Button { shown.toggle() } label: { Image(systemName: "questionmark.circle") }
            .buttonStyle(KikimimiButtonStyle.text)
            .accessibilityLabel(label)
            .popover(isPresented: $shown, arrowEdge: .bottom) {
                HelpPopoverContent(lines: lines, action: action.map { action in
                    .init(label: action.label) { shown = false; action.perform() }
                })
            }
    }
}

struct HelpPopoverContent: View {
    struct Action {
        let label: String
        let perform: () -> Void
    }
    let lines: [String]
    var action: Action? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(lines, id: \.self) { Text($0).kikimimiText(.small).fixedSize(horizontal: false, vertical: true) }
            if let action { Button(action.label, action: action.perform).buttonStyle(KikimimiButtonStyle.compactSecondary) }
        }
        .padding(16).frame(width: 320, alignment: .leading)
        .foregroundStyle(KikimimiColor.ink)
    }
}
