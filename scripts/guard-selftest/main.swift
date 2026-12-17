// Performance Guard mechanism self-test. Spawns throwaway `yes` processes, throttles only those, kills them at the end.
// Run: scripts/guard-selftest.sh
import Foundation
import AppKit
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
    t.apply(key: "victim", procs: [GuardProc.current(target)!], duty: 0.5)
    print("victim ready")
    if args[3] == "hang" { while true { sleep(1) } }
    exit(0)
}

// MARK: List mode (read only): how the guard would sort what is running right now
if args.contains("--list") {
    var apps = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.pathExtension == "app" && !OptimizerProc.isSystemPath($0.bundleURL!.path) }
        .map { MemoryRunningApp(pid: $0.processIdentifier, name: $0.localizedName ?? "App", bundleID: $0.bundleIdentifier,
                                bundlePath: $0.bundleURL?.path, isRegular: $0.activationPolicy == .regular) }
    let roots = Set(apps.compactMap(\.bundlePath))      // helper apps count as the app that contains them
    apps.removeAll { x in roots.contains { x.bundlePath!.hasPrefix($0 + "/") } }
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    let s = GuardScanner()
    _ = s.scan(apps: apps, frontPID: front)
    Thread.sleep(forTimeInterval: 3)
    let t = DispatchTime.now()
    let r = s.scan(apps: apps, frontPID: front)
    let ms = Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6
    for u in r.units.sorted(by: { $0.cpu > $1.cpu }).prefix(18) {
        print(f(u.cpu * 100), u.kind, u.name, u.hostName ?? "-", u.hostInFront ? "front" : "", "\(u.busy.count)/\(u.procs.count)", "tty:\(u.noStop.count)", u.kind == .job ? GuardScanner.task(of: u.busiest) ?? "" : "")
    }
    print("system:", r.system.prefix(6).map { "\($0.name) \(f($0.cpu * 100))" })
    print(String(format: "scan took %.0f ms", ms))
    exit(0)
}

let ncpu = Int(sysconf(_SC_NPROCESSORS_ONLN))
print("cores: \(ncpu)")

// MARK: 1. Level 1 under contention
print("\n[1] Level 1 (background QoS) with the CPU contended by \(ncpu * 2) busy processes")
let target = spawnYes()
let others = (0..<(ncpu * 2 - 1)).map { _ in spawnYes() }
// Whoever runs this test may be in the background itself (a live Performance Guard), and children inherit that.
for p in others + [target] { setpriority(PRIO_DARWIN_PROCESS, id_t(p), 0) }
Thread.sleep(forTimeInterval: 1)
let throttler = GuardThrottler(stateURL: stateURL)
let before = cpuPercent(target, 4)
print("  before: \(f(before)) of one core, background = \(bgFlag(target))")
throttler.apply(key: "t", procs: [GuardProc.current(target)!], duty: 1)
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
throttler.apply(key: "t", procs: [gp], duty: 0.5)
Thread.sleep(forTimeInterval: 1)
let firm = cpuPercent(target, 4)
print("  level 2 (target 50%): \(f(firm))")
check(abs(firm - free * 0.5) < 15, "level 2 is about half")
throttler.apply(key: "t", procs: [gp], duty: 0.25)
Thread.sleep(forTimeInterval: 1)
let strict = cpuPercent(target, 4)
print("  level 3 (target 25%): \(f(strict))")
check(abs(strict - free * 0.25) < 12, "level 3 is about a quarter")
throttler.apply(key: "t", procs: [gp], duty: 1)
Thread.sleep(forTimeInterval: 1)
let step = cpuPercent(target, 3)
print("  back to level 1: \(f(step)), status \(status(target))")
check(step > free * 0.85, "stepping down to level 1 stops the duty cycle")
throttler.apply(key: "t", procs: [gp], duty: 0.5)
Thread.sleep(forTimeInterval: 0.5)
throttler.release(key: "t")
Thread.sleep(forTimeInterval: 0.3)
check(status(target) == "running" && bgFlag(target) == 0, "release: running, normal priority (\(status(target)))")
let rel = cpuPercent(target, 3)
print("  after release: \(f(rel))")
check(rel > free * 0.85, "full speed after release")
throttler.apply(key: "t", procs: [gp], duty: 0.25)
Thread.sleep(forTimeInterval: 0.7)
throttler.releaseAll()
Thread.sleep(forTimeInterval: 0.3)
check(status(target) == "running" && bgFlag(target) == 0, "releaseAll: running, normal priority")
check(cpuPercent(target, 2) > free * 0.85, "full speed after teardown")

// MARK: 3. Process exits while throttled
print("\n[3] Process exits while stopped")
let doomed = spawnYes()
throttler.apply(key: "d", procs: [GuardProc.current(doomed)!], duty: 0.25)
Thread.sleep(forTimeInterval: 0.6)
kill(doomed, SIGKILL)
Thread.sleep(forTimeInterval: 0.6)
throttler.prune()
check(throttler.activeKeys == ["d"], "the job stays known while nothing of it runs")
throttler.release(key: "d")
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

