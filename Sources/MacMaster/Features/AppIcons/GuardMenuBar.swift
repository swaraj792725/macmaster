import AppKit
import Observation

/// Optional status item for Performance Guard: a shield, with the number of slowed apps beside it.
/// The menu switches the mode and releases single apps. Redraws only when the shown state changes.
@MainActor
final class GuardMenuBar: AppIconMenuController {
    static let shared = GuardMenuBar()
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
        if AppIconKeys.isOn(AppIconKeys.guardStatus) && !Services.isSnapshotRun {
            if item == nil {
                let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                it.autosaveName = "MacMaster.guard"
                it.button?.setAccessibilityLabel("MacMaster Performance Guard")
                it.button?.imagePosition = .imageLeading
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
        let engine = GuardEngine.shared
        let read = { (engine.isEnabled, engine.slowed.count) }
        let on: Bool, count: Int
        if armed { (on, count) = read() } else {
            armed = true
            (on, count) = withObservationTracking(read) {
                DispatchQueue.main.async { MainActor.assumeIsolated { GuardMenuBar.shared.armed = false; GuardMenuBar.shared.track() } }
            }
        }
        let key = "\(on)|\(count)"
        guard key != lastKey, let b = item?.button else { return }
        lastKey = key
        b.image = Self.barImage(on ? "shield.fill" : "shield", "Performance Guard")
        b.title = count > 0 ? " \(count)" : ""
        b.toolTip = !on ? "Performance Guard is off"
            : count > 0 ? "Performance Guard: slowing \(count) app\(count == 1 ? "" : "s")" : "Performance Guard: nothing slowed"
    }

    override func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let e = GuardEngine.shared
        menu.addItem(header(e.statusSentence))
        menu.addItem(.separator())
        menu.addItem(action("Off", checked: !e.isEnabled) { e.isEnabled = false })
        for m in GuardMode.allCases {
            menu.addItem(action(m.title, checked: e.isEnabled && e.mode == m) {
                e.mode = m
                e.isEnabled = true
            })
        }
        if !e.slowed.isEmpty {
            menu.addItem(.separator())
            menu.addItem(header("Slowed apps"))
            for s in e.slowed {
                menu.addItem(action("Release \(s.name)", symbol: "arrow.uturn.backward") { e.releaseByHand(s.id) })
            }
        }
        menu.addItem(.separator())
        menu.addItem(action("Open Performance Guard") { MainWindow.show(section: .guard) })
    }
}
