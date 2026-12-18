// `mm` on its own, plus `--rules` for checks that need no other computer. Run through scripts/offload-selftest.sh.
import Foundation

if CommandLine.arguments.contains("--usage") { print(OffloadUsage.script); exit(0) }
if CommandLine.arguments.contains("--guard") { print(OffloadGuard.script); exit(0) }
if CommandLine.arguments.contains("--rules") {
    var bad = 0
    func check(_ ok: Bool, _ s: String) { print(ok ? "  PASS  " : "  FAIL  ", s); if !ok { bad += 1 } }
    let scripts = ["build": "next build", "test": "vitest run", "dev": "next dev", "build:ios": "xcodebuild -scheme A", "test:watch": "vitest --watch",
                   "lint": "eslint .", "deploy": "vercel --prod", "check": "curl http://localhost:3000", "postlint": "git push"]
    func m(_ t: String, _ a: String) -> Bool { OffloadRules.match(tool: t, args: a.split(separator: " ").map(String.init), script: { scripts[$0] }) != nil }
    for (t, a) in [("npm", "run build"), ("npm", "test"), ("pnpm", "build"), ("npx", "tsc --noEmit"), ("npx", "next build"), ("cargo", "test"), ("go", "test ./...")] { check(m(t, a), "sends \(t) \(a)") }
    for (t, a) in [("npm", "run dev"), ("npm", "install"), ("npm", "run build:ios"), ("npm", "run test:watch"), ("npm", "run deploy"), ("npm", "run check"), ("npm", "run lint"),
                   ("npx", "next dev"), ("npx", "vitest"), ("cargo", "run"), ("cargo", "build"), ("go", "build"), ("npm", "publish"), ("npx", "create-next-app"), ("npm", "--version")] { check(!m(t, a), "keeps \(t) \(a)") }
    for f in [".env", "a/.env.local", "key.pem", "x/service-account.json", ".npmrc", "id_rsa"] { check(OffloadRules.isSecret(f), "secret: \(f)") }
    for f in [".env.example", "src/environment.ts", "keys.ts"] { check(!OffloadRules.isSecret(f), "not secret: \(f)") }
    for n in ["-oProxyCommand=x", "a b", "a;b", "", "$(x)"] { check(!OffloadHost.isValid(n), "refuses the name \"\(n)\"") }
    check(OffloadHost.isValid("me@10.0.0.2") && OffloadHost.isValid("my-server"), "accepts normal names")
    let text = "at /home/u/w/a.ts and /home/u/w\n/home/u/x"
    for size in 1...12 {
        var r = OffloadRewriter(from: "/home/u/w", to: "/Users/me/p"), out = Data(); let d = Array(text.utf8)
        for i in stride(from: 0, to: d.count, by: size) { out += r.feed(Data(d[i..<min(i + size, d.count)])) }
        out += r.finish()
        if String(decoding: out, as: UTF8.self) != "at /Users/me/p/a.ts and /Users/me/p\n/home/u/x" { check(false, "paths swapped in pieces of \(size)") }
    }
    check(true, "paths swapped, however the output is cut")
    for s in ["", "{}", #"{"hooks":{}}"#, #"{"hooks":{"SessionStart":[]},"a":1}"#, #"{"env":{"hooks":"x"},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"a"}]}]}}"#,
              #"{"hooks":{"PreToolUse":[{"hooks":[]}],"SessionStart":[{"hooks":[{"type":"command","command":"b"}]}]}}"#,
              (try? String(contentsOfFile: OffloadClaude.settings, encoding: .utf8)) ?? "{}"] where !s.contains(OffloadClaude.entry) {
        let new = OffloadClaude.adding(to: s), back = new.flatMap(OffloadClaude.removing(from:))
        check(new != nil && back == (s.isEmpty ? "{}" : s), "Claude settings (\(s.count) characters): entry added and removed without a trace")
    }
    check(OffloadClaude.adding(to: "{ // comment\n}") == nil, "a settings file it can't read is left alone")
    let fresh = OffloadConfig()
    check(!fresh.enabled && fresh.hosts.isEmpty && fresh.projects.isEmpty && !fresh.allProjects, "a new install is off, with no computer and no project")
    let u = OffloadUsage(["cores": "4", "busy": "2.5", "jobcpu": "1", "mem": "16777216", "free": "8388608", "jobmem": "1048576", "jobs": "1"])
    check(u?.own == 1.5 && u?.memoryUsed == 8 && u?.jobMemory == 1 && OffloadUsage([:]) == nil, "the meter keeps its own work and your jobs apart")
    print(bad == 0 ? "RULES PASSED" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)
}
OffloadCLI.main(CommandLine.arguments)
