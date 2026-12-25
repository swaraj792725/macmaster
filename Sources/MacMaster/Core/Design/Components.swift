import SwiftUI
import Charts

// MARK: - Card

enum CardKind {
    /// Inset grouped surface (System Settings style). Default.
    case grouped
    /// Liquid Glass on macOS 26+, material elsewhere. Use for hero surfaces.
    case glass
}

/// Card container. Grouped surface by default; optional Liquid Glass.
struct CardModifier: ViewModifier {
    var padding: CGFloat = Theme.spacing
    var kind: CardKind = .grouped
    var radius: CGFloat = Theme.Radius.card

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let padded = content.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
        switch kind {
        case .grouped:
            padded
                .background(Theme.cardFill, in: shape)
                .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.5))
        case .glass:
            if #available(macOS 26.0, *), Theme.glassEnabled {
                padded.glassEffect(.regular, in: shape)
            } else {
                padded
                    .background(.regularMaterial, in: shape)
                    .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.5))
            }
        }
    }
}

extension View {
    func card(padding: CGFloat = Theme.spacing) -> some View { modifier(CardModifier(padding: padding)) }

    func card(padding: CGFloat = Theme.spacing, kind: CardKind, radius: CGFloat = Theme.Radius.card) -> some View {
        modifier(CardModifier(padding: padding, kind: kind, radius: radius))
    }
}

// MARK: - Page scaffolding

/// Standard page header: large title, secondary subtitle, icon tile and trailing accessory.
struct PageHeader<Accessory: View>: View {
    let title: String
    let subtitle: String
    let symbol: String
    let colors: [Color]
    @ViewBuilder var accessory: () -> Accessory

    init(title: String, subtitle: String, symbol: String, colors: [Color],
         @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.title = title; self.subtitle = subtitle; self.symbol = symbol
        self.colors = colors; self.accessory = accessory
    }

    /// Title, icon and (unless given) subtitle from the page list, so page names match the sidebar.
    init(section: AppSection, subtitle: String? = nil, colors: [Color] = Theme.Palette.neutral,
         @ViewBuilder accessory: @escaping () -> Accessory = { EmptyView() }) {
        self.init(title: section.title, subtitle: subtitle ?? section.blurb, symbol: section.symbol,
                  colors: colors, accessory: accessory)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            IconTile(symbol: symbol, colors: colors, size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(Theme.Font.pageTitle)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 12)
            accessory()
        }
        .padding(.bottom, 4)
    }
}

/// Scrollable page with standard padding. Use for every feature screen.
/// `jump` adds a sticky bar of capsules that scroll to `.searchAnchor(id)` cards. Global search also scrolls here.
struct Page<Content: View>: View {
    var spacing: CGFloat = Theme.spacing
    var jump: [PageJump] = []
    @ViewBuilder var content: () -> Content
    @State private var router = AppSearchRouter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(spacing: CGFloat = Theme.spacing, jump: [PageJump] = [], @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.jump = jump
        self.content = content
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: spacing) { content() }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.top, 18)
                    .padding(.bottom, Theme.pagePadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
            .overlay(ToastOverlay())
            .safeAreaInset(edge: .top, spacing: 0) {
                if !jump.isEmpty {
                    PageJumpBar(items: jump) { id in
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { proxy.scrollTo(id, anchor: .top) }
                    }
                }
            }
            .onAppear { consumeSearch(proxy) }
            .onChange(of: router.tick) { _, _ in consumeSearch(proxy) }
        }
    }

    /// Scroll to and flash the anchor a search result asked for (after any tab switch has rendered).
    private func consumeSearch(_ proxy: ScrollViewProxy) {
        guard let target = router.pending else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(target.tab == nil ? 250 : 450))
            guard router.pending == target else { return }
            router.pending = nil
            guard let anchor = target.anchor else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { proxy.scrollTo(anchor, anchor: .top) }
            router.flash(anchor)
        }
    }
}

struct SectionTitle: View {
    let text: String
    var symbol: String? = nil
    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: SymbolKit.resolve(symbol))
                    .font(Theme.Font.sectionTitle)
            }
            Text(text).font(Theme.Font.sectionTitle)
        }
        .foregroundStyle(.secondary)
        .accessibilityAddTraits(.isHeader)
        .padding(.top, 2)
    }
}

// MARK: - Stat tile

struct StatTile: View {
    let title: String
    let value: String
    var caption: String? = nil
    var symbol: String
    var colors: [Color]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: SymbolKit.resolve(symbol))
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Text(value)
                .font(.system(size: 18, weight: .semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
                .lineLimit(1).minimumScaleFactor(0.7)
            if let caption {
                Text(caption).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .card()
    }
}

/// Key/value row for detail lists.
struct InfoRow: View {
    let label: String
    let value: String
    var symbol: String? = nil
    var body: some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: SymbolKit.resolve(symbol)).frame(width: 18).foregroundStyle(.secondary)
            }
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.callout)
        .padding(.vertical, 3)
    }
}

