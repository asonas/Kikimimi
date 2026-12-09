import SwiftUI

struct KikimimiButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, danger, text, dangerText }
    let kind: Kind
    private let compact: Bool
    static let primary = Self(kind: .primary)
    static let secondary = Self(kind: .secondary)
    static let compactSecondary = Self(kind: .secondary, compact: true)
    static let danger = Self(kind: .danger)
    static let text = Self(kind: .text)
    static let dangerText = Self(kind: .dangerText)

    private init(kind: Kind, compact: Bool = false) {
        self.kind = kind
        self.compact = compact
    }

    func makeBody(configuration: Configuration) -> some View {
        StyledButtonLabel(configuration: configuration, kind: kind, compact: compact)
    }

    private struct StyledButtonLabel: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        let compact: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.isFocused) private var focused
        private var fill: Color {
            switch kind {
            case .primary: KikimimiColor.ink
            case .secondary: KikimimiColor.surface
            case .danger: KikimimiColor.dangerFill
            case .text, .dangerText: .clear
            }
        }
        private var foreground: Color {
            switch kind {
            case .primary: KikimimiColor.surface
            case .danger: .white
            // Disabled, a faded red still reads as a warning.
            case .dangerText: enabled ? KikimimiColor.danger : KikimimiColor.ink
            case .secondary, .text: KikimimiColor.ink
            }
        }
        var body: some View {
            configuration.label.font(KikimimiFont.label.font)
                .foregroundStyle(foreground)
                .padding(.horizontal, compact ? 12 : 16).frame(minHeight: compact ? 32 : 40)
                .background(fill, in: RoundedRectangle(cornerRadius: 8))
                .overlay { if kind == .secondary { RoundedRectangle(cornerRadius: 8).strokeBorder(KikimimiColor.control, lineWidth: 1) } }
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .opacity(!enabled ? 0.4 : (configuration.isPressed ? 0.75 : 1))
                .overlay {
                    if focused {
                        RoundedRectangle(cornerRadius: 10).stroke(KikimimiColor.ink, lineWidth: 2).padding(-2)
                        RoundedRectangle(cornerRadius: 12).stroke(KikimimiColor.focus, lineWidth: 2).padding(-5)
                    }
                }
                .focusEffectDisabled()
        }
    }
}

struct KikimimiSegmentedChoice<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var selection: Value
    var body: some View {
        HStack(spacing: 12) {
            ForEach(options, id: \.0) { value, label in
                Button(label) { selection = value }
                    .buttonStyle(selection == value ? KikimimiButtonStyle.primary : .secondary)
                    .accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }
    }
}
