import SwiftUI
import AppKit

/// The app's side of sending jobs: which computers, which projects, and what is running. The work itself is done by `mm` (OffloadCLI).
@MainActor @Observable
final class OffloadManager {
    static let shared = OffloadManager()

    private(set) var config = OffloadStore.config()
    private(set) var jobs: [OffloadJob] = []
    private(set) var waiting: [String] = []              // projects that ran something heavy but aren't decided yet
    private(set) var checking: Set<String> = []
    private(set) var claudeConnected = OffloadClaude.isConnected
    private(set) var usage: [String: [OffloadUsage]] = [:]   // newest last, only while the page is open
    private(set) var unreachable: Set<String> = []
    static let keep = 60
    var message: String?

    private init() {}

    func start() { if config.enabled { installStandIns() } ; Task.detached(priority: .utility) { OffloadStore.tidy() } }

    func refresh() {
        let j = OffloadStore.jobs()
        if j.map(\.id) != jobs.map(\.id) || j.contains(where: \.isActive) || jobs.contains(where: \.isActive) { jobs = j }
        let known = Set(config.projects.map(\.path))
        let w = OffloadStore.seen().filter { !known.contains($0) && !config.allProjects }
        if w != waiting { waiting = w }
        let c = OffloadClaude.isConnected
        if c != claudeConnected { claudeConnected = c }
    }

    private func change(_ f: (inout OffloadConfig) -> Void) { f(&config); OffloadStore.save(config); refresh() }

    var isEnabled: Bool {
        get { config.enabled }
        set { change { $0.enabled = newValue }; newValue ? installStandIns() : removeStandIns() }
    }
    var when: OffloadConfig.When { get { config.when } set { change { $0.when = newValue } } }
    var allProjects: Bool { get { config.allProjects } set { change { $0.allProjects = newValue } } }

    // MARK: Computers

