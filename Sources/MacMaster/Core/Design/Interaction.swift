import SwiftUI

// MARK: - Button styles

/// Sizes follow `.controlSize`. `.regular` is the default look.
private struct ButtonMetrics {
    let font: Font
    let h: CGFloat
    let v: CGFloat
    let radius: CGFloat

    enum Kind { case primary, secondary, ghost }

    init(_ size: ControlSize, _ kind: Kind) {
        switch size {
        case .mini, .small:
            font = .subheadline
            h = kind == .primary ? 10 : kind == .secondary ? 9 : 6
            v = kind == .ghost ? 2 : 3
            radius = 6
        case .regular:
            font = .callout
            h = kind == .primary ? 14 : kind == .secondary ? 12 : 8
            v = kind == .ghost ? 4 : 5
            radius = kind == .ghost ? 6 : Theme.Radius.control
        default:
            font = .body
            h = kind == .primary ? 18 : kind == .secondary ? 16 : 10
            v = kind == .ghost ? 6 : 8
            radius = Theme.Radius.small
        }
    }
}

private struct FilledButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let fill: Color
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let m = ButtonMetrics(controlSize, .primary)
        let shape = RoundedRectangle(cornerRadius: m.radius, style: .continuous)
        configuration.label
            .font(m.font.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, m.h).padding(.vertical, m.v)
            .background(shape.fill(fill))
            .contentShape(shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(reduceMotion ? nil : .smooth(duration: 0.15), value: configuration.isPressed)
    }
}

private struct BorderedButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let text: Color
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    var body: some View {
        let m = ButtonMetrics(controlSize, .secondary)
        let shape = RoundedRectangle(cornerRadius: m.radius, style: .continuous)
        configuration.label
            .font(m.font)
            .foregroundStyle(text)
            .padding(.horizontal, m.h).padding(.vertical, m.v)
            .background(shape.fill(Color.primary.opacity(configuration.isPressed ? 0.12 : 0.06)))
            .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.5))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .animation(.smooth(duration: 0.15), value: configuration.isPressed)
    }
}

private struct GhostButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let text: Color
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize
    @State private var hover = false

    var body: some View {
        let m = ButtonMetrics(controlSize, .ghost)
        let shape = RoundedRectangle(cornerRadius: m.radius, style: .continuous)
        configuration.label
            .font(m.font)
            .foregroundStyle(text)
            .padding(.horizontal, m.h).padding(.vertical, m.v)
            .background(shape.fill(Color.primary.opacity(!isEnabled ? 0 : configuration.isPressed ? 0.12 : (hover ? 0.06 : 0))))
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hover = $0 }
            .animation(.smooth(duration: 0.15), value: hover)
    }
}

/// Prominent capsule button (filled with the tint). `role: .destructive` turns it red.
struct MMPrimaryButtonStyle: ButtonStyle {
    var tint: Color = .accentColor

    func makeBody(configuration: Configuration) -> some View {
        FilledButtonBody(configuration: configuration,
                         fill: configuration.role == .destructive ? Theme.bad : Theme.controlTint(tint))
    }
}

/// Secondary bordered capsule button. `role: .destructive` gives red text.
struct MMSecondaryButtonStyle: ButtonStyle {
    var tint: Color = .primary

    func makeBody(configuration: Configuration) -> some View {
        BorderedButtonBody(configuration: configuration,
                           text: configuration.role == .destructive ? Theme.bad
                               : Theme.statusColor(tint) ?? (tint == .accentColor ? Theme.accent : Color.primary))
    }
}

/// Borderless low-emphasis button with a hover wash. `role: .destructive` gives red text.
struct MMGhostButtonStyle: ButtonStyle {
    var tint: Color = .accentColor

    func makeBody(configuration: Configuration) -> some View {
        GhostButtonBody(configuration: configuration,
                        text: configuration.role == .destructive ? Theme.bad : Theme.controlTint(tint))
    }
}

/// Filled red button for the confirming step of something destructive.
struct MMDestructiveButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        FilledButtonBody(configuration: configuration, fill: Theme.bad)
    }
}

/// Bordered button with red text for destructive actions that are not the main action.
struct MMDestructiveSecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BorderedButtonBody(configuration: configuration, text: Theme.bad)
    }
}