// MARK: - Gauges

/// Circular ring gauge with a centered value.
struct RingGauge: View {
    let fraction: Double
    var lineWidth: CGFloat = 10
    var colors: [Color]? = nil
    var label: String? = nil
    var valueText: String? = nil
    /// For health-style values: turns orange/red when the level gets LOW instead of high.
    var higherIsBetter = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let clamped = min(max(fraction, 0), 1)
        // Only a status hue is honored; decorative colors fall back to the accent (orange/red when high).
        let custom = colors.flatMap { Theme.statusHue(of: $0) }
        let base = custom ?? (higherIsBetter ? Theme.gaugeColor(1 - clamped, warn: 0.2, critical: 0.3) : Theme.gaugeColor(clamped))
        ZStack {
            Circle().stroke(Color.primary.opacity(0.08), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.0005, clamped))
                .stroke(base, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .smooth, value: clamped)
            VStack(spacing: 0) {
                Text(valueText ?? Fmt.percent(clamped))
                    .font(.system(size: max(11, lineWidth * 1.5), weight: .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .minimumScaleFactor(0.6).lineLimit(1)
                if let label { Text(label).font(.caption2).foregroundStyle(.secondary) }
            }
            .padding(lineWidth)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? "Gauge")
        .accessibilityValue(valueText ?? Fmt.percent(clamped))
    }
}

/// Horizontal capsule bar.
struct CapsuleBar: View {
    let fraction: Double
    var color: Color? = nil
    var height: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let f = min(max(fraction, 0), 1)
        let c = color ?? Theme.gaugeColor(f)
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(c)
                    .frame(width: max(height, geo.size.width * f))
                    .animation(reduceMotion ? nil : .smooth, value: f)
            }
        }
        .frame(height: height)
    }
}

/// Tiny area chart for a history series (values 0…1 unless `maxValue` given).
struct Sparkline: View {
    let values: [Double]
    var color: Color = .accentColor
    var maxValue: Double? = nil
    var minValue: Double = 0

    var body: some View {
        Chart(Array(values.enumerated()), id: \.offset) { item in
            AreaMark(x: .value("t", item.offset), yStart: .value("floor", minValue), yEnd: .value("v", item.element))
                .foregroundStyle(LinearGradient(colors: [color.opacity(0.18), color.opacity(0.0)],
                                                startPoint: .top, endPoint: .bottom))
                .interpolationMethod(.monotone)
            LineMark(x: .value("t", item.offset), y: .value("v", item.element))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
                .interpolationMethod(.monotone)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: minValue...max(minValue + 1, maxValue ?? (values.max() ?? 1) * 1.15))
        .chartLegend(.hidden)
        .chartPlotStyle { $0.clipped() }
    }
}

// MARK: - Permission banner

/// Inline banner that explains a missing permission and links to System Settings.
struct PermissionBanner: View {
    let permission: Permission
    var reason: String
    /// For popovers and rows: smaller, buttons under the text.
    var compact = false

    var body: some View {
        let watcher = PermissionWatcher.shared
        if !watcher.isGranted(permission) {
            // On in System Settings but not working: asking again does nothing, the old entry has to be replaced.
            let broken = permission == .accessibility && watcher.accessibilityBroken
            Banner(kind: .warning, title: "\(permission.title) needed",
                   message: broken ? "\(reason) It is switched on in System Settings but not working. Press Fix, then switch MacMaster on again." : reason,
                   symbol: "lock.shield.fill", compact: compact) {
                Button("Recheck") { watcher.refreshSoon(after: 0) }
                    .buttonStyle(.mmSecondary)
                    .fixedSize()
                Button(broken ? "Fix" : "Grant Access") {
                    if broken { Permissions.repairAccessibility() } else { Permissions.request(permission) }
                    watcher.refreshSoon(after: 1.5)
                }
                    .buttonStyle(.mmPrimary)
                    .fixedSize()
            }
            .onAppear { watcher.refreshSoon() }
        }
    }
}

/// Small colored status dot + text.
struct StatusPill: View {
    let text: String
    var color: Color
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Color.primary.opacity(0.05), in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
    }
}

/// Empty / idle state placeholder.
struct EmptyStateView: View {
    let symbol: String
    let title: String
    var message: String = ""
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: SymbolKit.resolve(symbol))
                .font(.system(size: 20, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 2)
            Text(title).font(.headline)
            if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionTitle, let action {
                Button(actionTitle, action: action).buttonStyle(.mmPrimary).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(28)
    }
}

// MARK: - Relative time

/// "Checked 5 min ago", "Checked just now". Updates every 30 s. `Text(_, style: .relative)` reads
/// "37 min, 21 sec" and ticks every second, which is noisy for a status caption.
struct AgoText: View {
    let prefix: String
    let date: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            Text(ctx.date.timeIntervalSince(date) < 60 ? "\(prefix) just now"
                 : "\(prefix) \(date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))")
        }
    }
}
