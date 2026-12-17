import AppKit
import Darwin

/// One thing the guard can slow: an app, or the jobs of one kind an app started (every `node` under Claude).
struct GuardUnit: Sendable, Identifiable {
    enum Kind: Sendable { case app, job }
    var id: String
    var kind: Kind
    var name: String
    var pid: pid_t                  // for the icon: the app, or the app that started the job
    var appKey: String?             // the app it is or belongs to: bundle id, else path
    var bundleID: String?
    var hostName: String?           // jobs: the app that started them
    var hostInFront = false         // apps: in front themselves
    var isRegular = true            // has a Dock icon
    var procs: [GuardProc] = []
    var busy: Set<GuardProc> = []   // used CPU lately, or just started
    var noStop: Set<GuardProc> = [] // pausing them would confuse the shell they run in
    var cpu = 0.0                   // cores
    var busiest: pid_t = 0
}

struct GuardScan: Sendable {
    var units: [GuardUnit] = []
    /// Busy system processes: name and cores.
    var system: [(name: String, cpu: Double)] = []
}

/// Reads all processes and sorts them into apps and the jobs they started. Keeps the previous CPU times, so one
/// pass per tick is enough. Use from one task at a time, off the main thread.
final class GuardScanner: @unchecked Sendable {
    private struct Owner { var unit: String?; var host: pid_t? }

    private let lock = NSLock()
    private var last: [GuardProc: UInt64] = [:]
    private var lastAt: DispatchTime?
    private var owners: [GuardProc: Owner] = [:]        // a job keeps its owner even when its parent exits
    private var paths: [GuardProc: String] = [:]
    private var system: [(name: String, cpu: Double)] = []
    private var systemAt: DispatchTime?
    private let me = getpid()
    private let uid = getuid()

