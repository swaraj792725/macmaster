import AppKit
import Observation

/// Optional status item with the lowest battery level among connected Bluetooth devices (e.g. "R 90%").
/// Hidden while no device reports a level. Redraws only when the observed device list changes.
@MainActor
final class DeviceBatteryMenuBar: AppIconMenuController {
    static let shared = DeviceBatteryMenuBar()
    private var item: NSStatusItem?
    private var lastKey = ""
    private var armed = false
    private let menu = NSMenu()

    private override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    /// Creates, refreshes or removes the status item. Idempotent.
    func update() {
        guard AppIconKeys.isOn(AppIconKeys.devices), !Services.isSnapshotRun else { remove(); return }
        BluetoothBatteryMonitor.shared.start()
        track()
    }

    private func remove() {
        if let it = item { NSStatusBar.system.removeStatusItem(it) }
        item = nil
        lastKey = ""
    }

    /// The reading shown in the bar: the lowest level of the lowest device, ignoring a charging case.
    private static func lowest(_ devices: [BTDevice]) -> (device: BTDevice, part: BTBatteryPart)? {
        var best: (device: BTDevice, part: BTBatteryPart)?
        for d in devices {
            let parts = d.parts.filter { $0.label != "Case" }
            guard let p = (parts.isEmpty ? d.parts : parts).min(by: { $0.percent < $1.percent }) else { continue }
            if best == nil || p.percent < best!.part.percent { best = (d, p) }
        }
        return best
    }

    private func track() {
        let read = { BluetoothBatteryMonitor.shared.devices }
        let devices: [BTDevice]
        if armed { devices = read() } else {
            armed = true
            devices = withObservationTracking(read) {
                DispatchQueue.main.async { MainActor.assumeIsolated { DeviceBatteryMenuBar.shared.retrack() } }
            }
        }
        guard AppIconKeys.isOn(AppIconKeys.devices) else { return }
        guard let low = Self.lowest(devices) else { remove(); return }   // nothing reports: no icon
        if item == nil {
            let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            it.autosaveName = "MacMaster.devices"
            it.button?.setAccessibilityLabel("MacMaster device batteries")
            it.button?.imagePosition = .imageLeading
            it.menu = menu
            item = it
        }
        let text = (low.part.label == "Battery" ? "" : String(low.part.label.prefix(1)) + " ") + "\(low.part.percent)%"
        let key = "\(low.device.symbol)|\(text)"
        guard key != lastKey, let b = item?.button else { return }
        lastKey = key
        b.image = Self.barImage(low.device.symbol, low.device.name)
        let isLow = low.part.percent <= BluetoothBatteryMonitor.lowThreshold
        b.attributedTitle = NSAttributedString(string: " " + text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
            .foregroundColor: isLow ? NSColor.systemRed : NSColor.labelColor])
        b.toolTip = "\(low.device.name): \(text)"
    }

    /// Re-arm after a change, but only while the icon is wanted.
    private func retrack() {
        armed = false
        guard AppIconKeys.isOn(AppIconKeys.devices) else { return }
        track()
    }

    override func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        BluetoothBatteryMonitor.shared.refresh()   // throttled: at most every 30 s
        menu.addItem(header("Device batteries"))
        for d in BluetoothBatteryMonitor.shared.devices {
            let levels = d.parts.map { $0.label == "Battery" ? "\($0.percent)%" : "\($0.label) \($0.percent)%" }
                .joined(separator: "   ")
            menu.addItem(action("\(d.name)    \(levels)", symbol: d.symbol, enabled: false) {})
        }
        menu.addItem(.separator())
        menu.addItem(action("Open Battery") { MainWindow.show(section: .battery) })
    }
}
