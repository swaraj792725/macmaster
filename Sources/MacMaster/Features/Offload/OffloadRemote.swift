import Foundation

/// One other computer, reached with the Mac's own `ssh` and the user's own keys. Never asks for or keeps a password.
struct OffloadRemote {
    let alias: String

    /// Tests put a stand-in here.
    static let ssh = ProcessInfo.processInfo.environment["MM_OFFLOAD_SSH"] ?? "/usr/bin/ssh"

    private static let socketFolder: String? = {           // short on purpose: socket paths are limited to 104 bytes
        let p = "/tmp/mm-\(getuid())"
        mkdir(p, 0o700)
        var st = stat()
        guard lstat(p, &st) == 0, st.st_mode & S_IFMT == S_IFDIR, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else { return nil }
        return p
    }()

    func arguments(_ command: [String]) -> [String] {
        var a = ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=6", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
                 "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes"]
        if let s = Self.socketFolder { a += ["-o", "ControlMaster=auto", "-o", "ControlPath=\(s)/%C", "-o", "ControlPersist=120"] }
        return a + ["--", alias] + command
    }

    struct Reply { var status: Int32; var out: Data; var err: String
        var text: String { String(decoding: out, as: UTF8.self) }
        /// ssh itself failed, not what it ran.
        var unreachable: Bool { status == 255 || status == -1 }
    }

    /// Runs a script with the other computer's /bin/sh, whatever its login shell is.
    func run(_ script: String, timeout: TimeInterval = 30) -> Reply {
        let p = Process(), i = Pipe(), o = Pipe(), e = Pipe()
        p.executableURL = URL(fileURLWithPath: Self.ssh); p.arguments = arguments(["/bin/sh", "-s"])
        p.standardInput = i; p.standardOutput = o; p.standardError = e
        do { try p.run() } catch { return Reply(status: -1, out: Data(), err: error.localizedDescription) }
        let box = Box(), g = DispatchGroup()
        DispatchQueue.global().async(group: g) { box.out = o.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: g) { box.err = e.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async { try? i.fileHandleForWriting.write(contentsOf: Data(script.utf8)); try? i.fileHandleForWriting.close() }
        let end = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < end { usleep(10_000) }
        if p.isRunning { p.terminate(); usleep(200_000); if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            return Reply(status: -1, out: Data(), err: "No answer in \(Int(timeout)) seconds.") }
        _ = g.wait(timeout: .now() + 2)                    // a connection kept open for reuse may hold stderr
        return Reply(status: p.terminationStatus, out: box.out, err: String(decoding: box.err, as: UTF8.self))
    }
    private final class Box: @unchecked Sendable { var out = Data(); var err = Data() }

    /// Finds tools where people install them, since a plain ssh command doesn't read shell profiles.
    static let findTools = """
    for d in "$HOME/.local/bin" "$HOME/.bun/bin" "$HOME/.cargo/bin" "$HOME/go/bin" /usr/local/go/bin "$HOME/.volta/bin" \
    "$HOME/.local/share/pnpm" "$HOME/.local/share/mise/shims" "$HOME/.asdf/shims" /snap/bin; do [ -d "$d" ] && PATH="$PATH:$d"; done
    n=$(ls -d "$HOME"/.nvm/versions/node/*/bin "$HOME"/.local/share/fnm/node-versions/*/installation/bin 2>/dev/null | sort -V | tail -1)
    [ -n "$n" ] && PATH="$n:$PATH"; export PATH

    """

    /// What it is and how busy it is. Changes nothing there.
    static let probe = findTools + """
    echo "os=$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-$(uname -s)}")"
    echo "kernel=$(uname -s)"
    echo "cores=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN)"
    echo "load=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null)"
    awk '/^MemTotal/{print "mem=" $2} /^MemAvailable/{print "free=" $2}' /proc/meminfo 2>/dev/null
    echo "disk=$(df -Pk "$HOME" | awk 'NR==2{print $4}')"
    r=0; for f in "$HOME"/.macmaster/jobs/*/pid; do [ -f "$f" ] && [ ! -f "${f%pid}exit" ] && kill -0 "$(cat "$f")" 2>/dev/null && r=$((r+1)); done; echo "jobs=$r"
    for t in node npm pnpm yarn bun cargo go; do command -v $t >/dev/null 2>&1 || continue
    case $t in go) v=$(go version | awk '{print $3}');; cargo) v=$(cargo --version | awk '{print $2}');; *) v=$($t --version 2>/dev/null | head -1);; esac; echo "tool.$t=$v"; done

    """

    static func parse(_ text: String) -> [String: String] {
        text.split(separator: "\n").reduce(into: [:]) { d, l in
            let p = l.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if p.count == 2 { d[String(p[0])] = String(p[1]) }
        }
    }

    /// Asks the other computer what it is. Throws a plain sentence.
    func check(name: String) throws -> OffloadHost {
        let r = run(Self.probe, timeout: 25)
        guard r.status == 0 else { throw OffloadError(Self.explain(r)) }
        let d = Self.parse(r.text)
        guard d["kernel"] == "Linux" else { throw OffloadError("It runs \(d["os"] ?? "another system"). Only Linux works for now.") }
        return OffloadHost(alias: alias, name: name, cores: Int(d["cores"] ?? "") ?? 0, memoryGB: (Double(d["mem"] ?? "") ?? 0) / 1_048_576,
                           system: d["os"] ?? "Linux",
                           tools: d.reduce(into: [:]) { if $1.key.hasPrefix("tool.") { $0[String($1.key.dropFirst(5))] = $1.value } },
                           checkedAt: Date())
    }

    static func explain(_ r: Reply) -> String {
        let e = r.err.lowercased()
        if e.contains("host key verification failed") { return "This Mac hasn't connected to it before. Connect once with ssh in Terminal, then try again." }
        if e.contains("permission denied") { return "It refused the sign-in. MacMaster needs an SSH key that works without typing a password." }
        if e.contains("could not resolve") { return "No computer found with that name." }
        if e.contains("timed out") || e.contains("no route") || e.contains("no answer") || e.contains("refused") { return "It can't be reached right now." }
        return r.err.split(separator: "\n").last.map(String.init) ?? "It didn't answer."
    }

    /// Everything MacMaster ever put there is in this one folder. Running jobs are ended first.
    static let removeAll = """
    for f in "$HOME"/.macmaster/jobs/*/pid; do [ -f "$f" ] && [ ! -f "${f%pid}exit" ] && kill -TERM -"$(cat "$f")" 2>/dev/null; done
    sleep 1; rm -rf "$HOME/.macmaster"

    """
}

struct OffloadError: LocalizedError { let text: String; init(_ t: String) { text = t }; var errorDescription: String? { text } }
