import Foundation
import SwiftUI

/// One level reading, e.g. "Left 94%" or "Battery 80%".
struct BTBatteryPart: Hashable {
    let label: String
    let percent: Int
}

struct BTDevice: Identifiable, Hashable {
    let id: String          // normalized address, or lowercase name
    let name: String
    let kind: String        // headphones, mouse, keyboard, trackpad, other
    let parts: [BTBatteryPart]
    var lowest: Int { parts.map(\.percent).min() ?? 100 }

    var symbol: String {
        switch kind {
        case "headphones": "airpods"
        case "mouse": "magicmouse"
        case "keyboard": "keyboard"
        case "trackpad": "rectangle.and.hand.point.up.left"
        default: "dot.radiowaves.left.and.right"
        }
    }
}

/// Battery levels of connected Bluetooth devices. Sources are `ioreg` (HID devices) and
/// `system_profiler SPBluetoothDataType` (AirPods left/right/case). Both run off the main thread,
/// at most every few minutes in the background and on demand (throttled) when a view appears.
@Observable
@MainActor
final class BluetoothBatteryMonitor {
    static let shared = BluetoothBatteryMonitor()

    enum Key { static let lowAlert = "mm.devices.lowAlert" }
    static let lowThreshold = 15

    private(set) var devices: [BTDevice] = []
    private(set) var lastUpdate: Date?
    private(set) var loading = false

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var notified: Set<String> = []

    private init() { UserDefaults.standard.register(defaults: [Key.lowAlert: true]) }

    func start() {
        guard timer == nil else { return }
        refresh(force: true)
        let t = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(force: true) }
        }
        t.tolerance = 60
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil }

    /// On-demand refresh; skipped when the last one is under 30 s old.
    func refresh(force: Bool = false) {
        guard !loading else { return }
        if !force, let last = lastUpdate, Date().timeIntervalSince(last) < 30 { return }
        loading = true
        Task.detached(priority: .utility) {
            let found = BluetoothBatteryReader.read()
            await MainActor.run {
                BluetoothBatteryMonitor.shared.apply(found)
            }
        }
    }

    private func apply(_ found: [BTDevice]) {
        devices = found
        lastUpdate = Date()
        loading = false
        checkLow()
    }

    /// One notification per device per discharge: re-armed once the level climbs back above threshold + 5.
    private func checkLow() {
        let on = UserDefaults.standard.bool(forKey: Key.lowAlert)
        for d in devices {
            let low = d.lowest
            if low > Self.lowThreshold + 5 { notified.remove(d.id); continue }
            guard on, low <= Self.lowThreshold, !notified.contains(d.id) else { continue }
            notified.insert(d.id)
            Notifier.post(title: "\(d.name) battery low — \(low)%", body: "Charge it soon.", id: "mm.bt.low.\(d.id)")
        }
    }
}

/// Blocking readers; call off the main thread.
enum BluetoothBatteryReader {
    static func read() -> [BTDevice] {
        var byId: [String: BTDevice] = [:]
        for d in readHID() { byId[d.id] = d }
        for d in readProfiler() {
            // Profiler wins when it has the richer (multi-part) answer.
            if let old = byId[d.id], old.parts.count > d.parts.count { continue }
            byId[d.id] = d
        }
        return byId.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func norm(_ addr: String) -> String {
        String(addr.uppercased().filter { $0.isHexDigit })
    }

    private static func kind(of name: String, minor: String?) -> String {
        let s = ((minor ?? "") + " " + name).lowercased()
        if s.contains("airpods") || s.contains("headphone") || s.contains("headset") || s.contains("beats") { return "headphones" }
        if s.contains("trackpad") { return "trackpad" }
        if s.contains("mouse") { return "mouse" }
        if s.contains("keyboard") { return "keyboard" }
        return "other"
    }

    private static func readHID() -> [BTDevice] {
        let r = Shell.run("/usr/sbin/ioreg", ["-r", "-l", "-a", "-k", "BatteryPercent"], timeout: 10)
        guard r.ok, let data = r.stdout.data(using: .utf8), !data.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) else { return [] }
        var out: [BTDevice] = []
        var seen = Set<String>()
        func walk(_ node: Any) {
            if let arr = node as? [Any] { arr.forEach(walk); return }
            guard let d = node as? [String: Any] else { return }
            if let pct = d["BatteryPercent"] as? Int, (0...100).contains(pct) {
                let name = (d["Product"] as? String) ?? "Device"
                let addr = (d["DeviceAddress"] as? String).map(norm) ?? name.lowercased()
                let transport = (d["Transport"] as? String) ?? ""
                if transport.isEmpty || transport.lowercased().contains("bluetooth"), seen.insert(addr).inserted {
                    out.append(BTDevice(id: addr, name: name, kind: kind(of: name, minor: nil),
                                        parts: [BTBatteryPart(label: "Battery", percent: pct)]))
                }
            }
            if let kids = d["IORegistryEntryChildren"] { walk(kids) }
        }
        walk(plist)
        return out
    }

