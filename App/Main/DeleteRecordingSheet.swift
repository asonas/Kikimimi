import SwiftUI
import RecorderCore

struct DeleteRecordingSheet: View {
    let env: AppEnvironment
    let session: SessionListing
    let close: () -> Void
    let deleted: () -> Void
    /// The note the sheet tells the user about; `trash` moves no other. Unknown until looked up, so the sheet never
    /// confirms without saying whether a note goes too.
    @State private var note: NoteLookup = .unknown
    @State private var deleting = false
    @State private var error: String?

    enum NoteLookup: Equatable { case unknown, none, found(URL) }

    var body: some View {
        MainSheet {
            Text("\(target)を削除しますか").kikimimiText(.heading)
            Text("音声、文字起こし、要約、メモ、URL、チャットをゴミ箱に移します。")
                .kikimimiText(.body).fixedSize(horizontal: false, vertical: true)
            if let confirmedNote {
                Text("次のノートも、書き出し後の追記を含めてゴミ箱に移します。").kikimimiText(.body)
                Text(confirmedNote.path).kikimimiText(.small).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("ゴミ箱から元に戻せます。").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            if let error { Text(error).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
            HStack {
                Button("キャンセル", action: close).buttonStyle(KikimimiButtonStyle.secondary).disabled(deleting)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("ゴミ箱に移す", action: delete).buttonStyle(KikimimiButtonStyle.danger)
                    .disabled(deleting || note == .unknown || !env.canTrash(session))
            }
        }
        .interactiveDismissDisabled(deleting)
        .task { await lookUpNote() }
    }

    private var target: String { session.displayName }
    private var confirmedNote: URL? { if case .found(let url) = note { url } else { nil } }

    private func lookUpNote() async {
        note = ((try? await env.store.exportedNote(of: session.ref)) ?? nil).map(NoteLookup.found) ?? NoteLookup.none
    }

    private func delete() {
        deleting = true; error = nil
        Task {
            do {
                try await env.trash(session.ref, confirmedNote: confirmedNote)
                deleted()
            } catch {
                self.error = (error as? SessionTrashError)?.errorDescription ?? "ゴミ箱に移せませんでした: \(error.localizedDescription)"
                // The note may have gone to the Trash before the folder failed
                note = .unknown
                await lookUpNote()
                deleting = false
            }
        }
    }
}
