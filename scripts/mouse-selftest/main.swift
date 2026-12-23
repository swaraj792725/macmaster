import CoreGraphics
import Foundation
import os

// Stands in for MouseActions.swift so no real action can run.
let mouseSyntheticMagic: Int64 = 0x4D4D_4D4F_5553_4531
enum MouseActionRunner {
    static func run(_ a: MouseAction, button: Int) { fatalError("real action in self-test") }
    static func replayClick(button: Int) { fatalError("real click in self-test") }
}

final class MouseEngine { static let shared = MouseEngine(); func settingsChanged() {} }

var failures = 0
func check(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    print(ok ? "ok    \(name)" : "FAIL  \(name)  \(detail())")
    if !ok { failures += 1 }
}
func wait(_ s: Double) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }

final class Rig {
    var actions: [MouseActionKind] = [], clicks: [Int] = [], frozen: [Bool] = [], heldDown = true, t = 100.0
    let posted = OSAllocatedUnfairLock<[CGEvent]>(uncheckedState: [])
    var events: [CGEvent] { posted.withLockUnchecked { $0 } }
    lazy var core = make()
    let config: MouseConfig
    let swipe: MouseSpaceSwipe
    init(_ c: MouseConfig, swipe: MouseSpaceSwipe? = nil) {
        config = c
        self.swipe = swipe ?? MouseSpaceSwipe(output: .init(post: { _ in }, spaces: { _ in nil }, fallback: { _ in },
                                                            remember: { _, _, _ in }), usable: false, sign: 0)
    }
    private func make() -> MouseTapCore {
        MouseTapCore(config: OSAllocatedUnfairLock(initialState: config), output: .init(
            perform: { [unowned self] a, _ in actions.append(a.kind) },
            replayClick: { [unowned self] b in clicks.append(b) },
            post: { [posted] e in posted.withLockUnchecked { $0.append(e) } },
            freezePointer: { [unowned self] f in frozen.append(f) },
            isButtonDown: { [unowned self] _ in heldDown },
            now: { [unowned self] in t }), spaceSwipe: swipe)
    }
    private func event(_ type: CGEventType, _ b: Int, _ dx: Double = 0, _ dy: Double = 0) -> CGEvent {
        let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: 300, y: 300),
                        mouseButton: CGMouseButton(rawValue: UInt32(b))!)!
        e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(b))
        e.setDoubleValueField(.mouseEventDeltaX, value: dx)
        e.setDoubleValueField(.mouseEventDeltaY, value: dy)
        return e
    }
    func down(_ b: Int) { _ = core.handle(type: .otherMouseDown, event: event(.otherMouseDown, b)) }
    func up(_ b: Int) { _ = core.handle(type: .otherMouseUp, event: event(.otherMouseUp, b)) }
    /// Moves in 8 ms reports at `speed` points per second.
    func move(_ b: Int, _ x: Double, _ y: Double, speed: Double = 600) {
        let n = max(1, Int((hypot(x, y) / (speed * 0.008)).rounded()))
        var sx = 0.0, sy = 0.0
        for i in 1...n {
            t += 0.008
            // Mouse deltas are whole points: send what is due by now.
            let dx = (x * Double(i) / Double(n)).rounded() - sx, dy = (y * Double(i) / Double(n)).rounded() - sy
            sx += dx; sy += dy
            guard dx != 0 || dy != 0 else { continue }
            _ = core.handle(type: .otherMouseDragged, event: event(.otherMouseDragged, b, dx, dy))
        }
    }
}

func config(_ m: MouseButtonMapping, fluid: Bool = false) -> MouseConfig {
    var c = MouseConfig(); c.mappings = [3: m]; c.fluidSpaces = fluid; return c
}
let spaces = config(MouseButtonMapping(click: .back, drag: .spaces))

