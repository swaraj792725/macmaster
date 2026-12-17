import Foundation
import CryptoKit

/// Sending heavy commands (builds, tests) to another computer. Foundation only: shared by the app and the `mm` command.

struct OffloadHost: Codable, Identifiable, Hashable {
    var id: String { alias }
    /// What `ssh` is given: a name from ~/.ssh/config, or user@host.
    var alias: String
    var name: String
    var enabled = true
    var cores = 0
    var memoryGB = 0.0
    var system = ""
    /// Tool name → version, as found by the last check.
    var tools: [String: String] = [:]
    var checkedAt: Date?

    /// Nothing that ssh could read as an option or the shell as syntax.
    static func isValid(_ s: String) -> Bool {
        s.range(of: #"^[A-Za-z0-9_][A-Za-z0-9._@-]*$"#, options: .regularExpression) != nil
    }
}

struct OffloadProject: Codable, Identifiable, Hashable {
    var id: String { path }
    var path: String
    var allowed = true
    /// nil: not decided yet. A project with env files stays on the Mac until it is.
    var sendEnv: Bool?
    var name: String { (path as NSString).lastPathComponent }
}

struct OffloadConfig: Codable {
    enum When: String, Codable, CaseIterable { case always, busy }
    var enabled = false
    var when = When.always
    var allProjects = false
    var hosts: [OffloadHost] = []
    var projects: [OffloadProject] = []

    func project(at root: String) -> OffloadProject? {
        projects.first { $0.path == root } ?? (allProjects ? OffloadProject(path: root) : nil)
    }
}

struct OffloadJob: Codable, Identifiable {
    enum State: String, Codable { case sending, preparing, running, fetching, done, failed, stopped, movedBack }
    var id: String
    var project: String
    var command: String
    var host: String
    var hostName: String
    var state = State.sending
    var started = Date()
    var ended: Date?
    var exitCode: Int32?
    /// The `mm` process on this Mac that stands in for the command.
    var owner: Int32 = getpid()
    var filesBack = 0
    /// Files kept aside because they changed here while the job ran.
    var conflicts: [String] = []
    var note: String?

    var isActive: Bool { ended == nil }
    static func newID() -> String { "job-" + String(UInt32.random(in: 0x100000...0xffffff), radix: 16) }
}

/// What happened before with one command in one project.
struct OffloadHistory: Codable {
    var localSeconds: Double?
    var remoteOK = 0
    /// It failed there and passed here: leave it here for a while.
    var localOnlyUntil: Date?
}

enum OffloadStore {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static let folder: String = ProcessInfo.processInfo.environment["MM_OFFLOAD_DIR"]
        ?? home + "/Library/Application Support/MacMaster/offload"
    static var jobsFolder: String { folder + "/jobs" }
    static var logsFolder: String { folder + "/logs" }
    /// Results that must not overwrite newer files, and old build output that was replaced.
    static var asideFolder: String { folder + "/aside" }
    /// Commands that stand in for npm, cargo… Only used by shells that put this folder first in PATH.
    static let shimFolder = ProcessInfo.processInfo.environment["MM_OFFLOAD_SHIMS"] ?? home + "/.macmaster/bin"

    static func config() -> OffloadConfig { read("config.json") ?? OffloadConfig() }
    static func save(_ c: OffloadConfig) { write(c, "config.json") }

    static func jobs() -> [OffloadJob] {
        ((try? FileManager.default.contentsOfDirectory(atPath: jobsFolder)) ?? [])
            .filter { $0.hasSuffix(".json") }.compactMap { read("jobs/" + $0) }
            .sorted { $0.started > $1.started }
    }
    static func save(_ j: OffloadJob) { write(j, "jobs/\(j.id).json") }

    static func history(_ key: String) -> OffloadHistory { (read("history/\(key).json") as OffloadHistory?) ?? OffloadHistory() }
    static func save(_ h: OffloadHistory, _ key: String) { write(h, "history/\(key).json") }

