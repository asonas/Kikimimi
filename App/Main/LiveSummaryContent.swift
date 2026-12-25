import RecorderCore
import SwiftUI

/// The live summary's two forms. Persisted by the card under `liveSummary.view`, so the choice outlasts a recording.
enum LiveSummaryDisplay: String, CaseIterable {
    case outline, map

    var label: String { self == .outline ? "箇条書き" : "論点マップ" }
}

/// What the recording window's 「ここまでの要点」 card holds once the summary has a map: the switch, and the outline or the
/// map under it. Takes plain values, not `LiveSummary`, so the render harness can draw it from a fixture.
struct LiveSummaryContent: View {
    let graph: IssueGraph
    @Binding var display: LiveSummaryDisplay
    let openLarge: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                KikimimiSegmentedChoice(options: LiveSummaryDisplay.allCases.map { ($0, $0.label) }, selection: $display,
                                        label: "要点の表示", compact: true)
                Spacer(minLength: 0)
                Button(action: openLarge) {
                    Image(systemName: "arrow.up.forward.square").frame(width: 26, height: 26).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("論点マップを大きく開く").accessibilityLabel("論点マップを大きく開く")
            }
            switch display {
            case .outline:
                IssueOutlineList(outline: IssueOutline(graph))
            case .map:
                // Too small for every topic: the current one, and what is still open in the others
                IssueBoardNow(graph: graph)
            }
        }
    }
}

/// The outline's sections as they are: the model's words are not Markdown, so `Text` takes them verbatim.
private struct IssueOutlineList: View {
    let outline: IssueOutline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var following = true
    private let end = "outline-end"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if outline.sections.isEmpty {
                        Text("まだありません").kikimimiText(.body).foregroundStyle(KikimimiColor.secondary)
                    }
                    // Titles can repeat; offsets distinguish sections even when their time and topic match.
                    ForEach(Array(outline.sections.enumerated()), id: \.offset) { _, section in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(TranscriptTimestamp.format(Double(section.seconds)))
                                .monospacedDigit().foregroundStyle(KikimimiColor.secondary)
                            Text(section.topic)
                        }
                        .kikimimiText(.label).fontWeight(.semibold).padding(.top, 6)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(TranscriptTimestamp.format(Double(section.seconds)))、\(section.topic)")
                        .accessibilityAddTraits(.isHeader)
                        if section.items.isEmpty {
                            Text("まだありません").kikimimiText(.body).foregroundStyle(KikimimiColor.secondary)
                        }
                        ForEach(Array(section.items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("・")
                                Text(item)
                            }
                            .kikimimiText(.body)
                        }
                    }
                    Color.clear.frame(height: 1).id(end)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .onScrollPhaseChange { old, phase, context in
                guard phase == .idle, old == .interacting || old == .decelerating else { return }
                following = context.geometry.visibleRect.maxY >= context.geometry.contentSize.height - 48
            }
            .onScrollGeometryChange(for: [CGFloat].self) {
                [$0.contentSize.height, $0.containerSize.height]
            } action: { _, _ in
                guard following else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                    proxy.scrollTo(end, anchor: .bottom)
                }
            }
        }
    }
}

/// Where the card and the larger window say whether the summary is being made or when it last was.
struct LiveSummaryStatus: View {
    let state: LiveSummaryState
    let updatedAt: Date?

    var body: some View {
        if state == .updating {
            Text("更新しています").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        } else if let updatedAt {
            Text(updatedAt, format: .dateTime.hour().minute()).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        }
    }
}

/// Why the live summary is not updating, under the card and the map window. Nothing while it runs.
struct LiveSummaryNotice: View {
    let state: LiveSummaryState

    static func text(_ state: LiveSummaryState) -> String? {
        switch state {
        case .interrupted(let reason): "その場の要約を一時停止しています。つながると自動で再開します。録音と文字起こしは続いています。（\(reason)）"
        case .failed(let reason): "その場の要約を止めました。録音と文字起こしは続いています。（\(reason)）"
        case .off, .waiting, .updating: nil
        }
    }

    var body: some View {
        if let text = Self.text(state) {
            Text(text).kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
        }
    }
}

/// The content of the window 「大きく開く」 opens: the map alone, with the card's status and failure line. Takes plain
/// values for the same reason `LiveSummaryContent` does.
struct LiveIssueMapPanel: View {
    let graph: IssueGraph?
    let state: LiveSummaryState
    let updatedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("論点マップ").kikimimiText(.heading).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                LiveSummaryStatus(state: state, updatedAt: updatedAt)
            }
            LiveSummaryNotice(state: state)
            if let graph {
                IssueBoardView(graph: graph)
            } else if case .failed = state {
                Spacer(minLength: 0)
            } else {
                Text("発言がたまると、ここに論点マップを作ります").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(16)
    }
}