// Swipes
func swipeRun(_ c: MouseConfig, _ body: (Rig) -> Void) -> Rig { let r = Rig(c); r.down(3); body(r); r.up(3); return r }
var r = swipeRun(spaces) { $0.move(3, -60, 5) }
check(r.actions == [.spaceRight], "60 pt drag left switches Space", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, -700, 10) }
check(r.actions == [.spaceRight], "long drag switches once", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, -60, 0); $0.t += 0.3; $0.move(3, -60, 0) }
check(r.actions == [.spaceRight, .spaceRight], "pause then drag switches again", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, -60, 0); $0.move(3, 60, 0) }
check(r.actions == [.spaceRight], "hand drifting back doesn't undo the switch", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, -60, 0); $0.t += 0.3; $0.move(3, 60, 0) }
check(r.actions == [.spaceRight, .spaceLeft], "pause then swipe back goes back", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, 0, -80); $0.move(3, 0, 80) }
check(r.actions == [.missionControl, .missionControl], "drag up then back down closes Mission Control", "\(r.actions)")
r = swipeRun(spaces) { $0.t += 0.1; $0.move(3, 32, 2, speed: 900) }
check(r.actions == [.spaceLeft], "short fast flick counts", "\(r.actions)")
// Seen on an ASUS MW203: every side-button click became a Space switch.
r = swipeRun(spaces) { $0.move(3, 45, 0, speed: 1500) }
check(r.actions == [.back], "thumb shoving the mouse on a click still clicks", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, 45, 0, speed: 1500); $0.t += 0.05; $0.move(3, 4, 0, speed: 100) }
check(r.actions == [.back], "a shove that trails off still clicks", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, 0, -60, speed: 900) }
check(r.actions == [.back], "clicking while the mouse moves still clicks", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, -150, 0, speed: 2500) }
check(r.actions == [.spaceRight], "a very fast swipe fires", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, 40, 0, speed: 1500); $0.move(3, -60, 0, speed: 500) }
check(r.actions == [.spaceRight], "a shove one way then a swipe the other goes the swipe's way", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, 26, 0, speed: 60) }
check(r.actions.isEmpty, "short slow drag does nothing", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, 12, 0, speed: 300) }
check(r.actions == [.back], "nudged click still clicks", "\(r.actions)")
r = swipeRun(spaces) { _ in }
check(r.actions == [.back], "plain click", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, 0, -80) }
check(r.actions == [.missionControl], "drag up opens Mission Control", "\(r.actions)")
r = swipeRun(spaces) { $0.move(3, 50, -50) }
check(r.actions.count == 1, "diagonal fires exactly once", "\(r.actions)")

// A tap that is enabled but gets nothing
check(MouseTapCore.deaf(tapAgo: 30, hardwareAgo: 2), "a click the tap never saw means it is deaf")
check(!MouseTapCore.deaf(tapAgo: 2.2, hardwareAgo: 2), "a click the tap saw is fine")
check(!MouseTapCore.deaf(tapAgo: 600, hardwareAgo: 600), "nobody using the mouse is fine")
check(!MouseTapCore.deaf(tapAgo: 0.5, hardwareAgo: 1), "a tap made after the last click is fine")

// Custom
var m = MouseButtonMapping(click: .back, drag: .custom)
m.dragUp = MouseAction(.volumeUp); m.dragLeft = MouseAction(.nextTab); m.dragDown = MouseAction(.showDesktop)
r = swipeRun(config(m)) { $0.move(3, 0, -200) }
check(r.actions.count >= 4 && Set(r.actions) == [.volumeUp], "volume keeps stepping", "\(r.actions)")
r = swipeRun(config(m)) { $0.move(3, 0, 200) }
check(r.actions == [.showDesktop], "one-shot action fires once", "\(r.actions)")

