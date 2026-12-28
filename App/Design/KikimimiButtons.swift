import SwiftUI

struct KikimimiButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, danger, text, dangerText }
    let kind: Kind
    private let compact: Bool
    private let height: CGFloat?
    private let horizontalPadding: CGFloat?
    static let primary = Self(kind: .primary)
    static let secondary = Self(kind: .secondary)
    static let compactSecondary = Self(kind: .secondary, compact: true)
    static let danger = Self(kind: .danger)
    static let text = Self(kind: .text)
    static let headerText = Self(kind: .text, height: 28, horizontalPadding: 8)
    static let dangerText = Self(kind: .dangerText)

    private init(kind: Kind, compact: Bool = false, height: CGFloat? = nil, horizontalPadding: CGFloat? = nil) {
        self.kind = kind
        self.compact = compact
        self.height = height
        self.horizontalPadding = horizontalPadding
    }

    func makeBody(configuration: Configuration) -> some View {
        StyledButtonLabel(configuration: configuration, kind: kind, compact: compact, height: height, horizontalPadding: horizontalPadding)
    }

    private struct StyledButtonLabel: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        let compact: Bool
        let height: CGFloat?
        let horizontalPadding: CGFloat?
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
                .padding(.horizontal, horizontalPadding ?? (compact ? 12 : 16)).frame(minHeight: height ?? (compact ? 32 : 40))
                .background(fill, in: RoundedRectangle(cornerRadius: 8))
                .overlay { if kind == .secondary { RoundedRectangle(cornerRadius: 8).strokeBorder(KikimimiColor.control, lineWidth: 1) } }
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .opacity(!enabled ? 0.4 : (configuration.isPressed ? 0.75 : 1))
                .kikimimiFocusRing(focused)
        }
    }
}

private extension View {
    func kikimimiFocusRing(_ focused: Bool) -> some View {
        overlay {
            if focused {
                RoundedRectangle(cornerRadius: 10).stroke(KikimimiColor.ink, lineWidth: 2).padding(-2)
                RoundedRectangle(cornerRadius: 12).stroke(KikimimiColor.focus, lineWidth: 2).padding(-5)
            }
        }
        .focusEffectDisabled()
    }
}

/// One of a few ways to do the same thing. A fill marks the chosen option; a check adds a non-color cue when requested.
struct KikimimiSegmentedChoice<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var selection: Value
    /// What the choice is for. VoiceOver reads it as the group's name before the options, which keep their own.
    var label: String?
    /// For a choice that sits beside text in a card, where 40 pt would be taller than the line it belongs to.
    var compact = false

    var body: some View {
        if let label {
            choice.accessibilityElement(children: .contain).accessibilityLabel(label).help(label)
        } else {
            choice
        }
    }

    private var choice: some View {
        HStack(spacing: compact ? 2 : 4) {
            ForEach(options, id: \.0) { value, title in
                Button(title) { selection = value }
                    .buttonStyle(SegmentStyle(selected: selection == value, compact: compact))
                    .accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }
        .padding(compact ? 2 : 3)
        .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: compact ? 8 : 11))
        .overlay(RoundedRectangle(cornerRadius: compact ? 8 : 11).strokeBorder(KikimimiColor.line, lineWidth: 1))
        .fixedSize()
    }

    private struct SegmentStyle: ButtonStyle {
        let selected: Bool
        let compact: Bool
        func makeBody(configuration: Configuration) -> some View {
            Segment(configuration: configuration, selected: selected, compact: compact)
        }
    }

    private struct Segment: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        let compact: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.isFocused) private var focused
        @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
        @Environment(\.colorSchemeContrast) private var contrast
        var body: some View {
            let corner: CGFloat = compact ? 6 : 8
            HStack(spacing: compact ? 4 : 6) {
                if selected && (differentiateWithoutColor || contrast == .increased) {
                    Image(systemName: "checkmark").font(.system(size: compact ? 10 : 11, weight: .bold)).accessibilityHidden(true)
                }
                configuration.label
            }
            .font(KikimimiFont.label.font)
            .foregroundStyle(selected ? KikimimiColor.ink : KikimimiColor.secondary)
            .padding(.horizontal, compact ? 10 : 14).frame(minHeight: compact ? 26 : 40)
            .background(selected ? KikimimiColor.selected : .clear, in: RoundedRectangle(cornerRadius: corner))
            .contentShape(RoundedRectangle(cornerRadius: corner))
            .opacity(!enabled ? 0.4 : (configuration.isPressed ? 0.75 : 1))
            .kikimimiFocusRing(focused)
        }
    }
}

/// A tab over a document: the open one is underlined, so it is not mistaken for a primary button.
struct KikimimiTabStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { Tab(configuration: configuration, selected: selected) }

    private struct Tab: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        @Environment(\.isFocused) private var focused
        var body: some View {
            configuration.label.font(.system(size: 14, weight: selected ? .bold : .medium))
                .foregroundStyle(selected ? KikimimiColor.agendaTab : KikimimiColor.agendaSecondary)
                .padding(.horizontal, 6).frame(height: 33)
                .overlay(alignment: .bottom) { if selected { Rectangle().fill(KikimimiColor.recordingMark).frame(height: 2) } }
                .contentShape(Rectangle())
                .opacity(configuration.isPressed ? 0.75 : 1)
                .kikimimiFocusRing(focused)
        }
    }
}
