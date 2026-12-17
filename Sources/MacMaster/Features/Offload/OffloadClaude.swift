import Foundation

/// Connects Claude Code: one SessionStart hook puts MacMaster's stand-ins first in PATH for the commands Claude runs.
/// The settings file is edited as text so nothing else in it moves, and only after the result is proven to differ by that entry alone.
enum OffloadClaude {
    static let settings = OffloadStore.home + "/.claude/settings.json"
    static let script = OffloadStore.home + "/.macmaster/claude-env.sh"
    static let entry = #"{ "hooks": [ { "type": "command", "command": "sh \"$HOME/.macmaster/claude-env.sh\"", "timeout": 10 } ] }"#

    static let scriptText = """
    #!/bin/sh
    # Written by MacMaster (Other Computers). Puts its stand-ins for npm, cargo… first for the commands Claude runs.
    [ -n "$CLAUDE_ENV_FILE" ] && [ -x "$HOME/.macmaster/bin/mm" ] || exit 0
    echo 'export PATH="$HOME/.macmaster/bin:$PATH"' >> "$CLAUDE_ENV_FILE"
    echo "MacMaster may run heavy npm, npx, pnpm, yarn, bun, cargo and go commands on the user's other computer. Output, exit code and result files arrive here as usual. 'mm jobs' lists them, 'mm log <job>' shows output, 'mm stop <job>' stops one, and MM_LOCAL=1 before a command keeps it on this Mac."

    """

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: (settings as NSString).deletingLastPathComponent) }
    static var isConnected: Bool { ((try? String(contentsOfFile: settings, encoding: .utf8)) ?? "").contains(entry) }

    static func adding(to text: String) -> String? {
        let old = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : text
        guard !old.contains(entry), var want = parse(old) else { return nil }
        var hooks = want["hooks"] as? [String: Any] ?? [:]
        guard want["hooks"] == nil || want["hooks"] is [String: Any], let mine = parse(entry) else { return nil }
        hooks["SessionStart"] = [mine] + (hooks["SessionStart"] as? [Any] ?? [])
        want["hooks"] = hooks
        for (pattern, before, after) in [(#""SessionStart"\s*:\s*\["#, "\n      " + entry, ","), (#""hooks"\s*:\s*\{"#, "\n    \"SessionStart\": [ " + entry + " ]", ","),
                                         (#"^\s*\{"#, "\n  \"hooks\": { \"SessionStart\": [ " + entry + " ] }", ",")] {
            var from = old.startIndex
            while let r = old.range(of: pattern, options: .regularExpression, range: from..<old.endIndex) {
                for tail in [after, ""] {
                    let new = old.replacingCharacters(in: r.upperBound..<r.upperBound, with: before + tail)
                    if let got = parse(new), (got as NSDictionary).isEqual(to: want) { return new }
                }
                from = r.upperBound
            }
        }
        return nil
    }

    static func removing(from text: String) -> String? {
        for cut in ["\n      " + entry + ",", "\n      " + entry, "\n    \"SessionStart\": [ " + entry + " ],", "\n    \"SessionStart\": [ " + entry + " ]",
                    "\n  \"hooks\": { \"SessionStart\": [ " + entry + " ] },", "\n  \"hooks\": { \"SessionStart\": [ " + entry + " ] }", entry + ",", entry] {
            guard let r = text.range(of: cut) else { continue }
            let new = text.replacingCharacters(in: r, with: "")
            if parse(new) != nil { return new }
        }
        return nil
    }

    static func connect() throws {
        try FileManager.default.createDirectory(atPath: (script as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try scriptText.write(toFile: script, atomically: true, encoding: .utf8)
        if isConnected { return }
        let old = (try? String(contentsOfFile: settings, encoding: .utf8)) ?? ""
        guard let new = adding(to: old) else { throw OffloadError("Claude's settings file has an unexpected form, so it was left alone.") }
        try replace(old, new)
    }

    static func disconnect() throws {
        if isConnected {
            let old = try String(contentsOfFile: settings, encoding: .utf8)
            guard let new = removing(from: old) else { throw OffloadError("The entry couldn't be removed from Claude's settings file. Remove the line with claude-env.sh by hand.") }
            try replace(old, new)
        }
        try? FileManager.default.removeItem(atPath: script)
    }

    private static func replace(_ old: String, _ new: String) throws {
        let real = URL(fileURLWithPath: settings).resolvingSymlinksInPath()
        let mode = (try? FileManager.default.attributesOfItem(atPath: real.path))?[.posixPermissions]
        if !old.isEmpty { try old.write(to: real.appendingPathExtension("macmaster-backup"), atomically: true, encoding: .utf8) }
        try new.write(to: real, atomically: true, encoding: .utf8)
        if let mode { try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: real.path)
            try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: real.path + ".macmaster-backup") }
    }
    private static func parse(_ s: String) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] }
}
