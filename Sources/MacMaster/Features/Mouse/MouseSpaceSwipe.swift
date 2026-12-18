import ColorSync
import CoreGraphics
import Foundation
import os

private let swipeLog = Logger(subsystem: "com.macmaster.app", category: "mouse")

/// Slides the current Space along with the mouse by sending the Dock the same gesture events a trackpad's
/// three-finger swipe produces.
///
/// Those events are undocumented, so every finished swipe is checked: if the Space didn't change although there
/// was one to go to, the normal shortcut finishes the job. Until a swipe has worked once, a miss also flips the
/// direction sign (it isn't documented either); if neither works this stays off until the user switches the option on again. A macOS update doesn't reset that: the
/// first swipes after it would seem to do nothing while it is tried.
final class MouseSpaceSwipe: @unchecked Sendable {
    static let shared = MouseSpaceSwipe()

    /// The Spaces of one display, in order.
    struct Spaces: Equatable { var ids: [UInt64]; var current: UInt64
        var index: Int? { ids.firstIndex(of: current) }
    }

    struct Output {
        var post: (CGEvent) -> Void
        var spaces: (CGPoint) -> Spaces?
        var fallback: (MouseSwipeDirection) -> Void
        /// Saves what was learned: whether it works here, and the direction sign.
        var remember: (_ usable: Bool, _ sign: Double, _ confirmed: Bool) -> Void

        static let system = Output(
            post: { $0.post(tap: .cgSessionEventTap) },
            spaces: MouseSpaceSwipe.readSpaces,
            fallback: { MouseActionRunner.run(MouseAction($0 == .left ? .spaceRight : .spaceLeft), button: 0) },
            // On main: writing defaults off-main posts didChangeNotification on that thread.
            remember: { ok, sign, confirmed in
                DispatchQueue.main.async {
                    let d = UserDefaults.standard
                    d.set(ok ? "" : osVersion, forKey: offKey)
                    d.set(confirmed ? sign : 0, forKey: signKey)
                }
            })
    }

    private static let offKey = "mm.mouse.fluidSpaces.unsupportedOn"
    private static let signKey = "mm.mouse.fluidSpaces.sign"
    private static let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
    /// One Space takes this many swipe distances of mouse travel.
    private static let travelPerSpace = 7.0
    private static let checkInterval = 0.05
    /// Longer than the slowest switch animation, so a late switch is never done twice.
    private static let checkFor = 1.4
    /// A swipe shorter than this is a nudged click, not a flick.
    static let minFlick = 18.0

    private enum Phase: Int64 { case began = 1, changed = 2, ended = 4, cancelled = 8 }

    private let out: Output
    private let queue = DispatchQueue(label: "mm.mouse.spaces", qos: .userInteractive)
    private let usable: OSAllocatedUnfairLock<Bool>
    private let generation = OSAllocatedUnfairLock(initialState: 0)
    /// +1: dragging left is positive progress.
    private let sign: OSAllocatedUnfairLock<Double>

    // Tap thread only
    private var travel = 0.0, perSpace = 280.0
    private var point = CGPoint.zero
    private var active = false
    private var gestureSign = 1.0
    // `queue` only
    private var before: Spaces?
    private var misses = 0
    private var confirmed: Bool
    private var pending: (start: Spaces, at: Double)?

    /// `sign` is the remembered direction sign, 0 when none was confirmed yet.
    init(output: Output = .system, usable: Bool? = nil, sign: Double? = nil) {
        out = output
        let saved = sign ?? UserDefaults.standard.double(forKey: Self.signKey)
        confirmed = saved != 0
        self.sign = OSAllocatedUnfairLock(initialState: saved < 0 ? -1 : 1)
        // Without the list of Spaces a swipe can't be checked, so it isn't attempted.
        self.usable = OSAllocatedUnfairLock(
            initialState: (usable ?? (UserDefaults.standard.string(forKey: Self.offKey) ?? "").isEmpty)
                && output.spaces(.zero) != nil)
    }

    var isUsable: Bool { usable.withLock { $0 } }

    /// The user switched the option on again: give it another chance.
    func retry() {
        guard out.spaces(.zero) != nil else { return }
        usable.withLock { $0 = true }
        queue.async { [self] in
            misses = 0
            out.remember(true, sign.withLock { $0 }, confirmed)
        }
    }

