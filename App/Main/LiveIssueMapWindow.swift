import SwiftUI
import RecorderCore

/// The 論点マップ of the recording, in a window of its own: the recording window's card shows it small, and the main
/// window is out of the way while recording, so it has no recording screen to show it on.
struct LiveIssueMapWindow: View {
    let env: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if case .recording = env.recorder.phase {
                LiveIssueMapPanel(graph: env.liveSummary.graph, state: env.liveSummary.state, updatedAt: env.liveSummary.updatedAt)
            } else {
                Text("録音を保存しています").kikimimiText(.label)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 480, idealWidth: 968, maxWidth: .infinity, minHeight: 360, idealHeight: 700, maxHeight: .infinity)
        .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
        .task(id: isIdle) {
            // Ending the recording clears the map, and a window restored at launch has none to show.
            if isIdle { dismiss() }
        }
    }

    private var isIdle: Bool { if case .idle = env.recorder.phase { true } else { false } }
}
