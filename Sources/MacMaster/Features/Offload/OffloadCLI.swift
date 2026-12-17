import Foundation

/// The same program, started under another name: `mm`, or a stand-in for npm, cargo and friends.
/// A stand-in either becomes the real tool at once, or runs the command on another computer.
enum OffloadCLI {
    static func handles(_ argv: [String]) -> Bool {
        let n = ((argv.first ?? "") as NSString).lastPathComponent
        return n == "mm" || OffloadRules.tools.contains(n)
    }

    static func main(_ argv: [String]) -> Never {
        let name = (argv[0] as NSString).lastPathComponent, args = Array(argv.dropFirst())
        if name != "mm" { shim(name, args) }
        switch args.first {
        case "run":
            let w = Array(args.dropFirst().drop { $0 == "--" })
            guard !w.isEmpty else { usage() }
            decide(w, forced: true)
        case "jobs": jobs()
        case "log":
            let id = args.count > 1 ? args[1] : OffloadStore.jobs().first?.id ?? ""
            guard id.range(of: #"^job-[0-9a-f]+$"#, options: .regularExpression) != nil,
                  let d = FileManager.default.contents(atPath: "\(OffloadStore.logsFolder)/\(id).log") else { fail("No log for \(id).") }
            FileHandle.standardOutput.write(d); exit(0)
        case "stop":
            guard args.count > 1, let j = OffloadStore.jobs().first(where: { $0.id == args[1] && $0.isActive }) else { fail("No running job with that ID.") }
            kill(j.owner, SIGTERM); print("Stopping \(j.id)."); exit(0)
        default: usage()
        }
    }

    private static func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }
    private static func usage() -> Never {
        print("""
        mm run <command>   Run a command on your other computer; output and exit code arrive here
        mm jobs            What is running there, and what ran lately
        mm log [job]       Output of a job (the latest one if left out)
        mm stop <job>      Stop a job
        MM_LOCAL=1 npm …   Keep one command on this Mac
        """)
        exit(2)
    }

    private static func jobs() -> Never {
        OffloadStore.tidy()
        let all = OffloadStore.jobs().prefix(15)
        if all.isEmpty { print("No jobs yet.") }
        for j in all {
            let secs = Int((j.ended ?? Date()).timeIntervalSince(j.started))
            let what = switch j.state {
            case .done: "done"
            case .failed: "failed (exit \(j.exitCode ?? 1))"
            case .stopped: "stopped"
            case .movedBack: "ran on this Mac: \(j.note ?? "")"
            default: "\(j.state.rawValue) on \(j.hostName)"
            }
            print("\(j.id)  \(secs)s  \(what)  \(j.command)  [\((j.project as NSString).lastPathComponent)]")
        }
        exit(0)
    }

    // MARK: Stand-ins

    private static func shim(_ tool: String, _ args: [String]) -> Never {
        let env = ProcessInfo.processInfo.environment
        if env["MM_LOCAL"] != nil || env["MM_OFFLOAD_INNER"] != nil { become(tool, args) }
        setenv("MM_OFFLOAD_INNER", "1", 1)                     // what it starts isn't judged again
        decide([tool] + args, forced: false)
    }

    /// Why a command stays here, or where it goes.
    enum Plan { case here, go(OffloadRunner, String) }

    private static func decide(_ words: [String], forced: Bool) -> Never {
        func stay(_ why: String) -> Never {
            if forced { fail("Can't send it: \(why)") }
            become(words[0], Array(words.dropFirst()))
        }
        let config = OffloadStore.config()
        guard config.enabled else { stay("sending jobs is off in MacMaster.") }
        let hosts = config.hosts.filter { $0.enabled && OffloadHost.isValid($0.alias) }
        guard !hosts.isEmpty else { stay("no computer is connected in MacMaster.") }
        guard let cwd = realPath("."), let root = gitRoot(cwd) else { stay("this folder isn't a git project.") }
        let tool = words[0], args = Array(words.dropFirst())
        let found = OffloadRules.match(tool: tool, args: args, script: { script($0, cwd: cwd, root: root) })
        if !forced, found == nil { stay("") }
        let match = found ?? OffloadRules.Match(bringBack: true, needsNode: ["npm", "npx", "pnpm", "yarn", "bun", "bunx", "node"].contains(tool))
        if config.project(at: root) == nil { OffloadStore.noteSeen(root) }
        guard let project = config.project(at: root), project.allowed else { stay("\((root as NSString).lastPathComponent) isn't allowed in MacMaster.") }
        if project.sendEnv == nil, OffloadRunner.folders(from: cwd, to: root).contains(where: { !OffloadRunner.envFiles(in: $0).isEmpty }) {
            stay("the project has .env files. Choose in MacMaster whether they may be sent.")
        }
        let key = OffloadStore.hash(cwd + "\n" + words.joined(separator: "\u{1f}"))
        var history = OffloadStore.history(key)
        if !forced {
            if let u = history.localOnlyUntil, u > Date() { runHere(words, key: key, history: history) }
            let busy = isBusy()
            if let s = history.localSeconds, s < (busy ? 5 : 12) { runHere(words, key: key, history: history) }
            if config.when == .busy, !busy { runHere(words, key: key, history: history) }
        }

        catchStopSignals()
        let runner = OffloadRunner(root: root, cwd: cwd, words: words, hosts: hosts, match: match, project: project, proven: forced || history.remoteOK > 0)
        switch runner.run() {
        case .finished(let code):
            if code == 0 { history.remoteOK += 1; history.localOnlyUntil = nil; OffloadStore.save(history, key) }
            exit(code)
        case .stopped(let s):
            signal(s, SIG_DFL); raise(s); exit(128 + s)
        case .runHere(let why):
            runner.say("Running on this Mac: \(why).")
            if forced { exit(1) }
            let failedThere = why.hasPrefix("it failed on") || why.hasPrefix("its packages")
            runHere(words, key: key, history: history, failedThere: failedThere)
        }
    }

