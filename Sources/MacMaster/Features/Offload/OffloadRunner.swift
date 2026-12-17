import Foundation

/// Runs one command on another computer as if it ran here: same output, same exit code, results put back in the project.
/// Anything that goes wrong before the command is known to have run properly ends in `.runHere`, never in a broken command.
final class OffloadRunner {
    enum Outcome { case finished(Int32), runHere(String), stopped(Int32) }

    let root: String, cwd: String, words: [String], host: OffloadHost, match: OffloadRules.Match, project: OffloadProject, proven: Bool
    private(set) var job: OffloadJob
    private let remote: OffloadRemote
    private var log: FileHandle?
    private var sent: [String: (Int, Double)] = [:]          // path → size and time when it was sent
    private let begun = Date()

    private var dir: String { "$HOME/.macmaster/jobs/\(job.id)" }
    private var sub: String { cwd == root ? "." : String(cwd.dropFirst(root.count + 1)) }

    static let maxUpload = 300 * 1_048_576

    init(root: String, cwd: String, words: [String], host: OffloadHost, match: OffloadRules.Match, project: OffloadProject, proven: Bool) {
        self.root = root; self.cwd = cwd; self.words = words; self.host = host; self.match = match; self.project = project; self.proven = proven
        remote = OffloadRemote(alias: host.alias)
        job = OffloadJob(id: OffloadJob.newID(), project: root, command: words.joined(separator: " "), host: host.alias, hostName: host.name)
    }

