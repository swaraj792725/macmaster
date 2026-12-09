// Performance Guard mechanism self-test. Spawns throwaway `yes` processes, throttles only those, kills them at the end.
// Run: scripts/guard-selftest.sh
import Foundation
import Darwin

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("guard-selftest", isDirectory: true)
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let stateURL = dir.appendingPathComponent("state.json")
let victimState = dir.appendingPathComponent("victim.json")

var spawned: [pid_t] = []
func cleanup() { for p in spawned { kill(p, SIGKILL) } }

/// Starts an orphaned `yes > /dev/null` (not our child, like any other app) and returns its pid.
func spawnYes() -> pid_t {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "yes >/dev/null 2>&1 & echo $!"]
    let out = Pipe()
    p.standardOutput = out
    try! p.run()
    p.waitUntilExit()
    let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let pid = pid_t(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    spawned.append(pid)
    return pid
}

let tb: Double = { var i = mach_timebase_info_data_t(); mach_timebase_info(&i); return Double(i.numer) / Double(i.denom) }()
func cpuTime(_ pid: pid_t) -> Double {
    var info = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
    return rc == 0 ? Double(info.ri_user_time + info.ri_system_time) * tb / 1e9 : 0
}
/// CPU percent (100 = one core) of `pid` over `secs`.
func cpuPercent(_ pid: pid_t, _ secs: Double) -> Double {
    let a = cpuTime(pid)
    Thread.sleep(forTimeInterval: secs)
    return (cpuTime(pid) - a) / secs * 100
}
func status(_ pid: pid_t) -> String {
    var info = proc_bsdinfo()
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return "gone" }
    return info.pbi_status == 4 ? "STOPPED" : "running"   // SSTOP == 4
}
/// 1 when the process runs with background policy. getpriority(PRIO_DARWIN_PROCESS) does not report it; the
/// scheduler priority does (`ps -o pri`: about 31 normally, 4 in the background).
func bgFlag(_ pid: pid_t) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-o", "pri=", "-p", String(pid)]
    let out = Pipe(); p.standardOutput = out
    try? p.run(); p.waitUntilExit()
    let pri = Int(String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 99
    return pri <= 6 ? 1 : 0
}
func f(_ x: Double) -> String { String(format: "%.0f%%", x) }
var failures = 0
func check(_ ok: Bool, _ what: String) { print(ok ? "  PASS  " : "  FAIL  ", what); if !ok { failures += 1 } }

// MARK: Victim mode (a stand-in for MacMaster that gets killed)
if args.count >= 4, args[1] == "--victim" {
    let target = pid_t(args[2])!
    let t = GuardThrottler(stateURL: victimState)
    t.apply(key: "victim", procs: [GuardProc.current(target)!], level: .firm)
    print("victim ready")
    if args[3] == "hang" { while true { sleep(1) } }
    exit(0)
}

let ncpu = Int(sysconf(_SC_NPROCESSORS_ONLN))
print("cores: \(ncpu)")

// MARK: 1. Level 1 under contention
print("\n[1] Level 1 (background QoS) with the CPU contended by \(ncpu * 2) busy processes")
let target = spawnYes()
let others = (0..<(ncpu * 2 - 1)).map { _ in spawnYes() }
_ = others
Thread.sleep(forTimeInterval: 1)
let throttler = GuardThrottler(stateURL: stateURL)
let before = cpuPercent(target, 4)
print("  before: \(f(before)) of one core, background = \(bgFlag(target))")
throttler.apply(key: "t", procs: [GuardProc.current(target)!], level: .gentle)
Thread.sleep(forTimeInterval: 1)
let during = cpuPercent(target, 4)
print("  level 1: \(f(during)), background = \(bgFlag(target))")
check(bgFlag(target) == 1, "background policy set without root")
check(during < before * 0.6, "CPU share drops under contention")
throttler.release(key: "t")
Thread.sleep(forTimeInterval: 1)
let after = cpuPercent(target, 4)
print("  restored: \(f(after)), background = \(bgFlag(target))")
check(bgFlag(target) == 0, "background policy cleared")
check(after > during * 1.5, "CPU share comes back")
for p in others { kill(p, SIGKILL) }
spawned = [target]