extension ButtonStyle where Self == MMPrimaryButtonStyle {
    static var mmPrimary: MMPrimaryButtonStyle { MMPrimaryButtonStyle() }
    static func mmPrimary(tint: Color) -> MMPrimaryButtonStyle { MMPrimaryButtonStyle(tint: tint) }
}

extension ButtonStyle where Self == MMSecondaryButtonStyle {
    static var mmSecondary: MMSecondaryButtonStyle { MMSecondaryButtonStyle() }
    static func mmSecondary(tint: Color) -> MMSecondaryButtonStyle { MMSecondaryButtonStyle(tint: tint) }
}

extension ButtonStyle where Self == MMGhostButtonStyle {
    static var mmGhost: MMGhostButtonStyle { MMGhostButtonStyle() }
    static func mmGhost(tint: Color) -> MMGhostButtonStyle { MMGhostButtonStyle(tint: tint) }
}

extension ButtonStyle where Self == MMDestructiveButtonStyle {
    static var mmDestructive: MMDestructiveButtonStyle { MMDestructiveButtonStyle() }
}

extension ButtonStyle where Self == MMDestructiveSecondaryButtonStyle {
    static var mmDestructiveSecondary: MMDestructiveSecondaryButtonStyle { MMDestructiveSecondaryButtonStyle() }
}

/// Plain button that gives its (card) label a hover lift + press feedback.
struct MMCardButtonStyle: ButtonStyle {
    var scale: CGFloat = 1.0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(HoverLift(scale: scale, pressed: configuration.isPressed))
    }
}

extension ButtonStyle where Self == MMCardButtonStyle {
    static var mmCard: MMCardButtonStyle { MMCardButtonStyle() }
}

// MARK: - Hover

/// Subtle scale + brightness on hover. Cheap: no shadows, no blur.
struct HoverLift: ViewModifier {
    var scale: CGFloat = 1.015
    var pressed: Bool = false
    @State private var hover = false

    func body(content: Content) -> some View {
        content
            .opacity(pressed ? 0.8 : 1)
            .brightness(hover ? 0.02 : 0)
            .onHover { hover = $0 }
            .animation(.smooth(duration: 0.18), value: hover)
            .animation(.smooth(duration: 0.12), value: pressed)
    }
}

extension View {
    /// Subtle hover lift for interactive cards.
    func hoverLift(scale: CGFloat = 1.015) -> some View { modifier(HoverLift(scale: scale)) }
}

// MARK: - Availability-guarded effects

extension View {
    /// Bounce a symbol when `value` changes (macOS 14+, guarded for older SDK behavior).
    @ViewBuilder
    func mmSymbolBounce<V: Equatable>(value: V) -> some View {
        modifier(SymbolBounce(value: value))
    }

    /// Numeric roll for changing numbers.
    func mmNumeric() -> some View { self.contentTransition(.numericText()).monospacedDigit() }
}

private struct SymbolBounce<V: Equatable>: ViewModifier {
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.symbolEffect(.bounce, value: value)
            .symbolEffectsRemoved(reduceMotion)
    }
}

/// Settings-row switch: label on the left, switch pinned to the trailing edge (like System Settings).
struct MMSwitchToggleStyle: ToggleStyle {
    /// Pass `.infinity` where the switch must line up with the card's trailing edge.
    var maxWidth: CGFloat = 560

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .center, spacing: 12) {
            configuration.label
            Spacer(minLength: 12)
            // The hidden label is what VoiceOver reads for the switch.
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch).labelsHidden()
        }
        .frame(maxWidth: maxWidth)
    }
}

extension ToggleStyle where Self == MMSwitchToggleStyle {
    static var mmSwitch: MMSwitchToggleStyle { MMSwitchToggleStyle() }
    static func mmSwitch(maxWidth: CGFloat) -> MMSwitchToggleStyle { MMSwitchToggleStyle(maxWidth: maxWidth) }
}

extension Binding where Value == Double {
    /// Rounds writes to `step`. Use instead of `Slider(step:)`, which draws a tick mark for every step on macOS.
    func snapped(_ step: Double) -> Binding<Double> {
        Binding(get: { wrappedValue }, set: { wrappedValue = ($0 / step).rounded() * step })
    }
}
