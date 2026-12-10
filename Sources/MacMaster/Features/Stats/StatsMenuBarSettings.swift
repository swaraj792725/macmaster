import SwiftUI

/// "Menu Bar" card in StatsView: toggles modules and picks styles.
struct StatsMenuBarSettingsCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                IconTile(symbol: "menubar.rectangle", colors: Theme.Palette.stats, size: 26)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Menu Bar").font(.headline)
                    Text("Live stats next to the clock. Click any item for details.").font(.caption).foregroundStyle(.secondary)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12, alignment: .top)], spacing: 4) {
                ForEach(StatsModule.allCases) { StatsModuleToggleRow(module: $0) }
            }
            Divider()
            Text("Battery icon").font(.subheadline.weight(.semibold))
            BatteryMenuBarSection(embedded: true)
        }
        .card()
    }
}

private struct StatsModuleToggleRow: View {
    let module: StatsModule
    @AppStorage private var on: Bool
    @AppStorage private var style: String

    init(module: StatsModule) {
        self.module = module
        _on = AppStorage(wrappedValue: module.defaultEnabled, module.key)
        _style = AppStorage(wrappedValue: StatsSettings.style(module).rawValue, module.styleKey)
    }

    var body: some View {
        HStack(spacing: 10) {
            IconTile(symbol: module.symbol, colors: module.colors, size: 24)
            Text(module.title)
            Spacer()
            if module.hasBarStyle, on {
                Picker("Style", selection: $style) {
                    ForEach(StatsBarStyle.styles(for: module)) { Text($0.title(for: module)).tag($0.rawValue) }
                }
                .labelsHidden().frame(width: 120)
            }
            Toggle("", isOn: $on).labelsHidden().toggleStyle(.switch)
        }
        .padding(.vertical, 4)
    }
}
