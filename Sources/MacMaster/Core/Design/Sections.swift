import SwiftUI

// MARK: - Card header

/// Title row inside a card.
struct CardHeader<Trailing: View>: View {
    let title: String
    let symbol: String?
    let subtitle: String?
    let trailing: Trailing

    init(_ title: String, symbol: String? = nil, subtitle: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title; self.symbol = symbol; self.subtitle = subtitle; self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            if let symbol {
                Image(systemName: SymbolKit.resolve(symbol)).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.Font.itemTitle).accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Theme.Space.s)
            trailing
        }
    }
}

extension CardHeader where Trailing == EmptyView {
    init(_ title: String, symbol: String? = nil, subtitle: String? = nil) {
        self.init(title, symbol: symbol, subtitle: subtitle) { EmptyView() }
    }
}

// MARK: - Section card

/// Card with a header, for free-form content. For lists of settings use `GroupedSection`.
struct SectionCard<Accessory: View, Content: View>: View {
    let title: String
    let symbol: String?
    let subtitle: String?
    let accessory: Accessory
    let content: Content

    init(title: String, symbol: String? = nil, subtitle: String? = nil,
         @ViewBuilder accessory: () -> Accessory, @ViewBuilder content: () -> Content) {
        self.title = title; self.symbol = symbol; self.subtitle = subtitle
        self.accessory = accessory(); self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.ml) {
            CardHeader(title, symbol: symbol, subtitle: subtitle) { accessory }
            content
        }
        .card()
    }
}

extension SectionCard where Accessory == EmptyView {
    init(title: String, symbol: String? = nil, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, symbol: symbol, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }
}

// MARK: - Collapsible section

/// A `GroupedSection` whose rows fold away under its title. The choice is remembered per `id`.
struct CollapsibleSection<Content: View>: View {
    let title: String
    let symbol: String?
    let subtitle: String?
    let footer: String?
    let rowInset: CGFloat
    let content: () -> Content
    private let key: String
    @State private var expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(id: String, title: String, symbol: String? = nil, subtitle: String? = nil, footer: String? = nil,
         expandedByDefault: Bool = false, rowInset: CGFloat = 14, @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.symbol = symbol; self.subtitle = subtitle; self.footer = footer
        self.rowInset = rowInset; self.content = content
        let key = "mm.ui.expanded." + id
        self.key = key
        _expanded = State(initialValue: UserDefaults.standard.object(forKey: key) as? Bool ?? expandedByDefault)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                header
                if expanded {
                    HairlineDivider()
                    _VariadicView.Tree(GroupedRowsLayout(inset: rowInset)) { content() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.cardFill, in: shape)
            .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.5))
            .clipShape(shape)
            if let footer, expanded {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var header: some View {
        Button {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.2)) { expanded.toggle() }
            UserDefaults.standard.set(expanded, forKey: key)
        } label: {
            HStack(spacing: Theme.Space.s) {
                if let symbol {
                    Image(systemName: SymbolKit.resolve(symbol)).foregroundStyle(.secondary)
                        .frame(width: 24).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(Theme.Font.sectionTitle)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: Theme.Space.m)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, rowInset).padding(.vertical, Theme.Space.ml)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

// MARK: - Feature hero

/// Header card of a feature page: what it is, whether it is on, and how to turn it on.
struct FeatureHero: View {
    let symbol: String
    let title: String
    let message: String
    var isOn: Binding<Bool>? = nil
    var status: String? = nil
    var statusColor: Color? = nil
    var offMessage: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    init(symbol: String, title: String, message: String, isOn: Binding<Bool>? = nil, status: String? = nil,
         statusColor: Color? = nil, offMessage: String? = nil, actionTitle: String? = nil,
         action: (() -> Void)? = nil) {
        self.symbol = symbol; self.title = title; self.message = message; self.isOn = isOn
        self.status = status; self.statusColor = statusColor; self.offMessage = offMessage
        self.actionTitle = actionTitle; self.action = action
    }

    /// Title, icon and (unless given) description from the page list.
    init(section: AppSection, message: String? = nil, isOn: Binding<Bool>? = nil, status: String? = nil,
         statusColor: Color? = nil, offMessage: String? = nil, actionTitle: String? = nil,
         action: (() -> Void)? = nil) {
        self.init(symbol: section.symbol, title: section.title, message: message ?? section.blurb, isOn: isOn,
                  status: status, statusColor: statusColor, offMessage: offMessage,
                  actionTitle: actionTitle, action: action)
    }

    private var isOff: Bool { isOn?.wrappedValue == false }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(spacing: Theme.Space.m) {
                IconTile(symbol: symbol, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.Font.pageTitle).accessibilityAddTraits(.isHeader)
                    Text(message).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Theme.Space.m)
                if let text = status ?? isOn.map({ $0.wrappedValue ? "On" : "Off" }) {
                    StatusPill(text: text, color: statusColor ?? (isOff ? Color.secondary : Theme.good))
                        .fixedSize()
                }
                if !isOff, let actionTitle, let action {
                    Button(actionTitle, action: action).buttonStyle(.mmPrimary).fixedSize()
                }
                if let isOn {
                    Toggle(title, isOn: isOn).toggleStyle(.switch).labelsHidden()
                }
            }
            if isOff, let isOn {
                HairlineDivider()
                HStack(spacing: Theme.Space.m) {
                    Text(offMessage ?? "\(title) is off.").font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: Theme.Space.m)
                    Button("Turn On") { isOn.wrappedValue = true }.buttonStyle(.mmPrimary).fixedSize()
                }
            }
        }
        .card()
    }
}