    static func isBusy() -> Bool {
        var l = [0.0]
        let load = getloadavg(&l, 1) == 1 ? l[0] : 0
        return ProcessInfo.processInfo.thermalState != .nominal || load > Double(ProcessInfo.processInfo.activeProcessorCount) * 0.6
    }

    private static func gitRoot(_ cwd: String) -> String? {
        var d = cwd
        while d.count > 1, d != OffloadStore.home {
            if FileManager.default.fileExists(atPath: d + "/.git") { return d }
            d = (d as NSString).deletingLastPathComponent
        }
        return nil
    }
    static func realPath(_ p: String) -> String? { guard let c = realpath(p, nil) else { return nil }; defer { free(c) }; return String(cString: c) }

    private static func script(_ name: String, cwd: String, root: String) -> String? {
        for d in OffloadRunner.folders(from: cwd, to: root) {
            guard let j = FileManager.default.contents(atPath: d + "/package.json") else { continue }
            return ((try? JSONSerialization.jsonObject(with: j)) as? [String: Any]).flatMap { $0["scripts"] as? [String: String] }?[name]
        }
        return nil
    }

    // MARK: The real tool

    static func find(_ tool: String) -> String? {
        if tool.contains("/") { return tool }
        let mine = realPath(OffloadStore.shimFolder), me = realPath(Bundle.main.executablePath ?? CommandLine.arguments[0])
        for d in (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map(String.init) {
            let p = d + "/" + tool
            if realPath(d) == mine || access(p, X_OK) != 0 || (me != nil && realPath(p) == me) { continue }
            return p
        }
        return nil
    }

    /// Turns this process into the real tool.
    private static func become(_ tool: String, _ args: [String]) -> Never {
        guard let path = find(tool) else { FileHandle.standardError.write(Data("\(tool): command not found\n".utf8)); exit(127) }
        var c: [UnsafeMutablePointer<CChar>?] = ([tool] + args).map { strdup($0) } + [nil]
        execv(path, &c)
        fail("\(tool): \(String(cString: strerror(errno)))")
    }

    /// Runs the real tool and remembers how long it took.
    private static func runHere(_ words: [String], key: String, history: OffloadHistory, failedThere: Bool = false) -> Never {
        guard let path = find(words[0]) else { become(words[0], Array(words.dropFirst())) }
        var attr: posix_spawnattr_t?, all = sigset_t()
        posix_spawnattr_init(&attr); sigfillset(&all); sigdelset(&all, SIGKILL); sigdelset(&all, SIGSTOP)
        posix_spawnattr_setsigdefault(&attr, &all); posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF))
        var c: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        for s in [SIGINT, SIGQUIT] { signal(s, SIG_IGN) }       // the terminal sends these to the tool as well
        offloadChild = 0
        for s in [SIGTERM, SIGHUP] { signal(s) { if offloadChild > 0 { kill(offloadChild, $0) } } }
        let t = Date()
        guard posix_spawn(&offloadChild, path, nil, &attr, &c, environ) == 0 else { become(words[0], Array(words.dropFirst())) }
        var st: Int32 = 0
        while waitpid(offloadChild, &st, 0) < 0, errno == EINTR {}
        let sig = st & 0x7f
        if sig != 0 { signal(sig, SIG_DFL); raise(sig); exit(128 + sig) }
        let code = (st >> 8) & 0xff
        var h = history
        if code == 0 { h.localSeconds = Date().timeIntervalSince(t) }
        if code == 0, failedThere { h.localOnlyUntil = Date().addingTimeInterval(7 * 86400) }
        OffloadStore.save(h, key)
        exit(code)
    }
}

nonisolated(unsafe) private var offloadChild: pid_t = 0
