import AppKit
import Observation
import os

private let guardLog = Logger(subsystem: "com.macmaster.app", category: "guard")
private let defaults = UserDefaults.standard

/// Performance Guard: when the Mac gets hot or maxed out, slows heavy apps the user is not using,
/// and gives them full speed back when things calm down or the user switches to them.
///
/// Cheap until needed: every 3 s it reads values `SystemMonitor` already has. Only while a trigger is
/// active (or something is slowed) does it scan processes per app.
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

    /// One plain sentence for the top of the page.
    var statusSentence: String {
        switch condition {
        case .off: return "Off. Nothing is being slowed."
        case .paused: return "Paused while plugged in. Nothing is being slowed."
        default: break
        }
        let lead = condition == .hot ? "Hot" : condition == .warm ? "Warm" : coolingDown ? "Cooling down" : "Cool"
        if slowed.isEmpty { return condition == .cool ? "Cool. Nothing is being slowed." : "\(lead). Nothing to slow right now." }
        return "\(lead). Slowing \(slowed.count) background app\(slowed.count == 1 ? "" : "s")."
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
    @ObservationIgnored private var lastLevel: [String: (level: GuardLevel, at: Date)] = [:]
    @ObservationIgnored private var groupIDs: [pid_t: String] = [:]        // pid -> app id from the last scan
    @ObservationIgnored private var active = false                         // a heat or load trigger is on
    @ObservationIgnored private var activeSince: Date?
    @ObservationIgnored private var calmSince: Date?
    @ObservationIgnored private var reason = ""
    @ObservationIgnored private var lastNotified = Date.distantPast
    @ObservationIgnored private var pids: [String: Set<pid_t>] = [:]       // slowed app id -> processes held

    private static let interval: TimeInterval = 3
    private static let frontGrace: TimeInterval = 30       // an app you just left is not "in the background" yet
    private static let minHold: TimeInterval = 15          // time at one level before stepping up or down
    private static let maxSlowed = 6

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
        active = false; activeSince = nil; calmSince = nil; coolingDown = false
        cpuSamples.removeAll(); history.removeAll()
        condition = .off
    }

    private func closeAll(note: String) {
        for s in slowed { close(s.logID, note: note) }
        slowed.removeAll()
        pids.removeAll()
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
        cpuSamples.removeAll { now.timeIntervalSince($0.at) > 15 }

        if onlyOnBattery, hasBattery, BatteryMonitor.shared.reading.isPluggedIn {
            if !slowed.isEmpty { releaseAll(note: "plugged in") }
            active = false; activeSince = nil; calmSince = nil; coolingDown = false
            condition = .paused
            return
        }

        evaluateTrigger(now)
        refreshCondition()
        guard active || !slowed.isEmpty, !scanning else { return }
        scanning = true
        let apps = MemoryScanner.runningApps()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                (MemoryScanner.scan(apps: apps, frontPID: front), GuardSignals.read(), ThermalReader.shared.read().cpu)
            }.value
            self?.scanning = false
            self?.apply(result.0, signals: result.1, temperature: result.2)
        }
    }

    /// Decides whether the Mac is hot or maxed out, with hysteresis so it does not flap.
    private func evaluateTrigger(_ now: Date) {
        let sustained = cpuSamples.filter { now.timeIntervalSince($0.at) <= GuardMode.saturationSeconds + 0.5 }
        let saturated = sustained.count >= 4 && sustained.allSatisfy { $0.value >= mode.saturation }
        let temp = cpuTemperature
        let why: String?
        if thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            why = "Mac was hot (\(thermalState.label.lowercased()))"
        } else if thermalState == .fair {
            why = "Mac was warm (fair)"
        } else if let temp, temp >= mode.warmTemperature + 8 {
            why = "Mac was hot (\(Int(temp)) °C)"
        } else if let temp, temp >= mode.warmTemperature {
            why = "Mac was warm (\(Int(temp)) °C)"
        } else if saturated {
            why = "CPU was maxed out"
        } else {
            why = nil
        }
        if let why {
            if !active { activeSince = now }
            active = true
            reason = why
            calmSince = nil
            coolingDown = false
        } else if active {
            let calm = thermalState == .nominal && cpuTotal < mode.saturation - 0.15 && (temp.map { $0 < mode.warmTemperature - 6 } ?? true)
            if calm {
                if calmSince == nil { calmSince = now }
                if now.timeIntervalSince(calmSince!) >= mode.calmSeconds { active = false; activeSince = nil }
            } else {
                calmSince = nil
            }
        }
    }

    private func refreshCondition() {
        let hot = thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            || (cpuTemperature.map { $0 >= mode.warmTemperature + 8 } ?? false)
        condition = active ? (hot ? .hot : .warm) : .cool
        coolingDown = !active && !slowed.isEmpty
    }

    // MARK: Scan results (decisions)

    private func apply(_ snap: MemorySnapshot, signals: GuardSignals.Snapshot, temperature: Double?) {
        guard isEnabled else { return }
        let now = Date()
        if let temperature { cpuTemperature = temperature }
        let groups = Dictionary(snap.groups.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        groupIDs = [:]
        for g in snap.groups { for p in g.pids { groupIDs[p] = g.id } }
        for g in snap.groups {
            history[g.id, default: []].append(g.cpu)
            if history[g.id]!.count > 3 { history[g.id]!.removeFirst() }
            if g.isFrontmost { lastFront[g.id] = now }
        }
        history = history.filter { groups[$0.key] != nil }
        throttler.prune()

        // 1. Look after what is already slowed.
        for var s in slowed {
            guard let g = groups[s.id] else { release(s.id, note: "it quit"); continue }
            if g.isFrontmost { release(s.id, note: "you opened it"); continue }
            if let why = protectionReason(g, signals) { release(s.id, note: why); continue }
            s.cpuNow = average(g.id)
            s.quietScans = s.cpuNow < 0.05 ? s.quietScans + 1 : 0
            if s.quietScans >= 10 { replace(s); release(s.id, note: "it went quiet"); continue }
            let now = Set(g.pids)
            if now != pids[s.id] {
                pids[s.id] = now
                throttler.apply(key: s.id, procs: now.compactMap(GuardProc.current), level: s.level)
            }
            replace(s)
        }

        refreshCondition()
        let hot = condition == .hot
        var added = 0

        if active {
            // 2. Slow the heaviest eligible apps first.
            let ids = Set(neverSlow.map(\.id))
            let candidates = snap.groups.filter { g in
                !slowed.contains { $0.id == g.id } && !g.pids.isEmpty
                    && eligible(g, never: ids, signals: signals, now: now)
                    && (history[g.id]?.count ?? 0) >= 2 && average(g.id) >= mode.heavyCPU
            }.sorted { average($0.id) > average($1.id) }
            for g in candidates where added < 2 && slowed.count < Self.maxSlowed {
                slow(g, hot: hot, now: now)
                added += 1
            }
            // 3. Still hot and nothing new to slow: step the heaviest slowed app up a level.
            if added == 0, let since = activeSince, now.timeIntervalSince(since) >= Self.minHold,
               let target = slowed.filter({ s in
                   groups[s.id].map { s.level < maxLevel(for: $0, hot: hot) } ?? false
                       && now.timeIntervalSince(s.levelChangedAt) >= Self.minHold && s.cpuNow >= mode.heavyCPU / 2
               }).max(by: { $0.cpuNow < $1.cpuNow }), let next = target.level.next {
                setLevel(target.id, next, now: now)
            }
        } else if let since = calmSince, now.timeIntervalSince(since) >= mode.calmSeconds || !active {
            _ = since
        }

        // 4. Calm for long enough: give speed back one step at a time.
        if !active, !slowed.isEmpty {
            if let target = slowed.filter({ now.timeIntervalSince($0.levelChangedAt) >= Self.minHold })
                .max(by: { ($0.level, $1.since) < ($1.level, $0.since) }) {
                if let lower = target.level.previous { setLevel(target.id, lower, now: now) }
                else { release(target.id, note: nil) }
            }
        }

        if added > 0, slowed.count == added { notifyFirst() }
        refreshCondition()
    }

    private func eligible(_ g: MemoryGroup, never: Set<String>, signals: GuardSignals.Snapshot, now: Date) -> Bool {
        guard g.canQuit, !g.isFrontmost else { return false }
        if never.contains(g.bundleID ?? g.path ?? g.id) { return false }
        if let t = lastFront[g.id], now.timeIntervalSince(t) < Self.frontGrace { return false }
        if let until = heldOff[g.id], until > now { return false }
        return protectionReason(g, signals) == nil
    }

    /// Why this app must be left alone right now, in release-note wording. nil = fair game.
    private func protectionReason(_ g: MemoryGroup, _ signals: GuardSignals.Snapshot) -> String? {
        if GuardProtection.isAlwaysProtected(bundleID: g.bundleID, name: g.name) { return "it is on the protected list" }
        if neverSlow.contains(where: { $0.id == (g.bundleID ?? g.path ?? g.id) }) { return "it is on your never-slow list" }
        let ids = Set(g.pids)
        if !signals.audio.isDisjoint(with: ids) { return "it started playing or recording audio" }
        if !signals.keepsDisplayOn.isDisjoint(with: ids) { return "it is keeping the display on" }
        if !signals.fullScreen.isDisjoint(with: ids) { return "it went full screen" }
        return nil
    }

    private func maxLevel(for g: MemoryGroup, hot: Bool) -> GuardLevel {
        guard g.kind == .app, GuardProtection.canPause(bundleID: g.bundleID, name: g.name) else { return .gentle }
        if hot { return .strict }
        return mode.allowsFirmWhenWarm ? .firm : .gentle
    }

    private func average(_ id: String) -> Double {
        let h = history[id] ?? []
        return h.isEmpty ? 0 : h.reduce(0, +) / Double(h.count)
    }

    // MARK: Actions

    private func slow(_ g: MemoryGroup, hot: Bool, now: Date) {
        var level = GuardLevel.gentle
        if let last = lastLevel[g.id], now.timeIntervalSince(last.at) < 300 {
            level = min(last.level, maxLevel(for: g, hot: hot))
        }
        let cpu = average(g.id)
        let entry = GuardLogEntry(id: UUID(), start: now, app: g.name, why: reason, cpuPercent: Int((cpu * 100).rounded()))
        addLog(entry)
        pids[g.id] = Set(g.pids)
        slowed.append(GuardSlowedApp(id: g.id, pid: g.pid, name: g.name, isTerminalKind: g.kind == .process, level: level,
                                     since: now, levelChangedAt: now, cpuBefore: cpu, cpuNow: cpu, logID: entry.id))
        throttler.apply(key: g.id, procs: g.pids.compactMap(GuardProc.current), level: level)
        guardLog.notice("slowed \(g.name, privacy: .public) at level \(level.rawValue, privacy: .public): \(self.reason, privacy: .public)")
    }

    private func setLevel(_ id: String, _ level: GuardLevel, now: Date) {
        guard var s = slowed.first(where: { $0.id == id }) else { return }
        s.level = level
        s.levelChangedAt = now
        replace(s)
        lastLevel[id] = (level, now)
        throttler.apply(key: id, procs: (pids[id] ?? []).compactMap(GuardProc.current), level: level)
    }

    private func replace(_ s: GuardSlowedApp) {
        if let i = slowed.firstIndex(where: { $0.id == s.id }) { slowed[i] = s }
    }

    /// Gives one app its speed back. `note` is shown in the log; nil means things calmed down.
    private func release(_ id: String, note: String?) {
        throttler.release(key: id)
        pids[id] = nil
        if let s = slowed.first(where: { $0.id == id }) {
            lastLevel[id] = (s.level, Date())
            close(s.logID, note: note)
        }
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
        let id = groupIDs[app.processIdentifier] ?? app.bundleURL?.path ?? ""
        lastFront[id] = Date()
        for s in slowed where s.id == id || s.pid == app.processIdentifier || pids[s.id]?.contains(app.processIdentifier) == true {
            release(s.id, note: "you opened it")
        }
        refreshCondition()
    }

    // MARK: Never-slow list

    func addNeverSlow(id: String, name: String) {
        guard !neverSlow.contains(where: { $0.id == id }) else { return }
        neverSlow.append(GuardNeverSlowApp(id: id, name: name))
        if let s = slowed.first(where: { $0.id == id }) { release(s.id, note: "it is on your never-slow list") }
    }

    func removeNeverSlow(_ id: String) { neverSlow.removeAll { $0.id == id } }

    // MARK: Log and notification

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
                      body: "\(reason). Slowing \(first.name)\(more) in the background so the app you use stays fast.",
                      id: "mm.guard.first", sound: false)
    }

    // MARK: Demo (snapshots only)

    /// `MM_GUARD_DEMO=1`: fills the page with sample rows for screenshots. Touches no real process.
    func loadDemoIfRequested() {
        guard ProcessInfo.processInfo.environment["MM_GUARD_DEMO"] != nil, slowed.isEmpty else { return }
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let now = Date()
        for (i, a) in apps.prefix(2).enumerated() {
            slowed.append(GuardSlowedApp(id: "demo\(i)", pid: a.processIdentifier, name: a.localizedName ?? "App", isTerminalKind: false,
                                         level: i == 0 ? .firm : .gentle, since: now.addingTimeInterval(-240), levelChangedAt: now,
                                         cpuBefore: i == 0 ? 1.8 : 0.9, cpuNow: i == 0 ? 0.7 : 0.9, logID: UUID()))
        }
        condition = .warm; thermalState = .fair; cpuTotal = 0.78; cpuTemperature = 84
        reason = "Mac was warm (fair)"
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
