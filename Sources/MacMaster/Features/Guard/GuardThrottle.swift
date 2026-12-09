import Foundation
import Darwin

/// A process identity that survives pid reuse: pid plus kernel start time.
struct GuardProc: Hashable, Codable, Sendable {
    var pid: pid_t
    var start: UInt64   // microseconds since epoch (pbi_start_tvsec/usec)

    /// nil when the process is gone or not readable.
    static func current(_ pid: pid_t) -> GuardProc? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return GuardProc(pid: pid, start: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
    }

    /// Same process still running under this pid.
    var isAlive: Bool { GuardProc.current(pid)?.start == start }
}

enum GuardLevel: Int, Codable, Comparable, Sendable {
    case gentle = 1      // background QoS: efficiency cores, throttled I/O
    case firm = 2        // plus run half of every window
    case strict = 3      // plus run a quarter of every window

    static func < (a: GuardLevel, b: GuardLevel) -> Bool { a.rawValue < b.rawValue }

    /// Share of each window the process may run. nil = no duty cycling.
    var duty: Double? {
        switch self {
        case .gentle: nil
        case .firm: 0.5
        case .strict: 0.25
        }
    }
    var next: GuardLevel? { GuardLevel(rawValue: rawValue + 1) }
    var previous: GuardLevel? { GuardLevel(rawValue: rawValue - 1) }
}

// MARK: - Crash-safe resume list

/// Pids the signal handler must resume. Plain C memory: a handler can't touch Swift collections or locks.
private let crashSlots = 256
private let crashStopped = UnsafeMutablePointer<Int32>.allocate(capacity: crashSlots)
private let crashDemoted = UnsafeMutablePointer<Int32>.allocate(capacity: crashSlots)
private var crashStoppedCount: Int32 = 0
private var crashDemotedCount: Int32 = 0
private var crashHandlersInstalled = false

/// Undo everything on the way out. Only async-signal-safe calls: kill, setpriority, signal, raise.
private func guardCrashHandler(_ sig: Int32) {
    for i in 0..<Int(crashStoppedCount) { kill(crashStopped[i], SIGCONT) }
    for i in 0..<Int(crashDemotedCount) { setpriority(PRIO_DARWIN_PROCESS, id_t(crashDemoted[i]), 0) }
    signal(sig, SIG_DFL)
    raise(sig)
}

/// Throttles other processes of the same user, and always puts them back.
///
/// Level 1 sets the Darwin background policy (what `taskpolicy -b` does). Levels 2 and 3 also run a
/// SIGSTOP/SIGCONT duty cycle. Everything slowed is tracked by pid + start time, persisted to disk,
/// mirrored in a C array for signal handlers, and listed for a watchdog that outlives a crash.
final class GuardThrottler: @unchecked Sendable {
    static let window: TimeInterval = 0.2

    private struct Entry {
        var procs: Set<GuardProc>
        var level: GuardLevel
    }
    private struct Saved: Codable { var stopped: [GuardProc]; var demoted: [GuardProc] }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var demoted: Set<GuardProc> = []      // background policy applied by us
    private var stopped: Set<GuardProc> = []      // being duty-cycled (may be mid-stop at any time)
    private let wake = DispatchSemaphore(value: 0)
    private var cycler: Thread?
    private var watchdog: Process?
    private let stateURL: URL
    private let resumeListURL: URL

    init(stateURL: URL) {
        self.stateURL = stateURL
        self.resumeListURL = stateURL.deletingPathExtension().appendingPathExtension("resume.txt")
    }

    // MARK: Public API

    /// Applies `level` to every process in `procs`, replacing what was set for `key` before.
    /// Processes that left the set are restored; new ones are slowed.
    func apply(key: String, procs: [GuardProc], level: GuardLevel) {
        installCrashHandlers()
        lock.lock()
        let new = Set(procs)
        let old = entries[key]?.procs ?? []
        for p in old.subtracting(new) { restore(p) }
        entries[key] = Entry(procs: new, level: level)
        for p in new { demote(p) }
        rebuildLocked()
        lock.unlock()
        if level.duty != nil { startCycler() }
        wake.signal()
    }

    func release(key: String) {
        lock.lock()
        if let e = entries.removeValue(forKey: key) { for p in e.procs { restore(p) } }
        rebuildLocked()
        lock.unlock()
    }

    /// Resumes and restores everything. Safe to call any number of times, from any thread.
    func releaseAll() {
        lock.lock()
        for e in entries.values { for p in e.procs { restore(p) } }
        entries.removeAll()
        rebuildLocked()
        stopWatchdogLocked()
        lock.unlock()
        wake.signal()
    }

