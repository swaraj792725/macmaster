import AppKit

/// Opens MacMaster's own settings window from anywhere: the sidebar, the menu bar panel, the command bar.
/// Sending `showSettingsWindow:` by hand stopped working in macOS 14, so this presses the app menu's
/// "Settings…" item, which the system keeps wired to the settings scene.
@MainActor
enum AppSettingsWindow {
    @discardableResult
    static func open() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        guard let menu = NSApp.mainMenu?.items.first?.submenu else { return false }
        guard let index = menu.items.firstIndex(where: {
            $0.keyEquivalent == "," && $0.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == .command
        }) else { return false }
        menu.update()
        guard menu.items[index].isEnabled else { return false }
        menu.performActionForItem(at: index)
        return true
    }
}
