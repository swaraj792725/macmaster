import SwiftUI
import AppKit

/// Where an icon's detailed settings live.
struct AppIconOptions {
    let section: AppSection
    var anchor: String? = nil
    var tab: String? = nil
}

enum AppIconGroup: String, CaseIterable, Identifiable {
    case macmaster, system, tools, status
    var id: String { rawValue }

    var title: String {
        switch self {
        case .macmaster: "MacMaster"
        case .system: "System"
        case .tools: "Tools"
        case .status: "Status"
        }
    }
    var symbol: String {
        switch self {
        case .macmaster: "menubar.rectangle"
        case .system: "gauge.with.dots.needle.33percent"
        case .tools: "wrench.and.screwdriver"
        case .status: "checkmark.shield"
        }
    }
    var footer: String? {
        switch self {
        case .macmaster: "The MacMaster icon is your way in. Keep it on unless you use the Dock or Spotlight."
        case .system: "Live readouts. Each one is a small graph or number you can click for details."
        case .tools: nil
        case .status: "These only show what MacMaster is doing for you right now."
        }
    }
}

/// What to do before an icon is switched off.
enum AppIconOffCheck {
    case allow
    case confirm(title: String, message: String, button: String)
    case block(title: String, message: String)
}

/// One menu bar icon MacMaster can show. `isOn` / `set` are the icon's real enable setting: `set` writes it
/// and refreshes the status item, so the icon appears or disappears immediately.
struct AppIconSpec: Identifiable {
    let id: String
    let title: String
    let blurb: String
    let symbol: String
    let group: AppIconGroup
    var needs: String? = nil                       // plain dependency note, e.g. "Also turns on Drop Shelf."
    var apple: AppleMenuExtras.Item? = nil         // macOS may show its own copy of this icon
    var hiddenReason: (() -> String?)? = nil       // set while the switch is on but the icon cannot show
    var offCheck: (() -> AppIconOffCheck)? = nil
    var options: AppIconOptions? = nil
    let isOn: () -> Bool
    let set: (Bool) -> Void
}

/// The full list, in display order.
@MainActor
enum AppIconCatalog {
    private static let d = UserDefaults.standard

    static var all: [AppIconSpec] { macmaster + system + tools + status }

    static func specs(in group: AppIconGroup) -> [AppIconSpec] { all.filter { $0.group == group } }

    // MARK: MacMaster

    private static let macmaster: [AppIconSpec] = [
        AppIconSpec(
            id: "main", title: "MacMaster", blurb: "Opens the MacMaster panel with toggles, display and sound.",
            symbol: "slider.horizontal.3", group: .macmaster,
            hiddenReason: {
                AppleItemRedirect.shared.replacesControlCenterIcon ? "Hidden: Apple's Control Center icon opens MacMaster instead." : nil
            },
            offCheck: {
                if d.bool(forKey: "mm.app.hideDockIcon") {
                    return .block(title: "Keep the MacMaster icon",
                                  message: "The Dock icon is hidden too, so you would have no way to open MacMaster. Show the Dock icon first (App Settings).")
                }
                return .confirm(title: "Hide the MacMaster icon?",
                                message: "MacMaster keeps running, but you can then only open it from the Dock or Spotlight.",
                                button: "Hide Icon")
            },
            options: AppIconOptions(section: .controlcenter),
            isOn: { d.object(forKey: "mm.app.showMenuBarIcon") as? Bool ?? true },
            set: { d.set($0, forKey: "mm.app.showMenuBarIcon"); MainStatusItem.shared.update() }),
        AppIconSpec(
            id: "hider", title: "Hiding chevron", blurb: "A chevron that hides and reveals other apps' icons.",
            symbol: "chevron.left.2", group: .macmaster,
            options: AppIconOptions(section: .menubar),
            isOn: { MenuBarManagerPrefs.enabled },
            set: { on in
                d.set(on, forKey: MenuBarManagerPrefs.enabledKey)
                if on { MenuBarManager.shared.start() } else { MenuBarManager.shared.stop() }
            }),
    ]

    // MARK: System

