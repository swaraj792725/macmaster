import AppKit
import Observation

/// Optional status item: a cup (filled while the Mac is kept awake) with a menu to start or stop Keep Awake.
/// Redraws only when Keep Awake switches on or off; the remaining time is read when the menu opens.
@MainActor
final class KeepAwakeMenuBar: AppIconMenuController {
    static let shared = KeepAwakeMenuBar()
    private var item: NSStatusItem?
    private var lastKey = ""
    fileprivate var armed = false
    private let menu = NSMenu()

    private override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    /// Creates or removes the status item to match the setting. Idempotent.
    func update() {
        if AppIconKeys.isOn(AppIconKeys.keepAwake) && !Services.isSnapshotRun {
            if item == nil {
                let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
                it.autosaveName = "MacMaster.keepawake"
                it.button?.setAccessibilityLabel("MacMaster Keep Awake")
                it.menu = menu
                item = it
                lastKey = ""
            }
            track()
        } else if let it = item {
            NSStatusBar.system.removeStatusItem(it)
            item = nil
            lastKey = ""
        }
    }

    private func track() {
        guard item != nil else { return }
        let k = ToolsKeepAwake.shared
        let read = { k.isActive || k.isArmed }
        let active: Bool
        if armed { active = read() } else {
            armed = true
            active = withObservationTracking(read) {
                DispatchQueue.main.async { MainActor.assumeIsolated { KeepAwakeMenuBar.shared.armed = false; KeepAwakeMenuBar.shared.track() } }
            }
        }
        let key = active ? "on" : "off"
        guard key != lastKey, let b = item?.button else { return }
        lastKey = key
        b.image = Self.barImage(active ? "cup.and.saucer.fill" : "cup.and.saucer", "Keep Awake")
        b.toolTip = active ? "Keep Awake is on" : "Keep Awake is off"
    }

    override func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let k = ToolsKeepAwake.shared
        let running = k.isActive || k.isArmed
        menu.addItem(header(status(k)))
        menu.addItem(.separator())
        menu.addItem(action("Off", checked: !running) { k.stop() })
        let current = running ? k.currentDuration : nil
        for d in [ToolsAwakeDuration.m15, .h1, .h2, .indefinite] {
            let title = d == .indefinite ? "Indefinitely" : d.title
            menu.addItem(action(title, checked: current == d) { k.begin(d) })
        }
        menu.addItem(.separator())
        menu.addItem(action("Keep Awake Options…") {
            AppSearchRouter.shared.request(anchor: nil, tab: ToolsTool.keepAwake.rawValue)
            MainWindow.show(section: .tools)
        })
    }

    private func status(_ k: ToolsKeepAwake) -> String {
        if k.isArmed, let app = k.watchedAppName { return "Waiting for \(app)" }
        guard k.isActive else { return "Your Mac can sleep" }
        if let r = k.remaining {
            let m = max(1, Int((r / 60).rounded(.up)))
            return m >= 60 ? "Awake · \(m / 60) h \(m % 60) min left" : "Awake · \(m) min left"
        }
        return "Awake until you turn it off"
    }
}
