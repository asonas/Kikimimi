import SwiftUI
import RecorderCore

/// The 論点マップ of the recording, in a window of its own: the recording window's card shows it small, and the main
/// window is out of the way while recording, so it has no recording screen to show it on.
struct LiveIssueMapWindow: View {
    let env: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        LiveIssueMapPanel(graph: env.liveSummary.graph, state: env.liveSummary.state, updatedAt: env.liveSummary.updatedAt)
            .frame(minWidth: 480, idealWidth: 968, maxWidth: .infinity, minHeight: 360, idealHeight: 700, maxHeight: .infinity)
            .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
            .task(id: hasNothingToShow) {
                // The summary ends, and its map goes, when the recording stops or the summary is turned off or loses
                // what it sends with; the recording window's card then says why.
                if hasNothingToShow { dismiss() }
            }
    }

    private var hasNothingToShow: Bool {
        if case .recording = env.recorder.phase { env.liveSummary.state == .off } else { true }
    }
}