    func run() -> Outcome {
        OffloadStore.save(job)
        let fm = FileManager.default
        try? fm.createDirectory(atPath: OffloadStore.logsFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        fm.createFile(atPath: "\(OffloadStore.logsFolder)/\(job.id).log", contents: nil, attributes: [.posixPermissions: 0o600])
        log = FileHandle(forWritingAtPath: "\(OffloadStore.logsFolder)/\(job.id).log")
        let r = go()
        _ = remote.run("rm -rf \"\(dir)\"; rmdir \"$HOME/.macmaster/jobs\" 2>/dev/null; true\n", timeout: 20)
        job.ended = Date()
        switch r {
        case .finished(let c): job.exitCode = c; job.state = c == 0 ? .done : .failed
        case .runHere(let why): job.state = .movedBack; job.note = why
        case .stopped(let s): job.exitCode = 128 + s; job.state = .stopped
        }
        OffloadStore.save(job)
        return r
    }

    private func go() -> Outcome {
        // 1. What to send
        guard let files = listFiles() else { return .runHere("the project's files couldn't be listed") }
        guard sent.values.reduce(0, { $0 + $1.0 }) <= Self.maxUpload else { return .runHere("the project is too large to send") }
        var lockDir = "", lockKey = "", install = ""
        if match.needsNode {
            guard let l = lockFile() else { return .runHere("it has no lock file, so packages can't be reproduced") }
            (lockDir, lockKey, install) = l
        }

        // 2. Is there room right now?
        let r = remote.run(OffloadRemote.probe + """
        umask 077; mkdir -p "\(dir)/work" && echo ready=1
        find "$HOME/.macmaster/jobs" -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} + 2>/dev/null

        """, timeout: 25)
        if let s = stopSignal() { return .stopped(s) }
        guard r.status == 0 else { return .runHere(OffloadRemote.explain(r).lowercasedFirst) }
        let d = OffloadRemote.parse(r.text)
        guard d["ready"] == "1" else { return .runHere("its disk can't be written to") }
        let cores = Double(d["cores"] ?? "") ?? 1
        if let l = Double(d["load"] ?? ""), l > max(cores * 0.75, 0.9) { return .runHere("\(host.name) is busy") }
        if let f = Double(d["free"] ?? ""), f < 1_200_000 { return .runHere("\(host.name) is low on memory") }
        if let f = Double(d["disk"] ?? ""), f < 4_000_000 { return .runHere("\(host.name) is low on disk space") }
        if (Int(d["jobs"] ?? "") ?? 0) >= 2 { return .runHere("\(host.name) already has two jobs") }
        let tool = words[0]
        for t in Set([tool == "npx" ? "npm" : tool == "bunx" ? "bun" : tool] + (match.needsNode && tool != "bun" && tool != "bunx" ? ["node"] : []))
            where OffloadRules.tools.contains(t) || t == "node" {
            guard d["tool.\(t)"] != nil else { return .runHere("\(host.name) doesn't have \(t)") }
        }

        // 3. Send
        say("Running on \(host.name) (\(job.id)). MM_LOCAL=1 in front of a command keeps it on this Mac.")
        guard send(files) else { return stopSignal().map { .stopped($0) } ?? .runHere("sending the files failed") }
        if let s = stopSignal() { return .stopped(s) }

        // 4. Start, detached: it keeps going if this Mac sleeps or the network drops
        job.state = .running; OffloadStore.save(job)
        guard remote.run(startScript(lockDir: lockDir, lockKey: lockKey, install: install)).status == 0 else { return .runHere("it couldn't be started there") }

        // 5. Follow
        let merged = Self.sameFile(1, 2)
        let code: Int32
        switch follow(merged: merged) {
        case .stopped(let s): return .stopped(s)
        case .runHere(let why): return .runHere(why)
        case .finished(let c): code = c
        }
        if code == 97 { return .runHere("its packages couldn't be installed on \(host.name)") }
        if code != 0, !proven { return .runHere("it failed on \(host.name)") }

        // 6. Results
        if match.bringBack {
            job.state = .fetching; OffloadStore.save(job)
            if !fetch() { return code == 0 ? .runHere("the results couldn't be brought back") : .finished(code) }
        }
        return .finished(code)
    }

    func say(_ s: String) { FileHandle.standardError.write(Data("[MacMaster] \(s)\n".utf8)) }

    // MARK: Files out

    private func listFiles() -> [String]? {
        guard !FileManager.default.fileExists(atPath: root + "/.gitmodules") else { return nil }
        let r = Shell.run("/usr/bin/git", ["-C", root, "ls-files", "-co", "--exclude-standard", "-z"], timeout: 30)
        guard r.ok else { return nil }
        var list = Set(r.stdout.split(separator: "\0").map(String.init).filter { !OffloadRules.isSecret($0) })
        if project.sendEnv == true { for d in foldersUp() { list.formUnion(Self.envFiles(in: d).map { relative(d + "/" + $0) }) } }
        for f in list {
            var st = stat()
            guard lstat(root + "/" + f, &st) == 0, [S_IFREG, S_IFLNK].contains(st.st_mode & S_IFMT) else { list.remove(f); continue }
            sent[f] = (Int(st.st_size), Self.time(st))
        }
        return list.sorted()
    }
    private func relative(_ p: String) -> String { String(p.dropFirst(root.count + 1)) }
    private func foldersUp() -> [String] { Self.folders(from: cwd, to: root) }
    static func folders(from cwd: String, to root: String) -> [String] {
        var d = cwd, all = [cwd]
        while d != root, d.count > root.count { d = (d as NSString).deletingLastPathComponent; all.append(d) }
        return all
    }
    static func envFiles(in d: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: d)) ?? []).filter(OffloadRules.isEnv) }
    private static func time(_ s: stat) -> Double { Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9 }

    private func send(_ files: [String]) -> Bool {
        let tar = Process(), ssh = Process(), list = Pipe(), through = Pipe()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-C", root, "--no-xattrs", "--no-mac-metadata", "-n", "--null", "-T", "-", "-czf", "-"]
        tar.standardInput = list; tar.standardOutput = through; tar.standardError = FileHandle.nullDevice
        ssh.executableURL = URL(fileURLWithPath: OffloadRemote.ssh)
        ssh.arguments = remote.arguments(["/bin/sh -c 'umask 077; tar -xzf - -C \"$HOME/.macmaster/jobs/\(job.id)/work\"'"])
        ssh.standardInput = through; ssh.standardOutput = FileHandle.nullDevice; ssh.standardError = FileHandle.nullDevice
        do { try ssh.run(); try tar.run() } catch { return false }
        try? through.fileHandleForWriting.close(); try? through.fileHandleForReading.close()
        DispatchQueue.global().async {
            try? list.fileHandleForWriting.write(contentsOf: Data(files.joined(separator: "\0").utf8) + [0]); try? list.fileHandleForWriting.close()
        }
        while tar.isRunning || ssh.isRunning { usleep(20_000); if stopSignal() != nil { tar.terminate(); ssh.terminate(); return false } }
        return tar.terminationStatus == 0 && ssh.terminationStatus == 0
    }

    // MARK: The job

    /// Folder (relative to the root), cache key and install command of the nearest lock file.
    private func lockFile() -> (String, String, String)? {
        let fm = FileManager.default
        for d in foldersUp() {
            for (f, cmd) in [("pnpm-lock.yaml", "pnpm install --frozen-lockfile"), ("package-lock.json", "npm ci --no-audit --no-fund"),
                             ("bun.lock", "bun install --frozen-lockfile"), ("bun.lockb", "bun install --frozen-lockfile"),
                             ("yarn.lock", fm.fileExists(atPath: d + "/.yarnrc.yml") ? "yarn install --immutable" : "yarn install --frozen-lockfile")] {
                guard let lock = fm.contents(atPath: d + "/" + f) else { continue }
                var all = lock + Data(root.utf8)
                for p in sent.keys.filter({ $0.hasSuffix("package.json") }).sorted() { all += fm.contents(atPath: root + "/" + p) ?? Data() }
                return (d == root ? "." : relative(d), OffloadStore.hash(all), cmd)
            }
        }
        return nil
    }

    private func startScript(lockDir: String, lockKey: String, install: String) -> String {
        let q = Shell.quote
        let env = ProcessInfo.processInfo.environment
        var vars = ["CI", "NODE_ENV", "RUST_BACKTRACE", "TZ", "LANG"].compactMap { k in env[k].map { "\(k)=\(q($0))" } }
        vars += ["NEXT_TELEMETRY_DISABLED=1", "MM_OFFLOAD_INNER=1"]
        if isatty(1) == 1, env["NO_COLOR"] == nil { vars += ["FORCE_COLOR=1", "CLICOLOR_FORCE=1", "CARGO_TERM_COLOR=always"] }
        let cache = "$HOME/.macmaster/cache"
        let packages = !match.needsNode ? "" : """
        c="\(cache)/\(lockKey)-$(node -v 2>/dev/null || echo bun).tgz"
        cd "$W"/\(q(lockDir)) || exit 97
        if [ -f "$c" ]; then touch "$c"; tar -xzf "$c" -C "$W" || exit 97
        else
          mkdir -p "\(cache)"; env -u NODE_ENV \(install) >> "$J/prepare" 2>&1 || exit 97
          (cd "$W" && find . -name node_modules -type d -prune -print0 | tar --null -T - -cf - | gzip -1 > "$c.$$" && mv "$c.$$" "$c") 2>/dev/null || rm -f "$c.$$"
          while [ "$(du -sk "\(cache)" | cut -f1)" -gt 5242880 ]; do o=$(find "\(cache)" -maxdepth 1 -name '*.tgz' -printf '%T@ %p\\n' 2>/dev/null | sort -n | head -1 | cut -d' ' -f2-); [ -n "$o" ] && [ "$o" != "$c" ] || break; rm -f "$o"; done
        fi

        """
        let script = """
        umask 077
        J="\(dir)"; W="$J/work"
        echo 1000 > /proc/self/oom_score_adj 2>/dev/null
        \(OffloadRemote.findTools)
        export npm_config_cache="\(cache)/npm" npm_config_store_dir="\(cache)/pnpm" YARN_CACHE_FOLDER="\(cache)/yarn" BUN_INSTALL_CACHE_DIR="\(cache)/bun" CARGO_HOME="\(cache)/cargo" GOMODCACHE="\(cache)/gomod" GOCACHE="\(cache)/gobuild" TMPDIR="$J/tmp"
        mkdir -p "$TMPDIR"
        \(packages)cd "$W"/\(q(sub)) || exit 97
        touch "$J/started"; sleep 0.05
        export \(vars.joined(separator: " "))
        exec \(words.map(q).joined(separator: " "))

        """
        let out = Self.sameFile(1, 2) ? "> \"$J/out\" 2>&1" : "> \"$J/out\" 2> \"$J/err\""
        // The wrapper leads its own group. When the job ends, whatever it left running goes with it.
        let wrap = "J=\"\(dir)\"; timeout --foreground -k 10 3600 nice -n 15 sh \"$J/job.sh\" \(out); echo $? > \"$J/exit.new\"; mv \"$J/exit.new\" \"$J/exit\"; trap \"\" TERM; kill -TERM 0"
        return """
        umask 077; J="\(dir)"
        cat > "$J/job.sh" <<'MACMASTER_END'
        \(script)
        MACMASTER_END
        : > "$J/out"; : > "$J/err"
        setsid nohup sh -c \(q(wrap)) < /dev/null > /dev/null 2>&1 &
        echo $! > "$J/pid"

        """
    }

    // MARK: Output

    private func follow(merged: Bool) -> Outcome {
        let streams = merged ? [Stream(name: "out", fd: 1)] : [Stream(name: "out", fd: 1), Stream(name: "err", fd: 2)]
        let full = remoteHome().map { "\($0)/.macmaster/jobs/\(job.id)/work" }
        if let full { streams.forEach { $0.rewriter = OffloadRewriter(from: full, to: root) } }
        remoteWork = full
        var lostAt: Date?
        while true {
            let running = streams.map { s in tail(s) }
            while running.contains(where: \.isRunning) {
                usleep(40_000)
                if let s = stopSignal() {
                    running.forEach { $0.terminate() }
                    _ = remote.run("p=$(cat \"\(dir)/pid\"); kill -TERM -$p; sleep 1; kill -KILL -$p 2>/dev/null; true\n", timeout: 15)
                    return .stopped(s)
                }
            }
            let r = remote.run("cd \"\(dir)\" 2>/dev/null || { echo gone; exit 0; }; if [ -f exit ]; then cat exit; elif kill -0 \"$(cat pid)\" 2>/dev/null; then echo running; else echo gone; fi\n", timeout: 20)
            if r.status == 0 {
                lostAt = nil
                let t = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if t == "gone" { return .runHere("the job disappeared from \(host.name)") }
                if let c = Int32(t) {
                    for s in streams {
                        let rest = remote.run("tail -c +\(s.count + 1) \"\(dir)/\(s.name)\"\n", timeout: 60)
                        if rest.status == 0 { s.take(rest.out, log) }
                        s.finish(log)
                    }
                    return .finished(c)
                }
            } else {
                if lostAt == nil { lostAt = Date(); say("Lost the connection to \(host.name). The job keeps running there; trying again…") }
                if Date().timeIntervalSince(lostAt!) > 600 { return .runHere("\(host.name) couldn't be reached for 10 minutes") }
                for _ in 0..<50 { usleep(100_000); if let s = stopSignal() { return .stopped(s) } }
            }
        }
    }
    private var remoteWork: String?

    private func remoteHome() -> String? {
        let h = remote.run("cd \"$HOME\" && pwd -P\n").text.trimmingCharacters(in: .whitespacesAndNewlines)
        return h.hasPrefix("/") ? h : nil
    }

    private final class Stream: @unchecked Sendable {
        let name: String, fd: Int32
        var count = 0, rewriter: OffloadRewriter?
        let lock = NSLock()
        init(name: String, fd: Int32) { self.name = name; self.fd = fd }
        func take(_ d: Data, _ log: FileHandle?) {
            lock.lock(); defer { lock.unlock() }
            count += d.count
            put(rewriter?.feed(d) ?? d, log)
        }
        func finish(_ log: FileHandle?) { lock.lock(); defer { lock.unlock() }; if let d = rewriter?.finish() { put(d, log) } }
        private func put(_ d: Data, _ log: FileHandle?) {
            guard !d.isEmpty else { return }
            try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: d)
            try? log?.write(contentsOf: d)
        }
    }

    private func tail(_ s: Stream) -> Process {
        let p = Process(), i = Pipe(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: OffloadRemote.ssh); p.arguments = remote.arguments(["/bin/sh", "-s"])
        p.standardInput = i; p.standardOutput = o; p.standardError = FileHandle.nullDevice
        let log = log
        guard (try? p.run()) != nil else { return p }
        let script = """
        cd "\(dir)" || exit 0
        tail -c +\(s.count + 1) -f \(s.name) < /dev/null & t=$!
        while [ ! -f exit ] && kill -0 "$(cat pid)" 2>/dev/null; do sleep 0.2; done
        sleep 0.2; kill $t

        """
        try? i.fileHandleForWriting.write(contentsOf: Data(script.utf8)); try? i.fileHandleForWriting.close()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            while true { let d = o.fileHandleForReading.availableData; if d.isEmpty { break }; s.take(d, log) }
            done.signal()
        }
        readers.append(done)
        return p
    }
    private var readers: [DispatchSemaphore] = []

    static func sameFile(_ a: Int32, _ b: Int32) -> Bool {
        var x = stat(), y = stat()
        return fstat(a, &x) == 0 && fstat(b, &y) == 0 && x.st_dev == y.st_dev && x.st_ino == y.st_ino
    }

    // MARK: Files back

    /// Brings back what the job made or changed. Never replaces a file that changed here meanwhile.
    private func fetch() -> Bool {
        let hold = "\(OffloadStore.asideFolder)/\(job.id)/incoming", fm = FileManager.default
        try? fm.createDirectory(atPath: hold, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let get = """
        cd "\(dir)/work" && find . \\( -name node_modules -o -name .git -o -path '*/.next/cache' -o -path '*/.next/dev' -o -name .turbo -o -name .cache \\) -prune -o \\( -type f -o -type l \\) -cnewer ../started -print0 | tar --null -T - -czf -

        """
        let p = Process(), ssh = Process(), i = Pipe(), mid = Pipe()
        ssh.executableURL = URL(fileURLWithPath: OffloadRemote.ssh); ssh.arguments = remote.arguments(["/bin/sh", "-s"])
        ssh.standardInput = i; ssh.standardOutput = mid; ssh.standardError = FileHandle.nullDevice
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar"); p.arguments = ["-xzf", "-", "-C", hold]
        p.standardInput = mid; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try ssh.run(); try p.run() } catch { return false }
        try? mid.fileHandleForWriting.close(); try? mid.fileHandleForReading.close()
        try? i.fileHandleForWriting.write(contentsOf: Data(get.utf8)); try? i.fileHandleForWriting.close()
        ssh.waitUntilExit(); p.waitUntilExit()
        guard ssh.terminationStatus == 0, p.terminationStatus == 0 else { return false }
        place(from: hold)
        return true
    }

    /// Split from `fetch` so the rules about your files can be tested alone.
    func place(from hold: String) {
        let fm = FileManager.default
        var made = Set<String>()
        let all = (fm.enumerator(atPath: hold)?.allObjects as? [String]) ?? []
        for f in all.sorted() {
            var st = stat()
            guard lstat(hold + "/" + f, &st) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFLNK, !OffloadRules.isSecret(f) else { continue }
            let target = root + "/" + f
            if kind == S_IFLNK {                                   // only links that stay inside the project
                let to = (try? fm.destinationOfSymbolicLink(atPath: hold + "/" + f)) ?? "/"
                let full = (((target as NSString).deletingLastPathComponent + "/" + to) as NSString).standardizingPath
                guard !to.hasPrefix("/"), full.hasPrefix(root + "/") else { continue }
            }
            guard staysInside(target) else { continue }
            made.insert(f)
            var here = stat()
            if lstat(target, &here) == 0 {
                let t = Self.time(here)
                let changed = sent[f].map { $0.1 != t || $0.0 != Int(here.st_size) } ?? (t > begun.timeIntervalSince1970)
                if changed || here.st_mode & S_IFMT == S_IFDIR { job.conflicts.append(f); continue }
            }
            if kind == S_IFREG { fixPaths(hold + "/" + f, Int(st.st_size)) }
            try? fm.createDirectory(atPath: (target as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if rename(hold + "/" + f, target) != 0 {
                try? fm.removeItem(atPath: target)
                guard (try? fm.moveItem(atPath: hold + "/" + f, toPath: target)) != nil else { job.conflicts.append(f); continue }
            }
            chmod(target, kind == S_IFREG ? (st.st_mode & 0o111 != 0 ? 0o755 : 0o644) : 0o755)
            job.filesBack += 1
        }
        clearStale(made)
        if job.conflicts.isEmpty { try? fm.removeItem(atPath: hold) }
        else { say("\(job.conflicts.count) file(s) changed here while it ran and were left as they are. The other version: \(hold)") }
    }

    /// No folder on the way may be a link that leads out of the project.
    private func staysInside(_ target: String) -> Bool {
        var d = (target as NSString).deletingLastPathComponent
        while d.count > root.count {
            var st = stat()
            if lstat(d, &st) == 0, st.st_mode & S_IFMT != S_IFDIR { return false }
            d = (d as NSString).deletingLastPathComponent
        }
        return d == root
    }

    /// Build output names its own folder in places; make it name the one on this Mac.
    private func fixPaths(_ path: String, _ size: Int) {
        guard let from = remoteWork, size < 8_000_000, let d = FileManager.default.contents(atPath: path), d.range(of: Data(from.utf8)) != nil,
              String(data: d, encoding: .utf8) != nil else { return }
        var r = OffloadRewriter(from: from, to: root)
        let new = r.feed(d) + r.finish()
        if let h = FileHandle(forWritingAtPath: path) { try? h.truncate(atOffset: 0); try? h.write(contentsOf: new); try? h.close() }
    }

    /// A build replaces its output folder. Old files it no longer makes are put aside, not deleted.
    private func clearStale(_ made: Set<String>) {
        let fm = FileManager.default
        var tops = Set<String>()
        for f in made {
            let parts = f.split(separator: "/").map(String.init)
            if let i = parts.dropLast().firstIndex(where: OffloadRules.outputFolders.contains) { tops.insert(parts[...i].joined(separator: "/")) }
        }
        for t in tops where !sent.keys.contains(where: { $0.hasPrefix(t + "/") }) {
            for f in (fm.enumerator(atPath: root + "/" + t)?.allObjects as? [String]) ?? [] {
                let rel = t + "/" + f
                guard !made.contains(rel), !OffloadRules.keptInside.contains(f.split(separator: "/").first.map(String.init) ?? "") else { continue }
                var st = stat()
                guard lstat(root + "/" + rel, &st) == 0, st.st_mode & S_IFMT != S_IFDIR, Self.time(st) < begun.timeIntervalSince1970 else { continue }
                let to = "\(OffloadStore.asideFolder)/\(job.id)/replaced/\(rel)"
                try? fm.createDirectory(atPath: (to as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try? fm.moveItem(atPath: root + "/" + rel, toPath: to)
            }
        }
    }
}

extension String {
    /// "It can't be reached" → "it can't be reached", for use inside a sentence.
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

// MARK: Stop requests

nonisolated(unsafe) private var offloadSignal: sig_atomic_t = 0
func stopSignal() -> Int32? { offloadSignal == 0 ? nil : offloadSignal }
func catchStopSignals() { for s in [SIGINT, SIGTERM, SIGHUP] { signal(s) { offloadSignal = $0 } }; signal(SIGPIPE, SIG_IGN) }
