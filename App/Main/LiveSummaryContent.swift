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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            KikimimiSegmentedChoice(options: LiveSummaryDisplay.allCases.map { ($0, $0.label) }, selection: $display,
                                    label: "要点の表示", compact: true)
            switch display {
            case .outline:
                IssueOutlineList(outline: IssueOutline(graph))
            case .map:
                IssueMapView(graph: graph, initialZoom: .scale(0.8)).framed()
            }
        }
    }
}

/// The outline's sections as they are: the model's words are not Markdown, so `Text` takes them verbatim.
private struct IssueOutlineList: View {
    let outline: IssueOutline

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(outline.sections, id: \.title) { section in
                    Text(section.title)
                        .kikimimiText(.label).fontWeight(.semibold).foregroundStyle(KikimimiColor.secondary).padding(.top, 6)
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
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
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

struct LiveSummaryFailure: View {
    let reason: String

    var body: some View {
        Text("その場の要約を止めました。録音と文字起こしは続いています。（\(reason)）")
            .kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
    }
}

private extension View {
    /// The map scrolls inside its own edge, so it reads as a window onto a larger drawing.
    func framed() -> some View {
        clipShape(RoundedRectangle(cornerRadius: 6)).overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(KikimimiColor.line) }
    }
}
