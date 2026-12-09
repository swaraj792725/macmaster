import AppKit
import Darwin
import os

private let memoryLog = Logger(subsystem: "com.macmaster.app", category: "memory")

/// One app with every process it owns (helpers in its bundle plus child processes it launched),
/// or one stand-alone background process tree.
struct MemoryGroup: Identifiable, Sendable, Equatable {
    enum Kind: Sendable { case app, backgroundApp, process }
    var id: String
    var pid: pid_t
    var name: String
    var bundleID: String?
    var path: String?
    var kind: Kind
    var memory: UInt64
    var processCount: Int
    var pids: [pid_t] = []       // every process in the group (Performance Guard slows them together)
    var cpu: Double              // summed, 1.0 = one core
    var isFrontmost: Bool
    var startedAtLogin: Bool
    var isSelf: Bool

    var canQuit: Bool { !isSelf }
    var isIdle: Bool { cpu < 0.05 }
}

struct MemorySnapshot: Sendable {
    var reading: MemoryReading
    var groups: [MemoryGroup]
    /// Used memory not owned by any group above: the kernel, wired memory and system services.
    var system: UInt64
    var date = Date()

    var loginMemory: UInt64 { groups.filter { $0.startedAtLogin && !$0.isSelf }.reduce(0) { $0 + $1.memory } }
}

struct MemoryRunningApp: Sendable {
    var pid: pid_t
    var name: String
    var bundleID: String?
    var bundlePath: String?
    var isRegular: Bool
}

/// Reads every process this user can see and rolls it up per app. Blocking; call off the main thread.
enum MemoryScanner {
    private struct Proc { var pid: pid_t; var ppid: pid_t; var uid: uid_t; var start: Double }

    static func scan(apps: [MemoryRunningApp], frontPID: pid_t) -> MemorySnapshot {
        let reading = MemoryReader.read()
        let procs = processTable()
        let pids = procs.keys.filter { $0 > 1 }

        // Two CPU samples half a second apart; footprint from the second.
        let first = Dictionary(uniqueKeysWithValues: pids.compactMap { p in usage(p).map { (p, $0.cpu) } })
        Thread.sleep(forTimeInterval: 0.5)
        var footprint: [pid_t: UInt64] = [:]
        var cpu: [pid_t: Double] = [:]
        let tb = timebase
        for p in pids {
            guard let u = usage(p) else { continue }
            footprint[p] = u.mem
            if let a = first[p], u.cpu >= a { cpu[p] = Double(u.cpu - a) * tb / 1e9 / 0.5 }
        }

        let me = ProcessInfo.processInfo.processIdentifier
        let myBundle = Bundle.main.bundleIdentifier
        let myUID = getuid()
        let boot = bootTime
        let uptime = ProcessInfo.processInfo.systemUptime
        let appByPID = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let bundles = apps.compactMap { a in a.bundlePath.map { ($0 + "/", a.pid) } }.sorted { $0.0.count > $1.0.count }
        var paths: [pid_t: String] = [:]

        func owner(_ pid: pid_t) -> pid_t? {
            if appByPID[pid] != nil { return pid }
            if let path = paths[pid] ?? ProcessReader.path(of: pid) {
                paths[pid] = path
                if let hit = bundles.first(where: { path.hasPrefix($0.0) }) { return hit.1 }
            }
            var cur = procs[pid]?.ppid ?? 0
            for _ in 0..<16 where cur > 1 {
                if appByPID[cur] != nil { return cur }
                cur = procs[cur]?.ppid ?? 0
            }
            return nil
        }
        /// Topmost ancestor below launchd, for grouping stand-alone process trees.
        func root(_ pid: pid_t) -> pid_t {
            var cur = pid
            for _ in 0..<16 {
                guard let pp = procs[cur]?.ppid, pp > 1, procs[pp]?.uid == myUID else { break }
                cur = pp
            }
            return cur
        }
        func atLogin(_ pid: pid_t) -> Bool {
            guard let s = procs[pid]?.start, boot > 0, uptime > 300 else { return false }
            return s - boot < 180
        }

        var groups: [String: MemoryGroup] = [:]
        for (pid, mem) in footprint where mem > 0 {
            if let app = owner(pid).flatMap({ appByPID[$0] }) {
                let key = app.bundlePath ?? "pid:\(app.pid)"
                var g = groups[key] ?? MemoryGroup(
                    id: key, pid: app.pid, name: app.name, bundleID: app.bundleID, path: app.bundlePath,
                    kind: app.isRegular ? .app : .backgroundApp, memory: 0, processCount: 0, cpu: 0,
                    isFrontmost: app.pid == frontPID, startedAtLogin: atLogin(app.pid),
                    isSelf: app.pid == me || (myBundle != nil && app.bundleID == myBundle))
                g.memory += mem; g.processCount += 1; g.pids.append(pid); g.cpu += cpu[pid] ?? 0
                groups[key] = g
                continue
            }
            // Stand-alone processes: only the user's own, outside system locations.
            guard procs[pid]?.uid == myUID, let path = paths[pid] ?? ProcessReader.path(of: pid),
                  !OptimizerProc.isSystemPath(path) else { continue }
            paths[pid] = path
            let r = root(pid)
            let key = "proc:\(r)"
            var g = groups[key] ?? MemoryGroup(
                id: key, pid: r, name: ProcessReader.name(of: r), bundleID: nil,
                path: paths[r] ?? ProcessReader.path(of: r), kind: .process, memory: 0, processCount: 0, cpu: 0,
                isFrontmost: false, startedAtLogin: atLogin(r), isSelf: false)
            g.memory += mem; g.processCount += 1; g.pids.append(pid); g.cpu += cpu[pid] ?? 0
            groups[key] = g
        }

        let list = groups.values.filter { $0.memory >= 8 << 20 }.sorted { $0.memory > $1.memory }
        let owned = list.reduce(UInt64(0)) { $0 + $1.memory }
        let system = reading.used > owned ? reading.used - owned : reading.wired
        return MemorySnapshot(reading: reading, groups: list, system: system)
    }

