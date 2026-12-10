import SwiftUI

/// "Menu bar icon" settings for the battery: on/off, layout, a gallery of every glyph style drawn with the live reading,
/// and the time-left / smart-hide options. Used on the Battery page and (embedded) in System Stats → Menu bar,
/// so there is one source of truth.
struct BatteryMenuBarSection: View {
    /// Embedded in another card: no own card chrome, no on/off row (the host has one) and no link.
    var embedded = false

    @AppStorage(StatsModule.battery.key) private var on = StatsModule.battery.defaultEnabled
    @AppStorage(StatsModule.battery.styleKey) private var layout = StatsSettings.style(.battery).rawValue
    @AppStorage(StatsSettings.batteryGlyphKey) private var glyph = BatteryGlyphStyle.classic.rawValue
    @AppStorage(StatsSettings.batteryTimeKey) private var showTime = false
    @AppStorage(StatsSettings.batteryAutoHideKey) private var autoHide = false

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 12) {
            if !embedded { header }
            Text("Icon style").font(.subheadline.weight(.semibold))
            gallery
            options
            if on { DuplicateIconNote(item: .battery) }
            if !embedded {
                HStack {
                    Spacer()
                    Button("All MacMaster icons…") { MainWindow.show(section: .appicons) }
                        .buttonStyle(.mmSecondary).controlSize(.small)
                }
            }
        }
        if embedded { content } else { content.card() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            IconTile(symbol: "menubar.rectangle", colors: Theme.Palette.battery, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text("Menu bar icon").font(.headline)
                Text(on ? "MacMaster shows its own battery icon next to the clock."
                        : "Turn on to show charge in the menu bar. Pick a look below.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle("Show battery in menu bar", isOn: $on).labelsHidden().toggleStyle(.switch)
        }
    }

    private var gallery: some View {
        let r = BatteryMonitor.shared.reading
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        // Preview shows the tick even when no limit is set yet.
        let limit = BatteryChargeLimitAPI.lastKnownLimit.flatMap { $0 < 100 ? $0 : nil } ?? 80
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
            ForEach(BatteryGlyphStyle.allCases) { s in
                BatteryGlyphTile(style: s, selected: glyph == s.rawValue, reading: r, lowPower: lowPower, limit: limit) {
                    glyph = s.rawValue
                }
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !embedded {
                HStack {
                    Text("Layout")
                    Spacer()
                    Picker("Layout", selection: $layout) {
                        ForEach(StatsBarStyle.styles(for: .battery)) { Text($0.title(for: .battery)).tag($0.rawValue) }
                    }
                    .labelsHidden().frame(width: 130)
                }
            }
            Toggle("Show time left next to the icon", isOn: $showTime).toggleStyle(.switch)
            Toggle("Hide until it matters (charging or 30% and below)", isOn: $autoHide).toggleStyle(.switch)
        }
    }
}

private struct BatteryGlyphTile: View {
    let style: BatteryGlyphStyle
    let selected: Bool
    let reading: BatteryReading
    let lowPower: Bool
    let limit: Int
    let action: () -> Void

    var body: some View {
        let live = reading.isPresent
        Button(action: action) {
            VStack(spacing: 8) {
                BatteryGlyph(percent: live ? reading.percent : 0.72, isCharging: reading.isCharging, isPluggedIn: reading.isPluggedIn,
                             style: style, height: style.menuBarHeight(compact: false), lowPower: lowPower,
                             reading: live ? reading : nil, chargeLimit: limit)
                    .frame(height: 28)
                VStack(spacing: 1) {
                    Text(style.title).font(.callout.weight(.medium))
                    Text(style.blurb).font(.caption2).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).lineLimit(2, reservesSpace: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(Theme.cardFill, in: RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Theme.hairline, lineWidth: selected ? 2 : 0.5))
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
