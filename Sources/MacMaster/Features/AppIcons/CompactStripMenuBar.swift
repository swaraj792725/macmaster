import SwiftUI
import AppKit

// MARK: - Settings

/// Parts the compact strip can show, in the user's order. Stored as "battery,wifi,-cpu" (a leading "-" = hidden).
enum CompactStripPart: String, CaseIterable, Identifiable {
    case battery, wifi, cpu
    var id: String { rawValue }
    var title: String {
        switch self {
        case .battery: "Battery"
        case .wifi: "Wi-Fi"
        case .cpu: "CPU"
        }
    }
    var symbol: String {
        switch self {
        case .battery: "battery.75"
        case .wifi: "wifi"
        case .cpu: "cpu"
        }
    }
}

enum CompactStripSettings {
    static let key = "mm.icons.strip.parts"
    static let defaultValue = "battery,wifi,cpu"

    /// Every part once, in stored order, with its on/off flag. Unknown entries are dropped, missing ones appended as off.
    static func parse(_ raw: String) -> [(part: CompactStripPart, on: Bool)] {
        var out: [(CompactStripPart, Bool)] = []
        for token in raw.split(separator: ",") {
            let off = token.hasPrefix("-")
            guard let p = CompactStripPart(rawValue: off ? String(token.dropFirst()) : String(token)),
                  !out.contains(where: { $0.0 == p }) else { continue }
            out.append((p, !off))
        }
        for p in CompactStripPart.allCases where !out.contains(where: { $0.0 == p }) { out.append((p, false)) }
        return out
    }

    static func encode(_ items: [(part: CompactStripPart, on: Bool)]) -> String {
        items.map { ($0.on ? "" : "-") + $0.part.rawValue }.joined(separator: ",")
    }

    static var enabledParts: [CompactStripPart] {
        parse(UserDefaults.standard.string(forKey: key) ?? defaultValue).filter(\.on).map(\.part)
    }
}

// MARK: - Picture

/// Plain values the strip draws, so it can be compared and cached by signature.
struct CompactStripModel: Equatable {
    var parts: [CompactStripPart]
    var hasBattery = false
    var batteryPercent = 0.0
    var charging = false
    var plugged = false
    var lowPower = false
    var wifiConnected = false
    var wifiOn = true
    var wifiBars = 0
    var cpuPercent = 0

    var signature: String {
        let b = parts.contains(.battery) ? "\(Int(batteryPercent * 100))|\(charging)|\(plugged)|\(lowPower)|\(hasBattery)" : ""
        let w = parts.contains(.wifi) ? "\(wifiConnected)|\(wifiOn)|\(wifiBars)" : ""
        let c = parts.contains(.cpu) ? "\(cpuPercent)" : ""
        return "\(parts.map(\.rawValue).joined(separator: ","))/\(b)/\(w)/\(c)"
    }
}

private struct CompactStripView: View {
    let model: CompactStripModel

    var body: some View {
        let shown = model.parts.filter { $0 != .battery || model.hasBattery }
        HStack(spacing: 6) {
            // Never an empty item: a battery-only strip on a Mac without a battery shows a plug.
            if shown.isEmpty { Image(systemName: "powerplug").font(.system(size: 12, weight: .medium)) }
            ForEach(Array(shown.enumerated()), id: \.offset) { i, part in
                if i > 0 { Capsule().fill(Color.primary.opacity(0.25)).frame(width: 1, height: 11) }
                partView(part)
            }
        }
        .foregroundStyle(Color.primary)
        .padding(.horizontal, 2)
        .frame(height: 18)
        .fixedSize()
    }

    @ViewBuilder private func partView(_ part: CompactStripPart) -> some View {
        switch part {
        case .battery:
            HStack(spacing: 3) {
                BatteryGlyph(percent: model.batteryPercent, isCharging: model.charging, isPluggedIn: model.plugged,
                             style: .classic, height: 9, lowPower: model.lowPower)
                Text("\(Int((model.batteryPercent * 100).rounded()))")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(model.batteryPercent < 0.2 && !model.charging ? Color(hex: 0xEF4444) : Color.primary)
            }
        case .wifi:
            // Poor signal is the one thing worth color.
            let poor = model.wifiConnected && model.wifiBars <= 1
            WiFiArcsView(bars: model.wifiBars, ink: poor ? Color(hex: 0xFF453A) : Color.primary,
                         slashed: !model.wifiConnected, height: 11)
        case .cpu:
            VStack(alignment: .leading, spacing: -1) {
                Text("CPU").font(.system(size: 7, weight: .bold)).opacity(0.55)
                Text("\(model.cpuPercent)%").font(.system(size: 10.5, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(model.cpuPercent > 85 ? Color(hex: 0xEF4444) : Color.primary)
            }
        }
    }
}

// MARK: - Status item

/// One status item that shows battery %, Wi-Fi bars and CPU % together, to save notch space.
/// Off by default. Reads the existing monitors (no sampling of its own) and redraws only when the picture changes.
/// Click opens a small menu with the readouts and shortcuts.
@MainActor
final class CompactStripMenuBar: AppIconMenuController {
    static let shared = CompactStripMenuBar()
    private var item: NSStatusItem?
    private var timer: Timer?
    private var signature = ""
    private var darkFlag: Bool?
    private var wifiHeld = false
    private let menu = NSMenu()

    private override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    /// Creates, updates or removes the status item to match settings. Idempotent.
    func update() {
        let parts = CompactStripSettings.enabledParts
        if AppIconKeys.isOn(AppIconKeys.strip), !parts.isEmpty, !Services.isSnapshotRun {
            if item == nil {
                let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                it.autosaveName = "MacMaster.strip"
                it.button?.imagePosition = .imageOnly
                it.button?.setAccessibilityLabel("MacMaster compact strip")
                it.menu = menu
                item = it
            }
            if parts.contains(.cpu) { SystemMonitor.shared.start() }
            if parts.contains(.battery) { BatteryMonitor.shared.start() }
            setWiFiHeld(parts.contains(.wifi))
            if timer == nil {
                // Same cadence as the stats items; never faster than every 2 s.
                let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.redraw() }
                }
                t.tolerance = 0.5
                RunLoop.main.add(t, forMode: .common)
                timer = t
            }
            redraw(force: true)
        } else {
            timer?.invalidate(); timer = nil
            setWiFiHeld(false)
            if let it = item { NSStatusBar.system.removeStatusItem(it) }
            item = nil
            signature = ""; darkFlag = nil
        }
    }

