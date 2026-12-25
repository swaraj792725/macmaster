import AppKit
import Carbon.HIToolbox

/// Finds the key that types a character on the keyboard layout in use, so a synthetic ⌘V is really
/// ⌘V on Dvorak, AZERTY, German and other layouts. Reading is safe from any thread; the layout itself
/// is only ever read on the main thread, where the system requires it.
enum KeyLayout {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var table: [Character: UInt16] = [:]
    nonisolated(unsafe) private static var built = false
    nonisolated(unsafe) private static var watching = false

    /// Key code that types `ch` on the current layout (as the system sees it with Command held), or nil
    /// when the layout has no plain key for it. Letters are matched without regard to case.
    static func keyCode(for ch: Character) -> UInt16? {
        ensureBuilt()
        let key = Character(String(ch).lowercased())
        lock.lock(); defer { lock.unlock() }
        return table[key]
    }

    /// Same, with the US key code to fall back on.
    static func keyCode(for ch: Character, or fallback: UInt16) -> UInt16 {
        keyCode(for: ch) ?? fallback
    }

    /// Takes the key code a shortcut has on a US keyboard and returns the key that types the same
    /// character here. Codes for keys that do not type a character (arrows, Return, F-keys) and
    /// characters this layout cannot type with one key come back unchanged.
    static func localized(usKeyCode: UInt16) -> UInt16 {
        guard let ch = usCharacters[usKeyCode] else { return usKeyCode }
        return keyCode(for: ch) ?? usKeyCode
    }

    /// Builds the table now and keeps it current. Call once on the main thread at start-up so the
    /// first lookup from a background thread already has an answer.
    static func warmUp() {
        guard Thread.isMainThread else { DispatchQueue.main.async { warmUp() }; return }
        if !watching {
            watching = true
            DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                object: nil, queue: .main) { _ in rebuild() }
        }
        rebuild()
    }

    private static func ensureBuilt() {
        lock.lock(); let ready = built; lock.unlock()
        guard !ready else { return }
        // Off the main thread the first answer is the fallback; the table is ready for the next call.
        if Thread.isMainThread { warmUp() } else { DispatchQueue.main.async { warmUp() } }
    }

    private static func rebuild() {
        let fresh = readLayout()
        lock.lock()
        table = fresh
        built = true
        lock.unlock()
    }

    /// Main thread only.
    private static func readLayout() -> [Character: UInt16] {
        let sources = [TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                       TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()]
        for case let src? in sources {
            guard let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { continue }
            let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
            let map = data.withUnsafeBytes { raw -> [Character: UInt16] in
                guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return [:] }
                var out: [Character: UInt16] = [:]
                // With Command held first: that is what an app compares a shortcut against
                // ("Dvorak - QWERTY ⌘", Cyrillic and Greek layouts answer in Latin letters there).
                let command = UInt32(cmdKey >> 8) & 0xFF
                for state in [command, 0] {
                    for code in 0..<UInt16(128) where !keypad.contains(code) {
                        var dead: UInt32 = 0
                        var length = 0
                        var chars = [UniChar](repeating: 0, count: 4)
                        let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), state, UInt32(LMGetKbdType()),
                                                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &chars)
                        guard status == noErr, length == 1, let scalar = Unicode.Scalar(chars[0]),
                              scalar.value > 0x20, scalar.value != 0x7F else { continue }
                        let ch = Character(String(Character(scalar)).lowercased())
                        if out[ch] == nil { out[ch] = code }
                    }
                }
                return out
            }
            if !map.isEmpty { return map }
        }
        return [:]
    }

    /// Number pad keys type digits and signs too; a shortcut wants the main block.
    private static let keypad: Set<UInt16> = [65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]

    /// What each key types on a US keyboard.
    private static let usCharacters: [UInt16: Character] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b", 12: "q", 13: "w",
        14: "e", 15: "r", 16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
        26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "o", 32: "u", 33: "[", 34: "i", 35: "p", 37: "l", 38: "j",
        39: "'", 40: "k", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "n", 46: "m", 47: ".", 50: "`",
    ]
}