// Drag scrolling
let scroll = config(MouseButtonMapping(click: .forward, drag: .scroll))
func pixels(_ es: [CGEvent]) -> Int64 { es.reduce(0) { $0 + $1.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) } }
r = Rig(scroll); r.down(3); r.move(3, 0, 200, speed: 1200)
let dragged = pixels(r.events)
r.up(3); wait(1.6)
let all = r.events
check(r.frozen == [true, false], "pointer frozen and released", "\(r.frozen)")
check(dragged >= 180, "content follows the drag", "\(dragged)")
check(pixels(all) > dragged + 150, "glides after letting go", "\(dragged) → \(pixels(all))")
check(all.last!.getIntegerValueField(.scrollWheelEventMomentumPhase) == 3, "glide ends with an end event")
r = Rig(scroll); r.down(3); r.move(3, 0, 200, speed: 1200); r.t += 0.3
let still = pixels(r.events); r.up(3); wait(0.3)
check(pixels(r.events) == still, "no glide after resting")
r = Rig(scroll); r.down(3); r.move(3, 0, 60); r.heldDown = false; wait(1.2)
check(r.frozen == [true, false], "missed release frees the pointer", "\(r.frozen)")
r = Rig(spaces); r.down(3); r.move(3, -60, 0); r.down(3); r.move(3, -60, 0); r.up(3)
check(r.actions == [.spaceRight, .spaceRight], "missed release doesn't block the next swipe", "\(r.actions)")

// Wheel
check(MouseWheel.ticks(0.1, line: true) == 1 && MouseWheel.ticks(-0.1, line: true) == -1, "slow tick is a full tick")
check(MouseWheel.ticks(0.25, line: false) == 0.25 && MouseWheel.ticks(9, line: true) == 4, "fractions kept, spikes capped")

// Spaces that follow the mouse. The fake Dock obeys the gesture only when `works`, with the given sign.
final class Dock {
    let s = OSAllocatedUnfairLock(initialState: (cur: UInt64(2), fallbacks: 0, saved: [String](), ended: 0))
    let works: Bool, sign: Double
    init(works: Bool, sign: Double) { self.works = works; self.sign = sign }
    lazy var swipe = MouseSpaceSwipe(output: .init(
        post: { [self] e in
            guard e.getIntegerValueField(CGEventField(rawValue: 55)!) == 30,
                  e.getIntegerValueField(CGEventField(rawValue: 132)!) == 4 else { return }
            let p = e.getDoubleValueField(CGEventField(rawValue: 124)!) * sign
            s.withLock { s in
                s.ended += 1
                // The end event is sent twice; a real Dock ignores the second.
                if works, s.ended % 2 == 1 { s.cur = UInt64(max(1, min(3, Int(s.cur) + (p > 0 ? 1 : -1)))) }
            }
        },
        spaces: { [self] _ in .init(ids: [1, 2, 3], current: s.withLock { $0.cur }) },
        fallback: { [self] d in s.withLock { $0.fallbacks += 1; $0.cur = $0.cur + (d == .left ? 1 : 0) - (d == .left ? 0 : 1) } },
        remember: { [self] ok, g, c in s.withLock { $0.saved.append("\(ok) \(g) \(c)") } }), usable: true, sign: 0)
    var cur: UInt64 { s.withLock { $0.cur } }
    func run(_ dx: Double, speed: Double = 900) -> Rig {
        let r = Rig(config(MouseButtonMapping(click: .back, drag: .spaces), fluid: true), swipe: swipe)
        r.down(3); r.move(3, dx, 0, speed: speed); r.up(3)
        return r
    }
}
var d = Dock(works: true, sign: 1)
_ = d.run(-80); wait(1.0)
check(d.cur == 3 && d.s.withLock { $0.fallbacks } == 0, "follow: drag left lands on the next Space", "\(d.cur)")
check(d.s.withLock { $0.saved } == ["true 1.0 true"], "follow: remembered as working", "\(d.s.withLock { $0.saved })")
d = Dock(works: true, sign: 1)
r = d.run(12, speed: 300); wait(0.6)
check(d.cur == 2 && r.actions == [.back], "follow: nudged click still clicks", "\(d.cur) \(r.actions)")
_ = d.run(40, speed: 80); wait(0.6)
check(d.cur == 2, "follow: short slow drag snaps back", "\(d.cur)")
d = Dock(works: true, sign: -1)
_ = d.run(-80); wait(1.0)
check(d.cur == 3, "follow: wrong sign is corrected", "\(d.cur) \(d.s.withLock { ($0.fallbacks, $0.ended, $0.saved) })")
_ = d.run(80); wait(1.0)
check(d.cur == 2 && d.swipe.isUsable, "follow: learned sign is used next", "\(d.cur)")
d = Dock(works: false, sign: 1)
_ = d.run(-80); wait(1.8)
check(d.cur == 3, "follow: unsupported falls back to the shortcut", "\(d.cur)")
_ = d.run(80); wait(1.8)
check(d.cur == 2 && !d.swipe.isUsable, "follow: switched off after both signs failed", "\(d.cur)")
r = d.run(-80)
check(r.actions == [.spaceRight], "follow: then uses the normal switch at once", "\(r.actions)")
// Found not to work on an earlier macOS: an update must not spend the user's first swipes on trying again.
UserDefaults.standard.register(defaults: ["mm.mouse.fluidSpaces.unsupportedOn": "Version 1.0 (Build 1A1)"])
check(!MouseSpaceSwipe(output: .init(post: { _ in }, spaces: { _ in .init(ids: [1, 2], current: 1) }, fallback: { _ in },
                                     remember: { _, _, _ in })).isUsable, "follow: stays off after a macOS update")

