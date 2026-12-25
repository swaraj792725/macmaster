import AppKit
import IOKit.ps
import Observation

/// One point in the rolling metrics history.
struct MetricPoint: Identifiable {
    let date: Date
    let cpu: Double
    let memory: Double
    let gpu: Double
    let netDown: Double
    let netUp: Double
    let diskRead: Double
    let diskWrite: Double
    let cpuTemp: Double?
    var id: Date { date }
}

/// Shared live system metrics. Single sampler for the whole app — features read
/// from here instead of polling hardware themselves.
@Observable
@MainActor
final class SystemMonitor {
    static let shared = SystemMonitor()

    private(set) var cpu = CPUReading(total: 0, user: 0, system: 0, perCore: [], loadAverage: (0, 0, 0))
    private(set) var memory = MemoryReader.read()
    private(set) var disk = DiskReading(total: 0, available: 0, readRate: 0, writeRate: 0)
    private(set) var network = NetworkReading(downRate: 0, upRate: 0, totalDown: 0, totalUp: 0)
    /// GPU load 0…1. Reading it marks it as wanted: with no reader, window or popover it is sampled only every 10 s.
    var gpu: Double {
        gpuAskedAt = Self.uptime
        return gpuLoad
    }
    private var gpuLoad: Double = 0
    private(set) var thermal = ThermalReading(sensors: [], state: .nominal)
    private(set) var processes: [ProcessSample] = []
    private(set) var history: [MetricPoint] = []
    private(set) var lastUpdate = Date()

    /// Seconds between samples while someone is there. While the user is away (`UserPresence.isAway`) sampling
    /// slows to at least 10 s, unless an on-screen view holds processes.
    var interval: TimeInterval = 2 { didSet { restart() } }
    /// The history covers this many seconds at every refresh interval; charts and "last 5 min" labels rely on it.
    static let historyWindow: TimeInterval = 300
    /// History length in samples for the current interval (300 at 1 s, 150 at 2 s, 60 at 5 s).
    var historyLimit: Int { max(30, Int((Self.historyWindow / max(interval, 0.5)).rounded(.up))) }
    /// Process sampling costs more; consumers opt in by incrementing.
    @ObservationIgnored private var processDemand = 0

    private static let awayInterval: TimeInterval = 10
    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    @ObservationIgnored private var lastSampleAt = -TimeInterval.infinity
    @ObservationIgnored private var lastProcessRead = -TimeInterval.infinity
    @ObservationIgnored private var lastThermalRead = -TimeInterval.infinity
    @ObservationIgnored private var lastGPURead = -TimeInterval.infinity
    @ObservationIgnored private var gpuAskedAt = -TimeInterval.infinity
    @ObservationIgnored private var presenceObserver: NSObjectProtocol?

    @ObservationIgnored private let cpuReader = CPUReader()
    @ObservationIgnored private let diskReader = DiskReader()
    @ObservationIgnored private let netReader = NetworkReader()
    @ObservationIgnored private let procReader = ProcessReader()
    @ObservationIgnored private let queue = DispatchQueue(label: "macmaster.monitor", qos: .utility)
    @ObservationIgnored private var timer: Timer?
    /// A read still running (slow sensor, stalled sysctl): skip ticks instead of queueing more behind it.
    @ObservationIgnored private var sampling = false

    private init() {}