    private static let system: [AppIconSpec] = {
        let blurbs: [StatsModule: String] = [
            .cpu: "CPU load as a live graph or percentage.",
            .memory: "How much memory is in use.",
            .gpu: "Graphics load.",
            .disk: "Disk activity and free space.",
            .network: "Upload and download speed.",
            .sensors: "Temperatures and fan speed.",
            .battery: "Charge level and time left.",
        ]
        let symbols: [StatsModule: String] = [
            .cpu: "cpu", .memory: "memorychip", .gpu: "display", .disk: "internaldrive",
            .network: "arrow.up.arrow.down", .sensors: "thermometer.medium", .battery: "battery.75",
        ]
        let order: [StatsModule] = [.cpu, .memory, .gpu, .disk, .network, .sensors, .battery]
        var out: [AppIconSpec] = order.map { m in
            AppIconSpec(
                id: "stats.\(m.rawValue)", title: m.title, blurb: blurbs[m] ?? "", symbol: symbols[m] ?? m.symbol,
                group: .system,
                apple: m == .battery ? .battery : nil,
                hiddenReason: m == .battery ? {
                    BatteryMonitor.shared.reading.isPresent ? nil : "Not shown: this Mac has no battery."
                } : nil,
                options: m == .battery ? AppIconOptions(section: .battery, anchor: "battery.menubar")
                                       : AppIconOptions(section: .stats, anchor: "stats.menubar"),
                isOn: { StatsSettings.enabled(m) },
                // The stats controller watches UserDefaults and adds or removes the item within a moment.
                set: { d.set($0, forKey: m.key) })
        }
        out.append(AppIconSpec(
            id: "wifi", title: "Wi-Fi", blurb: "Signal and speed; click for details and nearby networks.",
            symbol: "wifi", group: .system, apple: .wifi,
            options: AppIconOptions(section: .wifi, anchor: "wifi.iconstyle"),
            isOn: { WiFiSettings.enabled },
            set: { d.set($0, forKey: WiFiSettings.enabledKey); WiFiMenuBar.shared.update() }))
        out.append(AppIconSpec(
            id: "strip", title: "Compact strip", blurb: "Battery, Wi-Fi and CPU in one small icon. Saves notch space.",
            symbol: "square.split.2x1", group: .system,
            isOn: { AppIconKeys.isOn(AppIconKeys.strip) },
            set: { d.set($0, forKey: AppIconKeys.strip); CompactStripMenuBar.shared.update() }))
        return out
    }()

    // MARK: Tools

