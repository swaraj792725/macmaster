import AppKit

/// Shared helpers for the small menu-style status items (Keep Awake, Devices, Guard, Quick Actions).
/// Subclasses build their `NSMenu` in `menuNeedsUpdate` with `action(...)` and `header(...)`.
@MainActor
class AppIconMenuController: NSObject, NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {}

    func header(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    func action(_ title: String, symbol: String? = nil, checked: Bool = false, enabled: Bool = true,
                _ run: @escaping () -> Void) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: #selector(runAction(_:)), keyEquivalent: "")
        it.target = self
        it.isEnabled = enabled
        it.representedObject = TimerMenuAction(run)
        if checked { it.state = .on }
        if let symbol { it.image = NSImage(systemSymbolName: SymbolKit.resolve(symbol), accessibilityDescription: nil) }
        return it
    }

    @objc private func runAction(_ sender: NSMenuItem) {
        (sender.representedObject as? TimerMenuAction)?.run()
    }

    /// Template symbol for the menu bar.
    static func barImage(_ symbol: String, _ label: String) -> NSImage? {
        let img = NSImage(systemSymbolName: SymbolKit.resolve(symbol), accessibilityDescription: label)
        img?.isTemplate = true
        return img
    }
}

/// UserDefaults keys for the optional icons added with the MacMaster Icons page. All default to off.
enum AppIconKeys {
    static let keepAwake = "mm.icons.keepAwake"
    static let devices = "mm.icons.devices"
    static let guardStatus = "mm.icons.guard"
    static let quickActions = "mm.icons.quickActions"
    static let strip = "mm.icons.strip"

    static func isOn(_ key: String) -> Bool { UserDefaults.standard.bool(forKey: key) }
}
