import AppKit

extension NSStatusBar {
    /// Removes a status item without losing the place the user dragged it to.
    /// The system forgets an item's saved position the moment the item is removed, so an icon that is
    /// switched off and on again would otherwise come back at the far left of the menu bar.
    func removeKeepingPosition(_ item: NSStatusItem) {
        let key = (item.autosaveName as String?).map { "NSStatusItem Preferred Position \($0)" }
        let saved = key.flatMap { UserDefaults.standard.object(forKey: $0) }
        removeStatusItem(item)
        if let key, let saved { UserDefaults.standard.set(saved, forKey: key) }
    }
}
