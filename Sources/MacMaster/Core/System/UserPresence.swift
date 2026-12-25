import AppKit
import CoreGraphics

/// Is anybody there to see the screen? One shared answer, so periodic work can pause or slow down while the
/// display sleeps, the screen is locked, another user has the Mac or the Mac is going to sleep.
/// Starts itself on first use. Posts `.userPresenceChanged` on the main thread after every change.
@MainActor
final class UserPresence: NSObject {
    static let shared = UserPresence()

    private(set) var isDisplayAsleep = false
    private(set) var isScreenLocked = false
    /// Fast user switching: somebody else's session is on screen.
    private(set) var isSessionInactive = false
    /// Between "will sleep" and "did wake".
    private(set) var isSystemAsleep = false

    var isAway: Bool { isDisplayAsleep || isScreenLocked || isSessionInactive || isSystemAsleep }

    private override init() {
        super.init()
        readSystemState()
        let ws = NSWorkspace.shared.notificationCenter
        let events: [(Notification.Name, Selector)] = [
            (NSWorkspace.screensDidSleepNotification, #selector(displaySlept)),
            (NSWorkspace.screensDidWakeNotification, #selector(displayWoke)),
            (NSWorkspace.sessionDidResignActiveNotification, #selector(sessionResigned)),
            (NSWorkspace.sessionDidBecomeActiveNotification, #selector(sessionReturned)),
            (NSWorkspace.willSleepNotification, #selector(systemWillSleep)),
            (NSWorkspace.didWakeNotification, #selector(systemWoke)),
        ]
        for (name, selector) in events { ws.addObserver(self, selector: selector, name: name, object: nil) }
        // Distributed notifications are held back while the app is not active unless asked for immediately,
        // and a menu bar app is almost never active.
        let dc = DistributedNotificationCenter.default()
        dc.addObserver(self, selector: #selector(screenLocked), name: .init("com.apple.screenIsLocked"),
                       object: nil, suspensionBehavior: .deliverImmediately)
        dc.addObserver(self, selector: #selector(screenUnlocked), name: .init("com.apple.screenIsUnlocked"),
                       object: nil, suspensionBehavior: .deliverImmediately)
        // Somebody clicking in the app is proof of presence: recover from a notification that never arrived.
        NotificationCenter.default.addObserver(self, selector: #selector(appActivated),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
    }

    private func readSystemState() {
        isDisplayAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        isScreenLocked = (session?["CGSSessionScreenIsLocked"] as? Bool) ?? false
        isSessionInactive = !((session?["kCGSSessionOnConsoleKey"] as? Bool) ?? true)
    }

    /// Reads the lock, display and session state again. A notification can go missing (the app was suspended,
    /// the system was busy), and "away" must never stick: the monitor calls this on its slow away tick.
    func recheck() {
        change {
            readSystemState()
            // A lit display in an unlocked session, a minute of awake time after the sleep notice: the wake
            // notice went missing. (System uptime does not advance while the Mac sleeps.)
            if isSystemAsleep, !isDisplayAsleep, !isScreenLocked, !isSessionInactive,
               ProcessInfo.processInfo.systemUptime - sleepNoticeAt > 60 { isSystemAsleep = false }
        }
    }
    private var sleepNoticeAt: TimeInterval = 0

    private func change(_ body: () -> Void) {
        let before = (isDisplayAsleep, isScreenLocked, isSessionInactive, isSystemAsleep)
        body()
        if before != (isDisplayAsleep, isScreenLocked, isSessionInactive, isSystemAsleep) {
            NotificationCenter.default.post(name: .userPresenceChanged, object: self)
        }
    }

    @objc private func displaySlept() { change { isDisplayAsleep = true } }
    @objc private func displayWoke() { change { isDisplayAsleep = false; isSystemAsleep = false } }
    @objc private func sessionResigned() { change { isSessionInactive = true } }
    @objc private func sessionReturned() { change { isSessionInactive = false } }
    @objc private func systemWillSleep() {
        sleepNoticeAt = ProcessInfo.processInfo.systemUptime
        change { isSystemAsleep = true }
    }
    @objc private func systemWoke() { change { isSystemAsleep = false } }
    @objc private func screenLocked() { change { isScreenLocked = true } }
    @objc private func screenUnlocked() { change { isScreenLocked = false } }
    @objc private func appActivated() { change { isSystemAsleep = false; readSystemState() } }
}

extension Notification.Name {
    /// Posted by `UserPresence.shared` on the main thread when any of its states changes.
    static let userPresenceChanged = Notification.Name("MacMaster.userPresenceChanged")
}
