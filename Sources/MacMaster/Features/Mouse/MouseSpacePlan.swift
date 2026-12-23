import Foundation

/// Plans Space switches so quick swipes add up. While a switch is still sliding, macOS reports the old Space; reading
/// that would make a second swipe look like it starts from there (an "already at the last one" that isn't, or a retry
/// that switches once too often). Pure, tested in scripts/mouse-selftest.
struct MouseSpacePlan {
    /// A switch animation is over by then.
    static let settle = 1.0

    enum Step: Equatable {
        /// Send one switch; `generation` tells later checks whether a newer switch came after it.
        case send(generation: Int)
        /// Nothing there to go to.
        case atEdge
    }

    private(set) var generation = 0
    private var target: Int?
    private var ids: [UInt64] = []
    private var issuedAt = -Double.infinity

    mutating func request(right: Bool, spaces: MouseSpaceSwipe.Spaces?, now: Double) -> Step {
        guard let spaces, let current = spaces.index else {
            // macOS didn't say where we are: switch and don't judge.
            target = nil
            generation += 1
            return .send(generation: generation)
        }
        let sliding = target != nil && now - issuedAt < Self.settle && ids == spaces.ids
        let from = sliding ? target! : current
        let next = from + (right ? 1 : -1)
        guard spaces.ids.indices.contains(next) else {
            if !sliding { target = nil }
            return .atEdge
        }
        target = next
        ids = spaces.ids
        issuedAt = now
        generation += 1
        return .send(generation: generation)
    }

    /// After a switch had time to finish: try the other shortcut only when no newer switch came, the Space never
    /// moved, and it was meant to.
    func shouldRetry(generation g: Int, startedAt start: UInt64, now spaces: MouseSpaceSwipe.Spaces?) -> Bool {
        guard g == generation, let spaces, let target, ids == spaces.ids, ids.indices.contains(target) else { return false }
        return spaces.current == start && ids[target] != start
    }
}