    private static let tools: [AppIconSpec] = [
        AppIconSpec(
            id: "clock", title: "Clock", blurb: "Time and date; click for the calendar and world clocks.",
            symbol: "clock", group: .tools,
            hiddenReason: {
                AppleItemRedirect.shared.replacesClockIcon ? "Hidden: Apple's clock opens MacMaster's Clock instead." : nil
            },
            options: AppIconOptions(section: .clock),
            isOn: { ClockSettings.shared.showInMenuBar },
            set: { ClockSettings.shared.showInMenuBar = $0 }),
        AppIconSpec(
            id: "sound", title: "Sound", blurb: "Volume and mic mute; click to switch output and input.",
            symbol: "speaker.wave.2", group: .tools,
            options: AppIconOptions(section: .sound),
            isOn: { SoundSettings.bool(SoundSettings.menuBarKey, false) },
            set: { d.set($0, forKey: SoundSettings.menuBarKey); SoundMenuBar.shared.update() }),
        AppIconSpec(
            id: "timer", title: "Timer", blurb: "Time left on your running timers.",
            symbol: "timer", group: .tools, needs: "Appears only while a timer is running.",
            options: AppIconOptions(section: .tools, tab: ToolsTool.timer.rawValue),
            isOn: { TimerPrefs.bool(TimerPrefs.menuBar, true) },
            set: { d.set($0, forKey: TimerPrefs.menuBar); TimerMenuBar.shared.update() }),
        AppIconSpec(
            id: "clipboard", title: "Clipboard", blurb: "Clipboard history; click to search and paste.",
            symbol: "doc.on.clipboard", group: .tools, needs: "Turning on also turns on Clipboard History.",
            options: AppIconOptions(section: .tools, tab: ToolsTool.clipboard.rawValue),
            isOn: { ToolsClipboard.shared.showInMenuBar },
            set: { on in
                if on, !ToolsClipboard.shared.isEnabled { ToolsClipboard.shared.isEnabled = true }
                ToolsClipboard.shared.showInMenuBar = on
            }),
        AppIconSpec(
            id: "shelf", title: "Drop Shelf", blurb: "Number of parked files; drop files on it to park them.",
            symbol: "tray.and.arrow.down", group: .tools, needs: "Turning on also turns on Drop Shelf.",
            options: AppIconOptions(section: .shelf),
            isOn: { DropShelfSettings.shared.enabled && DropShelfSettings.shared.showInMenuBar },
            set: { on in
                if on { DropShelfSettings.shared.enabled = true }
                DropShelfSettings.shared.showInMenuBar = on
            }),
        AppIconSpec(
            id: "capture", title: "Capture", blurb: "Copy text, scan QR codes, pick colors, take screenshots.",
            symbol: "camera.viewfinder", group: .tools,
            options: AppIconOptions(section: .capture),
            isOn: { d.bool(forKey: CapturePrefs.menuBar) },
            set: { d.set($0, forKey: CapturePrefs.menuBar); CaptureEngine.shared.updateMenuBar() }),
        AppIconSpec(
            id: "keepAwake", title: "Keep Awake", blurb: "A cup that fills while your Mac is kept from sleeping. Click to set a time.",
            symbol: "cup.and.saucer", group: .tools,
            options: AppIconOptions(section: .tools, tab: ToolsTool.keepAwake.rawValue),
            isOn: { AppIconKeys.isOn(AppIconKeys.keepAwake) },
            set: { d.set($0, forKey: AppIconKeys.keepAwake); KeepAwakeMenuBar.shared.update() }),
        AppIconSpec(
            id: "quickActions", title: "Quick Actions", blurb: "Lock, screen saver, sleep displays, empty Trash, free memory, eject disks.",
            symbol: "bolt", group: .tools,
            options: AppIconOptions(section: .tools, tab: ToolsTool.quickActions.rawValue),
            isOn: { AppIconKeys.isOn(AppIconKeys.quickActions) },
            set: { d.set($0, forKey: AppIconKeys.quickActions); QuickActionsMenuBar.shared.update() }),
        AppIconSpec(
            id: "devices", title: "Device Batteries", blurb: "Lowest battery among connected AirPods, mouse and keyboard.",
            symbol: "airpods", group: .tools, needs: "Appears only while a Bluetooth device reports its battery.",
            options: AppIconOptions(section: .battery),
            isOn: { AppIconKeys.isOn(AppIconKeys.devices) },
            set: { d.set($0, forKey: AppIconKeys.devices); DeviceBatteryMenuBar.shared.update() }),
    ]

    // MARK: Status

    private static let status: [AppIconSpec] = [
        AppIconSpec(
            id: "privacy", title: "Privacy indicator", blurb: "An eye while Privacy Guard watches your screen.",
            symbol: "eye", group: .status, needs: "Appears only while Privacy Guard is on.",
            options: AppIconOptions(section: .tools, tab: ToolsTool.privacyGuard.rawValue),
            // The engine watches UserDefaults and updates its item when this changes.
            isOn: { d.object(forKey: PrivacyGuardKeys.menuBar) as? Bool ?? true },
            set: { d.set($0, forKey: PrivacyGuardKeys.menuBar) }),
        AppIconSpec(
            id: "guard", title: "Performance Guard", blurb: "A shield with the number of apps being slowed. Click to change the mode.",
            symbol: "shield", group: .status,
            options: AppIconOptions(section: .guard),
            isOn: { AppIconKeys.isOn(AppIconKeys.guardStatus) },
            set: { d.set($0, forKey: AppIconKeys.guardStatus); GuardMenuBar.shared.update() }),
    ]

    /// Applies every new-style icon at launch. The older icons start with their own features.
    static func startAll() {
        KeepAwakeMenuBar.shared.update()
        QuickActionsMenuBar.shared.update()
        GuardMenuBar.shared.update()
        DeviceBatteryMenuBar.shared.update()
        CompactStripMenuBar.shared.update()
    }
}
