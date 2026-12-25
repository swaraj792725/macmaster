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
    private static var waiting: [@MainActor () -> Void] = []
    private static var fedAt = -TimeInterval.infinity
    private static var recheck: (@MainActor () -> Void)?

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
        guard AXIsProcessTrusted() else { return }
        // Callers that arrive while a scan runs get its answer.
        waiting.append(done)
        guard !scanning else { return }
        scanning = true
        DispatchQueue.global(qos: .utility).async {
            let ids = AppleMenuScanner.scan(timeout: 0.4).keys.map { $0.lowercased() }
            DispatchQueue.main.async {
                scanning = false
                let callbacks = waiting
                waiting = []
                guard record(ids) else { return }
                MainActor.assumeIsolated { callbacks.forEach { $0() } }
            }
        }
    }

    /// False for an empty scan: it failed (Control Center's own icon is always there), so keep the old answer.
    private static func record(_ ids: [String]) -> Bool {
        guard !ids.isEmpty else { return false }
        seenOnScreen[.wifi] = ids.contains { $0.hasSuffix(".wifi") || $0.contains("airport") }
        seenOnScreen[.battery] = ids.contains { $0.hasSuffix(".battery") }
        return true
    }

    /// For another scanner of the menu bar: hand over the identifiers it found, and this watcher skips its own
    /// scan for a while.
    @MainActor static func ingest(_ identifiers: [String]) {
        guard record(identifiers.map { $0.lowercased() }) else { return }
        fedAt = ProcessInfo.processInfo.systemUptime
        recheck?()
    }

    /// Looks at the menu bar now; `done` runs on the main thread if the look succeeded.
    @MainActor static func rescan(_ done: @escaping @MainActor () -> Void = {}) {
        scan {
            recheck?()
            done()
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
        recheck = check
        let t = Timer(timeInterval: 30, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard !UserPresence.shared.isAway else { return }
                check()
                if ProcessInfo.processInfo.systemUptime - fedAt > 10 { scan(check) }
            }
        }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        watcher = t
        // Icons are switched on and off in System Settings: look as soon as the user leaves it.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == "com.apple.systempreferences" else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                MainActor.assumeIsolated {
                    check()
                    scan(check)
                }
            }
        }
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
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refresh()
            onChange()
        }
        .onChange(of: allow) { _, _ in onChange() }
    }

    private func refresh() {
        appleShown = AppleMenuExtras.isVisible(item)
        AppleMenuExtras.rescan { appleShown = AppleMenuExtras.isVisible(item) }
    }
}
