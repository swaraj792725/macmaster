import AppKit
import Observation
import os

private let guardLog = Logger(subsystem: "com.macmaster.app", category: "guard")
private let defaults = UserDefaults.standard

/// Performance Guard: keeps the Mac cool and the app in front fast by holding background work to a CPU budget.
///
/// Every 3 s it judges how stressed the Mac is (heat, long heavy load), ranks everything busy by how much it
/// matters to the user, and shares what is left after the app in front. Work that apps start (builds, tests,
/// scripts) is judged on its own, even when the app that started it is in front. The result is measured on the next
/// tick and the shares are corrected. Cheap until needed: processes are scanned only while the Mac is busy.
@Observable
@MainActor
final class GuardEngine {
    static let shared = GuardEngine()

    // MARK: Settings (UserDefaults, prefix mm.guard.)
    var isEnabled: Bool = defaults.bool(forKey: "mm.guard.enabled") {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: "mm.guard.enabled")
            if isEnabled { begin() } else { end(note: "Performance Guard turned off") }
        }
    }
    var mode: GuardMode = GuardMode(rawValue: defaults.string(forKey: "mm.guard.mode") ?? "") ?? .balanced {
        didSet { defaults.set(mode.rawValue, forKey: "mm.guard.mode") }
    }
    var onlyOnBattery: Bool = defaults.bool(forKey: "mm.guard.battery") {
        didSet { defaults.set(onlyOnBattery, forKey: "mm.guard.battery"); if isEnabled { tick() } }
    }
    var notify: Bool = defaults.object(forKey: "mm.guard.notify") as? Bool ?? true {
        didSet { defaults.set(notify, forKey: "mm.guard.notify") }
    }
    private(set) var neverSlow: [GuardNeverSlowApp] = (defaults.data(forKey: "mm.guard.never")
        .flatMap { try? JSONDecoder().decode([GuardNeverSlowApp].self, from: $0) }) ?? [] {
        didSet { defaults.set(try? JSONEncoder().encode(neverSlow), forKey: "mm.guard.never") }
    }

    // MARK: Outputs
    private(set) var condition: GuardCondition = .off
    private(set) var slowed: [GuardSlowedApp] = []
    private(set) var log: [GuardLogEntry] = Store.load([GuardLogEntry].self, from: "guard-log.json") ?? []
    private(set) var thermalState: ProcessInfo.ThermalState = .nominal
    private(set) var cpuTotal = 0.0
    private(set) var cpuTemperature: Double?
    private(set) var coolingDown = false

    private(set) var stress: GuardStress = .none
    /// Cores background work may use right now.
    private(set) var budget = 0.0
    /// Busy things that are left alone, and why.
    private(set) var spared: [GuardSpared] = []

    var coreCount: Int { ProcessInfo.processInfo.activeProcessorCount }
    var wantedCores: Double { slowed.reduce(0) { $0 + $1.wanted } }
    var usedCores: Double { slowed.reduce(0) { $0 + $1.cpuNow } }

    /// One plain sentence for the top of the page.
    var statusSentence: String {
        switch condition {
        case .off: return "Off. Nothing is being slowed."
        case .paused: return "Paused while plugged in. Nothing is being slowed."
        default: break
        }
        let lead = condition == .hot ? "Hot" : condition == .warm ? "Warm" : condition == .busy ? "Busy" : coolingDown ? "Settling down" : "Cool"
        if slowed.isEmpty { return condition == .cool ? "Cool. Nothing is being slowed." : "\(lead). Nothing to slow right now." }
        return "\(lead). Holding back \(slowed.count) background task\(slowed.count == 1 ? "" : "s")."
    }

    var hasBattery: Bool { BatteryMonitor.shared.reading.isPresent }

    // MARK: Internals
    @ObservationIgnored private let throttler = GuardThrottler(stateURL: AppPaths.supportFile("guard-state.json"))
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var activation: NSObjectProtocol?
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var cpuSamples: [(at: Date, value: Double)] = []
    @ObservationIgnored private var history: [String: [Double]] = [:]      // last few CPU readings per app
    @ObservationIgnored private var lastFront: [String: Date] = [:]        // app id -> last time it was in front
    @ObservationIgnored private var heldOff: [String: Date] = [:]          // released by hand: leave alone until
    @ObservationIgnored private let scanner = GuardScanner()
    @ObservationIgnored private var unitIDs: [pid_t: String] = [:]         // app pid -> unit id from the last scan
    @ObservationIgnored private var stressSince = Date()                   // when the current stress began
    @ObservationIgnored private var lowerSince: Date?                      // when it started to look better than that
    @ObservationIgnored private var squeeze = 0.0
    @ObservationIgnored private var lastApply: Date?
    @ObservationIgnored private var suppressed = 0.0                       // cores background work would use on top
    @ObservationIgnored private var reason = ""
    @ObservationIgnored private var lastNotified = Date.distantPast
    @ObservationIgnored private var held: [String: (procs: Set<GuardProc>, noStop: Set<GuardProc>)] = [:]
    @ObservationIgnored private var follower: Task<Void, Never>?           // catches processes slowed jobs start

    private static let interval: TimeInterval = 3
    private static let frontGrace: TimeInterval = 30       // an app you just left is not "in the background" yet
    private static let recent: TimeInterval = 600          // used a moment ago: you are probably coming back
    private static let maxSlowed = 16

    private init() {}

    // MARK: Lifecycle

    /// Called at launch whether or not the guard is on: undoes anything a crashed run left behind.
    func start() {
        let n = throttler.recoverFromLastRun()
        if n > 0 { guardLog.notice("resumed \(n, privacy: .public) processes left over from an earlier run") }
        if isEnabled { begin() }
    }

    /// Called when MacMaster quits.
    func stop() {
        throttler.releaseAll()
        closeAll(note: "MacMaster quit")
    }

    private func begin() {
        guard timer == nil else { return }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.appActivated(app) }
        }
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    private func end(note: String) {
        timer?.invalidate(); timer = nil
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        throttler.releaseAll()
        closeAll(note: note)
        resetStress()
        cpuSamples.removeAll(); history.removeAll(); spared = []
        scanner.forget()
        condition = .off
    }

    private func resetStress() {
        stress = .none; stressSince = Date(); lowerSince = nil; squeeze = 0; suppressed = 0; lastApply = nil; coolingDown = false
    }

    private func closeAll(note: String) {
        for s in slowed { close(s.logID, note: note) }
        slowed.removeAll()
        held.removeAll()
        follower?.cancel(); follower = nil
    }

    // MARK: Tick (cheap)

    private func tick() {
        guard isEnabled else { return }
        let now = Date()
        let monitor = SystemMonitor.shared
        thermalState = ProcessInfo.processInfo.thermalState
        cpuTotal = monitor.cpu.total
        cpuTemperature = monitor.thermal.cpu
        cpuSamples.append((now, cpuTotal))
        cpuSamples.removeAll { now.timeIntervalSince($0.at) > 65 }

        if onlyOnBattery, hasBattery, BatteryMonitor.shared.reading.isPluggedIn {
            if !slowed.isEmpty { releaseAll(note: "plugged in") }
            resetStress()
            spared = []
            condition = .paused
            return
        }

        judge(now)
        refreshCondition()
        // From 40% CPU on, keep readings ready so the first decision is not blind.
        guard stress > .none || !slowed.isEmpty || cpuTotal >= 0.4, !scanning else {
            if !scanning, !spared.isEmpty { spared = [] }
            return
        }
        scanning = true
        let apps = MemoryScanner.runningApps()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let scanner = scanner
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                (scanner.scan(apps: apps, frontPID: front), GuardSignals.read(), ThermalReader.shared.read().cpu)
            }.value
            self?.scanning = false
            self?.apply(result.0, signals: result.1, temperature: result.2)
        }
    }

    /// How stressed the Mac is. Rises at once; falls only after it has looked better for a while, so it does not flap.
    /// Load counts what is being held back too, else slowing things would look like they had finished.
    private func judge(_ now: Date) {
        let extra = suppressed / Double(coreCount)
        let last10 = cpuSamples.filter { now.timeIntervalSince($0.at) <= GuardMode.saturationSeconds + 0.5 }
        let maxed = last10.count >= 4 && last10.allSatisfy { $0.value + extra >= mode.saturation }
        let long = cpuSamples.count >= 15 && cpuSamples.reduce(0) { $0 + $1.value } / Double(cpuSamples.count) + extra >= mode.longLoad
        let temp = cpuTemperature ?? 0
        let seen: (GuardStress, String)
        if thermalState == .critical { seen = (.critical, "Mac was very hot") }
        else if thermalState == .serious { seen = (.hot, "Mac was hot") }
        else if temp >= mode.warmTemperature + 8 { seen = (.hot, "Mac was hot (\(Int(temp)) °C)") }
        else if thermalState == .fair { seen = (.warm, "Mac was warm") }
        else if temp >= mode.warmTemperature { seen = (.warm, "Mac was warm (\(Int(temp)) °C)") }
        else if maxed { seen = (.busy, "CPU was maxed out") }
        else if long { seen = (.busy, "CPU was busy for a while") }
        else { seen = (.none, "") }

        if seen.0 > stress {
            stress = seen.0; stressSince = now; lowerSince = nil; reason = seen.1
        } else if seen.0 == stress {
            lowerSince = nil
        } else {
            if lowerSince == nil { lowerSince = now }
            if now.timeIntervalSince(lowerSince!) >= mode.calmSeconds {
                stress = seen.0; stressSince = now; lowerSince = nil
                if stress > .none { reason = seen.1 }
            }
        }
    }

    private func refreshCondition() {
        condition = switch stress {
        case .none: .cool
        case .busy: .busy
        case .warm: .warm
        case .hot, .critical: .hot
        }
        coolingDown = stress == .none && !slowed.isEmpty
    }

    // MARK: Scan results (decisions)

    private func apply(_ scan: GuardScan, signals: GuardSignals.Snapshot, temperature: Double?) {
        guard isEnabled, condition != .paused else { return }
        let now = Date()
        if let temperature { cpuTemperature = temperature }
        let units = Dictionary(scan.units.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        unitIDs = Dictionary(scan.units.filter { $0.kind == .app }.map { ($0.pid, $0.id) }, uniquingKeysWith: { a, _ in a })
        for u in scan.units {
            history[u.id, default: []].append(u.cpu)
            if history[u.id]!.count > 3 { history[u.id]!.removeFirst() }
            if u.hostInFront, let key = u.appKey { lastFront[key] = now }
        }
        // A job that just ended often starts again (the next test run): its reading fades instead of vanishing.
        for id in history.keys where units[id] == nil {
            if slowed.contains(where: { $0.id == id }) { history[id] = Array((history[id]! + [0]).suffix(3)) } else { history[id] = nil }
        }
        throttler.prune()

        // 1. Let go of what must not be slowed any more.
        for var s in slowed {
            if let u = units[s.id], let why = untouchable(u, signals, now: now) { release(s.id, note: why); continue }
            if units[s.id] == nil, !s.isJob { release(s.id, note: "it quit"); continue }
            s.cpuNow = units[s.id]?.cpu ?? 0
            s.quietScans = s.cpuNow < 0.05 ? s.quietScans + 1 : 0
            replace(s)
            if s.quietScans >= 20 { release(s.id, note: units[s.id] == nil ? "it finished" : "it went quiet") }
        }

        // 2. Take on whatever is heavy enough, heaviest first.
        let before = slowed.count
        if stress > .none {
            let heavy = stress >= .hot ? mode.heavyCPU / 2 : mode.heavyCPU
            let next = scan.units.filter { u in
                !slowed.contains { $0.id == u.id } && (history[u.id]?.count ?? 0) >= 2 && average(u.id) >= heavy
                    && untouchable(u, signals, now: now) == nil
            }.sorted { average($0.id) > average($1.id) }
            for u in next where slowed.count < Self.maxSlowed { take(u, now: now) }
        }

        // 3. Share the budget and correct every share.
        let seconds = lastApply.map { now.timeIntervalSince($0) } ?? Self.interval
        lastApply = now
        squeeze = GuardPolicy.squeeze(squeeze, stress: stress, heldFor: now.timeIntervalSince(stressSince), seconds: min(seconds, 10))
        let mine = slowed.reduce(0) { $0 + $1.cpuNow }
        budget = GuardPolicy.budget(stress: stress, mode: mode, cores: coreCount,
                                    untouchable: max(cpuTotal * Double(coreCount) - mine, 0), squeeze: squeeze)
        let demands = slowed.map { s in
            GuardPolicy.Demand(id: s.id, usage: units[s.id] == nil ? 0 : average(s.id), duty: s.duty,
                               importance: units[s.id].map { importance($0, now) } ?? s.importance,
                               pausable: canPause(s, units[s.id]))
        }
        let goals = stress == .none ? [:] : GuardPolicy.shares(demands, budget: budget, stress: stress)
        var held = 0.0
        for d in demands {
            guard var s = slowed.first(where: { $0.id == d.id }) else { continue }
            s.duty = GuardPolicy.step(from: s.duty, to: goals[d.id] ?? 1)
            s.importance = d.importance
            s.wanted = max(d.wanted, s.cpuNow)
            if let u = units[s.id] {
                s.pid = u.pid
                if u.busiest > 0, s.isJob, let t = GuardScanner.task(of: u.busiest) { s.task = t }
                // Only what uses CPU now. Pausing an idle process saves nothing and stalls everything that waits on it
                // (a daemon its workers talk to), so they pile up instead of finishing.
                self.held[s.id] = (u.busy, u.noStop)
            }
            replace(s)
            enforce(s)
            held += max(0, s.wanted - s.cpuNow)
        }
        suppressed = held

        // 4. Calm, and everything is back at full speed: done.
        if stress == .none {
            for s in slowed where s.duty >= GuardThrottler.fullDuty { release(s.id, note: nil) }
        }

        listSpared(scan, signals, now: now)
        if before == 0, !slowed.isEmpty { notifyFirst() }
        refreshCondition()
        follow()
    }

    /// Why this must be left alone right now, in release-note wording. nil = fair game.
    private func untouchable(_ u: GuardUnit, _ signals: GuardSignals.Snapshot, now: Date) -> String? {
        if GuardProtection.isAlwaysProtected(bundleID: u.bundleID, name: u.name) { return "it is on the protected list" }
        if neverSlow.contains(where: { $0.id == u.appKey || $0.id == u.id }) { return "it is on your never-slow list" }
        if let until = heldOff[u.id], until > now { return "you released it" }
        if u.kind == .app {
            if u.hostInFront { return "you are using it" }
            if let t = u.appKey.flatMap({ lastFront[$0] }), now.timeIntervalSince(t) < Self.frontGrace { return "you just used it" }
        }
        let ids = Set(u.procs.map(\.pid))
        if !signals.audio.isDisjoint(with: ids) { return "it is playing or recording audio" }
        if !signals.keepsDisplayOn.isDisjoint(with: ids) { return "it is keeping the display on" }
        if !signals.fullScreen.isDisjoint(with: ids) { return "it is full screen" }
        return nil
    }

    /// The app you use comes first (never slowed). Then apps you just left, then jobs you are probably waiting for,
    /// then everything nobody has looked at for a while.
    private func importance(_ u: GuardUnit, _ now: Date) -> GuardImportance {
        let recently = u.hostInFront || (u.appKey.flatMap { lastFront[$0] }.map { now.timeIntervalSince($0) < Self.recent } ?? false)
        guard recently else { return .low }
        return u.kind == .app ? .high : .normal
    }

    private func canPause(_ s: GuardSlowedApp, _ u: GuardUnit?) -> Bool {
        guard stress == .none || stress >= mode.pausesFrom else { return false }
        return GuardProtection.canPause(bundleID: u?.bundleID, name: s.name)
    }

    /// Busy things that keep their speed, so the page explains where the rest of the CPU goes.
    private func listSpared(_ scan: GuardScan, _ signals: GuardSignals.Snapshot, now: Date) {
        var out: [GuardSpared] = scan.units.compactMap { u in
            guard average(u.id) >= 0.2, !slowed.contains(where: { $0.id == u.id }), let why = untouchable(u, signals, now: now) else { return nil }
            return GuardSpared(id: u.id, name: u.hostName.map { "\(u.name) (\($0))" } ?? u.name, why: why.prefix(1).uppercased() + why.dropFirst(), cpu: average(u.id))
        }
        for p in scan.system where p.cpu >= 0.2 {
            out.append(GuardSpared(id: "sys:" + p.name, name: GuardSystemWork.text(p.name), why: "Part of macOS", cpu: p.cpu))
        }
        spared = Array(out.sorted { $0.cpu > $1.cpu }.prefix(6))
    }

    private func average(_ id: String) -> Double {
        let h = history[id] ?? []
        return h.isEmpty ? 0 : h.reduce(0, +) / Double(h.count)
    }

    // MARK: Actions

    private func take(_ u: GuardUnit, now: Date) {
        let cpu = average(u.id)
        var s = GuardSlowedApp(id: u.id, pid: u.pid, name: u.name, hostName: u.hostName, isJob: u.kind == .job,
                               importance: importance(u, now), duty: 1, since: now, wanted: cpu, cpuNow: u.cpu, logID: UUID())
        s.logID = openLog(s.logName, cpu: cpu, now: now)
        slowed.append(s)
        guardLog.notice("slowing \(u.name, privacy: .public): \(self.reason, privacy: .public)")
    }

    private func enforce(_ s: GuardSlowedApp) {
        guard let h = held[s.id] else { return }
        throttler.apply(key: s.id, procs: Array(h.procs), noStop: h.noStop, duty: s.duty)
    }

    /// Builds and test runs start new processes all the time, and those start at full speed. Catch them every second
    /// instead of at the next full scan.
    private func follow() {
        guard slowed.contains(where: { $0.isJob && $0.duty < 1 }) else { follower?.cancel(); follower = nil; return }
        guard follower == nil else { return }
        let scanner = scanner
        follower = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                guard !self.scanning else { continue }
                let ids = Set(self.slowed.filter { $0.isJob && $0.duty < 1 }.map(\.id))
                let apps = MemoryScanner.runningApps()
                let found = await Task.detached(priority: .userInitiated) { scanner.newcomers(for: ids, apps: apps) }.value
                guard !Task.isCancelled else { return }
                for s in self.slowed {
                    guard let u = found[s.id], let h = self.held[s.id], !u.busy.isSubset(of: h.procs) else { continue }
                    self.held[s.id] = (h.procs.union(u.busy), h.noStop.union(u.noStop))
                    self.enforce(s)
                }
            }
        }
    }

    private func replace(_ s: GuardSlowedApp) {
        if let i = slowed.firstIndex(where: { $0.id == s.id }) { slowed[i] = s }
    }

    /// Gives one app its speed back. `note` is shown in the log; nil means things calmed down.
    private func release(_ id: String, note: String?) {
        throttler.release(key: id)
        held[id] = nil
        if let s = slowed.first(where: { $0.id == id }) { close(s.logID, note: note) }
        slowed.removeAll { $0.id == id }
    }

    private func releaseAll(note: String) {
        for s in slowed { release(s.id, note: note) }
    }

    /// The Release button: back to full speed, and left alone for 10 minutes.
    func releaseByHand(_ id: String) {
        heldOff[id] = Date().addingTimeInterval(600)
        release(id, note: "you released it")
        refreshCondition()
    }

    /// The user brought an app forward: its full speed comes back before the next frame matters.
    private func appActivated(_ app: NSRunningApplication?) {
        guard let app else { return }
        if let key = app.bundleIdentifier ?? app.bundleURL?.path { lastFront[key] = Date() }
        let id = unitIDs[app.processIdentifier] ?? app.bundleURL?.path ?? ""
        for s in slowed where !s.isJob && (s.id == id || s.pid == app.processIdentifier) {
            release(s.id, note: "you opened it")
        }
        refreshCondition()
    }

    // MARK: Never-slow list

    func addNeverSlow(id: String, name: String) {
        guard !neverSlow.contains(where: { $0.id == id }) else { return }
        neverSlow.append(GuardNeverSlowApp(id: id, name: name))
        // Anything it covers (the app and the jobs it started) is released by the next tick, this one at once.
        if slowed.contains(where: { $0.id == id }) { release(id, note: "it is on your never-slow list") }
        if isEnabled { tick() }
    }

    func removeNeverSlow(_ id: String) { neverSlow.removeAll { $0.id == id } }

    // MARK: Log and notification

    /// Work that comes back within ten minutes continues its entry instead of filling the list.
    private func openLog(_ name: String, cpu: Double, now: Date) -> UUID {
        if let i = log.firstIndex(where: { $0.app == name }), let end = log[i].end, now.timeIntervalSince(end) < 600 {
            log[i].end = nil
            log[i].endNote = nil
            log[i].cpuPercent = max(log[i].cpuPercent, Int((cpu * 100).rounded()))
            Store.save(log, to: "guard-log.json")
            return log[i].id
        }
        let e = GuardLogEntry(id: UUID(), start: now, app: name, why: reason, cpuPercent: Int((cpu * 100).rounded()))
        addLog(e)
        return e.id
    }

    private func addLog(_ e: GuardLogEntry) {
        log.insert(e, at: 0)
        if log.count > 60 { log.removeLast(log.count - 60) }
        Store.save(log, to: "guard-log.json")
    }

    private func close(_ id: UUID, note: String?) {
        guard let i = log.firstIndex(where: { $0.id == id }), log[i].end == nil else { return }
        log[i].end = Date()
        log[i].endNote = note
        Store.save(log, to: "guard-log.json")
    }

    func clearLog() {
        log.removeAll { $0.end != nil }
        Store.save(log, to: "guard-log.json")
    }

    private func notifyFirst() {
        guard notify, Date().timeIntervalSince(lastNotified) > 1800, let first = slowed.first else { return }
        lastNotified = Date()
        let more = slowed.count > 1 ? " and \(slowed.count - 1) more" : ""
        Notifier.post(title: "Performance Guard",
                      body: "\(reason). Holding back \(first.logName)\(more) so the app you use stays fast.",
                      id: "mm.guard.first", sound: false)
    }

    // MARK: Demo (snapshots only)

    /// `MM_GUARD_DEMO=1`: fills the page with sample rows for screenshots. Touches no real process.
    func loadDemoIfRequested() {
        guard ProcessInfo.processInfo.environment["MM_GUARD_DEMO"] != nil, slowed.isEmpty else { return }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let now = Date()
        let a = apps.first
        slowed = [
            GuardSlowedApp(id: "demo0", pid: a?.processIdentifier ?? 0, name: "node", hostName: a?.localizedName ?? "App", task: "next build", isJob: true,
                           importance: .normal, duty: 0.35, since: now.addingTimeInterval(-240), wanted: 4.1, cpuNow: 1.4, logID: UUID()),
            GuardSlowedApp(id: "demo1", pid: apps.last?.processIdentifier ?? 0, name: apps.last?.localizedName ?? "App", isJob: false,
                           importance: .low, duty: 1, since: now.addingTimeInterval(-60), wanted: 0.6, cpuNow: 0.6, logID: UUID()),
        ]
        spared = [GuardSpared(id: "s0", name: a?.localizedName ?? "App", why: "You are using it", cpu: 0.8),
                  GuardSpared(id: "s1", name: GuardSystemWork.text("mediaanalysisd"), why: "Part of macOS", cpu: 0.5)]
        budget = 2
        condition = .warm; thermalState = .fair; cpuTotal = 0.48; cpuTemperature = 84
        reason = "Mac was warm"
        let earlier = now.addingTimeInterval(-3600)
        log = [GuardLogEntry(id: UUID(), start: now.addingTimeInterval(-240), app: slowed.first?.name ?? "App", why: reason, cpuPercent: 180),
               GuardLogEntry(id: UUID(), start: earlier, app: "Chrome", why: "Mac was hot (serious)", cpuPercent: 230,
                             end: earlier.addingTimeInterval(300), endNote: nil)]
    }
}

extension AppSearchIndex {
    static let guardEntries: [SearchEntry] = [
        SearchEntry(.guard, crumb: "Status", "Performance Guard", "throttle slow heavy apps hot heat lag fans cool thermal", anchor: "guard.status"),
        SearchEntry(.guard, crumb: "Settings", "Balanced or Cool & Quiet", "mode eager quiet fans throttle", anchor: "guard.settings"),
        SearchEntry(.guard, crumb: "Settings", "Only slow apps on battery", "battery plugged in power", anchor: "guard.settings"),
        SearchEntry(.guard, crumb: "Slowed apps", "Apps being slowed", "release throttle background cpu", anchor: "guard.slowed"),
        SearchEntry(.guard, crumb: "Never slow", "Never-slow list", "exclude protect whitelist apps", anchor: "guard.never"),
        SearchEntry(.guard, crumb: "Activity", "Guard activity log", "history slowed released", anchor: "guard.activity"),
    ]
}
