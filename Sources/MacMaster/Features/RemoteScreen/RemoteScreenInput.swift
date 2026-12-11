import Foundation
import CoreGraphics
import AppKit

/// Turns viewer messages into CGEvents on this Mac. Coordinates arrive normalised (0...1) over the shared image,
/// so they map straight onto the display's rectangle in global points: correct for Retina and multi-display layouts.
final class RemoteScreenInput: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mm.remote.input", qos: .userInteractive)
    private let source = CGEventSource(stateID: .hidSystemState)
    private var displayID: CGDirectDisplayID = CGMainDisplayID()
    private var leftDown = false, rightDown = false
    private var lastPoint = CGPoint.zero

    func setDisplay(_ id: CGDirectDisplayID) { queue.async { self.displayID = id } }

    func handle(_ m: [String: Any]) {
        queue.async { [self] in
            guard let t = m["t"] as? String else { return }
            let flags = Self.flags(m["m"] as? Int ?? 0)
            switch t {
            case "mm":
                let p = point(m); lastPoint = p
                let type: CGEventType = leftDown ? .leftMouseDragged : rightDown ? .rightMouseDragged : .mouseMoved
                post(mouse: type, at: p, button: rightDown ? .right : .left, flags: flags)
            case "md":
                let p = point(m); lastPoint = p
                let right = (m["b"] as? Int) == 2
                post(mouse: .mouseMoved, at: p, button: .left, flags: flags)
                if right { rightDown = true } else { leftDown = true }
                post(mouse: right ? .rightMouseDown : .leftMouseDown, at: p, button: right ? .right : .left,
                     flags: flags, clicks: min(3, max(1, m["c"] as? Int ?? 1)))
            case "mu":
                let p = point(m); lastPoint = p
                let right = (m["b"] as? Int) == 2
                if right { guard rightDown else { return }; rightDown = false } else { guard leftDown else { return }; leftDown = false }
                post(mouse: right ? .rightMouseUp : .leftMouseUp, at: p, button: right ? .right : .left, flags: flags)
            case "sc":
                var dx = (m["dx"] as? Double) ?? 0, dy = (m["dy"] as? Double) ?? 0
                // Viewer sends "content follows finger" deltas; undo that if the Mac uses traditional scrolling.
                if (UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool) == false { dx = -dx; dy = -dy }
                dx = max(-400, min(400, dx)); dy = max(-400, min(400, dy))
                if let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                   wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) {
                    e.location = lastPoint; e.flags = flags; e.post(tap: .cghidEventTap)
                }
            case "txt":
                guard let s = m["s"] as? String, s.count <= 64 else { return }
                if flags.intersection([.maskCommand, .maskControl]).isEmpty { typeText(s, flags: flags) }
            case "k":
                guard let code = m["code"] as? String, let vk = Self.keyCodes[code] else { return }
                let down = (m["d"] as? Int ?? 1) == 1
                if let e = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: down) {
                    e.flags = flags; e.post(tap: .cghidEventTap)
                }
            default: break
            }
        }
    }

    /// Release anything held (called when the viewer leaves) so no button stays stuck down.
    func releaseAll() {
        queue.async { [self] in
            if leftDown { leftDown = false; post(mouse: .leftMouseUp, at: lastPoint, button: .left, flags: []) }
            if rightDown { rightDown = false; post(mouse: .rightMouseUp, at: lastPoint, button: .right, flags: []) }
        }
    }

    // MARK: Helpers

    private func point(_ m: [String: Any]) -> CGPoint {
        let nx = min(1, max(0, (m["x"] as? Double) ?? 0)), ny = min(1, max(0, (m["y"] as? Double) ?? 0))
        let b = CGDisplayBounds(displayID)
        // Keep 1 pt inside the display so the cursor never lands on a neighbouring display's edge.
        return CGPoint(x: b.minX + min(b.width - 1, nx * b.width), y: b.minY + min(b.height - 1, ny * b.height))
    }

    private func post(mouse type: CGEventType, at p: CGPoint, button: CGMouseButton, flags: CGEventFlags, clicks: Int = 1) {
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.flags = flags
        if type == .leftMouseDown || type == .rightMouseDown || type == .leftMouseUp || type == .rightMouseUp {
            e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        }
        e.post(tap: .cghidEventTap)
    }

    private func typeText(_ s: String, flags: CGEventFlags) {
        for ch in s {
            if ch == "\n" || ch == "\r" { tap(36, flags: flags); continue }
            if ch == "\t" { tap(48, flags: flags); continue }
            let u = Array(String(ch).utf16)
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
                e.flags = flags.subtracting([.maskCommand, .maskControl])
                e.post(tap: .cghidEventTap)
            }
        }
    }

    private func tap(_ vk: CGKeyCode, flags: CGEventFlags) {
        for down in [true, false] {
            if let e = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: down) { e.flags = flags; e.post(tap: .cghidEventTap) }
        }
    }

    /// Bitmask from the viewer: shift 1, ctrl 2, alt 4, cmd 8.
    static func flags(_ m: Int) -> CGEventFlags {
        var f: CGEventFlags = []
        if m & 1 != 0 { f.insert(.maskShift) }
        if m & 2 != 0 { f.insert(.maskControl) }
        if m & 4 != 0 { f.insert(.maskAlternate) }
        if m & 8 != 0 { f.insert(.maskCommand) }
        return f
    }

    /// `KeyboardEvent.code` to macOS virtual key code (ANSI layout).
    static let keyCodes: [String: CGKeyCode] = {
        var d: [String: CGKeyCode] = [
            "KeyA": 0, "KeyS": 1, "KeyD": 2, "KeyF": 3, "KeyH": 4, "KeyG": 5, "KeyZ": 6, "KeyX": 7, "KeyC": 8, "KeyV": 9,
            "KeyB": 11, "KeyQ": 12, "KeyW": 13, "KeyE": 14, "KeyR": 15, "KeyY": 16, "KeyT": 17,
            "Digit1": 18, "Digit2": 19, "Digit3": 20, "Digit4": 21, "Digit6": 22, "Digit5": 23, "Equal": 24, "Digit9": 25,
            "Digit7": 26, "Minus": 27, "Digit8": 28, "Digit0": 29, "BracketRight": 30, "KeyO": 31, "KeyU": 32,
            "BracketLeft": 33, "KeyI": 34, "KeyP": 35, "Enter": 36, "KeyL": 37, "KeyJ": 38, "Quote": 39, "KeyK": 40,
            "Semicolon": 41, "Backslash": 42, "Comma": 43, "Slash": 44, "KeyN": 45, "KeyM": 46, "Period": 47,
            "Tab": 48, "Space": 49, "Backquote": 50, "Backspace": 51, "Escape": 53, "NumpadEnter": 76,
            "Delete": 117, "Home": 115, "End": 119, "PageUp": 116, "PageDown": 121,
            "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126,
            "MissionControl": 160,
        ]
        let f: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, k) in f.enumerated() { d["F\(i + 1)"] = k }
        return d
    }()
}
