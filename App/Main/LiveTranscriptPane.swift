import SwiftUI
import RecorderCore

/// What was said during the recording, the other side and you side by side. Display only: the transcript of record is
/// made after the recording stops.
struct LiveTranscriptPane: View {
    let live: LiveTranscription
    let meta: SessionMeta?
    var height: CGFloat = 260

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("その場の文字起こし").kikimimiText(.label)
                status
                Spacer(minLength: 0)
            }
            if case .failed(let reason) = live.state {
                Notice(tone: .warning, title: "その場の文字起こしを止めました",
                       message: "録音は続いています。録音を止めた後の文字起こしは、いつも通り行います。（\(reason)）")
            }
            HStack(alignment: .top, spacing: 16) {
                lane(.remote, title: "相手")
                lane(.me, title: "自分")
            }
            .frame(height: height)
        }
    }

    @ViewBuilder private var status: some View {
        switch live.state {
        case .loading:
            Text("モデルを読み込んでいます").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        case .running where live.dropped > 0:
            Text("追いつかないため、一部の発言を表示できませんでした")
                .kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
        case .running, .off, .failed:
            EmptyView()
        }
    }

    private func lane(_ track: Track, title: String) -> some View {
        let lines = live.lines.filter { $0.track == track }
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(lines) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(TranscriptTimestamp.format(meta.map { line.timelineSeconds(in: $0) } ?? line.start))
                                    .monospacedDigit().foregroundStyle(KikimimiColor.secondary)
                                Text(line.text).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .kikimimiText(.small)
                            .id(line.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .onChange(of: lines.last?.id, initial: true) { _, id in
                    if let id { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .bottom) } }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title)の発言")
    }
}