    // MARK: Gesture (tap thread)

    func begin(at p: CGPoint, threshold: Double) {
        generation.withLock { $0 += 1 }
        travel = 0
        perSpace = threshold * Self.travelPerSpace
        point = p
        active = true
        gestureSign = sign.withLock { $0 }
        queue.async { [self] in
            before = out.spaces(p)
            // Swiping again because nothing happened: that was a miss too.
            if let last = pending, let now = before, now.current == last.start.current,
               ProcessInfo.processInfo.systemUptime - last.at > 0.6 { miss() }
            pending = nil
        }
        send(.began, speed: 0)
    }

    func move(_ dx: Double) {
        guard active else { return }
        // Never further than the neighbouring Space: one drag, one Space.
        travel = max(-perSpace, min(perSpace, travel + dx))
        send(.changed, speed: 0)
    }

    /// Returns the direction when the swipe went far or fast enough to switch, nil when it snaps back.
    @discardableResult
    func end(speed: Double) -> MouseSwipeDirection? {
        guard active else { return nil }
        active = false
        let sameWay = speed * travel > 0
        let far = abs(travel) >= perSpace * 0.4 && (sameWay || abs(speed) < 250)
        let flick = sameWay && abs(speed) >= 250 && abs(travel) >= Self.minFlick
        guard far || flick else { finish(.cancelled, speed: 0); return nil }
        let dir: MouseSwipeDirection = travel < 0 ? .left : .right
        finish(.ended, speed: (travel < 0 ? -1 : 1) * max(abs(speed) / perSpace, 2.5))
        verify(dir)
        return dir
    }

    func cancel() {
        guard active else { return }
        active = false
        finish(.cancelled, speed: 0)
    }

    private func finish(_ phase: Phase, speed: Double) {
        send(phase, speed: speed)
        // The Dock can miss an end event under load and leave the Space half way, so it is sent once more.
        let mine = generation.withLock { $0 }
        let progress = -travel / perSpace * gestureSign, exit = -speed * gestureSign
        queue.asyncAfter(deadline: .now() + 0.25) { [self] in
            guard generation.withLock({ $0 }) == mine else { return }
            Self.events(phase, progress: progress, speed: exit).forEach(out.post)
        }
    }

    private func send(_ phase: Phase, speed: Double) {
        Self.events(phase, progress: -travel / perSpace * gestureSign, speed: -speed * gestureSign).forEach(out.post)
    }

    // MARK: Check (queue)

    private func verify(_ dir: MouseSwipeDirection) {
        let mine = generation.withLock { $0 }
        let p = point
        queue.async { [self] in
            guard let start = before, let i = start.index else { return }
            let target = dir == .left ? i + 1 : i - 1
            guard start.ids.indices.contains(target) else { return }   // already at the last Space
            pending = (start, ProcessInfo.processInfo.systemUptime)
            check(dir, start: start, expected: start.ids[target], point: p, generation: mine,
                  deadline: DispatchTime.now() + Self.checkFor)
        }
    }

    private func check(_ dir: MouseSwipeDirection, start: Spaces, expected: UInt64, point p: CGPoint,
                       generation mine: Int, deadline: DispatchTime) {
        // A new swipe started meanwhile: this one can't be judged any more.
        guard generation.withLock({ $0 }) == mine, let now = out.spaces(p) else { return }
        if now.current == expected {
            pending = nil
            misses = 0
            if !confirmed {
                confirmed = true
                out.remember(true, sign.withLock { $0 }, true)
            }
            return
        }
        if now.current == start.current, DispatchTime.now() < deadline {
            queue.asyncAfter(deadline: .now() + Self.checkInterval) { [self] in
                check(dir, start: start, expected: expected, point: p, generation: mine, deadline: deadline)
            }
            return
        }
        pending = nil
        miss()
        if now.current == start.current {
            out.fallback(dir)
        } else if let was = start.index, let at = now.index, let want = start.ids.firstIndex(of: expected),
                  (at - was) * (want - was) < 0 {
            // Went the wrong way: back, and on to where the user wanted to go.
            for _ in 0..<abs(want - at) { out.fallback(dir) }
        }
    }