    private func setWiFiHeld(_ on: Bool) {
        guard on != wifiHeld else { return }
        wifiHeld = on
        WiFiModel.shared.setStripActive(on)
    }

    private func makeModel(_ parts: [CompactStripPart]) -> CompactStripModel {
        var m = CompactStripModel(parts: parts)
        let b = BatteryMonitor.shared.reading
        m.hasBattery = b.isPresent
        m.batteryPercent = b.percent
        m.charging = b.isCharging
        m.plugged = b.isPluggedIn
        m.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let l = WiFiModel.shared.link
        m.wifiConnected = l.isConnected
        m.wifiOn = l.powerOn
        m.wifiBars = l.bars
        m.cpuPercent = Int((SystemMonitor.shared.cpu.total * 100).rounded())
        return m
    }

    private func redraw(force: Bool = false) {
        guard let button = item?.button else { return }
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let model = makeModel(CompactStripSettings.enabledParts)
        let sig = model.signature
        if !force, sig == signature, darkFlag == dark { return }
        signature = sig; darkFlag = dark
        let r = ImageRenderer(content: CompactStripView(model: model).environment(\.colorScheme, dark ? .dark : .light))
        r.scale = NSScreen.main?.backingScaleFactor ?? 2
        let img = r.nsImage
        img?.isTemplate = false
        button.image = img
    }

    override func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let parts = CompactStripSettings.enabledParts
        let b = BatteryMonitor.shared.reading
        if parts.contains(.battery), b.isPresent { menu.addItem(header("Battery  \(BatteryFormat.headline(b))")) }
        if parts.contains(.wifi) {
            let l = WiFiModel.shared.link
            menu.addItem(header(l.isConnected ? "Wi-Fi  \(l.ssid ?? "Connected") · \(l.quality)" : "Wi-Fi  \(l.quality)"))
        }
        if parts.contains(.cpu) { menu.addItem(header("CPU  \(StatsFmt.percent(SystemMonitor.shared.cpu.total))")) }
        menu.addItem(.separator())
        menu.addItem(action("Open MacMaster", symbol: "slider.horizontal.3") { MainWindow.show() })
        if parts.contains(.battery) { menu.addItem(action("Battery details", symbol: "battery.75") { MainWindow.show(section: .battery) }) }
        if parts.contains(.wifi) { menu.addItem(action("Wi-Fi details", symbol: "wifi") { MainWindow.show(section: .wifi) }) }
        if parts.contains(.cpu) { menu.addItem(action("System Stats", symbol: "chart.xyaxis.line") { MainWindow.show(section: .stats) }) }
        menu.addItem(.separator())
        menu.addItem(action("Strip settings…", symbol: "menubar.arrow.up.rectangle") {
            AppSearchRouter.shared.request(anchor: "icons.strip", tab: nil)
            MainWindow.show(section: .appicons)
        })
    }
}

// MARK: - Options row (shown under the strip's switch on MacMaster Icons)

/// Pick which parts the strip shows and their order.
struct CompactStripOptions: View {
    @AppStorage(CompactStripSettings.key) private var raw = CompactStripSettings.defaultValue

    var body: some View {
        let items = CompactStripSettings.parse(raw)
        VStack(alignment: .leading, spacing: 6) {
            Text("Parts, left to right").font(.caption).foregroundStyle(.secondary)
            ForEach(Array(items.enumerated()), id: \.element.part) { i, item in
                HStack(spacing: 8) {
                    Toggle(item.part.title, isOn: Binding(get: { item.on }, set: { set(i, $0, items) }))
                        .toggleStyle(.checkbox)
                    Spacer()
                    Button { move(i, -1, items) } label: { Image(systemName: "chevron.up") }
                        .buttonStyle(.borderless).disabled(i == 0)
                    Button { move(i, 1, items) } label: { Image(systemName: "chevron.down") }
                        .buttonStyle(.borderless).disabled(i == items.count - 1)
                }
                .frame(maxWidth: 260)
            }
        }
        .padding(.leading, 38)
        .padding(.bottom, 4)
    }

    private func set(_ i: Int, _ on: Bool, _ items: [(part: CompactStripPart, on: Bool)]) {
        var l = items
        l[i].on = on
        write(l)
    }

    private func move(_ i: Int, _ d: Int, _ items: [(part: CompactStripPart, on: Bool)]) {
        var l = items
        l.swapAt(i, i + d)
        write(l)
    }

    private func write(_ l: [(part: CompactStripPart, on: Bool)]) {
        raw = CompactStripSettings.encode(l)
        CompactStripMenuBar.shared.update()
    }
}