    /// Projects where something heavy ran that nobody has decided about yet.
    static func noteSeen(_ root: String) { write([root], "seen/\(hash(root)).json") }
    static func seen() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder + "/seen")) ?? []).compactMap { (read("seen/" + $0) as [String]?)?.first }
            .filter { FileManager.default.fileExists(atPath: $0) }.sorted()
    }

    /// A computer that didn't answer isn't asked again for a few minutes, so commands don't wait for it.
    static func noteOffline(_ alias: String) { write([Date()], "offline/\(hash(alias)).json") }
    static func wasOffline(_ alias: String) -> Bool { ((read("offline/\(hash(alias)).json") as [Date]?)?.first).map { Date().timeIntervalSince($0) < 180 } ?? false }

    static func hash(_ s: String) -> String { hash(Data(s.utf8)) }
    static func hash(_ d: Data) -> String { SHA256.hash(data: d).prefix(8).map { String(format: "%02x", $0) }.joined() }

    /// Forget finished jobs, their logs and files put aside after two days. A job whose `mm` is gone is marked stopped.
    static func tidy() {
        let fm = FileManager.default, old = Date().addingTimeInterval(-2 * 86400)
        for var j in jobs() {
            if j.isActive, kill(j.owner, 0) != 0, errno == ESRCH {
                j.state = .stopped; j.ended = Date(); j.note = "The command on this Mac was closed."
                save(j)
            }
            guard let e = j.ended, e < old else { continue }
            try? fm.removeItem(atPath: "\(jobsFolder)/\(j.id).json")
            try? fm.removeItem(atPath: "\(logsFolder)/\(j.id).log")
            try? fm.removeItem(atPath: "\(asideFolder)/\(j.id)")
        }
    }

    private static func read<T: Decodable>(_ name: String) -> T? {
        guard let d = FileManager.default.contents(atPath: folder + "/" + name) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
    private static func write<T: Encodable>(_ v: T, _ name: String) {
        let path = folder + "/" + name
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? e.encode(v) { try? d.write(to: URL(fileURLWithPath: path), options: .atomic) }
    }
}

/// Which commands are worth sending, and safe to run somewhere else.
enum OffloadRules {
    static let tools = ["npm", "npx", "pnpm", "yarn", "bun", "bunx", "cargo", "go"]

    struct Match: Equatable {
        /// Bring files it made back. False for compilers: Linux programs are no use on a Mac.
        var bringBack: Bool
        var needsNode: Bool
    }

    private static let goodScripts = ["build", "test", "typecheck", "type-check", "tsc", "lint", "check", "ci", "coverage"]
    private static let nodeTools: [String: [String]] = [   // tool → first argument it must have ([] = any)
        "tsc": [], "eslint": [], "jest": [], "next": ["build"], "vite": ["build"], "vitest": ["run"],
        "turbo": ["build", "test", "lint", "typecheck", "run"], "webpack": [], "rollup": [], "astro": ["build", "check"],
        "nuxt": ["build"], "tsup": [], "ng": ["build", "test"],
    ]
    /// Anything that talks to the outside world, never ends, or needs this Mac.
    private static let never = ["deploy", "publish", "release", "push", "migrate", "seed", "docker", "vercel", "wrangler", "netlify",
                                "xcodebuild", "xcrun", "swift ", "pod ", "electron", "tauri", "expo", "react-native", "fastlane",
                                "codesign", "osascript", "ssh ", "rsync", "curl ", "open ", "--watch", "--ui", "--headed", "localhost", "127.0.0.1"]

