import Foundation

enum MouseSwipeDirection: Hashable, Sendable {
    case left, right, up, down

    var opposite: MouseSwipeDirection {
        switch self {
        case .left: return .right
        case .right: return .left
        case .up: return .down
        case .down: return .up
        }
    }
    var isHorizontal: Bool { self == .left || self == .right }
    var arrow: String {
        switch self {
        case .left: return "←"
        case .right: return "→"
        case .up: return "↑"
        case .down: return "↓"
        }
    }
}

enum MouseWheel {
    /// Wheel ticks behind one event. macOS scales slow ticks of a normal wheel down to about a tenth of a line
    /// (while still reporting one whole line), so slow turning barely moved the page: count those as a full tick.
    /// High-resolution wheels report no whole line and keep their fractions.
    static func ticks(_ delta: Double, line: Bool) -> Double {
        let size = min(4, line ? max(1, abs(delta)) : abs(delta))
        return delta < 0 ? -size : size
    }
}

/// Speed over the last moments of a drag, in points per second. Falls to zero when the mouse rests.
struct MouseSpeedometer {
    private static let window = 0.08
    private var samples: [(t: Double, dx: Double, dy: Double)] = []

    mutating func add(_ dx: Double, _ dy: Double, at t: Double) {
        samples.removeAll { t - $0.t > Self.window }
        samples.append((t, dx, dy))
    }

    func value(at now: Double) -> (dx: Double, dy: Double) {
        let recent = samples.filter { now - $0.t <= Self.window }
        guard let first = recent.first else { return (0, 0) }
        // The first sample's movement happened before its timestamp: allow one typical report interval for it.
        let span = max(now - first.t + 0.008, 0.016)
        return (recent.reduce(0) { $0 + $1.dx } / span, recent.reduce(0) { $0 + $1.dy } / span)
    }
}

/// Turns the movement of a held button into swipes. One swipe fires once however long it is; pausing briefly
/// or reversing starts the next one. Pure logic, covered by scripts/mouse-selftest.sh.
struct MouseSwipeRecognizer {
    var threshold = 40.0

    private static let rearmPause = 0.15
    private static let flickDistance = 18.0
    private static let flickSpeed = 350.0

    private var x = 0.0, y = 0.0
    private var lastMove = 0.0
    private var fired: MouseSwipeDirection?

    /// Movement before the press counts as a drag.
    mutating func preload(_ dx: Double, _ dy: Double, at t: Double) {
        x += dx; y += dy; lastMove = t
    }

    /// `steps` says whether a direction's action keeps firing every `threshold` points.
    /// `reverses` says whether moving back the other way in the same swipe fires the opposite direction. For Spaces
    /// it doesn't sideways: the hand drifting back after a swipe would switch straight back.
    mutating func move(_ dx: Double, _ dy: Double, at t: Double, steps: (MouseSwipeDirection) -> Bool,
                       reverses: (MouseSwipeDirection) -> Bool = { _ in true }) -> MouseSwipeDirection? {
        if fired != nil, t - lastMove > Self.rearmPause { fired = nil; x = 0; y = 0 }
        lastMove = t
        x += dx; y += dy

        guard let last = fired else {
            let major = max(abs(x), abs(y)), minor = min(abs(x), abs(y))
            // A clear direction fires at the threshold; a diagonal gets a little longer to make up its mind.
            guard major >= threshold, major >= minor * 1.25 || major >= threshold * 1.5 else { return nil }
            return fire(dominant)
        }

        // Same swipe still going: only the fired axis counts, measured from the furthest point reached.
        var along = last.isHorizontal ? x : y
        if last == .left || last == .up { along = -along }
        if along > 0 {
            if steps(last), along >= threshold { return fire(last) }
            if !steps(last) { x = 0; y = 0 }
        } else if !reverses(last) {
            x = 0; y = 0
        } else if -along >= threshold {
            return fire(last.opposite)
        }
        return nil
    }

    /// Button released before anything fired: a fast flick still counts.
    func release(speed: (dx: Double, dy: Double)) -> MouseSwipeDirection? {
        guard fired == nil, max(abs(x), abs(y)) >= Self.flickDistance else { return nil }
        let d = dominant
        let v = d.isHorizontal ? speed.dx : speed.dy
        let forward = d == .left || d == .up ? -v : v
        return forward >= Self.flickSpeed ? d : nil
    }

    private var dominant: MouseSwipeDirection {
        abs(x) > abs(y) ? (x < 0 ? .left : .right) : (y < 0 ? .up : .down)
    }

    private mutating func fire(_ d: MouseSwipeDirection) -> MouseSwipeDirection {
        fired = d; x = 0; y = 0
        return d
    }
}
