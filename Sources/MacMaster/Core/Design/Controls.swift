import SwiftUI

// MARK: - Badge

/// Small tinted capsule for a fixed label ("Homebrew", "Safe"). Use `StatusPill` for live state.
struct Badge: View {
    let text: String
    var symbol: String? = nil
    var color: Color = .secondary

    init(_ text: String, symbol: String? = nil, color: Color = .secondary) {
        self.text = text; self.symbol = symbol; self.color = color
    }

    var body: some View {
        let c = Theme.statusColor(color) ?? color
        HStack(spacing: 3) {
            if let symbol { Image(systemName: SymbolKit.resolve(symbol)).accessibilityHidden(true) }
            Text(text).lineLimit(1)
        }
        .font(Theme.Font.badge)
        .foregroundStyle(c)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background(c.opacity(0.14), in: Capsule())
        .fixedSize()
    }
}

// MARK: - Icon button

/// Icon-only button with a tooltip, a VoiceOver label and at least a 22 pt hit area.
struct IconButton: View {
    let symbol: String
    let help: String
    var tint: Color = .secondary
    var size: CGFloat = 12
    var role: ButtonRole? = nil
    let action: () -> Void

    init(symbol: String, help: String, tint: Color = .secondary, size: CGFloat = 12, role: ButtonRole? = nil,
         action: @escaping () -> Void) {
        self.symbol = symbol; self.help = help; self.tint = tint; self.size = size
        self.role = role; self.action = action
    }

    var body: some View {
        Button(role: role, action: action) {
            Image(systemName: SymbolKit.resolve(symbol)).font(.system(size: size, weight: .medium))
        }
        .buttonStyle(IconButtonStyle(tint: role == .destructive ? Theme.bad : tint))
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct IconButtonStyle: ButtonStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, tint: tint)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let tint: Color
        @Environment(\.isEnabled) private var isEnabled
        @State private var hover = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
            configuration.label
                .foregroundStyle(tint)
                .frame(minWidth: 22, minHeight: 22)
                .background(shape.fill(Color.primary.opacity(!isEnabled ? 0 : configuration.isPressed ? 0.12 : (hover ? 0.07 : 0))))
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { hover = $0 }
        }
    }
}

// MARK: - Search field

/// Filter field with a clear button. Esc clears it.
struct SearchField: View {
    @Binding var text: String
    var prompt: String
    var maxWidth: CGFloat?
    var autoFocus: Bool
    @FocusState private var focused: Bool

    init(text: Binding<String>, prompt: String = "Search", maxWidth: CGFloat? = nil, autoFocus: Bool = false) {
        _text = text
        self.prompt = prompt; self.maxWidth = maxWidth; self.autoFocus = autoFocus
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        HStack(spacing: Theme.Space.s6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                // nil leaves Esc to the enclosing sheet or popover.
                .onExitCommand(perform: text.isEmpty ? nil : { text = "" })
            if !text.isEmpty {
                IconButton(symbol: "xmark.circle.fill", help: "Clear search") { text = "" }
                    .padding(.vertical, -4).padding(.trailing, -4)
            }
        }
        .font(.callout)
        .padding(.horizontal, Theme.Space.s).padding(.vertical, 5)
        .background(Theme.fillSubtle, in: shape)
        .overlay(shape.strokeBorder(focused ? Theme.accent : Theme.hairline, lineWidth: focused ? 1.5 : 1))
        .contentShape(shape)
        .onTapGesture { focused = true }
        .frame(maxWidth: maxWidth)
        .onAppear { if autoFocus { focused = true } }
    }
}

// MARK: - Shortcut field

/// Look of a keyboard shortcut recorder. The caller owns the key capture.
struct ShortcutField: View {
    let display: String?
    let recording: Bool
    var live: String = ""
    var conflict: Bool = false
    var placeholder: String = "Record shortcut"
    var minWidth: CGFloat = 84
    let onToggle: () -> Void
    var onClear: (() -> Void)? = nil
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        HStack(spacing: Theme.Space.s6) {
            if conflict {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Theme.warn)
                    .help("This shortcut is already used by another app or the system.")
                    .accessibilityLabel("Shortcut already in use")
            }
            Button(action: onToggle) {
                Text(recording ? (live.isEmpty ? "Type shortcut…" : live) : (display ?? placeholder))
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundStyle(recording ? Theme.accent : (display == nil ? Color.secondary : Color.primary))
                    .frame(minWidth: minWidth)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(shape.fill(recording ? Theme.accent.opacity(0.14) : Color.primary.opacity(hover ? 0.09 : 0.06)))
                    .overlay(shape.strokeBorder(recording ? Theme.accent : Theme.hairline, lineWidth: recording ? 1.5 : 1))
                    .contentShape(shape)
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .help(recording ? "Press the keys. Esc cancels." : "Click to record a shortcut")
            .accessibilityLabel("Keyboard shortcut")
            .accessibilityValue(recording ? "Recording" : (display ?? "Not set"))
            if let onClear, display != nil, !recording {
                IconButton(symbol: "xmark.circle.fill", help: "Clear shortcut", action: onClear)
            }
        }
    }
}

// MARK: - Glass

extension View {
    /// Surface of a floating panel: Liquid Glass on macOS 26+, material elsewhere.
    @ViewBuilder
    func mmGlass<S: InsettableShape>(in shape: S) -> some View {
        if #available(macOS 26.0, *), Theme.glassEnabled {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.5))
        }
    }
}
