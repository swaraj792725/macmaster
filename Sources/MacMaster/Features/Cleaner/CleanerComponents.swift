import SwiftUI

/// Animated scan orb: pulsing rings + rotating arc. Doubles as the primary "Scan" button.
struct CleanerOrb: View {
    var scanning: Bool
    var progress: Double = 0
    var title: String
    var subtitle: String?
    var size: CGFloat = 132
    var action: () -> Void = {}

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.08), lineWidth: 4)
                Circle()
                    .trim(from: 0, to: scanning ? max(0.02, min(progress, 1)) : 0)
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.smooth, value: progress)
                Circle()
                    .fill(scanning ? AnyShapeStyle(Color.primary.opacity(0.06)) : AnyShapeStyle(Theme.accent))
                    .padding(10)
                VStack(spacing: 2) {
                    Text(title)
                        .font(.system(size: 20, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(scanning ? Color.primary : .white)
                        .contentTransition(.numericText())
                        .minimumScaleFactor(0.6).lineLimit(1)
                    if let subtitle {
                        Text(subtitle).font(.caption)
                            .foregroundStyle(scanning ? Color.secondary : Color.white.opacity(0.85))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 18)
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(scanning)
        .accessibilityLabel(scanning ? "Scanning" : "Start scan")
    }
}

struct CleanerCheckbox: View {
    var state: CleanerCheckState
    var enabled: Bool = true
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: state == .on ? "checkmark.square.fill" : (state == .mixed ? "minus.square.fill" : "square"))
                .font(.system(size: 18))
                .foregroundStyle(state == .off ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.Palette.cleaner[1]))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

/// Counts up to `value` when it changes inside an animation.
struct CleanerCountUp: View, Animatable {
    var value: Double
    var size: CGFloat = 48
    var animatableData: Double {
        get { value }
        set { value = newValue }
    }
    var body: some View {
        Text(Fmt.bytes(Int64(max(0, value))))
            .font(.system(size: size, weight: .bold))
            .monospacedDigit()
    }
}

/// Wrapping legend/pill flow.
struct CleanerFlow: Layout {
    var spacing: CGFloat = 8
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout(proposal.width ?? 600, subviews).size
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let r = layout(bounds.width, subviews)
        for (i, f) in r.frames.enumerated() {
            subviews[i].place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), proposal: ProposedViewSize(f.size))
        }
    }
    private func layout(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        var frames: [CGRect] = []
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > width && x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowH), frames)
    }
}