    /// Running apps outside the system, with helper apps folded into the app that contains them.
    @MainActor
    static func runningApps() -> [MemoryRunningApp] {
        var apps = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && $0.bundleURL?.pathExtension == "app" }
            .map { MemoryRunningApp(pid: $0.processIdentifier, name: $0.localizedName ?? $0.bundleURL?.deletingPathExtension().lastPathComponent ?? "App",
                                    bundleID: $0.bundleIdentifier, bundlePath: $0.bundleURL?.path,
                                    isRegular: $0.activationPolicy == .regular) }
            .filter { a in a.bundlePath.map { !OptimizerProc.isSystemPath($0) } ?? false }
        // Helper apps inside another app's bundle (Claude Helper.app in Claude.app) count toward that app.
        let roots = Set(apps.compactMap(\.bundlePath))
        apps = apps.filter { a in !roots.contains { r in a.bundlePath?.hasPrefix(r + "/") == true } }
        return apps
    }

    // MARK: Pieces

    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()

    private static func usage(_ pid: pid_t) -> (cpu: UInt64, mem: UInt64)? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return rc == 0 ? (info.ri_user_time + info.ri_system_time, info.ri_phys_footprint) : nil
    }

    private static var bootTime: Double {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0 else { return 0 }
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
    }

    private static func processTable() -> [pid_t: Proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        size = list.count * stride
        guard sysctl(&mib, 4, &list, &size, nil, 0) == 0 else { return [:] }
        var out: [pid_t: Proc] = [:]
        for k in list.prefix(size / stride) {
            let st = k.kp_proc.p_un.__p_starttime
            out[k.kp_proc.p_pid] = Proc(pid: k.kp_proc.p_pid, ppid: k.kp_eproc.e_ppid,
                                        uid: k.kp_eproc.e_ucred.cr_uid,
                                        start: Double(st.tv_sec) + Double(st.tv_usec) / 1e6)
        }
        return out
    }
}

