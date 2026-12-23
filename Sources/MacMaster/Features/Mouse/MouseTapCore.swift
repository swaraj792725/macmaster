import CoreGraphics
import Foundation
import os

private let mouseLog = Logger(subsystem: "com.macmaster.app", category: "mouse")

// MARK: - Tap core (runs entirely off the main thread)

private let mouseTapCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let core = Unmanaged<MouseTapCore>.fromOpaque(refcon).takeUnretainedValue()
    return core.handle(type: type, event: event)
}

final class MouseTapCore: @unchecked Sendable {
    private let config: OSAllocatedUnfairLock<MouseConfig>
    private let scroller = MouseSmoothScroller()
    private let stats = MouseStatsStore.shared
    private let telemetry = MouseTelemetry.shared
    private let spaceSwipe: MouseSpaceSwipe

    /// Where results go. Replaced by scripts/mouse-selftest so the tests never touch the real system.
    struct Output {
        var perform: (MouseAction, Int) -> Void
        var replayClick: (Int) -> Void
        var post: (CGEvent) -> Void
        var freezePointer: (Bool) -> Void
        var isButtonDown: (Int) -> Bool
        var now: () -> Double

        /// Actions can take a while (they talk to the window server), so they never run on the tap thread:
        /// a slow tap delays every click and scroll, and macOS switches it off.
        private static let queue = DispatchQueue(label: "mm.mouse.actions", qos: .userInteractive)

        static let system = Output(
            perform: { action, button in queue.async { MouseActionRunner.run(action, button: button) } },
            replayClick: { button in queue.async { MouseActionRunner.replayClick(button: button) } },
            post: { $0.post(tap: .cgSessionEventTap) },
            freezePointer: { CGAssociateMouseAndMouseCursorPosition($0 ? 0 : 1) },
            isButtonDown: { b in
                guard let button = CGMouseButton(rawValue: UInt32(b)) else { return false }
                return CGEventSource.buttonState(.hidSystemState, button: button)
            },
            now: { ProcessInfo.processInfo.systemUptime })
    }
    private let out: Output

    // Tap-thread-only state
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private let doneSem = DispatchSemaphore(value: 0)

    private struct ButtonState {
        var mapping = MouseButtonMapping()
        var firedOnDown = false
        var holdFired = false
        /// Moved past the slop with a drag mode set: no click on release.
        var dragging = false
        var totalX = 0.0, totalY = 0.0      // since the press, for the slop test
        var swipe = MouseSwipeRecognizer()
        var speed = MouseSpeedometer()
        var firedDirections: Set<MouseSwipeDirection> = []  // one-shot actions fire once per direction
        /// The Space is following the mouse.
        var followingSpace = false
        var scrollBegan = false
        var remX = 0.0, remY = 0.0          // fractional scroll pixels carried over
        var anchor = CGPoint.zero
        var frozeCursor = false
        var holdTimer: CFRunLoopTimer?
        var pressedAt = 0.0
        /// A drag step ran a discrete action (Space switch, Mission Control, custom): the press was a gesture.
        var dragFired = false
        /// Movement right after the press, held back: pressing a side button with the thumb shoves the mouse, and
        /// a mouse already moving keeps going. Neither is a swipe.
        var joltX = 0.0, joltY = 0.0
        /// Movement after the jolt, until it shows the hand means it.
        var lateX = 0.0, lateY = 0.0
        var settled = false
    }
    private var buttons: [Int: ButtonState] = [:]
    private var pendingClicks: [Int: CFRunLoopTimer] = [:]
    /// Runs while the pointer is frozen, in case the button release never reaches us.
    private var freezeWatchdog: CFRunLoopTimer?

    private var lastWheelTime = 0.0
    private var emaRate = 0.0

    private static let pixelsPerTick = 56.0
    private static let holdDelay = 0.4
    /// Gesture movement in this long after a press is held back (see `ButtonState.joltX`).
    static let pressSettle = 0.07
    /// ...unless it is this far: then it was a real, fast swipe.
    static let settleBreakout = 100.0
    private static let doubleClickWindow = 0.28
    private static let dragSlop = 10.0
    /// A press this short that moved this little is a click, even if the hand nudged the mouse past the slop.
    private static let tapTime = 0.35
    private static let tapMove = 30.0