    func start() {
        if presenceObserver == nil {
            presenceObserver = NotificationCenter.default.addObserver(
                forName: .userPresenceChanged, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.presenceChanged() }
            }
        }
        guard timer == nil else { return }
        sample()
        restart()
    }

    private var effectiveInterval: TimeInterval {
        UserPresence.shared.isAway && processDemand == 0 ? max(interval, Self.awayInterval) : interval
    }

    private func retime() {
        guard let timer, timer.timeInterval != effectiveInterval else { return }
        restart()
    }

    private func presenceChanged() {
        retime()
        // Back again: do not leave old numbers on screen until the next tick.
        if !UserPresence.shared.isAway, timer != nil, Self.uptime - lastSampleAt > 1 { sample() }
    }

    private func restart() {
        timer?.invalidate()
        let every = effectiveInterval
        let t = Timer(timeInterval: every, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
        t.tolerance = every * 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Call from `onAppear` / services needing per-process data; balance with `releaseProcesses()`.
    /// `background` holders (health, auto-optimize) only need a sample every ~10 s; on-screen views get every tick.
    /// An on-screen holder also gets fresh temperatures at once and at the faster rate.
    func requestProcesses(background: Bool = false) {
        if background { backgroundProcessDemand += 1; return }
        processDemand += 1
        guard processDemand == 1, timer != nil else { return }
        retime()
        lastThermalRead = Self.uptime
        queue.async {
            let th = ThermalReader.shared.read()
            DispatchQueue.main.async { self.thermal = th }
        }
    }
    func releaseProcesses(background: Bool = false) {
        if background { backgroundProcessDemand = max(0, backgroundProcessDemand - 1) }
        else { processDemand = max(0, processDemand - 1); retime() }
    }
    @ObservationIgnored private var backgroundProcessDemand = 0

    private func sample() {
        guard !sampling else { return }
        sampling = true
        // Costs nothing extra (this tick runs anyway) and heals a missed unlock or wake notice within one tick.
        if UserPresence.shared.isAway { UserPresence.shared.recheck() }
        let now = Self.uptime
        lastSampleAt = now
        let away = UserPresence.shared.isAway
        let step = effectiveInterval
        // Timers fire a little early or late: due when the nearest tick to the period has arrived.
        func due(_ last: TimeInterval, every period: TimeInterval) -> Bool { now - last >= period - step / 2 }
        let watched = processDemand > 0 || (!away && Self.windowVisible)
        let wantProcs = processDemand > 0
            || (backgroundProcessDemand > 0 && due(lastProcessRead, every: away ? Self.awayInterval : 5 * interval))
        // Sensors are the most expensive read: every other tick while watched, every ~30 s otherwise.
        let wantThermal = due(lastThermalRead, every: watched ? 2 * interval : away ? 30 : 15 * interval)
        let wantGPU = watched || (!away && now - gpuAskedAt < max(6, 3 * interval)) || due(lastGPURead, every: 10)
        if wantProcs { lastProcessRead = now }
        if wantThermal { lastThermalRead = now }
        if wantGPU { lastGPURead = now }
        queue.async { [cpuReader, diskReader, netReader, procReader] in
            let c = cpuReader.read()
            let m = MemoryReader.read()
            let d = diskReader.read()
            let n = netReader.read()
            let g = wantGPU ? GPUReader.utilization() ?? 0 : nil
            let th = wantThermal ? ThermalReader.shared.read() : nil
            let p = wantProcs ? procReader.read() : nil
            DispatchQueue.main.async {
                self.sampling = false
                self.apply(cpu: c, mem: m, disk: d, net: n, gpu: g, thermal: th, procs: p)
            }
        }
    }

    private func apply(cpu c: CPUReading, mem: MemoryReading, disk d: DiskReading, net n: NetworkReading,
                       gpu g: Double?, thermal th: ThermalReading?, procs: [ProcessSample]?) {
        cpu = c; memory = mem; disk = d; network = n
        if let g { gpuLoad = g }
        if let th { thermal = th }
        if let procs { processes = procs }
        lastUpdate = Date()
        history.append(MetricPoint(date: lastUpdate, cpu: c.total, memory: mem.usedFraction, gpu: gpuLoad,
                                   netDown: n.downRate, netUp: n.upRate, diskRead: d.readRate,
                                   diskWrite: d.writeRate, cpuTemp: thermal.cpu))
        let limit = historyLimit
        if history.count > limit { history.removeFirst(history.count - limit) }
        // Samples are sparser while away: cap the age too, so charts still cover the stretch their labels name.
        let oldest = lastUpdate.addingTimeInterval(-Self.historyWindow)
        if let keep = history.firstIndex(where: { $0.date >= oldest }), keep > 0 { history.removeFirst(keep) }
    }

    /// Any sizeable on-screen window of ours (main window, settings). Menu bar items alone don't count.
    static var windowVisible: Bool {
        NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && $0.frame.width > 400 }
    }

    var topCPU: [ProcessSample] { Array(processes.sorted { $0.cpu > $1.cpu }.prefix(8)) }
    var topMemory: [ProcessSample] { Array(processes.sorted { $0.memory > $1.memory }.prefix(8)) }
}

