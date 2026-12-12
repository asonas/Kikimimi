import RecorderCore
import SwiftUI

extension EarlierMeeting {
    /// "前回（12月3日 週次定例）の要約を参考にしました"
    var note: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.dateFormat = "M月d日"
        let label = [formatter.string(from: startedAt), title].compactMap { $0 }.joined(separator: " ")
        return "前回（\(label)）の要約を参考にしました"
    }
}

/// Says which earlier recording's summary was sent. With `env`, a click opens that recording while it is still there.
struct EarlierMeetingNote: View {
    let meeting: EarlierMeeting
    var env: AppEnvironment?
    @State private var target: SessionRef?

    var body: some View {
        Group {
            if let env, let target {
                Button { env.navigation.showSession(target) } label: {
                    Text(meeting.note).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).underline()
                }
                .buttonStyle(.plain)
            } else {
                Text(meeting.note).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
        }
        .task(id: meeting.id) {
            guard let env else { return }
            target = try? await env.store.list().first { $0.id == meeting.id }?.ref
        }
    }
}
