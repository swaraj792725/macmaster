import AppKit
import SwiftUI

/// Which of Apple's own menu bar icons macOS is showing right now. Read-only: MacMaster never changes them.
/// Used so MacMaster does not put a second Wi-Fi or battery icon next to the one macOS already shows.
enum AppleMenuExtras {
    enum Item: String {
        case wifi = "WiFi"
        case battery = "Battery"

        var title: String { self == .wifi ? "Wi-Fi" : "battery" }
    }

    /// "Show MacMaster's icon even when macOS shows its own" (off by default).
    static let allowDuplicatesKey = "mm.menubar.allowDuplicates"
    static var allowDuplicates: Bool { UserDefaults.standard.bool(forKey: allowDuplicatesKey) }

    private static var cache: [Item: (value: Bool, at: Date)] = [:]

    /// True when Control Center's preferences say this icon is in the menu bar. Cached for a few seconds
    /// because menu bar code asks on every refresh. Main thread only.
    static func isVisible(_ item: Item) -> Bool {
        if let c = cache[item], Date().timeIntervalSince(c.at) < 4 { return c.value }
        let domain = "com.apple.controlcenter" as CFString
        CFPreferencesAppSynchronize(domain)
        var shown = false
        for key in ["NSStatusItem VisibleCC \(item.rawValue)", "NSStatusItem Visible \(item.rawValue)"] {
            if let v = CFPreferencesCopyAppValue(key as CFString, domain) as? Bool { shown = v; break }
        }
        cache[item] = (shown, Date())
        return shown
    }

    private static var watcher: Timer?
    private static var lastSeen: [Item: Bool] = [:]

    /// Calls `onChange` when the user shows or hides one of Apple's icons, or flips "Show both".
    static func startWatching(_ onChange: @escaping () -> Void) {
        guard watcher == nil else { return }
        var lastAllow = allowDuplicates
        let t = Timer(timeInterval: 6, repeats: true) { _ in
            var changed = false
            for item in [Item.wifi, .battery] {
                let v = isVisible(item)
                if lastSeen[item] != v { changed = lastSeen[item] != nil; lastSeen[item] = v }
            }
            if lastAllow != allowDuplicates { lastAllow = allowDuplicates; changed = true }
            if changed { onChange() }
        }
        t.tolerance = 3
        RunLoop.main.add(t, forMode: .common)
        watcher = t
        for item in [Item.wifi, .battery] { lastSeen[item] = isVisible(item) }
    }

    /// True when MacMaster should keep its own icon for `item` out of the menu bar.
    static func suppresses(_ item: Item) -> Bool { !allowDuplicates && isVisible(item) }

    static func openMenuBarSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension") {
            NSWorkspace.shared.open(u)
        }
    }
}

/// Note shown under a "show in menu bar" switch while MacMaster is holding its icon back.
struct DuplicateIconNote: View {
    let item: AppleMenuExtras.Item
    var onChange: () -> Void = {}
    @AppStorage(AppleMenuExtras.allowDuplicatesKey) private var allow = false
    @State private var appleShown = false

    var body: some View {
        Group {
            if appleShown {
                SettingsRow(title: allow ? "macOS also shows its own \(item.title) icon"
                                         : "Hidden: macOS already shows its \(item.title) icon",
                            subtitle: allow ? "You will see two icons. Hide Apple's in Menu Bar settings to keep one."
                                            : "To use MacMaster's icon instead, hide Apple's in Menu Bar settings.") {
                    HStack(spacing: 8) {
                        Button("Menu Bar Settings") { AppleMenuExtras.openMenuBarSettings() }.buttonStyle(.mmSecondary)
                        Toggle("Show both", isOn: $allow).toggleStyle(.checkbox)
                    }
                }
            }
        }
        .onAppear { appleShown = AppleMenuExtras.isVisible(item) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appleShown = AppleMenuExtras.isVisible(item)
            onChange()
        }
        .onChange(of: allow) { _, _ in onChange() }
    }
}
