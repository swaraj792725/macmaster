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

    /// What the last Accessibility scan of the menu bar saw. nil = no scan yet or Accessibility not granted.
    private static var seenOnScreen: [Item: Bool] = [:]
    private static var scanning = false

    /// True only when we are sure macOS shows this icon. The on-screen scan wins; preferences are a fallback.
    /// When unsure, answers false so MacMaster keeps its own icon (two icons beat none). Main thread only.
    static func isVisible(_ item: Item) -> Bool {
        if let v = seenOnScreen[item] { return v }
        return prefsSayVisible(item)
    }

    /// Control Center keeps two records: "NSStatusItem VisibleCC <item>" (often stale on macOS 26+) and a
    /// per-host flag word where 8 means "don't show in menu bar". Visible only when neither says hidden.
    private static func prefsSayVisible(_ item: Item) -> Bool {
        let domain = "com.apple.controlcenter" as CFString
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        if let flags = CFPreferencesCopyValue(item.rawValue as CFString, domain, kCFPreferencesCurrentUser,
                                              kCFPreferencesCurrentHost) as? Int, flags & 8 != 0 {
            return false
        }
        CFPreferencesAppSynchronize(domain)
        for key in ["NSStatusItem VisibleCC \(item.rawValue)", "NSStatusItem Visible \(item.rawValue)"] {
            if let v = CFPreferencesCopyAppValue(key as CFString, domain) as? Bool { return v }
        }
        return false
    }

    /// Looks at the real menu bar (Accessibility) off the main thread and updates `seenOnScreen`.
    private static func scan(_ done: @escaping @MainActor () -> Void) {
        guard !scanning, AXIsProcessTrusted() else { return }
        scanning = true
        DispatchQueue.global(qos: .utility).async {
            let ids = AppleMenuScanner.scan(timeout: 0.4).keys.map { $0.lowercased() }
            DispatchQueue.main.async {
                scanning = false
                // An empty result means the scan failed (Control Center's own icon is always there): keep the old answer.
                guard !ids.isEmpty else { return }
                seenOnScreen[.wifi] = ids.contains { $0.hasSuffix(".wifi") || $0.contains("airport") }
                seenOnScreen[.battery] = ids.contains { $0.hasSuffix(".battery") }
                MainActor.assumeIsolated { done() }
            }
        }
    }

    private static var watcher: Timer?
    private static var lastSeen: [Item: Bool] = [:]

    /// Calls `onChange` when the user shows or hides one of Apple's icons, or flips "Show both".
    static func startWatching(_ onChange: @escaping () -> Void) {
        guard watcher == nil else { return }
        var lastAllow = allowDuplicates
        let check: @MainActor () -> Void = {
            var changed = false
            for item in [Item.wifi, .battery] {
                let v = isVisible(item)
                if lastSeen[item] != v { changed = true; lastSeen[item] = v }
            }
            if lastAllow != allowDuplicates { lastAllow = allowDuplicates; changed = true }
            if changed { onChange() }
        }
        for item in [Item.wifi, .battery] { lastSeen[item] = isVisible(item) }
        let t = Timer(timeInterval: 6, repeats: true) { _ in
            MainActor.assumeIsolated {
                check()
                scan(check)
            }
        }
        t.tolerance = 3
        RunLoop.main.add(t, forMode: .common)
        watcher = t
        scan(check)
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