    private func miss() {
        misses += 1
        swipeLog.error("Space did not follow the swipe (miss \(self.misses))")
        if !confirmed { sign.withLock { $0 = -$0 } }
        // Unproven: both signs were tried. Proven before: allow for a busy Mac.
        guard misses >= (confirmed ? 4 : 2) else { return }
        usable.withLock { $0 = false }
        out.remember(false, sign.withLock { $0 }, confirmed)
        swipeLog.error("Spaces that follow the mouse are not supported here; using the normal switch")
    }

    // MARK: Events

    /// Field numbers of the private gesture events, as seen in events from a real trackpad.
    private enum Field {
        static let type = 55, magic = 41, hidType = 110, scrollY = 119, motion = 123, progress = 124
        static let velocityX = 129, velocityY = 130, phase = 132, phase2 = 134, progressBits = 135
        static let zoomDelta = 139, motion2 = 165
    }

    private static func events(_ phase: Phase, progress: Double, speed: Double) -> [CGEvent] {
        guard let swipe = CGEvent(source: nil), let gesture = CGEvent(source: nil) else { return [] }
        func set(_ e: CGEvent, _ f: Int, _ v: Double) {
            if let field = CGEventField(rawValue: UInt32(f)) { e.setDoubleValueField(field, value: v) }
        }
        func setInt(_ e: CGEvent, _ f: Int, _ v: Int64) {
            if let field = CGEventField(rawValue: UInt32(f)) { e.setIntegerValueField(field, value: v) }
        }
        let horizontal = 1.0, tiny = Double(Float.leastNonzeroMagnitude)
        setInt(swipe, Field.type, 30)                 // Dock control
        setInt(swipe, Field.hidType, 23)              // Dock swipe
        setInt(swipe, Field.magic, 33231)
        setInt(swipe, Field.phase, phase.rawValue)
        setInt(swipe, Field.phase2, phase.rawValue)
        set(swipe, Field.progress, progress)
        setInt(swipe, Field.progressBits, Int64(Float(progress).bitPattern))
        set(swipe, Field.scrollY, tiny)
        set(swipe, Field.zoomDelta, tiny)
        set(swipe, Field.motion, horizontal)
        set(swipe, Field.motion2, horizontal)
        if phase == .ended || phase == .cancelled {
            set(swipe, Field.velocityX, speed)
            set(swipe, Field.velocityY, speed)
        }
        setInt(gesture, Field.type, 29)
        setInt(gesture, Field.magic, 33231)
        for e in [swipe, gesture] { e.setIntegerValueField(.eventSourceUserData, value: mouseSyntheticMagic) }
        return [swipe, gesture]
    }

    // MARK: Spaces

    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias CopySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private static func sym<T>(_ name: String, _: T.Type) -> T? {
        guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let s = dlsym(h, name) else { return nil }
        return unsafeBitCast(s, to: T.self)
    }
    private static let connection = sym("CGSMainConnectionID", ConnectionFn.self)
    private static let copySpaces = sym("CGSCopyManagedDisplaySpaces", CopySpacesFn.self)

    /// The Spaces on the display under `p`. Nil when macOS doesn't tell.
    static func readSpaces(at p: CGPoint) -> Spaces? {
        guard let connection, let copySpaces,
              let all = copySpaces(connection())?.takeRetainedValue() as? [[String: Any]], !all.isEmpty else { return nil }
        var display = CGMainDisplayID(), count: UInt32 = 0
        _ = CGGetDisplaysWithPoint(p, 1, &display, &count)
        let uuid = CGDisplayCreateUUIDFromDisplayID(display)
            .map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
        let entry = all.first { ($0["Display Identifier"] as? String) == uuid }
            ?? all.first { ($0["Display Identifier"] as? String) == "Main" }
            ?? (all.count == 1 ? all[0] : nil)
        func id(_ d: [String: Any]) -> UInt64? { (d["id64"] as? NSNumber ?? d["ManagedSpaceID"] as? NSNumber)?.uint64Value }
        guard let entry, let current = (entry["Current Space"] as? [String: Any]).flatMap(id),
              let list = entry["Spaces"] as? [[String: Any]] else { return nil }
        return Spaces(ids: list.compactMap(id), current: current)
    }
}