/// Cleaner › Memory: what is holding RAM, and quitting it on request.
@MainActor @Observable
final class MemoryCleaner {
    static let shared = MemoryCleaner()
    private init() {}

    static let loginItemsURL = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!

    private(set) var snapshot: MemorySnapshot?
    private(set) var isScanning = false
    private(set) var isFreeing = false
    private(set) var progress: String?
    private(set) var resultMessage: String?
    var selection: Set<String> = []
    var alsoPurge = false

    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var viewers = 0

    /// Live refresh while the Memory tab is on screen.
    func appear() {
        viewers += 1
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    func disappear() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        loop?.cancel()
        loop = nil
    }

    func refresh() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        let apps = MemoryScanner.runningApps()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let snap = await Task.detached(priority: .utility) { MemoryScanner.scan(apps: apps, frontPID: front) }.value
        snapshot = snap
        let alive = Set(snap.groups.map(\.id))
        selection.formIntersection(alive)
    }

    /// Idle apps worth quitting: not frontmost, not MacMaster, at least 150 MB.
    func selectIdle() {
        selection = Set((snapshot?.groups ?? []).filter { $0.canQuit && $0.kind != .process && !$0.isFrontmost && $0.isIdle && $0.memory >= 150 << 20 }.map(\.id))
    }

    var selectedBytes: UInt64 {
        (snapshot?.groups ?? []).filter { selection.contains($0.id) }.reduce(0) { $0 + $1.memory }
    }

    /// Quits the selected apps (gracefully, so they can ask to save), then optionally purges the file cache.
    func freeSelected() {
        guard !isFreeing, let snap = snapshot else { return }
        let targets = snap.groups.filter { selection.contains($0.id) && $0.canQuit }
        guard !targets.isEmpty || alsoPurge else { return }
        isFreeing = true
        resultMessage = nil
        let usedBefore = snap.reading.used
        let purge = alsoPurge
        Task {
            var quit: [String] = [], stuck: [String] = []
            for g in targets {
                progress = "Quitting \(g.name)…"
                let ok = await Self.quit(g)
                if ok { quit.append(g.name) } else { stuck.append(g.name) }
            }
            var purgeNote = ""
            if purge {
                progress = "Clearing the file cache…"
                let r = await ToolsAdmin.run("/usr/sbin/purge", [], prompt: "MacMaster wants to clear the file cache with the built-in purge command.")
                purgeNote = ToolsAdmin.isCancelled(r) ? " File cache not cleared (cancelled)." : r.ok ? "" : " Couldn't clear the file cache."
            }
            progress = "Measuring…"
            try? await Task.sleep(for: .seconds(1.5))
            await refresh()
            let usedAfter = snapshot?.reading.used ?? usedBefore
            let freed = usedBefore > usedAfter ? usedBefore - usedAfter : 0
            var msg = freed >= 50 << 20 ? "Freed \(Fmt.bytes(freed))." : quit.isEmpty ? "Done." : "Apps quit. macOS will hand the memory back over the next few seconds."
            if !quit.isEmpty { msg += " Quit \(Self.list(quit))." }
            if !stuck.isEmpty { msg += " \(Self.list(stuck)) didn't quit, it may be asking to save." }
            resultMessage = msg + purgeNote
            memoryLog.info("freed \(freed, privacy: .public) bytes; quit \(quit.count, privacy: .public), stuck \(stuck.count, privacy: .public)")
            selection.removeAll()
            progress = nil
            isFreeing = false
        }
    }

    func quitOne(_ g: MemoryGroup) {
        selection = [g.id]
        let purge = alsoPurge
        alsoPurge = false
        freeSelected()
        alsoPurge = purge
    }

    private static func quit(_ g: MemoryGroup) async -> Bool {
        await OptimizerProc.quit(pid: g.pid, expectedPath: g.path, name: g.name, force: false).ok
    }

    private static func list(_ names: [String]) -> String {
        names.count <= 3 ? names.joined(separator: ", ") : names.prefix(3).joined(separator: ", ") + " and \(names.count - 3) more"
    }
}