    static func match(tool: String, args: [String], script: (String) -> String?) -> Match? {
        if args.contains(where: { ["--watch", "-w", "--ui", "--help", "-h", "--version", "-v", "--headed", "--inspect-brk", "-g", "--global"].contains($0) }) { return nil }
        switch tool {
        case "cargo":
            guard let a = args.first(where: { !$0.hasPrefix("+") }), ["test", "check", "clippy", "nextest"].contains(a), !args.contains("--fix") else { return nil }
            return Match(bringBack: false, needsNode: false)
        case "go":
            guard let a = args.first, ["test", "vet"].contains(a) else { return nil }
            return Match(bringBack: false, needsNode: false)
        case "npx", "bunx":
            return nodeTool(args.drop { $0 == "--no-install" || $0 == "--yes" || $0 == "-y" || $0 == "--no" })
        case "npm", "pnpm", "yarn", "bun":
            guard let first = args.first, !first.hasPrefix("-") else { return nil }       // `pnpm --filter x build` and friends stay here
            if first == "exec" || first == "dlx" || first == "x" { return nodeTool(args.dropFirst().drop { $0 == "--" }) }
            let name: String
            if first == "run" || first == "run-script" { guard args.count > 1 else { return nil }; name = args[1] }
            else if first == "test" || first == "t" { name = "test" }
            else if tool == "pnpm" || tool == "yarn" { name = first }
            else { return nil }
            if tool == "bun", first == "test" { return Match(bringBack: true, needsNode: true) }
            guard let text = script(name) else {
                return tool == "pnpm" || tool == "yarn" ? nodeTool(args[...]) : nil
            }
            let base = name.lowercased().split(separator: ":").first.map(String.init) ?? ""
            guard goodScripts.contains(base) else { return nil }
            let all = [script("pre" + name), text, script("post" + name)].compactMap { $0 }.joined(separator: " && ") + " " + name
            guard !isRisky(all) else { return nil }
            return Match(bringBack: true, needsNode: true)
        default: return nil
        }
    }

    static func isRisky(_ text: String) -> Bool { let t = text.lowercased() + " "; return never.contains { t.contains($0) } }

    private static func nodeTool(_ args: ArraySlice<String>) -> Match? {
        guard let t = args.first, let need = nodeTools[t], !isRisky(args.joined(separator: " ")) else { return nil }
        guard need.isEmpty || need.contains(args.dropFirst().first ?? "") else { return nil }
        return Match(bringBack: true, needsNode: true)
    }

    /// Left out of every copy, even when the project doesn't ignore them.
    static func isSecret(_ path: String) -> Bool {
        let n = (path as NSString).lastPathComponent.lowercased()
        if isEnv(path) { return true }
        return [".pem", ".key", ".p12", ".pfx", ".keystore", ".jks", ".mobileprovision"].contains { n.hasSuffix($0) }
            || n.hasPrefix("id_rsa") || n.hasPrefix("id_ed25519") || n == ".netrc" || n == ".npmrc" || n == ".pgpass"
            || (n.hasSuffix(".json") && (n.hasPrefix("credentials") || n.contains("service-account") || n.contains("serviceaccount")))
    }
    static func isEnv(_ path: String) -> Bool {
        let n = (path as NSString).lastPathComponent.lowercased()
        guard n == ".env" || n.hasPrefix(".env.") else { return false }
        return ![".example", ".sample", ".template", ".dist"].contains { n.hasSuffix($0) }
    }

    static let outputFolders: Set<String> = [".next", "dist", "build", "out", "coverage", ".output", "storybook-static"]
    /// Left alone inside output folders: caches, and what a running dev server uses.
    static let keptInside: Set<String> = ["cache", "dev"]
}

/// Swaps the server's folder for the Mac's in a stream, however it is cut into pieces.
struct OffloadRewriter {
    let from: Data, to: Data
    private var held = Data()
    init(from: String, to: String) { self.from = Data(from.utf8); self.to = Data(to.utf8) }

    mutating func feed(_ d: Data) -> Data {
        held.append(d)
        var out = Data()
        while let r = held.range(of: from) {
            out.append(held[held.startIndex..<r.lowerBound]); out.append(to)
            held = Data(held[r.upperBound...])
        }
        var keep = min(from.count - 1, held.count)                 // the start of a match may be at the very end
        while keep > 0, held.suffix(keep) != from.prefix(keep) { keep -= 1 }
        out.append(held.prefix(held.count - keep)); held = Data(held.suffix(keep))
        return out
    }
    mutating func finish() -> Data { defer { held = Data() }; return held }
}