// Space switches that come faster than the slide
do {
    var plan = MouseSpacePlan()
    let s3 = MouseSpaceSwipe.Spaces(ids: [1, 2, 3], current: 1)
    check(plan.request(right: true, spaces: s3, now: 0) == .send(generation: 1), "plan: first switch is sent")
    // Still sliding: macOS still says Space 1. Back left goes to 1, not "already at the first".
    check(plan.request(right: false, spaces: s3, now: 0.3) == .send(generation: 2), "plan: back while sliding is sent")
    check(!plan.shouldRetry(generation: 1, startedAt: 1, now: s3), "plan: an older switch is never retried")
    check(!plan.shouldRetry(generation: 2, startedAt: 1, now: s3), "plan: back to where it started needs no retry")
    var p2 = MouseSpacePlan()
    let s2 = MouseSpaceSwipe.Spaces(ids: [1, 2], current: 1)
    _ = p2.request(right: true, spaces: s2, now: 0)
    check(p2.request(right: true, spaces: s2, now: 0.2) == .atEdge, "plan: two rights on two Spaces stop at the edge")
    check(p2.shouldRetry(generation: 1, startedAt: 1, now: s2), "plan: a switch that never moved is retried")
    check(!p2.shouldRetry(generation: 1, startedAt: 1, now: .init(ids: [1, 2], current: 2)), "plan: a switch that moved is not retried")
    var p3 = MouseSpacePlan()
    _ = p3.request(right: true, spaces: s2, now: 0)
    check(p3.request(right: false, spaces: .init(ids: [1, 2], current: 2), now: 5) == .send(generation: 2), "plan: after it settled, the real Space counts")
    check(p3.request(right: false, spaces: .init(ids: [1, 2], current: 1), now: 9) == .atEdge, "plan: at the first Space left is the edge")
    var p4 = MouseSpacePlan()
    check(p4.request(right: true, spaces: nil, now: 0) == .send(generation: 1), "plan: unknown Spaces still switch")
}

// Saved settings
func load(_ j: String) -> MouseConfig { try! JSONDecoder().decode(MouseConfig.self, from: Data(j.utf8)) }
var c = load(#"{"gestureThreshold":170.2,"reverseVertical":true}"#)
check(c.gestureThreshold == 40 && c.reverseVertical && c.mappings == MouseConfig.recommendedMappings, "old settings migrate")
c.gestureThreshold = 75; c.mappings = [:]
let again = try! JSONDecoder().decode(MouseConfig.self, from: JSONEncoder().encode(c))
check(again == c, "current settings survive a round trip")

print(failures == 0 ? "ALL OK" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
