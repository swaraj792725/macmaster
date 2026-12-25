import SwiftUI

enum BannerKind {
    case info, warning, error, success

    var color: Color {
        switch self {
        case .info: Theme.info
        case .warning: Theme.warn
        case .error: Theme.bad
        case .success: Theme.good
        }
    }

    var symbol: String {
        switch self {
        case .info: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        case .success: "checkmark.circle.fill"
        }
    }

    var label: String {
        switch self {
        case .info: "Information"
        case .warning: "Warning"
        case .error: "Error"
        case .success: "Success"
        }
    }
}

/// Inline message with an optional dismiss button and actions. `compact` puts the actions under the text.
struct Banner<Actions: View>: View {
    let kind: BannerKind
    let title: String
    let message: String?
    let symbol: String?
    let compact: Bool
    let onDismiss: (() -> Void)?
    let actions: Actions

    init(kind: BannerKind, title: String, message: String? = nil, symbol: String? = nil, compact: Bool = false,
         onDismiss: (() -> Void)? = nil, @ViewBuilder actions: () -> Actions) {
        self.kind = kind; self.title = title; self.message = message; self.symbol = symbol
        self.compact = compact; self.onDismiss = onDismiss; self.actions = actions()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? Theme.Radius.tile : Theme.Radius.card, style: .continuous)
        let side: CGFloat = compact ? 22 : 28
        HStack(alignment: compact ? .top : .center, spacing: compact ? Theme.Space.s : Theme.Space.m) {
            Image(systemName: SymbolKit.resolve(symbol ?? kind.symbol))
                .font(.system(size: side * 0.5, weight: .medium))
                .foregroundStyle(kind.color)
                .frame(width: side, height: side)
                .background(kind.color.opacity(0.14), in: RoundedRectangle(cornerRadius: side * 0.26, style: .continuous))
                .accessibilityLabel(kind.label)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(compact ? .callout.weight(.semibold) : .headline)
                    .fixedSize(horizontal: false, vertical: true)
                if let message, !message.isEmpty {
                    Text(message).font(compact ? .caption : .callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if compact, Actions.self != EmptyView.self {
                    HStack(spacing: Theme.Space.s) { actions }
                        .controlSize(.small)
                        .padding(.top, Theme.Space.xs)
                }
            }
            Spacer(minLength: compact ? 0 : Theme.Space.m)
            if !compact { actions.fixedSize() }
            if let onDismiss {
                IconButton(symbol: "xmark", help: "Dismiss", size: 10, action: onDismiss)
            }
        }
        .padding(compact ? Theme.Space.ml : Theme.spacing)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(kind.color.opacity(0.08), in: shape)
        .overlay(shape.strokeBorder(kind.color.opacity(0.25), lineWidth: 0.5))
        .accessibilityElement(children: .contain)
    }
}

extension Banner where Actions == EmptyView {
    // Disfavoured so that a trailing closure means `actions`, not `onDismiss`.
    @_disfavoredOverload
    init(kind: BannerKind, title: String, message: String? = nil, symbol: String? = nil, compact: Bool = false,
         onDismiss: (() -> Void)? = nil) {
        self.init(kind: kind, title: title, message: message, symbol: symbol, compact: compact,
                  onDismiss: onDismiss) { EmptyView() }
    }
}