    init(config: OSAllocatedUnfairLock<MouseConfig>, output: Output = .system, spaceSwipe: MouseSpaceSwipe = .shared) {
        self.config = config
        out = output
        self.spaceSwipe = spaceSwipe
        scroller.post = output.post
    }

    // MARK: Lifecycle

    /// False when the tap's port died or macOS left it disabled. Read off the tap thread: `tap` is only
    /// written before `start` returns and inside `stop`.
    var isHealthy: Bool {
        guard let t = tap else { return false }
        return CFMachPortIsValid(t) && CGEvent.tapIsEnabled(tap: t)
    }

    /// When the tap last saw any event, and when it was made. A tap can be enabled and still get nothing (made
    /// at login before the session was ready, or muted by macOS): `isDeaf` catches that by comparing with the
    /// clicks and scrolls the mouse hardware really sent.
    private let lastSeen = OSAllocatedUnfairLock(initialState: CFAbsoluteTimeGetCurrent())

    var isDeaf: Bool {
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let hardware = types.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
        return Self.deaf(tapAgo: CFAbsoluteTimeGetCurrent() - lastSeen.withLock { $0 }, hardwareAgo: hardware)
    }

    /// Pure rule, tested in scripts/mouse-selftest: the hardware sent a click or scroll recently that the tap
    /// never saw.
    static func deaf(tapAgo: Double, hardwareAgo: Double) -> Bool {
        hardwareAgo < 20 && tapAgo > hardwareAgo + 1.5
    }