    func level(of key: String) -> GuardLevel? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.level
    }

    var activeKeys: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(entries.keys)
    }

    /// Drops processes that exited from every entry, and entries with nothing left.
    func prune() {
        lock.lock()
        for (k, e) in entries {
            let alive = e.procs.filter(\.isAlive)
            if alive.isEmpty { entries[k] = nil } else if alive.count != e.procs.count { entries[k]?.procs = alive }
        }
        rebuildLocked()
        lock.unlock()
    }

    /// At launch: resumes and restores anything an earlier run left behind (crash, force quit).
    @discardableResult
    func recoverFromLastRun() -> Int {
        guard let data = try? Data(contentsOf: stateURL),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return 0 }
        var n = 0
        for p in saved.stopped where p.isAlive { kill(p.pid, SIGCONT); n += 1 }
        for p in saved.demoted where p.isAlive { setpriority(PRIO_DARWIN_PROCESS, id_t(p.pid), 0) }
        try? FileManager.default.removeItem(at: stateURL)
        try? FileManager.default.removeItem(at: resumeListURL)
        return n
    }

    // MARK: Mechanism (caller holds the lock)

    private func demote(_ p: GuardProc) {
        guard !demoted.contains(p), p.isAlive else { return }
        if setpriority(PRIO_DARWIN_PROCESS, id_t(p.pid), PRIO_DARWIN_BG) == 0 { demoted.insert(p) }
    }

    private func restore(_ p: GuardProc) {
        if stopped.contains(p) { resume(p) }
        if demoted.contains(p) { unDemote(p) }
    }

    private func unDemote(_ p: GuardProc) {
        if p.isAlive { setpriority(PRIO_DARWIN_PROCESS, id_t(p.pid), 0) }
    }

    /// SIGCONT is harmless on a running process, so always send it to a live one.
    private func resume(_ p: GuardProc) {
        if p.isAlive { kill(p.pid, SIGCONT) }
    }

    /// Recomputes the stop and demote sets from the entries, resumes or restores whatever dropped out,
    /// and publishes the result to disk, the signal-handler array and the watchdog.
    private func rebuildLocked() {
        var wantStopped: Set<GuardProc> = []
        var wantDemoted: Set<GuardProc> = []
        for e in entries.values {
            wantDemoted.formUnion(e.procs)
            if e.level.duty != nil { wantStopped.formUnion(e.procs) }
        }
        for p in stopped.subtracting(wantStopped) { resume(p) }
        for p in demoted.subtracting(wantDemoted) { unDemote(p) }
        stopped = wantStopped.intersection(demoted)
        demoted = demoted.intersection(wantDemoted)
        publishLocked()
    }

    private func publishLocked() {
        let s = Array(stopped.prefix(crashSlots)), d = Array(demoted.prefix(crashSlots))
        for (i, p) in s.enumerated() { crashStopped[i] = p.pid }
        for (i, p) in d.enumerated() { crashDemoted[i] = p.pid }
        crashStoppedCount = Int32(s.count)
        crashDemotedCount = Int32(d.count)
        if stopped.isEmpty && demoted.isEmpty {
            try? FileManager.default.removeItem(at: stateURL)
            try? FileManager.default.removeItem(at: resumeListURL)
        } else {
            if let data = try? JSONEncoder().encode(Saved(stopped: Array(stopped), demoted: Array(demoted))) {
                try? data.write(to: stateURL, options: .atomic)
            }
            let list = stopped.map { String($0.pid) }.joined(separator: "\n")
            try? list.write(to: resumeListURL, atomically: true, encoding: .utf8)
        }
        if stopped.isEmpty { stopWatchdogLocked() } else { startWatchdogLocked() }
    }

    // MARK: Duty cycle

    private func startCycler() {
        lock.lock(); defer { lock.unlock() }
        guard cycler == nil else { return }
        let t = Thread { [weak self] in self?.cycle() }
        t.name = "macmaster.guard.duty"
        t.qualityOfService = .userInteractive   // a late SIGCONT is a visible stall: never let this thread starve
        cycler = t
        t.start()
    }

    private func cycle() {
        while true {
            lock.lock()
            let work = entries.values.compactMap { e in e.level.duty.map { (procs: e.procs, duty: $0) } }
            if work.isEmpty { cycler = nil; lock.unlock(); return }
            // Window start: everybody runs.
            for p in stopped { kill(p.pid, SIGCONT) }
            lock.unlock()

            // Then stop each group once its share of the window is used. A configuration change
            // (wake) restarts the window with fresh work.
            let t0 = DispatchTime.now()
            var interrupted = false
            for share in Set(work.map(\.duty)).sorted() {
                if wake.wait(timeout: t0 + share * Self.window) != .timedOut { interrupted = true; break }
                lock.lock()
                for item in work where item.duty == share {
                    for p in item.procs where stopped.contains(p) {
                        if p.isAlive { kill(p.pid, SIGSTOP) } else { stopped.remove(p) }
                    }
                }
                lock.unlock()
            }
            if !interrupted { _ = wake.wait(timeout: t0 + Self.window) }
        }
    }

    // MARK: Watchdog

    /// A tiny shell that outlives MacMaster: if we die for any reason, even SIGKILL, it resumes every
    /// process in the resume list. It exits on its own once it has done that.
    private func startWatchdogLocked() {
        if let w = watchdog, w.isRunning { return }
        let list = resumeListURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        while kill -0 \(getpid()) 2>/dev/null; do sleep 1; done
        [ -f '\(list)' ] && for p in $(cat '\(list)'); do kill -CONT $p 2>/dev/null; done
        rm -f '\(list)'
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); watchdog = p } catch { watchdog = nil }
    }

    private func stopWatchdogLocked() {
        guard let w = watchdog else { return }
        if w.isRunning { w.terminate() }
        watchdog = nil
    }

    // MARK: Signals

    private func installCrashHandlers() {
        lock.lock(); defer { lock.unlock() }
        guard !crashHandlersInstalled else { return }
        crashHandlersInstalled = true
        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP, SIGTERM, SIGINT, SIGHUP, SIGQUIT] {
            var action = sigaction()
            action.__sigaction_u.__sa_handler = guardCrashHandler
            sigemptyset(&action.sa_mask)
            action.sa_flags = SA_NODEFER
            sigaction(sig, &action, nil)
        }
    }
}
