import SwiftUI
import RecorderSummary

/// Markdown as the summary and the chat answers show it: headings, bullets and inline styles, one line at a time.
struct MarkdownLinesView: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(markdown.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                switch SummaryLine.classify(String(line)) {
                case .heading(let text):
                    Text(inline(text)).kikimimiText(.heading).padding(.top, 12)
                        .accessibilityAddTraits(.isHeader)
                case .bullet(let text, let depth):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("・")
                        Text(inline(text)).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .kikimimiText(.body).padding(.leading, CGFloat(depth) * 16)
                case .paragraph(let text):
                    Text(inline(text)).kikimimiText(.body).frame(maxWidth: .infinity, alignment: .leading)
                case .blank:
                    Color.clear.frame(height: 8).accessibilityHidden(true)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}