    func start() -> Bool {
        let ready = DispatchSemaphore(value: 0)
        let ok = OSAllocatedUnfairLock(initialState: false)
        let th = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            ok.withLock { $0 = installTap() }
            ready.signal()
            if ok.withLock({ $0 }) { CFRunLoopRun() }
            doneSem.signal()
        }
        th.name = "MacMaster.MouseTap"
        th.qualityOfService = .userInteractive
        thread = th
        th.start()
        _ = ready.wait(timeout: .now() + 3)
        if !ok.withLock({ $0 }) {
            _ = doneSem.wait(timeout: .now() + 1)
            thread = nil
            return false
        }
        return true
    }

    func stop() {
        if let rl = runLoop {
            CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue) { [self] in
                for (_, t) in pendingClicks { CFRunLoopTimerInvalidate(t) }
                pendingClicks.removeAll()
                for b in Array(buttons.keys) { abandon(b) }
                if let src = source { CFRunLoopRemoveSource(rl, src, .commonModes); CFRunLoopSourceInvalidate(src) }
                if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
                source = nil
                tap = nil
                CFRunLoopStop(rl)
            }
            CFRunLoopWakeUp(rl)
            _ = doneSem.wait(timeout: .now() + 1.5)
        }
        scroller.shutdown()
        runLoop = nil
        thread = nil
    }

    private static let testDeaf = OSAllocatedUnfairLock(initialState: ProcessInfo.processInfo.environment["MM_TEST_DEAF_TAP"] == "1")

    private func installTap() -> Bool {
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .otherMouseUp,
                                    .otherMouseDragged, .scrollWheel]
        var mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        // Test switch: the first tap is enabled but listens to nothing, like a tap made too early at login.
        if Self.testDeaf.withLock({ let d = $0; $0 = false; return d }) { mask = 0; mouseLog.notice("test: first tap made deaf") }
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                        options: .defaultTap, eventsOfInterest: mask,
                                        callback: mouseTapCallback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        guard let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0) else {
            CFMachPortInvalidate(t)
            return false
        }
        tap = t
        source = src
        lastSeen.withLock { $0 = CFAbsoluteTimeGetCurrent() }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    // MARK: Event handling

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        lastSeen.withLock { $0 = CFAbsoluteTimeGetCurrent() }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            mouseLog.error("mouse tap was disabled by macOS (\(type.rawValue)); re-enabled")
            // A release may have been missed meanwhile: don't leave a gesture (or a frozen pointer) hanging.
            for b in Array(buttons.keys) where !out.isButtonDown(b) { abandon(b) }
            return pass
        default:
            break
        }
        if event.getIntegerValueField(.eventSourceUserData) == mouseSyntheticMagic { return pass }

        switch type {
        case .scrollWheel:
            return handleScroll(event)
        case .leftMouseDown:
            stats.recordClick(button: 0)
            return pass
        case .rightMouseDown:
            stats.recordClick(button: 1)
            return pass
        case .otherMouseDown:
            return handleButtonDown(event)
        case .otherMouseUp:
            return handleButtonUp(event)
        case .otherMouseDragged:
            return handleButtonDrag(event)
        default:
            return pass
        }
    }

    // MARK: Scrolling

    private func handleScroll(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
        let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        if continuous || phase != 0 || momentum != 0 {
            // Trackpad / Magic Mouse: never touched.
            if telemetry.isRecording {
                let py = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
                let px = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
                if py != 0 || px != 0 { telemetry.recordRaw(hypot(py, px), device: "Trackpad / Magic Mouse") }
            }
            return pass
        }

        let cfg = config.withLock { $0 }
        let flags = event.flags

        var dy = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        var dx = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        let line = event.getIntegerValueField(.scrollWheelEventDeltaAxis1) != 0
            || event.getIntegerValueField(.scrollWheelEventDeltaAxis2) != 0
        if dy == 0 { dy = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)) }
        if dx == 0 { dx = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)) }
        if dy == 0 && dx == 0 { return pass }
        telemetry.recordRaw(hypot(dy, dx) * Self.pixelsPerTick, device: "Mouse wheel")

        // ⌘ + scroll → zoom in apps; leave untouched except direction.
        let commandPass = cfg.commandZoomPassthrough && flags.contains(.maskCommand)

        var newFlags = flags
        var swapped = false
        if cfg.shiftHorizontal && flags.contains(.maskShift) && !commandPass {
            swap(&dy, &dx)
            newFlags.remove(.maskShift)
            swapped = true
        }
        if cfg.reverseVertical { dy = -dy }
        if cfg.reverseHorizontal { dx = -dx }
        // When axes were swapped the user's "vertical" intent is now horizontal; direction flags above
        // already apply to the resulting axes.

        var speedFactor = 1.0
        if !commandPass {
            if cfg.optionPrecise && flags.contains(.maskAlternate) {
                speedFactor = cfg.preciseFactor
                newFlags.remove(.maskAlternate)
            } else if cfg.controlFast && flags.contains(.maskControl) {
                speedFactor = cfg.fastFactor
                newFlags.remove(.maskControl)
            }
        }

        if cfg.smoothEnabled && !commandPass {
            // Smooth path: swallow the wheel tick, feed the animator.
            let now = MouseSmoothScroller.now()
            let interval = now - lastWheelTime
            lastWheelTime = now
            let rate = 1 / max(interval, 0.004)
            emaRate = interval > 0.3 ? 0 : (emaRate == 0 ? rate : emaRate * 0.5 + rate * 0.5)
            let t = max(0, min(1, (emaRate - 5) / 30))
            let accel = 1 + cfg.acceleration.gain * (t * t * (3 - 2 * t))

            func px(_ d: Double) -> Double {
                guard d != 0 else { return 0 }
                let ticks = MouseWheel.ticks(d, line: line)
                return ticks * Self.pixelsPerTick * cfg.speed * speedFactor * accel
            }
            if scroller.add(dy: px(dy), dx: px(dx), flags: newFlags,
                            params: .init(tau: cfg.smoothness.tau, inertia: cfg.inertia)) {
                return nil
            }
            // Animator was stalled and has been restarted: let this tick through as a plain scroll.
        }

        writeInPlace(event, swapped: swapped, negY: cfg.reverseVertical, negX: cfg.reverseHorizontal,
                     scale: commandPass ? 1 : speedFactor, flags: newFlags)
        let pts = hypot(Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)),
                        Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)))
        stats.recordScroll(pixels: pts)
        return pass
    }

    /// Rewrite a discrete wheel event (reverse / swap / scale) without smoothing.
    private func writeInPlace(_ e: CGEvent, swapped: Bool, negY: Bool, negX: Bool, scale: Double, flags: CGEventFlags) {
        let line1 = Double(e.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        let line2 = Double(e.getIntegerValueField(.scrollWheelEventDeltaAxis2))
        let pt1 = Double(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
        let pt2 = Double(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
        let fx1 = e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let fx2 = e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        let (l1, l2) = swapped ? (line2, line1) : (line1, line2)
        let (p1, p2) = swapped ? (pt2, pt1) : (pt1, pt2)
        let (f1, f2) = swapped ? (fx2, fx1) : (fx1, fx2)

        func scaled(_ v: Double, _ neg: Bool) -> Double { v * scale * (neg ? -1 : 1) }
        func whole(_ v: Double) -> Int64 {
            let r = Int64(v.rounded())
            return r == 0 && v != 0 ? (v < 0 ? -1 : 1) : r
        }
        e.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: whole(scaled(l1, negY)))
        e.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: whole(scaled(l2, negX)))
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: whole(scaled(p1, negY)))
        e.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: whole(scaled(p2, negX)))
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: scaled(f1, negY))
        e.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: scaled(f2, negX))
        e.flags = flags
    }

    // MARK: Buttons

    private func handleButtonDown(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let b = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        stats.recordClick(button: b)
        telemetry.recordButton(b, down: true)
        let cfg = config.withLock { $0 }
        let mapping = cfg.mappings[b] ?? MouseButtonMapping()
        guard mapping.isManaged else { return Unmanaged.passUnretained(event) }

        if buttons[b] != nil { abandon(b) }   // its release was missed
        scroller.halt()                       // like touching a trackpad: a press stops the glide

        var st = ButtonState()
        st.mapping = mapping
        st.anchor = event.location
        st.pressedAt = out.now()
        st.swipe.threshold = cfg.gestureThreshold
        if mapping.hold.kind != .none {
            st.holdTimer = makeTimer(after: Self.holdDelay) { [weak self] in self?.holdFired(b) }
        }
        let clickIsReplay = mapping.click.kind == .none || mapping.click.kind == .middleClick
        let deferred = mapping.drag != .none || mapping.hold.kind != .none || mapping.doubleClick.kind != .none || clickIsReplay
        if !deferred {
            out.perform(mapping.click, b)
            st.firedOnDown = true
        }
        buttons[b] = st
        return nil
    }

    private func handleButtonDrag(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let b = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        guard var st = buttons[b] else { return Unmanaged.passUnretained(event) }
        let mode = st.mapping.drag
        // The original drag is always suppressed while a managed button is down.
        guard mode != .none, !st.holdFired, !st.firedOnDown else { return nil }
        var dx = event.getDoubleValueField(.mouseEventDeltaX)
        var dy = event.getDoubleValueField(.mouseEventDeltaY)
        let now = out.now()
        if mode == .spaces || mode == .custom, !st.settled {
            if now - st.pressedAt < Self.pressSettle {
                st.joltX += dx; st.joltY += dy
                guard hypot(st.joltX, st.joltY) >= Self.settleBreakout else { buttons[b] = st; return nil }
                dx = st.joltX; dy = st.joltY   // a real, fast swipe: it all counts
            } else {
                st.lateX += dx; st.lateY += dy
                guard hypot(st.lateX, st.lateY) >= Self.dragSlop else { buttons[b] = st; return nil }
                // Still moving the same way: the jolt was the start of the swipe. A shove stops instead.
                let same = st.lateX * st.joltX + st.lateY * st.joltY > 0
                dx = st.lateX + (same ? st.joltX : 0); dy = st.lateY + (same ? st.joltY : 0)
            }
            st.settled = true
        }
        st.totalX += dx; st.totalY += dy
        st.speed.add(dx, dy, at: now)

        if !st.dragging {
            guard hypot(st.totalX, st.totalY) >= Self.dragSlop else {
                // Counts toward the swipe, so the first few points aren't lost.
                st.swipe.preload(dx, dy, at: now)
                buttons[b] = st
                return nil
            }
            st.dragging = true
            if let t = st.holdTimer { CFRunLoopTimerInvalidate(t); st.holdTimer = nil }
            if mode == .scroll || mode == .horizontalScroll {
                // Keep the pointer still so the scroll target stays under it (like grabbing the page).
                out.freezePointer(true)
                st.frozeCursor = true
                startFreezeWatchdog()
            }
        }

        switch mode {
        case .none:
            break
        case .scroll, .horizontalScroll:
            postDragScroll(&st, dx: dx, dy: mode == .horizontalScroll ? 0 : dy, phaseEnd: false)
        case .spaces:
            dragSpaces(&st, dx: dx, dy: dy, now: now, button: b)
        case .custom:
            let m = st.mapping
            if let dir = st.swipe.move(dx, dy, at: now, steps: { m.action($0).kind.stepsWhileDragging }) {
                fireCustom(&st, dir, button: b)
            }
        }
        buttons[b] = st
        return nil
    }

    private func dragSpaces(_ st: inout ButtonState, dx: Double, dy: Double, now: Double, button b: Int) {
        if st.followingSpace {
            spaceSwipe.move(dx)
            return
        }
        // Sideways drags move the Space along with the mouse, like three fingers on a trackpad.
        if st.firedDirections.isEmpty, abs(st.totalX) >= abs(st.totalY) * 1.2,
           config.withLock({ $0.fluidSpaces }), spaceSwipe.isUsable {
            st.followingSpace = true
            st.dragFired = true
            spaceSwipe.begin(at: st.anchor, threshold: st.swipe.threshold)
            spaceSwipe.move(st.totalX)
            return
        }
        if let dir = st.swipe.move(dx, dy, at: now, steps: { _ in false }, reverses: { !$0.isHorizontal }) { fireSpaces(&st, dir, button: b) }
    }

    private func fireSpaces(_ st: inout ButtonState, _ dir: MouseSwipeDirection, button b: Int) {
        let kind: MouseActionKind
        switch dir {
        // Drag left → the Space on the right comes in, like a trackpad swipe.
        case .left: kind = .spaceRight
        case .right: kind = .spaceLeft
        // Dragging back closes what the drag opened (both actions toggle).
        case .up: kind = st.firedDirections.contains(.down) ? .appExpose : .missionControl
        case .down: kind = st.firedDirections.contains(.up) ? .missionControl : .appExpose
        }
        if dir == .up || dir == .down {
            if st.firedDirections.contains(dir.opposite) { st.firedDirections.remove(dir.opposite) }
            else { st.firedDirections.insert(dir) }
        } else {
            st.firedDirections.insert(dir)
        }
        st.dragFired = true
        telemetry.recordGesture(dir, result: kind.title)
        mouseLog.notice("button \(b) drag \(String(describing: dir), privacy: .public): \(kind.title, privacy: .public)")
        out.perform(MouseAction(kind), b)
    }

    private func fireCustom(_ st: inout ButtonState, _ dir: MouseSwipeDirection, button b: Int) {
        let action = st.mapping.action(dir)
        st.dragFired = true
        guard action.kind != .none, action.kind.repeatsWhileDragging || !st.firedDirections.contains(dir) else { return }
        st.firedDirections.insert(dir)
        telemetry.recordGesture(dir, result: action.summary)
        out.perform(action, b)
    }

    // MARK: Cleanup

    /// Ends whatever button `b` was doing without running anything. Used when its release never arrived.
    private func abandon(_ b: Int) {
        guard var st = buttons.removeValue(forKey: b) else { return }
        if let t = st.holdTimer { CFRunLoopTimerInvalidate(t) }
        if st.scrollBegan { postDragScroll(&st, dx: 0, dy: 0, phaseEnd: true) }
        if st.followingSpace { spaceSwipe.cancel() }
        if st.frozeCursor { unfreeze() }
    }

    private func unfreeze() {
        out.freezePointer(false)
        if let t = freezeWatchdog { CFRunLoopTimerInvalidate(t); freezeWatchdog = nil }
    }

    private func startFreezeWatchdog() {
        guard freezeWatchdog == nil else { return }
        let t = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 0.5, 0.5, 0, 0) { [weak self] _ in
            guard let self else { return }
            for (b, st) in self.buttons where st.frozeCursor && !self.out.isButtonDown(b) {
                mouseLog.error("button \(b) release was missed; pointer released")
                self.abandon(b)
            }
        }
        freezeWatchdog = t
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), t, .commonModes)
    }

    /// Grab-and-drag scrolling: pixel-precise, trackpad-like (continuous + phases) scroll events at the press point.
    private func postDragScroll(_ st: inout ButtonState, dx: Double, dy: Double, phaseEnd: Bool) {
        st.remX += dx; st.remY += dy
        let ix = st.remX.rounded(.towardZero), iy = st.remY.rounded(.towardZero)
        st.remX -= ix; st.remY -= iy
        if !phaseEnd && ix == 0 && iy == 0 { return }
        if phaseEnd && !st.scrollBegan { return }
        guard let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                              wheel1: Int32(iy), wheel2: Int32(ix), wheel3: 0) else { return }
        e.setIntegerValueField(.eventSourceUserData, value: mouseSyntheticMagic)
        e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e.setIntegerValueField(.scrollWheelEventScrollPhase, value: phaseEnd ? 4 : (st.scrollBegan ? 2 : 1))
        e.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 0)
        e.location = st.anchor
        out.post(e)
        st.scrollBegan = true
    }

    private func handleButtonUp(_ event: CGEvent) -> Unmanaged<CGEvent>? {
        let b = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        telemetry.recordButton(b, down: false)
        guard var st = buttons[b] else { return Unmanaged.passUnretained(event) }
        buttons[b] = nil
        if let t = st.holdTimer { CFRunLoopTimerInvalidate(t) }
        let now = out.now()
        let speed = st.speed.value(at: now)
        if st.frozeCursor { unfreeze() }
        if st.scrollBegan {
            postDragScroll(&st, dx: 0, dy: 0, phaseEnd: true)
            // Let go while moving → keep gliding, like a trackpad flick.
            if config.withLock({ $0.inertia }), hypot(st.totalX, st.totalY) >= Self.tapMove {
                scroller.fling(vy: st.mapping.drag == .horizontalScroll ? 0 : speed.dy, vx: speed.dx, flags: event.flags)
            }
        }
        if st.followingSpace, now - st.pressedAt < Self.tapTime, hypot(st.totalX, st.totalY) < MouseSpaceSwipe.minFlick {
            // A click that nudged the mouse: the Space snaps back and the click still counts.
            spaceSwipe.cancel()
            st.dragFired = false
        } else if st.followingSpace {
            if let dir = spaceSwipe.end(speed: speed.dx) {
                telemetry.recordGesture(dir, result: (dir == .left ? MouseActionKind.spaceRight : .spaceLeft).title)
            }
            return nil
        }
        if st.firedOnDown || st.holdFired { return nil }
        if st.dragging {
            // A short, fast flick counts even when it didn't cover the full swipe distance.
            if st.mapping.drag == .spaces || st.mapping.drag == .custom, !st.dragFired, let dir = st.swipe.release(speed: speed) {
                if st.mapping.drag == .spaces { fireSpaces(&st, dir, button: b) } else { fireCustom(&st, dir, button: b) }
                return nil
            }
            if !st.dragFired, st.mapping.drag == .spaces || st.mapping.drag == .custom { mouseLog.notice("button \(b) drag too short or slow for a gesture (\(Int(st.totalX)), \(Int(st.totalY)))") }
            let quick = now - st.pressedAt < Self.tapTime
            guard !st.dragFired, quick, hypot(st.totalX, st.totalY) < Self.tapMove else { return nil }
        }

        let m = st.mapping
        if m.doubleClick.kind != .none {
            if let pending = pendingClicks[b] {
                CFRunLoopTimerInvalidate(pending)
                pendingClicks[b] = nil
                out.perform(m.doubleClick, b)
            } else {
                pendingClicks[b] = makeTimer(after: Self.doubleClickWindow) { [weak self] in
                    self?.pendingClicks[b] = nil
                    self?.runClick(m.click, button: b)
                }
            }
        } else {
            runClick(m.click, button: b)
        }
        return nil
    }

    private func holdFired(_ b: Int) {
        guard var st = buttons[b], !st.dragging, !st.holdFired else { return }
        st.holdFired = true
        st.holdTimer = nil
        buttons[b] = st
        out.perform(st.mapping.hold, b)
    }

    private func runClick(_ action: MouseAction, button: Int) {
        switch action.kind {
        case .none, .middleClick: out.replayClick(action.kind == .middleClick ? 2 : button)
        default: out.perform(action, button)
        }
    }

    private func makeTimer(after delay: TimeInterval, _ block: @escaping () -> Void) -> CFRunLoopTimer? {
        guard let t = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + delay, 0, 0, 0,
                                                      { _ in block() }) else { return nil }
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), t, .commonModes)
        return t
    }
}
