import Foundation

/// How bad things are right now. Higher = background work gets less.
enum GuardStress: Int, Comparable, Sendable {
    case none, busy, warm, hot, critical
    static func < (a: GuardStress, b: GuardStress) -> Bool { a.rawValue < b.rawValue }
}

/// How much a piece of background work matters to the user right now.
enum GuardImportance: Int, Comparable, Sendable {
    case low            // nobody is waiting for it
    case normal         // started by the app in front, or by one used a moment ago
    case high           // an app the user just left
    static func < (a: GuardImportance, b: GuardImportance) -> Bool { a.rawValue < b.rawValue }

    var weight: Double { self == .low ? 1 : self == .normal ? 2 : 3 }

    /// Never run less than this share of the time, so nothing stalls or times out for good.
    func minDuty(_ stress: GuardStress) -> Double {
        switch self {
        case .low: stress >= .critical ? 0.10 : stress >= .hot ? 0.15 : 0.25
        case .normal: stress >= .critical ? 0.15 : stress >= .hot ? 0.25 : 0.35
        case .high: stress >= .hot ? 0.40 : 0.60
        }
    }
}

/// Pure arithmetic: how many cores background work may use, and how that is shared. No side effects, so it is testable.
enum GuardPolicy {
    struct Demand: Sendable {
        var id: String
        var usage: Double           // cores used now, while held to `duty`
        var duty: Double
        var importance: GuardImportance
        var pausable: Bool
        /// What it would use at full speed.
        var wanted: Double { usage / max(duty, 0.05) }
    }

    /// Share of the whole CPU the Mac should settle at.
    static func target(_ stress: GuardStress, mode: GuardMode) -> Double {
        let cool = mode == .coolQuiet
        return switch stress {
        case .none: 1
        case .busy: cool ? 0.60 : 0.80
        case .warm: cool ? 0.40 : 0.60
        case .hot: cool ? 0.28 : 0.40
        case .critical: 0.20
        }
    }

    /// Cores left for background work after everything that is never slowed has had its share.
    /// `squeeze` (0...1) tightens the target while the Mac stays warm in spite of it.
    static func budget(stress: GuardStress, mode: GuardMode, cores: Int, untouchable: Double, squeeze: Double) -> Double {
        let n = Double(cores)
        let total = target(stress, mode: mode) * n * (1 - 0.5 * min(max(squeeze, 0), 1))
        return max(total - untouchable, 0.06 * n)
    }

    /// Splits `budget` by importance: whoever wants less than their part leaves the rest to the others.
    static func shares(_ demands: [Demand], budget: Double, stress: GuardStress) -> [String: Double] {
        var out: [String: Double] = [:]
        var left = budget
        var open = demands.filter(\.pausable)
        for d in demands where !d.pausable { out[d.id] = 1; left -= d.usage }
        left = max(left, 0)
        while !open.isEmpty {
            let unit = left / open.reduce(0) { $0 + $1.importance.weight }
            let fits = open.filter { $0.wanted <= unit * $0.importance.weight }
            if fits.isEmpty {
                for d in open { out[d.id] = max(unit * d.importance.weight / d.wanted, d.importance.minDuty(stress)) }
                break
            }
            for d in fits { out[d.id] = 1; left -= d.wanted }
            left = max(left, 0)
            let done = Set(fits.map(\.id))
            open.removeAll { done.contains($0.id) }
        }
        return out
    }

    /// Moves toward the goal: quickly down, gently up, and not at all for tiny differences.
    static func step(from now: Double, to goal: Double) -> Double {
        if abs(goal - now) < 0.04 { return now }
        return goal < now ? max(goal, now * 0.5) : min(goal, now * 1.25 + 0.02)
    }

    /// The squeeze after `seconds` more at this stress: grows while heat persists, fades once it is gone.
    static func squeeze(_ s: Double, stress: GuardStress, heldFor: TimeInterval, seconds: TimeInterval) -> Double {
        if stress >= .warm { return heldFor < 30 ? s : min(1, s + seconds / 120) }
        return max(0, s - seconds / 60)
    }
}