// MARK: 2. Level 2 / 3 duty cycle on an otherwise idle machine
print("\n[2] Duty cycle (one busy process, idle machine)")
Thread.sleep(forTimeInterval: 1)
let free = cpuPercent(target, 3)
print("  free: \(f(free))")
let gp = GuardProc.current(target)!
throttler.apply(key: "t", procs: [gp], level: .firm)
Thread.sleep(forTimeInterval: 1)
let firm = cpuPercent(target, 4)
print("  level 2 (target 50%): \(f(firm))")
check(abs(firm - free * 0.5) < 15, "level 2 is about half")
throttler.apply(key: "t", procs: [gp], level: .strict)
Thread.sleep(forTimeInterval: 1)
let strict = cpuPercent(target, 4)
print("  level 3 (target 25%): \(f(strict))")
check(abs(strict - free * 0.25) < 12, "level 3 is about a quarter")
throttler.apply(key: "t", procs: [gp], level: .gentle)
Thread.sleep(forTimeInterval: 1)
let step = cpuPercent(target, 3)
print("  back to level 1: \(f(step)), status \(status(target))")
check(step > free * 0.85, "stepping down to level 1 stops the duty cycle")
throttler.apply(key: "t", procs: [gp], level: .firm)
Thread.sleep(forTimeInterval: 0.5)
throttler.release(key: "t")
Thread.sleep(forTimeInterval: 0.3)
check(status(target) == "running" && bgFlag(target) == 0, "release: running, normal priority (\(status(target)))")
let rel = cpuPercent(target, 3)
print("  after release: \(f(rel))")
check(rel > free * 0.85, "full speed after release")
throttler.apply(key: "t", procs: [gp], level: .strict)
Thread.sleep(forTimeInterval: 0.7)
throttler.releaseAll()
Thread.sleep(forTimeInterval: 0.3)
check(status(target) == "running" && bgFlag(target) == 0, "releaseAll: running, normal priority")
check(cpuPercent(target, 2) > free * 0.85, "full speed after teardown")

// MARK: 3. Process exits while throttled
print("\n[3] Process exits while stopped")
let doomed = spawnYes()
throttler.apply(key: "d", procs: [GuardProc.current(doomed)!], level: .strict)
Thread.sleep(forTimeInterval: 0.6)
kill(doomed, SIGKILL)
Thread.sleep(forTimeInterval: 0.6)
throttler.prune()
check(throttler.activeKeys.isEmpty, "entry dropped, no crash")
throttler.releaseAll()

// MARK: 4. The controlling process dies while it holds a process stopped
func victimRun(_ how: String, killSignal: Int32, killWatchdog: Bool) -> pid_t {
    let y = spawnYes()
    let v = Process()
    v.executableURL = URL(fileURLWithPath: args[0])
    v.arguments = ["--victim", String(y), "hang"]
    let out = Pipe()
    v.standardOutput = out
    try! v.run()
    _ = out.fileHandleForReading.availableData      // wait for "victim ready"
    Thread.sleep(forTimeInterval: 1)
    print("  \(how): while guarded, \(f(cpuPercent(y, 2))) CPU")
    if killWatchdog { let k = Process(); k.executableURL = URL(fileURLWithPath: "/usr/bin/pkill"); k.arguments = ["-f", "kill -0 \(v.processIdentifier)"]; try? k.run(); k.waitUntilExit() }
    kill(v.processIdentifier, killSignal)
    v.waitUntilExit()
    return y
}

print("\n[4a] Controller gets SIGTERM")
let y1 = victimRun("SIGTERM", killSignal: SIGTERM, killWatchdog: false)
Thread.sleep(forTimeInterval: 0.5)
check(cpuPercent(y1, 1.5) > 80, "signal handler resumed it (\(f(cpuPercent(y1, 0.01))) -> status \(status(y1)))")

print("\n[4b] Controller gets SIGKILL (no handler can run): watchdog resumes it")
let y2 = victimRun("SIGKILL", killSignal: SIGKILL, killWatchdog: false)
Thread.sleep(forTimeInterval: 2.5)
check(cpuPercent(y2, 1.5) > 80, "watchdog resumed it")

print("\n[4c] SIGKILL and the watchdog is gone too: next launch recovers it")
let y3 = victimRun("SIGKILL+no watchdog", killSignal: SIGKILL, killWatchdog: true)
Thread.sleep(forTimeInterval: 2.5)
let pre = status(y3)
let frozen = cpuPercent(y3, 1) < 60 || pre == "STOPPED"
let recovered = GuardThrottler(stateURL: victimState).recoverFromLastRun()
Thread.sleep(forTimeInterval: 0.5)
print("  before recovery: \(pre), recovered \(recovered)")
check(cpuPercent(y3, 1.5) > 80, "launch-time recovery resumed it (was frozen or throttled: \(frozen))")

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
cleanup()
exit(failures == 0 ? 0 : 1)
