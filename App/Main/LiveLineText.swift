import SwiftUI
import RecorderCore

/// The text of one live line. A closed line can be edited while recording, from a button shown on hover or the context
/// menu, and lights up for a moment when it was transcribed again.
struct LiveLineText: View {
    let live: LiveTranscription
    let line: LiveLine
    /// Still being spoken: shown faint, and not editable.
    var speaking = false
    let reveal: StreamingReveal
    @State private var saving = false
    @State private var failure: String?
    @FocusState private var focused: Bool
    @FocusState private var buttonFocused: Bool
    @State private var hovered = false

    var body: some View {
        if live.editing?.line == line.id { editor } else { reading }
    }

    private func close() { if live.editing?.line == line.id { live.editing = nil } }

    private var draft: Binding<String> {
        Binding { live.editing?.text ?? "" } set: { text in
            if live.editing?.line == line.id { live.editing?.text = text }
        }
    }

    @ViewBuilder private var reading: some View {
        let _ = { if live.rewritten[line.id] != nil || line.edit != nil { reveal.whole.insert(line.id) } }()
        // One editor at a time, so that opening another does not drop a draft
        let editable = !speaking && live.canEdit && live.editing == nil
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                if line.text.isEmpty {
                    Text("この行は表示しないようにしています").foregroundStyle(KikimimiColor.secondary)
                } else {
                    StreamingText(id: line.id, text: line.text, reveal: reveal,
                                  color: speaking ? KikimimiColor.secondary : KikimimiColor.ink)
                }
                if line.edit != nil {
                    Text("手で直した文").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(RewriteFlash(at: live.rewritten[line.id]))
            if editable {
                // Hidden rather than removed, so that it stays reachable from the keyboard and VoiceOver
                Button("修正", action: open).buttonStyle(KikimimiButtonStyle.text).kikimimiText(.small)
                    .focused($buttonFocused)
                    .opacity(hovered || buttonFocused ? 1 : 0)
                    .accessibilityLabel("\(line.track == .me ? "自分" : "相手")の発言を修正")
            }
        }
        .onHover { hovered = $0 }
        .contextMenu { if editable { Button("修正", action: open) } }
    }

    private func open() { failure = nil; live.editing = LiveEditDraft(line: line); focused = true }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("空にして保存すると、この行を表示しません", text: draft, axis: .vertical)
                .kikimimiField().focused($focused).disabled(saving)
                .onSubmit(commit)
                .onExitCommand(perform: close)
                .accessibilityLabel("\(line.track == .me ? "自分" : "相手")の発言の文字起こし")
            HStack(spacing: 12) {
                Button("保存", action: commit).buttonStyle(KikimimiButtonStyle.primary)
                Button("キャンセル", action: close).buttonStyle(KikimimiButtonStyle.secondary)
            }
            .disabled(saving)
            if let failure {
                Text(failure).kikimimiText(.small).foregroundStyle(KikimimiColor.danger)
            }
        }
    }

    private func commit() {
        guard !saving, let open = live.editing, open.line == line.id else { return }
        guard open.text != open.original else { close(); return }
        saving = true; failure = nil
        let text = open.text
        Task {
            do {
                try await live.edit(line.id, text: text)
                close()
            } catch LiveEditError.notEditable {
                failure = "録音が終わったので、ここでは直せません。録音後の文字起こしで直してください"
            } catch {
                failure = "保存できませんでした（\(error.localizedDescription)）"
            }
            saving = false
        }
    }
}

/// A background that lights up when `at` is new and fades within about 1.5 s.
private struct RewriteFlash: ViewModifier {
    let at: Date?
    @State private var lit = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .background(KikimimiColor.selected.opacity(lit ? 1 : 0), in: RoundedRectangle(cornerRadius: 4))
            .task(id: at) {
                // A row rebuilt by a lazy stack lights up only for what is left of the 1.5 s
                guard let at else { return }
                let left = 1.5 - Date().timeIntervalSince(at)
                guard left > 0.2 else { lit = false; return }
                lit = true
                do {
                    if reduceMotion {
                        try await Task.sleep(for: .seconds(left))
                        lit = false
                    } else {
                        try await Task.sleep(for: .milliseconds(100))
                        withAnimation(.easeOut(duration: left - 0.1)) { lit = false }
                    }
                } catch {
                    // Replaced by a newer flash, which owns `lit` now
                }
            }
    }
}