/// Battery history point, persisted.
struct BatteryPoint: Codable, Identifiable, Sendable {
    let date: Date
    let percent: Double
    let isCharging: Bool
    let watts: Double
    let temperature: Double?
    /// Nil in history saved before this field existed.
    var isPluggedIn: Bool? = nil
    var id: Date { date }
}

@Observable
@MainActor
final class BatteryMonitor {
    private nonisolated static let saveQueue = DispatchQueue(label: "macmaster.battery.save", qos: .utility)
    static let shared = BatteryMonitor()

    private(set) var reading = BatteryReader.read()
    /// Up to 7 days at 1-minute resolution.
    private(set) var history: [BatteryPoint] = Store.load([BatteryPoint].self, from: "battery-history.json") ?? []
    @ObservationIgnored private var fastTimer: Timer?
    @ObservationIgnored private var historyTimer: Timer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var powerSource: CFRunLoopSource?
    @ObservationIgnored private var unsaved = false
    @ObservationIgnored private var lastSaved = Date()
    /// The history is a week of points (hundreds of KB): write it rarely, and flush before sleep and quit.
    private static let saveEvery: TimeInterval = 600

    private init() {}

    func start() {
        guard fastTimer == nil else { return }
        refresh()
        scheduleFastTimer()
        // The charge limit explains "plugged in, not charging", so read it up front and keep it current
        // (it can also change in System Settings).
        let slow = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.record()
                if !UserPresence.shared.isAway { await BatteryChargeLimiter.shared.refresh() }
            }
        }
        slow.tolerance = 6
        historyTimer = slow

        // Plugging in or out shows at once, also while the slow timer is running.
        if let source = IOPSNotificationCreateRunLoopSource({ _ in
            Task { @MainActor in BatteryMonitor.shared.refresh() }
        }, nil)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerSource = source
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: .userPresenceChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.presenceChanged() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        })

        record()
        Task { await BatteryChargeLimiter.shared.refresh() }
    }

    private func scheduleFastTimer() {
        let every: TimeInterval = UserPresence.shared.isAway ? 30 : 5
        guard fastTimer?.timeInterval != every else { return }
        fastTimer?.invalidate()
        let fast = Timer.scheduledTimer(withTimeInterval: every, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        fast.tolerance = every * 0.2
        fastTimer = fast
    }

    private func presenceChanged() {
        let was = fastTimer?.timeInterval
        scheduleFastTimer()
        guard was != fastTimer?.timeInterval, !UserPresence.shared.isAway else { return }
        refresh()
        Task { await BatteryChargeLimiter.shared.refresh() }
    }

    func refresh() {
        Task.detached(priority: .utility) {
            let r = BatteryReader.read()
            await MainActor.run { if r != self.reading { self.reading = r } }
        }
    }

    /// Writes unsaved history now and returns when it is on disk. For sleep and quit.
    func flush() {
        let pending = unsaved && !Services.isSnapshotRun ? history : nil
        unsaved = false
        // Synchronous even with nothing new: a write already queued must finish before the process ends.
        Self.saveQueue.sync {
            if let pending { Store.save(pending, to: "battery-history.json") }
        }
    }

    private func record() {
        guard reading.isPresent else { return }
        history.append(BatteryPoint(date: Date(), percent: reading.percent, isCharging: reading.isCharging,
                                    watts: reading.batteryPowerWatts, temperature: reading.temperature,
                                    isPluggedIn: reading.isPluggedIn))
        let cutoff = Date().addingTimeInterval(-7 * 86_400)
        history.removeAll { $0.date < cutoff }
        unsaved = true
        // A snapshot run is a second copy of the app: it must not overwrite the installed copy's history.
        guard !Services.isSnapshotRun, abs(Date().timeIntervalSince(lastSaved)) >= Self.saveEvery else { return }
        lastSaved = Date()
        unsaved = false
        // Encoding a week of points and writing it is file IO: keep it off the main thread (serial, so writes stay in order).
        let snapshot = history
        Self.saveQueue.async { Store.save(snapshot, to: "battery-history.json") }
    }
}
