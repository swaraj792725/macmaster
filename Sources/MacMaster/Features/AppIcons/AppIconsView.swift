import SwiftUI
import AppKit

/// MacMaster Icons: one list of every menu bar icon MacMaster can show, each with an on/off switch
/// bound to the icon's real setting and an Options button for its detailed settings.
struct AppIconsView: View {
    @State private var tick = 0                       // bumps after any change so rows re-read their settings
    @AppStorage(AppleMenuExtras.allowDuplicatesKey) private var allowDuplicates = false

    var body: some View {
        Page(jump: AppIconGroup.allCases.map { PageJump("icons.\($0.rawValue)", $0.title) }) {
            PageHeader(title: "MacMaster Icons",
                       subtitle: "Choose which icons MacMaster puts in the menu bar",
                       symbol: AppSection.appicons.symbol, colors: AppSection.appicons.colors)
            fullBar.searchAnchor("icons.help")
            ForEach(AppIconGroup.allCases) { group in
                GroupedSection(group.title, symbol: group.symbol, footer: group.footer) {
                    ForEach(AppIconCatalog.specs(in: group)) { spec in
                        AppIconRow(spec: spec, tick: $tick)
                            .searchAnchor("icons.\(spec.id)")
                        if spec.id == "strip", spec.isOn() { CompactStripOptions() }
                    }
                }
                .searchAnchor("icons.\(group.rawValue)")
            }
        }
    }

    private var fullBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text("If an icon is on but you can't see it, the menu bar may be full (notch). Turn off a few icons or use Menu Bar Hiding.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Menu Bar Hiding") { MainWindow.show(section: .menubar) }
                .buttonStyle(.mmSecondary)
        }
        .card()
    }
}

private struct AppIconRow: View {
    let spec: AppIconSpec
    @Binding var tick: Int
    @AppStorage(AppleMenuExtras.allowDuplicatesKey) private var allowDuplicates = false

    private var appleOwns: Bool {
        guard let a = spec.apple else { return false }
        return AppleMenuExtras.suppresses(a)
    }

    var body: some View {
        let on = spec.isOn()
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Image(systemName: SymbolKit.resolve(spec.symbol))
                    .font(.system(size: 14))
                    .frame(width: 26, height: 22)
                    .foregroundStyle(on ? .primary : .tertiary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(spec.title).font(.body)
                    Text(spec.blurb).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if let o = spec.options {
                    Button("Options") {
                        if o.anchor != nil || o.tab != nil {
                            AppSearchRouter.shared.request(anchor: o.anchor, tab: o.tab)
                        }
                        MainWindow.show(section: o.section)
                    }
                    .buttonStyle(.mmSecondary)
                    .controlSize(.small)
                }
                Toggle(spec.title, isOn: Binding(get: { spec.isOn() }, set: change))
                    .labelsHidden().toggleStyle(.switch)
            }
            if on, let note = status {
                HStack(spacing: 8) {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                    if appleOwns {
                        Button("Show anyway") { allowDuplicates = true; refreshAll() }
                            .buttonStyle(.link).font(.caption)
                    }
                }
                .padding(.leading, 38)
            } else if let needs = spec.needs {
                Text(needs).font(.caption).foregroundStyle(.tertiary).padding(.leading, 38)
            }
        }
    }

    /// Why a switched-on icon is not visible right now.
    private var status: String? {
        if appleOwns { return "Hidden: macOS shows its own." }
        return spec.hiddenReason?()
    }

    private func change(_ on: Bool) {
        if !on, let check = spec.offCheck?() {
            switch check {
            case .allow: break
            case .block(let title, let message):
                alert(title, message, button: "OK", cancel: false) { }
                return
            case .confirm(let title, let message, let button):
                alert(title, message, button: button, cancel: true) { apply(false) }
                return
            }
        }
        apply(on)
    }

    private func apply(_ on: Bool) {
        spec.set(on)
        tick += 1
    }

    private func refreshAll() {
        WiFiMenuBar.shared.update()
        tick += 1
    }

    private func alert(_ title: String, _ message: String, button: String, cancel: Bool, _ ok: @escaping () -> Void) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.addButton(withTitle: button)
        if cancel { a.addButton(withTitle: "Cancel") }
        if a.runModal() == .alertFirstButtonReturn { ok() } else { tick += 1 }
    }
}
