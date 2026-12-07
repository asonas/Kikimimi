import AppKit
import SwiftUI

/// Copies a file path to the clipboard and says so on the button for a moment.
struct CopyPathButton: View {
    let path: String
    @State private var copied = false
    @State private var failed = false

    var body: some View {
        Button(label, action: copy)
            .buttonStyle(KikimimiButtonStyle.text)
            .help(path)
            .task(id: copied || failed) {
                guard copied || failed else { return }
                try? await Task.sleep(for: .seconds(2))
                copied = false; failed = false
            }
    }
    private var label: String {
        if failed { return "コピーできませんでした" }
        return copied ? "パスをコピーしました" : "パスをコピー"
    }
    private func copy() {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(path, forType: .string) { copied = true; failed = false } else { failed = true; copied = false }
    }
}
