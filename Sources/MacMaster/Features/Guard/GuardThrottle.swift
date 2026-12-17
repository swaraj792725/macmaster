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

// MARK: - Crash-safe resume list

/// Pids the signal handler must resume. Plain C memory: a handler can't touch Swift collections or locks.
private let crashSlots = 2048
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
/// Everything slowed gets the Darwin background policy (what `taskpolicy -b` does: efficiency cores, throttled
/// disk). With a duty below 1 it also runs only that share of every window (SIGSTOP/SIGCONT). Everything slowed is tracked by pid + start time, persisted to disk,
/// mirrored in a C array for signal handlers, and listed for a watchdog that outlives a crash.
final class GuardThrottler: @unchecked Sendable {
    static let window: TimeInterval = 0.2

    private struct Entry {
        var procs: Set<GuardProc>
        var noStop: Set<GuardProc>      // background policy only, never paused
        var duty: Double                // share of each window it may run; 1 = no pausing
        var since: UInt64               // when the first process was slowed (µs since epoch)
        var pausable: Set<GuardProc> { duty < 1 ? procs.subtracting(noStop) : [] }
    }
    private struct Saved: Codable { var stopped: [GuardProc]; var demoted: [GuardProc] }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var demoted: Set<GuardProc> = []      // background policy applied by us
    private var stopped: Set<GuardProc> = []      // being duty-cycled (may be mid-stop at any time)
    private var published: (Set<GuardProc>, Set<GuardProc>)?   // what is on disk and in the crash arrays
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

    /// Slows every process in `procs` to `duty`, replacing what was set for `key` before.
    /// Processes that left the set are restored; new ones are slowed. `noStop` are never paused.
    func apply(key: String, procs: [GuardProc], noStop: Set<GuardProc> = [], duty: Double) {
        installCrashHandlers()
        lock.lock()
        let new = Set(procs), old = entries[key]
        for p in (old?.procs ?? []).subtracting(new) { restore(p) }
        let duty = duty >= Self.fullDuty ? 1 : max(duty, 0.05)
        entries[key] = Entry(procs: new, noStop: noStop, duty: duty, since: old?.since ?? Self.nowMicros)
        for p in new { demote(p) }
        rebuildLocked()
        lock.unlock()
        // A new share takes effect with the next window (at most 0.2 s away), so changing it never adds a stall.
        if duty < 1 { startCycler() }
    }

    /// Gives `key` its speed back, along with processes it started meanwhile: children inherit the background policy.
    func release(key: String) {
        lock.lock()
        if let e = entries.removeValue(forKey: key) {
            for p in e.procs { restore(p) }
            let held = Set(entries.values.flatMap(\.procs))
            for p in Self.descendants(of: e.procs, startedAfter: e.since) where !held.contains(p) { unDemote(p) }
        }
        rebuildLocked()
        lock.unlock()
    }

    /// Resumes and restores everything. Safe to call any number of times, from any thread.
    func releaseAll() {
        lock.lock()
        let all = Array(entries.values)
        entries.removeAll()
        for e in all {
            for p in e.procs { restore(p) }
            for p in Self.descendants(of: e.procs, startedAfter: e.since) { unDemote(p) }
        }
        rebuildLocked()
        stopWatchdogLocked()
        lock.unlock()
        wake.signal()
    }

    func duty(of key: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return entries[key]?.duty
    }

    static let fullDuty = 0.93      // pausing for less than this is not worth the signals
    static var nowMicros: UInt64 { UInt64(Date().timeIntervalSince1970 * 1_000_000) }

    var activeKeys: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(entries.keys)
    }

    /// Drops processes that exited. An entry stays, even empty, until it is released: its job may start new ones.
    func prune() {
        lock.lock()
        for (k, e) in entries {
            let alive = e.procs.filter(\.isAlive)
            if alive.count != e.procs.count { entries[k]?.procs = alive; entries[k]?.noStop.formIntersection(alive) }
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
            wantStopped.formUnion(e.pausable)
        }
        for p in stopped.subtracting(wantStopped) { resume(p) }
        for p in demoted.subtracting(wantDemoted) { unDemote(p) }
        stopped = wantStopped.intersection(demoted)
        demoted = demoted.intersection(wantDemoted)
        publishLocked()
    }

    private func publishLocked() {
        guard published == nil || published! != (stopped, demoted) else { return }
        published = (stopped, demoted)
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

    /// Processes started after `startedAfter` by anything in `roots`, directly or through other processes.
    private static func descendants(of roots: Set<GuardProc>, startedAfter: UInt64) -> [GuardProc] {
        guard !roots.isEmpty else { return [] }
        var children: [pid_t: [GuardProcessTable.Row]] = [:]
        for row in GuardProcessTable.read() { children[row.ppid, default: []].append(row) }
        var out: [GuardProc] = [], queue = roots.map(\.pid), seen = Set(queue)
        while let pid = queue.popLast() {
            for c in children[pid] ?? [] where c.proc.start >= startedAfter && seen.insert(c.proc.pid).inserted {
                out.append(c.proc)
                queue.append(c.proc.pid)
            }
        }
        return out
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
            let work = entries.values.compactMap { e in e.pausable.isEmpty ? nil : (procs: e.pausable, duty: e.duty) }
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

/// Every process on the Mac: identity, parent, owner, terminal and short name. One system call, about a millisecond.
enum GuardProcessTable {
    struct Row: Sendable {
        var proc: GuardProc
        var ppid: pid_t
        var uid: uid_t
        var hasTTY: Bool
        var name: String        // the executable's name, at most 16 characters
    }

    static func read() -> [Row] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        size = list.count * stride
        guard sysctl(&mib, 4, &list, &size, nil, 0) == 0 else { return [] }
        return list.prefix(size / stride).map { k in
            let st = k.kp_proc.p_un.__p_starttime
            let name = withUnsafeBytes(of: k.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            return Row(proc: GuardProc(pid: k.kp_proc.p_pid, start: UInt64(st.tv_sec) * 1_000_000 + UInt64(st.tv_usec)),
                       ppid: k.kp_eproc.e_ppid, uid: k.kp_eproc.e_ucred.cr_uid,
                       hasTTY: k.kp_eproc.e_tdev != -1, name: name)
        }
    }
}