    /// Live tools the user talks to. They count as part of the app they run in, so only what they start is a job.
    private static let interactive: Set<String> = [
        "claude", "codex", "gemini", "opencode", "cursor-agent", "copilot", "aider", "disclaimer",
        "ssh", "sshd", "sshd-session", "mosh-client", "tmux", "tmux: server", "screen", "login", "sudo", "vim", "nvim", "emacs", "less", "man",
        "gopls", "rust-analyzer", "clangd", "sourcekit-lsp",
    ]
    private static let shells: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "nu", "-zsh", "-bash", "-sh", "-fish"]

    func scan(apps: [MemoryRunningApp], frontPID: pid_t) -> GuardScan {
        lock.lock(); defer { lock.unlock() }
        let table = GuardProcessTable.read()
        let now = DispatchTime.now()
        let seconds = lastAt.map { Double(now.uptimeNanoseconds - $0.uptimeNanoseconds) / 1e9 } ?? 0
        var times: [GuardProc: UInt64] = [:]
        var cpu: [pid_t: Double] = [:]
        for row in table where row.uid == uid && row.proc.pid > 1 {
            guard let t = Self.cpuTime(row.proc.pid) else { continue }
            times[row.proc] = t
            // A process that started since the last pass has used all its time since then.
            let before = last[row.proc] ?? (row.proc.start + UInt64(seconds * 1e6) > GuardThrottler.nowMicros ? 0 : t)
            if seconds > 0.2, t >= before { cpu[row.proc.pid] = Double(t - before) * Self.timebase / 1e9 / seconds }
        }
        last = times
        lastAt = now
        var out = GuardScan()
        out.units = sort(table, apps: apps, frontPID: frontPID, cpu: cpu)
        out.system = systemLoad(now)
        return out
    }

    /// Quick pass between scans: processes that started lately and belong to one of `ids`.
    func newcomers(for ids: Set<String>, apps: [MemoryRunningApp]) -> [String: GuardUnit] {
        lock.lock(); defer { lock.unlock() }
        let units = sort(GuardProcessTable.read(), apps: apps, frontPID: 0, cpu: [:])
        return Dictionary(units.filter { ids.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func forget() {
        lock.lock(); defer { lock.unlock() }
        last = [:]; lastAt = nil; owners = [:]; paths = [:]; system = []; systemAt = nil
    }

    // MARK: Sorting

    private func sort(_ table: [GuardProcessTable.Row], apps: [MemoryRunningApp], frontPID: pid_t, cpu: [pid_t: Double]) -> [GuardUnit] {
        let rows = Dictionary(table.map { ($0.proc.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let appByPID = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        let bundles = apps.compactMap { a in a.bundlePath.map { (prefix: $0 + "/", pid: a.pid) } }.sorted { $0.prefix.count > $1.prefix.count }
        owners = owners.filter { rows[$0.key.pid]?.proc == $0.key }
        paths = paths.filter { rows[$0.key.pid]?.proc == $0.key }

        func path(_ row: GuardProcessTable.Row) -> String {
            if let p = paths[row.proc] { return p }
            let p = ProcessReader.path(of: row.proc.pid) ?? ""
            paths[row.proc] = p
            return p
        }
        func appKey(_ a: MemoryRunningApp) -> String { a.bundlePath ?? "pid:\(a.pid)" }

        /// Which unit a process belongs to. Parents are asked first, so whatever a job starts is judged by its host.
        func owner(_ pid: pid_t, depth: Int = 0) -> Owner {
            guard depth < 40, let row = rows[pid], pid > 1, row.uid == uid else { return Owner(unit: nil, host: nil) }
            if let known = owners[row.proc], known.host.map({ appByPID[$0] != nil }) ?? true { return known }
            var result: Owner
            if pid == me {
                result = Owner(unit: nil, host: me)
            } else if let a = appByPID[pid] {
                result = Owner(unit: appKey(a), host: pid)
            } else {
                let parent = row.ppid > 1 ? owner(row.ppid, depth: depth + 1) : Owner(unit: nil, host: nil)
                let file = path(row)
                if parent.host == me {
                    result = parent
                } else if let b = bundles.first(where: { file.hasPrefix($0.prefix) && (parent.host == nil || parent.host == $0.pid) }) {
                    result = Owner(unit: appByPID[b.pid].map(appKey), host: b.pid)      // the app's own helper
                } else if let h = parent.host, let a = appByPID[h] {
                    let own = Self.interactive.contains(row.name) || (Self.shells.contains(row.name) && row.hasTTY)
                    result = Owner(unit: own ? appKey(a) : "job:\(appKey(a))|\(row.name)", host: h)
                } else if file.isEmpty || Self.interactive.contains(row.name)
                            || (OptimizerProc.isSystemPath(file) && !row.hasTTY && parent.unit == nil) {
                    result = Owner(unit: nil, host: nil)                                // macOS itself
                } else {
                    result = Owner(unit: "job:|\(row.name)", host: nil)
                }
            }
            owners[row.proc] = result
            return result
        }

        let fresh = GuardThrottler.nowMicros - 8_000_000
        var units: [String: GuardUnit] = [:]
        var top: [String: Double] = [:]
        for row in table where row.uid == uid && row.proc.pid > 1 {
            let o = owner(row.proc.pid)
            guard let id = o.unit else { continue }
            let app = o.host.flatMap { appByPID[$0] }
            let isJob = id.hasPrefix("job:")
            var u = units[id] ?? GuardUnit(
                id: id, kind: isJob ? .job : .app, name: isJob ? row.name : app?.name ?? row.name, pid: app?.pid ?? row.proc.pid,
                appKey: app.map { $0.bundleID ?? $0.bundlePath ?? $0.name }, bundleID: isJob ? nil : app?.bundleID,
                hostName: isJob ? app?.name : nil, hostInFront: app != nil && app?.pid == frontPID, isRegular: app?.isRegular ?? false)
            let c = cpu[row.proc.pid] ?? 0
            u.cpu += c
            u.procs.append(row.proc)
            if c >= 0.02 || row.proc.start > fresh { u.busy.insert(row.proc) }
            // An interactive shell notices when its own child stops and takes the terminal back.
            if row.hasTTY, let p = rows[row.ppid], p.hasTTY, Self.shells.contains(p.name) { u.noStop.insert(row.proc) }
            if c > top[id] ?? -1 { top[id] = c; u.busiest = row.proc.pid }
            units[id] = u
        }
        return Array(units.values)
    }

    // MARK: Readings

    private static let timebase: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()

    private static func cpuTime(_ pid: pid_t) -> UInt64? {
        var info = rusage_info_v2()
        let rc = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return rc == 0 ? info.ri_user_time + info.ri_system_time : nil
    }

    /// Other users' processes can't be read directly; `ps` may. Once every 15 s is plenty.
    private func systemLoad(_ now: DispatchTime) -> [(name: String, cpu: Double)] {
        if let at = systemAt, now.uptimeNanoseconds - at.uptimeNanoseconds < 15_000_000_000 { return system }
        systemAt = now
        let r = Shell.run("/bin/ps", ["-Axo", "pcpu=,comm="], timeout: 5)
        guard r.ok else { return system }
        var sum: [String: Double] = [:]
        for line in r.stdout.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, let v = Double(parts[0]), v >= 1 else { continue }
            let file = parts[1].trimmingCharacters(in: .whitespaces)
            let name = (file as NSString).lastPathComponent
            if GuardSystemWork.names[name] != nil { sum[name, default: 0] += v / 100 }
        }
        system = sum.map { (name: $0.key, cpu: $0.value) }.sorted { $0.cpu > $1.cpu }
        return system
    }

    /// What a process is doing, in a word or two: "next build", "vitest", "study". Shown in the window only.
    static func task(of pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }          // executable path
        while i < size, buf[i] == 0 { i += 1 }          // padding
        var args: [String] = []
        while i < size, args.count < min(argc, 12) {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return describe(args)
    }

    static func describe(_ args: [String]) -> String? {
        var words = Array(args.dropFirst())
        if words.first == "-m" { words.removeFirst() }                          // python -m pytest
        guard let k = words.firstIndex(where: { !$0.hasPrefix("-") && !$0.isEmpty }), k < 3 else { return nil }
        var file = (words[k] as NSString).lastPathComponent
        if ["-c", "-e", "-p"].contains(k > 0 ? words[k - 1] : "") || file.contains(" ") { return nil }
        // …/node_modules/vitest/dist/workers/forks.js says more as "vitest".
        let parts = words[k].components(separatedBy: "/")
        if let n = parts.lastIndex(of: "node_modules"), n + 1 < parts.count {
            file = parts[n + 1].hasPrefix("@") && n + 2 < parts.count ? parts[n + 2] : parts[n + 1]
            if file == ".bin", let l = parts.last { file = l }
        }
        for ext in [".js", ".mjs", ".cjs", ".ts", ".py"] where file.hasSuffix(ext) { file.removeLast(ext.count) }
        // A plain second word is usually the command: "next build", "npm run".
        if k + 1 < words.count, words[k + 1].count <= 16, words[k + 1].allSatisfy({ $0.isLetter || $0 == "-" || $0 == ":" }), !words[k + 1].hasPrefix("-") {
            file += " " + words[k + 1]
        }
        return String(file.prefix(40))
    }
}

/// macOS's own heavy lifters, in plain words. The guard never touches them; it says what they are.
enum GuardSystemWork {
    static let names: [String: String] = [
        "mediaanalysisd": "macOS is analyzing your photos and videos",
        "photoanalysisd": "Photos is recognizing faces and scenes",
        "photolibraryd": "Photos is updating its library",
        "mds_stores": "Spotlight is indexing files",
        "mds": "Spotlight is indexing files",
        "mdworker_shared": "Spotlight is indexing files",
        "mdbulkimport": "Spotlight is indexing files",
        "corespotlightd": "Spotlight is indexing app content",
        "spotlightknowledged": "Spotlight is indexing app content",
        "backupd": "Time Machine is backing up",
        "cloudd": "iCloud is syncing",
        "bird": "iCloud Drive is syncing",
        "fileproviderd": "Cloud files are syncing",
        "softwareupdated": "macOS is preparing an update",
        "XProtectRemediatorSheepSwap": "macOS is checking for malware",
        "XprotectService": "macOS is checking an app for malware",
        "syspolicyd": "macOS is checking newly built or downloaded apps",
        "trustd": "macOS is checking signatures",
        "WindowServer": "Drawing windows and effects",
        "kernel_task": "macOS is holding the CPU back to cool down",
        "coreaudiod": "Playing or recording audio",
    ]
    static func text(_ name: String) -> String { names[name] ?? name }
}
