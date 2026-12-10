import AppKit

/// Optional status item with a bolt and a menu of one-click actions: lock, screen saver, sleep displays,
/// empty Trash, free memory, eject disks, dark mode. Everything runs only when the user picks it from the menu;
/// destructive ones ask first. Uses the same implementations as the Command Bar and Toolbox.
@MainActor
final class QuickActionsMenuBar: AppIconMenuController {
    static let shared = QuickActionsMenuBar()
    private var item: NSStatusItem?
    private let menu = NSMenu()
    private let tools = ToolsQuickActionsModel()

    private override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    /// Creates or removes the status item to match the setting. Idempotent.
    func update() {
        if AppIconKeys.isOn(AppIconKeys.quickActions) && !Services.isSnapshotRun {
            guard item == nil else { return }
            let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            it.autosaveName = "MacMaster.quickactions"
            it.button?.image = Self.barImage("bolt.fill", "Quick Actions")
            it.button?.setAccessibilityLabel("MacMaster Quick Actions")
            it.button?.toolTip = "Quick Actions"
            it.menu = menu
            item = it
        } else if let it = item {
            NSStatusBar.system.removeStatusItem(it)
            item = nil
        }
    }

    override func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(action("Lock Screen", symbol: "lock.fill") { Task { await PowerActions.lock() } })
        menu.addItem(action("Start Screen Saver", symbol: "sparkles.tv") { Task { await PowerActions.screenSaver() } })
        menu.addItem(action("Sleep Displays", symbol: "display") { Task { await PowerActions.displaySleep() } })
        menu.addItem(action("Toggle Dark Mode", symbol: "circle.lefthalf.filled") { [weak self] in self?.toggleDarkMode() })
        menu.addItem(.separator())
        menu.addItem(action("Free Up Memory", symbol: "memorychip") { [weak self] in self?.freeMemory() })
        menu.addItem(action("Eject All Disks…", symbol: "eject") { [weak self] in self?.ejectAll() })
        menu.addItem(action("Empty Trash…", symbol: "trash") {
            CBConfirm.ask("Empty the Trash?", "Everything in the Trash is deleted for good. This cannot be undone.",
                          button: "Empty Trash") { CommandBarProviders.emptyTrash() }
        })
        menu.addItem(.separator())
        menu.addItem(action("Open MacMaster", symbol: "macwindow") { MainWindow.show() })
    }

    private func toggleDarkMode() {
        Task.detached {
            let err = MenuBarSystem.toggleDarkMode()
            await CommandBarHUD.show(err ?? "Appearance switched", symbol: "circle.lefthalf.filled")
        }
    }

    private func freeMemory() {
        guard let hook = MenuBarHooks.freeMemory else { MainWindow.show(section: .optimizer); return }
        Task {
            CommandBarHUD.show("Freeing memory...", symbol: "memorychip")
            CommandBarHUD.show(await hook(), symbol: "memorychip")
        }
    }

    private func ejectAll() {
        guard let eject = tools.actions.first(where: { $0.id == "eject" }) else { return }
        CBConfirm.ask("Eject all external disks?", eject.confirm ?? "All external disks will be ejected.",
                      button: "Eject") {
            Task {
                let r = await eject.run()
                CommandBarHUD.show(r.message, symbol: r.ok ? "eject" : "exclamationmark.triangle.fill")
            }
        }
    }
}