// MARK: 5. Processes a slowed job starts
print("\n[5] Children of a slowed job")
let shell = Process()
shell.executableURL = URL(fileURLWithPath: "/bin/sh")
shell.arguments = ["-c", "read go; yes >/dev/null & echo $!; wait"]
let toShell = Pipe(), fromShell = Pipe()
shell.standardInput = toShell; shell.standardOutput = fromShell
try! shell.run()
spawned.append(shell.processIdentifier)
throttler.apply(key: "job", procs: [GuardProc.current(shell.processIdentifier)!], duty: 1)
Thread.sleep(forTimeInterval: 0.3)
toShell.fileHandleForWriting.write(Data("go\n".utf8))
let kid = pid_t(String(decoding: fromShell.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
spawned.append(kid)
Thread.sleep(forTimeInterval: 0.5)
check(bgFlag(kid) == 1, "a child inherits the background policy")
throttler.release(key: "job")
Thread.sleep(forTimeInterval: 0.5)
check(bgFlag(kid) == 0, "release frees the child too, though it was never listed")

// MARK: 6. Sorting processes into apps and jobs (this test plays the app)
print("\n[6] Scanner: the jobs an app started")
let scanner = GuardScanner()
let host = MemoryRunningApp(pid: shell.processIdentifier, name: "Host", bundleID: "test.host", bundlePath: "/Applications/Host.app", isRegular: true)
_ = scanner.scan(apps: [host], frontPID: host.pid)
Thread.sleep(forTimeInterval: 1.5)
let scan = scanner.scan(apps: [host], frontPID: host.pid)
let mine = scan.units.first { $0.procs.contains { $0.pid == kid } }
print("  found \(scan.units.count) units; child is in \(mine?.id ?? "none"), \(f((mine?.cpu ?? 0) * 100))")
check(mine?.kind == .job && mine?.hostName == "Host" && mine?.hostInFront == true, "a child of the app in front is a job of its own")
check((mine?.cpu ?? 0) > 0.7, "its CPU use is measured")
check(!GuardScanner().scan(apps: [], frontPID: 0).units.contains { $0.procs.contains { $0.pid == kid } }, "what MacMaster itself started is never offered")
kill(kid, SIGKILL); kill(shell.processIdentifier, SIGKILL)
let orphan = spawnYes()
let hostApp = MemoryRunningApp(pid: orphan, name: "Host", bundleID: "test.host", bundlePath: "/Applications/Host.app", isRegular: true)
check(scanner.scan(apps: [hostApp], frontPID: orphan).units.contains { $0.kind == .app && $0.hostInFront && $0.procs.first?.pid == orphan }, "the app in front is an app, marked in front")
kill(orphan, SIGKILL)
check(GuardScanner.describe(["node", "/x/node_modules/.bin/next", "build"]) == "next build", "names next build")
check(GuardScanner.describe(["node", "/x/node_modules/vitest/dist/workers/forks.js"]) == "vitest", "names vitest")
check(GuardScanner.describe(["python3", "-m", "pytest", "-q"]) == "pytest", "names pytest")
check(GuardScanner.describe(["zsh", "-c", "secret stuff"]) == nil, "never shows inline scripts")

// MARK: 7. Budget arithmetic
print("\n[7] Budget")
func d(_ id: String, _ usage: Double, _ imp: GuardImportance, duty: Double = 1, pausable: Bool = true) -> GuardPolicy.Demand {
    GuardPolicy.Demand(id: id, usage: usage, duty: duty, importance: imp, pausable: pausable)
}
let b = GuardPolicy.budget(stress: .warm, mode: .coolQuiet, cores: 10, untouchable: 1.5, squeeze: 0)
check(abs(b - 2.5) < 0.01, "warm, Cool & Quiet: 4 of 10 cores in total, 2.5 for background work")
check(GuardPolicy.budget(stress: .critical, mode: .balanced, cores: 10, untouchable: 9, squeeze: 1) >= 0.6, "background work never drops to nothing")
let sh = GuardPolicy.shares([d("build", 4, .normal), d("batch", 4, .low), d("small", 0.2, .low)], budget: 2.5, stress: .warm)
print("  \(sh.mapValues { (($0 * 100).rounded()) / 100 })")
check(sh["small"] == 1, "small work is left at full speed")
check(sh["build"]! > sh["batch"]!, "work you wait for gets more than work nobody watches")
let again = GuardPolicy.shares([d("build", 4 * 0.4, .normal, duty: 0.4)], budget: 2, stress: .warm)
check(abs(again["build"]! - 0.5) < 0.01, "a held job is judged by what it wants, not by what it gets")
var duty = 1.0, worst = 0.0
for _ in 0..<12 { let n = GuardPolicy.step(from: duty, to: 0.3); worst = max(worst, duty - n); duty = n }
check(abs(duty - 0.3) < 0.04, "settles at its goal")
var up = 0.3
for _ in 0..<8 { up = GuardPolicy.step(from: up, to: 1) }
check(up >= 0.93, "speed comes back within eight steps")

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
cleanup()
exit(failures == 0 ? 0 : 1)
