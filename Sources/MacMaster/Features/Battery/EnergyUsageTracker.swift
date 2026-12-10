import SwiftUI
import AppKit

/// Accumulates per-app CPU time (a proxy for energy) while the Mac runs on battery, per day, for 7 days.
/// No process spawning: it reads `SystemMonitor.processes` (proc_pid_rusage, already sampled for the UI)
/// once a minute, and only holds the monitor's low-rate background process sampling while unplugged.
@Observable
@MainActor
final class EnergyUsageTracker {
    static let shared = EnergyUsageTracker()

    private struct Days: Codable {
        var days: [String: [String: Double]] = [:]   // yyyy-MM-dd -> app key -> core-seconds
        var names: [String: String] = [:]            // app key -> display name
    }

    private static let file = "energy-usage.json"
    private static let interval: TimeInterval = 60
    @ObservationIgnored private var store = Store.load(Days.self, from: file) ?? Days()
    private(set) var revision = 0

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var holding = false
    @ObservationIgnored private var lastSample: Date?
    @ObservationIgnored private var saveItem: DispatchWorkItem?
    @ObservationIgnored private var keyCache: [pid_t: (name: String, key: String, label: String)] = [:]

    private init() {}

    // MARK: lifecycle

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        setHolding(false)
        saveNow()
    }

    private func setHolding(_ on: Bool) {
        guard on != holding else { return }
        holding = on
        if on { SystemMonitor.shared.requestProcesses(background: true) }
        else { SystemMonitor.shared.releaseProcesses(background: true) }
    }

    // MARK: sampling

    private func tick() {
        let r = BatteryMonitor.shared.reading
        let onBattery = r.isPresent && !r.isPluggedIn && !r.isCharging
        setHolding(onBattery)
        guard onBattery else { lastSample = nil; return }
        let now = Date()
        defer { lastSample = now }
        guard let last = lastSample else { return }
        let dt = now.timeIntervalSince(last)
        // A gap well past the interval means sleep or a stall: nothing was measured, so count nothing.
        guard dt > 0, dt <= Self.interval * 2.5 else { return }
        let sys = SystemMonitor.shared
        guard now.timeIntervalSince(sys.lastUpdate) < 30 else { return }

        let day = AppUsageTracker.key(now)
        var live = Set<pid_t>()
        for p in sys.processes {
            live.insert(p.pid)
            guard p.cpu >= 0.005 else { continue }
            let g = group(for: p)
            store.days[day, default: [:]][g.key, default: 0] += p.cpu * dt
            if store.names[g.key] != g.label { store.names[g.key] = g.label }
        }
        if keyCache.count > live.count + 64 { keyCache = keyCache.filter { live.contains($0.key) } }
        prune()
        revision += 1
        scheduleSave()
    }

    /// Helpers fold into their outermost .app bundle (Claude Helper (Renderer) -> Claude); others group by name.
    private func group(for p: ProcessSample) -> (key: String, label: String) {
        if let c = keyCache[p.pid], c.name == p.name { return (c.key, c.label) }
        var key = "proc:" + p.name, label = p.name
        if let path = ProcessReader.path(of: p.pid), let r = path.range(of: ".app/") {
            let appPath = String(path[..<r.lowerBound]) + ".app"
            key = "app:" + appPath
            label = ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension
        }
        keyCache[p.pid] = (p.name, key, label)
        return (key, label)
    }

    private func prune() {
        let keep = Set((0..<7).compactMap { Calendar.current.date(byAdding: .day, value: -$0, to: Date()) }.map(AppUsageTracker.key))
        guard store.days.keys.contains(where: { !keep.contains($0) }) else { return }
        store.days = store.days.filter { keep.contains($0.key) }
        let used = Set(store.days.values.flatMap(\.keys))
        store.names = store.names.filter { used.contains($0.key) }
    }

    private func scheduleSave() {
        guard saveItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveNow() }
        }
        saveItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: item)
    }

    private func saveNow() {
        saveItem?.cancel(); saveItem = nil
        let snapshot = store
        DispatchQueue.global(qos: .utility).async { Store.save(snapshot, to: Self.file) }
    }

    // MARK: queries

    struct Row: Identifiable {
        let id: String
        let name: String
        let coreSeconds: Double
        let share: Double
        var appPath: String? { id.hasPrefix("app:") ? String(id.dropFirst(4)) : nil }
    }

    /// Top apps over the last `days` days (1 = today), largest first, with share of the total.
    func top(days: Int, limit: Int = 5) -> (rows: [Row], total: Double) {
        _ = revision
        var sum: [String: Double] = [:]
        for ago in 0..<days {
            let d = Calendar.current.date(byAdding: .day, value: -ago, to: Date()) ?? Date()
            for (k, v) in store.days[AppUsageTracker.key(d)] ?? [:] { sum[k, default: 0] += v }
        }
        let total = sum.values.reduce(0, +)
        let rows = sum.map { Row(id: $0.key, name: store.names[$0.key] ?? $0.key, coreSeconds: $0.value,
                                 share: total > 0 ? $0.value / total : 0) }
            .sorted { $0.coreSeconds > $1.coreSeconds }
        return (Array(rows.prefix(limit)), total)
    }
}