    /// Names in ~/.ssh/config, without patterns.
    func knownNames() -> [String] {
        let t = (try? String(contentsOfFile: OffloadStore.home + "/.ssh/config", encoding: .utf8)) ?? ""
        let have = Set(config.hosts.map(\.alias))
        return t.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.lowercased().hasPrefix("host ") }
            .flatMap { $0.dropFirst(5).split(separator: " ").map(String.init) }
            .filter { OffloadHost.isValid($0) && !have.contains($0) }
    }

    func add(_ alias: String) {
        let a = alias.trimmingCharacters(in: .whitespaces)
        guard OffloadHost.isValid(a) else { message = "Use a name from your SSH settings, or user@address."; return }
        check(a, name: a.split(separator: "@").last.map(String.init) ?? a)
    }

    func check(_ alias: String, name: String) {
        guard checking.insert(alias).inserted else { return }
        message = nil
        Task {
            let r = await Task.detached { Result { try OffloadRemote(alias: alias).check(name: name) } }.value
            checking.remove(alias)
            switch r {
            case .success(var h):
                change { c in
                    if let i = c.hosts.firstIndex(where: { $0.alias == alias }) { h.enabled = c.hosts[i].enabled; c.hosts[i] = h }
                    else { c.hosts.append(h) }
                }
                if h.tools.isEmpty { message = "\(h.name) is connected, but has none of: node, bun, cargo, go. Install what your projects need there." }
            case .failure(let e): message = "\(name): \(e.localizedDescription)"
            }
        }
    }

    /// Each job goes to the one in use that has the most to spare.
    func use(_ h: OffloadHost, _ on: Bool) { change { c in if let i = c.hosts.firstIndex(where: { $0.alias == h.alias }) { c.hosts[i].enabled = on } } }

    func remove(_ h: OffloadHost) {
        let a = NSAlert()
        a.messageText = "Remove \(h.name)?"
        a.informativeText = "MacMaster can also delete everything it put there: the folder ~/.macmaster, with its running jobs and saved packages. Nothing else on it is touched."
        a.addButton(withTitle: "Remove and Clean Up"); a.addButton(withTitle: "Only Remove Here"); a.addButton(withTitle: "Cancel")
        let r = a.runModal()
        guard r != .alertThirdButtonReturn else { return }
        change { c in c.hosts.removeAll { $0.alias == h.alias } }
        guard r == .alertFirstButtonReturn else { return }
        Task {
            let r = await Task.detached { OffloadRemote(alias: h.alias).run(OffloadRemote.removeAll, timeout: 60) }.value
            message = r.status == 0 ? "\(h.name) is clean: ~/.macmaster was deleted." : "\(h.name) was removed here, but its ~/.macmaster folder couldn't be deleted. \(OffloadRemote.explain(r))"
        }
    }

    // MARK: Meter

    /// One look at every computer in use. Asked only while the page is visible.
    func measure() async {
        guard NSApp.occlusionState.contains(.visible) else { return }
        let names = config.hosts.filter(\.enabled).map(\.alias)
        await withTaskGroup(of: (String, OffloadUsage?).self) { g in
            for a in names {
                g.addTask { await Task.detached(priority: .utility) {
                    let r = OffloadRemote(alias: a).run(OffloadUsage.script, timeout: 12)
                    return (a, r.status == 0 ? OffloadUsage(OffloadRemote.parse(r.text)) : nil)
                }.value }
            }
            for await (a, u) in g {
                if let u { unreachable.remove(a); usage[a] = ((usage[a] ?? []) + [u]).suffix(Self.keep) } else { unreachable.insert(a) }
            }
        }
    }

    /// Jobs finished elsewhere, and how long they took there. The list goes back two days.
    var savedHere: (jobs: Int, seconds: TimeInterval) {
        let d = jobs.filter { [.done, .failed].contains($0.state) }
        return (d.count, d.reduce(0) { $0 + ($1.ended ?? $1.started).timeIntervalSince($1.started) })
    }

    // MARK: Projects

    func addProject() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true
        p.message = "Choose projects whose builds and tests may run on your other computer."
        guard p.runModal() == .OK else { return }
        for u in p.urls {
            guard let path = OffloadCLI.realPath(u.path), FileManager.default.fileExists(atPath: path + "/.git") else {
                message = "\(u.lastPathComponent) isn't a git project. MacMaster uses git to know which files belong to it."; continue
            }
            decide(path, allowed: true)
        }
    }

    func decide(_ path: String, allowed: Bool) {
        change { c in
            if let i = c.projects.firstIndex(where: { $0.path == path }) { c.projects[i].allowed = allowed }
            else { c.projects.append(OffloadProject(path: path, allowed: allowed)) }
        }
    }
    func setEnv(_ path: String, _ send: Bool?) { change { c in if let i = c.projects.firstIndex(where: { $0.path == path }) { c.projects[i].sendEnv = send } } }
    func forget(_ path: String) { change { $0.projects.removeAll { $0.path == path } } }
    func hasEnv(_ path: String) -> Bool { !OffloadRunner.envFiles(in: path).isEmpty }

    // MARK: Jobs

    func stop(_ j: OffloadJob) { if j.isActive, j.owner > 1 { kill(j.owner, SIGTERM) } }
    func openLog(_ j: OffloadJob) { NSWorkspace.shared.open([URL(fileURLWithPath: "\(OffloadStore.logsFolder)/\(j.id).log")], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: NSWorkspace.OpenConfiguration()) }

    // MARK: Claude and stand-ins

    func setClaude(_ on: Bool) {
        do { try on ? OffloadClaude.connect() : OffloadClaude.disconnect() } catch { message = error.localizedDescription }
        claudeConnected = OffloadClaude.isConnected
        if on, claudeConnected { message = "Claude Code is connected. It applies to sessions you start from now on." }
    }

    private func installStandIns() {
        guard let me = Bundle.main.executablePath else { return }
        let fm = FileManager.default, dir = OffloadStore.shimFolder
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for t in ["mm"] + OffloadRules.tools {
            let p = dir + "/" + t
            if (try? fm.destinationOfSymbolicLink(atPath: p)) == me { continue }
            try? fm.removeItem(atPath: p)
            try? fm.createSymbolicLink(atPath: p, withDestinationPath: me)
        }
    }
    /// Without them every shell finds the real tools again.
    private func removeStandIns() {
        for t in ["mm"] + OffloadRules.tools {
            let p = OffloadStore.shimFolder + "/" + t
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: p)) != nil { try? FileManager.default.removeItem(atPath: p) }
        }
    }

    /// Sample content for page snapshots.
    func loadDemo() {
        config = OffloadConfig(enabled: true, when: .always, allProjects: false,
            hosts: [OffloadHost(alias: "my-server", name: "my-server", cores: 8, memoryGB: 15.6, system: "Ubuntu 24.04 LTS", tools: ["node": "v24.4.0", "npm": "11.4.2", "go": "go1.25"], checkedAt: Date())],
            projects: [OffloadProject(path: "/Users/me/shop", sendEnv: false), OffloadProject(path: "/Users/me/website")])
        var a = OffloadJob(id: "job-7f3a21", project: "/Users/me/shop", command: "npm run build", host: "my-server", hostName: "my-server"); a.state = .running; a.started = Date().addingTimeInterval(-42)
        var b = OffloadJob(id: "job-18c0de", project: "/Users/me/shop", command: "npm test", host: "my-server", hostName: "my-server"); b.state = .done; b.started = Date().addingTimeInterval(-400); b.ended = Date().addingTimeInterval(-345); b.filesBack = 3
        var c = OffloadJob(id: "job-5b22f0", project: "/Users/me/website", command: "npx tsc --noEmit", host: "my-server", hostName: "my-server"); c.state = .movedBack; c.started = Date().addingTimeInterval(-900); c.ended = Date().addingTimeInterval(-898); c.note = "my-server is busy"
        jobs = [a, b, c]; waiting = ["/Users/me/api"]; isDemo = true
        usage["my-server"] = (0..<52).map { i in
            var u = OffloadUsage(); u.cores = 8; u.memory = 15.6; u.jobs = i > 30 ? 1 : 0
            u.jobCores = i > 30 ? min(3.4, Double(i - 30) * 0.8) : 0; u.busy = 1.5 + 0.4 * sin(Double(i) / 3) + u.jobCores
            u.jobMemory = i > 30 ? 1.8 : 0; u.memoryUsed = 6.1 + u.jobMemory; return u
        }
    }
    private(set) var isDemo = false
}
