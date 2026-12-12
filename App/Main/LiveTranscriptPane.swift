import SwiftUI
import RecorderCore

/// What was said during the recording, the other side and you side by side. Display only: the transcript of record is
/// made after the recording stops.
struct LiveTranscriptPane: View {
    let live: LiveTranscription
    let meta: SessionMeta?
    /// Why there is no live transcript in this recording, shown in place of the lanes.
    let offReason: String
    var height: CGFloat = 260
    @State private var reveal = StreamingReveal()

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
            if live.state == .off {
                Text(offReason).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            } else {
                HStack(alignment: .top, spacing: 16) {
                    lane(.remote, title: "相手")
                    lane(.me, title: "自分")
                }
                .frame(height: height)
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch live.state {
        case .off: StatusIndicator(text: "使っていません", tone: .idle, subject: "その場の文字起こし")
        case .loading: StatusIndicator(text: "モデルを読み込み中", tone: .progress, subject: "その場の文字起こし")
        case .running where live.dropped > 0:
            StatusIndicator(text: "追いつかず一部を省略", tone: .attention, subject: "その場の文字起こし")
        case .running: StatusIndicator(text: "動作中", tone: .ready, subject: "その場の文字起こし")
        case .failed: StatusIndicator(text: "停止", tone: .attention, subject: "その場の文字起こし")
        }
    }

    private func lane(_ track: Track, title: String) -> some View {
        let lines = live.lines.filter { $0.track == track }
        let speaking = live.provisional[track]
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if lines.isEmpty, speaking == nil {
                            Text("まだ発言はありません").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                        }
                        ForEach(lines) { line in row(line, speaking: false) }
                        if let speaking { row(speaking, speaking: true) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .onChange(of: (speaking ?? lines.last).map { "\($0.id)\($0.text.count)" }, initial: true) { _, _ in
                    // An open editor stays where it is
                    guard live.editing == nil else { return }
                    if let id = (speaking ?? lines.last)?.id {
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title)の発言")
    }

    private func row(_ line: LiveLine, speaking: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(TranscriptTimestamp.format(meta.map { line.timelineSeconds(in: $0) } ?? line.start))
                .monospacedDigit().foregroundStyle(KikimimiColor.secondary)
            LiveLineText(live: live, line: line, speaking: speaking, reveal: reveal)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .kikimimiText(.small)
        .id(line.id)
    }
}
