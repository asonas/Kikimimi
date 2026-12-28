import SwiftUI

enum NoticeTone {
    case success, warning, danger
    var foreground: Color {
        switch self {
        case .success: KikimimiColor.success
        case .warning: KikimimiColor.warning
        case .danger: KikimimiColor.danger
        }
    }
    var background: Color {
        switch self {
        case .success: KikimimiColor.successBg
        case .warning: KikimimiColor.warningBg
        case .danger: KikimimiColor.dangerBg
        }
    }
    var symbol: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .danger: "exclamationmark.circle.fill"
        }
    }
}

struct Notice: View {
    struct Action {
        let label: String
        var isEnabled = true
        let perform: () -> Void
    }
    let tone: NoticeTone
    let title: String
    var message: String? = nil
    var action: Action? = nil

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                symbol
                words.frame(minWidth: 200, idealWidth: 200, maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 12)
                actionButton
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    symbol
                    words
                }
                actionButton
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(tone.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private var symbol: some View {
        Image(systemName: tone.symbol).font(KikimimiFont.label.font).foregroundStyle(tone.foreground)
            .accessibilityHidden(true)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).kikimimiText(.label).foregroundStyle(tone.foreground)
            if let message { Text(message).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary) }
        }
    }

    @ViewBuilder private var actionButton: some View {
        if let action {
            Button(action.label, action: action.perform).buttonStyle(KikimimiButtonStyle.secondary)
                .disabled(!action.isEnabled)
        }
    }
}

struct PermissionRelaunchNotice: View {
    let env: AppEnvironment
    var body: some View {
        Notice(tone: .warning, title: "許可を反映するため再起動が必要です",
               message: "Kikimimiを再起動すると、相手のアプリの音声を録音できるようになります。",
               action: .init(label: "再起動") { env.readiness.relaunchApp() })
    }
}