    private static func readProfiler() -> [BTDevice] {
        let r = Shell.run("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json"], timeout: 20)
        guard r.ok, let data = r.stdout.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let top = (root["SPBluetoothDataType"] as? [[String: Any]])?.first,
              let connected = top["device_connected"] as? [[String: [String: Any]]] else { return [] }
        func pct(_ v: Any?) -> Int? {
            guard let s = v as? String else { return nil }
            return Int(s.filter(\.isNumber))
        }
        var out: [BTDevice] = []
        for entry in connected {
            for (name, p) in entry {
                var parts: [BTBatteryPart] = []
                if let v = pct(p["device_batteryLevelLeft"]) { parts.append(.init(label: "Left", percent: v)) }
                if let v = pct(p["device_batteryLevelRight"]) { parts.append(.init(label: "Right", percent: v)) }
                if let v = pct(p["device_batteryLevelCase"]) { parts.append(.init(label: "Case", percent: v)) }
                if parts.isEmpty, let v = pct(p["device_batteryLevelMain"]) { parts.append(.init(label: "Battery", percent: v)) }
                guard !parts.isEmpty else { continue }
                let addr = (p["device_address"] as? String).map(norm) ?? name.lowercased()
                out.append(BTDevice(id: addr, name: name, kind: kind(of: name, minor: p["device_minorType"] as? String), parts: parts))
            }
        }
        return out
    }
}

// MARK: - Views

/// Status color for a level; neutral unless low.
private func btColor(_ pct: Int) -> Color {
    pct <= 15 ? .red : (pct <= 30 ? .orange : .secondary)
}

struct BluetoothDevicesSection: View {
    private var m: BluetoothBatteryMonitor { .shared }
    @AppStorage(BluetoothBatteryMonitor.Key.lowAlert) private var alert = true

    var body: some View {
        GroupedSection("Devices", symbol: "dot.radiowaves.left.and.right",
                       footer: m.devices.isEmpty ? nil : "Bluetooth devices that report a battery level.") {
            if m.devices.isEmpty {
                Text(m.lastUpdate == nil ? "Looking for Bluetooth devices…" : "No Bluetooth devices reporting battery.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(m.devices) { d in
                    HStack(spacing: 10) {
                        Image(systemName: SymbolKit.firstAvailable([d.symbol, "dot.radiowaves.left.and.right"]))
                            .font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 20)
                        Text(d.name).font(.callout).lineLimit(1)
                        Spacer(minLength: 8)
                        HStack(spacing: 10) {
                            ForEach(d.parts, id: \.self) { p in
                                HStack(spacing: 4) {
                                    if p.label != "Battery" { Text(p.label).foregroundStyle(.tertiary) }
                                    Text("\(p.percent)%").monospacedDigit().foregroundStyle(btColor(p.percent))
                                }
                            }
                        }
                        .font(.callout)
                    }
                }
            }
            Toggle("Notify at \(BluetoothBatteryMonitor.lowThreshold)% or lower", isOn: $alert)
                .font(.callout).toggleStyle(.mmSwitch)
        }
        .onAppear { m.refresh() }
        .onChange(of: alert) { _, on in if on { Notifier.requestAuthorization() } }
    }
}

/// Compact list for the battery menu bar popover. Hidden when nothing reports a battery.
struct BluetoothDevicesCompact: View {
    private var m: BluetoothBatteryMonitor { .shared }

    var body: some View {
        Group {
            if !m.devices.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Devices").font(.subheadline.weight(.semibold))
                    ForEach(m.devices) { d in
                        HStack(spacing: 6) {
                            Image(systemName: SymbolKit.firstAvailable([d.symbol, "dot.radiowaves.left.and.right"]))
                                .font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 16)
                            Text(d.name).font(.caption).lineLimit(1)
                            Spacer(minLength: 6)
                            Text(d.parts.map { $0.label != "Battery" ? "\($0.label.prefix(1)) \($0.percent)%" : "\($0.percent)%" }.joined(separator: "  "))
                                .font(.caption).monospacedDigit().foregroundStyle(btColor(d.lowest))
                        }
                    }
                }
            }
        }
        .onAppear { m.refresh() }
    }
}
