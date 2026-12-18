import SwiftUI
import AppKit

struct OffloadView: View {
    private let mgr = OffloadManager.shared
    @State private var newName = ""

    var body: some View {
        Page {
            PageHeader(title: "Other Computers", subtitle: "Run heavy builds and tests on your server instead of this Mac",
                       symbol: AppSection.computers.symbol, colors: Theme.Palette.gray) {
                Toggle("", isOn: Binding(get: { mgr.isEnabled }, set: { mgr.isEnabled = $0 }))
                    .labelsHidden().toggleStyle(.switch).disabled(mgr.config.hosts.isEmpty && !mgr.isEnabled)
                    .help(mgr.config.hosts.isEmpty ? "Add a computer first" : "Send jobs")
            }
            if let m = mgr.message {
                HStack(alignment: .top) {
                    Text(m).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("OK") { mgr.message = nil }.controlSize(.small)
                }.card()
            }
            computers.searchAnchor("computers.hosts")
            if !mgr.jobs.isEmpty { jobs.searchAnchor("computers.jobs") }
            projects.searchAnchor("computers.projects")
            automatic.searchAnchor("computers.claude")
        }
        .task {
            if ProcessInfo.processInfo.environment["MM_OFFLOAD_DEMO"] != nil { mgr.loadDemo() }
            while !Task.isCancelled, !mgr.isDemo { mgr.refresh(); try? await Task.sleep(for: .seconds(2)) }
        }
        .task {
            while !Task.isCancelled, !mgr.isDemo { await mgr.measure(); try? await Task.sleep(for: .seconds(2)) }
        }
    }

    private var computers: some View {
        GroupedSection("Computers", footer: "Uses your own SSH key; MacMaster never asks for a password. Jobs only use power the computer has to spare: a fifth of its CPU always stays clear, and a job pauses or comes back to this Mac when the computer needs it. With several, each job goes to the one with the most room. Nothing is installed there. Everything stays in one folder, ~/.macmaster, and each job's files are deleted when it ends. Linux only for now.") {
            ForEach(mgr.config.hosts) { h in
                SettingsRow(title: h.name, subtitle: describe(h), symbol: "server.rack") {
                    HStack(spacing: 8) {
                        if mgr.checking.contains(h.alias) { ProgressView().controlSize(.small) }
                        if mgr.config.hosts.count > 1 {
                            Toggle("", isOn: Binding(get: { h.enabled }, set: { mgr.use(h, $0) })).labelsHidden().toggleStyle(.switch)
                        }
                        Button("Check") { mgr.check(h.alias, name: h.name) }.disabled(mgr.checking.contains(h.alias))
                        Button("Remove") { mgr.remove(h) }
                    }.controlSize(.small)
                }
                if h.enabled {
                    if mgr.unreachable.contains(h.alias) { Text("Can't be reached right now. Jobs stay on this Mac.").font(.callout).foregroundStyle(.secondary) }
                    else { OffloadMeter(samples: mgr.usage[h.alias] ?? []) }
                }
            }
            if mgr.config.hosts.isEmpty { guide }
            HStack(spacing: 8) {
                TextField("Name from your SSH settings, or user@address", text: $newName).textFieldStyle(.roundedBorder).onSubmit(add)
                Menu("My SSH names") { ForEach(mgr.knownNames(), id: \.self) { n in Button(n) { newName = n } } }.fixedSize()
                Button("Connect", action: add).buttonStyle(.mmPrimary).disabled(newName.isEmpty || !mgr.checking.isEmpty)
            }
        }
    }

    /// For someone who has never connected one.
    private var guide: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Connect a computer of your own").font(.body.weight(.medium))
            Text("Any Linux computer you can sign in to works, such as a cloud server or an old PC. It needs the tools your projects use, like Node.")
            HStack(spacing: 8) {
                Text("1.  Let this Mac sign in without a password. In Terminal, with your own user name and address:")
                Spacer(minLength: 8)
                Button("Copy Command") {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString("ssh-copy-id user@address", forType: .string)
                }.controlSize(.small)
            }
            Text("ssh-copy-id user@address").font(.callout.monospaced()).textSelection(.enabled).padding(.leading, 18)
            Text("2.  Type the same user@address below and click Connect.")
            Text("3.  Turn on the switch at the top and choose your projects.")
            Text("No SSH key yet? Run ssh-keygen first and press Return at each question.").foregroundStyle(.secondary)
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
    }

    private func add() { mgr.add(newName); newName = "" }

    private func describe(_ h: OffloadHost) -> String {
        let tools = ["node", "bun", "cargo", "go"].compactMap { t in h.tools[t].map { v in
            "\(t) \(v.trimmingCharacters(in: CharacterSet(charactersIn: "vgo")).split(separator: ".").prefix(2).joined(separator: "."))" } }
        return ([h.system, "\(h.cores) cores", String(format: "%.0f GB", h.memoryGB)] + (tools.isEmpty ? ["no build tools found"] : tools)).joined(separator: " · ")
    }

    private var projects: some View {
        GroupedSection("Projects", footer: "Only files git knows or would add are sent. Passwords and keys (.env, .pem, .npmrc…) stay here unless you allow a project's .env files. Files you edit while a job runs are never replaced.") {
            SettingsRow(title: "All my git projects", subtitle: "Otherwise only the ones below") {
                Toggle("", isOn: Binding(get: { mgr.allProjects }, set: { mgr.allProjects = $0 })).labelsHidden().toggleStyle(.switch)
            }
            ForEach(mgr.waiting, id: \.self) { p in
                SettingsRow(title: (p as NSString).lastPathComponent, subtitle: "Ran something heavy. Send it next time?") {
                    HStack { Button("No") { mgr.decide(p, allowed: false) }; Button("Allow") { mgr.decide(p, allowed: true) } }.controlSize(.small)
                }
            }
            ForEach(mgr.config.projects) { p in
                SettingsRow(title: p.name, subtitle: p.allowed && p.sendEnv == nil && mgr.hasEnv(p.path) ? "Has .env files. Choose what to do with them; until then it stays on this Mac." : (p.path as NSString).abbreviatingWithTildeInPath) {
                    HStack(spacing: 8) {
                        if p.allowed, mgr.hasEnv(p.path) || p.sendEnv != nil {
                            Picker("", selection: Binding(get: { p.sendEnv.map { $0 ? 2 : 1 } ?? 0 }, set: { mgr.setEnv(p.path, $0 == 0 ? nil : $0 == 2) })) {
                                Text("Choose…").tag(0); Text("Don't send .env").tag(1); Text("Send .env").tag(2)
                            }.labelsHidden().fixedSize()
                        }
                        Toggle("", isOn: Binding(get: { p.allowed }, set: { mgr.decide(p.path, allowed: $0) })).labelsHidden().toggleStyle(.switch)
                    }
                }
                .contextMenu { Button("Remove From List") { mgr.forget(p.path) } }
            }
            Button("Add Project…") { mgr.addProject() }.controlSize(.small)
        }
    }

    private var automatic: some View {
        GroupedSection("Automatic", footer: "Sends builds, tests, type checks and lint run with npm, pnpm, yarn, bun, npx, cargo or go. Dev servers, deploys, installs and Mac or iOS builds always stay here. If the other computer is busy, offline or can't do it, the command runs on this Mac as usual.") {
            SettingsRow(title: "Send heavy commands", subtitle: "Commands known to be quick stay here") {
                Picker("", selection: Binding(get: { mgr.when }, set: { mgr.when = $0 })) {
                    Text("Always").tag(OffloadConfig.When.always); Text("When this Mac is busy or warm").tag(OffloadConfig.When.busy)
                }.labelsHidden().fixedSize()
            }
            SettingsRow(title: "Claude Code", subtitle: mgr.claudeConnected ? "Connected. Claude sees the same output and results as if it ran here."
                            : OffloadClaude.isInstalled ? "Adds one start hook to ~/.claude/settings.json and keeps a backup" : "Not found on this Mac") {
                Button(mgr.claudeConnected ? "Disconnect" : "Connect") { mgr.setClaude(!mgr.claudeConnected) }
                    .controlSize(.small).disabled(!OffloadClaude.isInstalled)
            }
            SettingsRow(title: "Your own terminal", subtitle: "Add this line at the end of ~/.zshrc, then open a new window") {
                Button("Copy Line") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(#"export PATH="$HOME/.macmaster/bin:$PATH""#, forType: .string)
                }.controlSize(.small)
            }
        }
    }

    private var jobs: some View {
        GroupedSection("Jobs", footer: mgr.savedHere.jobs == 0 ? nil : "\(Fmt.count(mgr.savedHere.jobs, "job"))" + (mgr.savedHere.seconds >= 60 ? " and \(Fmt.duration(mgr.savedHere.seconds)) of work" : "") + " kept off this Mac in the last two days.") {
            ForEach(mgr.jobs.prefix(12)) { j in
                SettingsRow(title: j.command, subtitle: status(j)) {
                    HStack(spacing: 8) {
                        if j.isActive { ProgressView().controlSize(.small); Button("Stop") { mgr.stop(j) } }
                        Button("Log") { mgr.openLog(j) }
                    }.controlSize(.small)
                }
            }
        }
    }

    private func status(_ j: OffloadJob) -> String {
        let s = Int((j.ended ?? Date()).timeIntervalSince(j.started)), time = s < 60 ? "\(s) s" : "\(s / 60) min \(s % 60) s"
        let what = switch j.state {
        case .sending, .preparing: "Sending to \(j.hostName)"
        case .running: "Running on \(j.hostName)"
        case .fetching: "Bringing results back"
        case .done: j.filesBack > 0 ? "Done on \(j.hostName), \(j.filesBack) files back" : "Done on \(j.hostName)"
        case .failed: "Failed on \(j.hostName) (exit \(j.exitCode ?? 1))"
        case .stopped: "Stopped"
        case .movedBack: "Ran on this Mac: \(j.note ?? "")"
        }
        let aside = j.conflicts.isEmpty ? "" : " · \(j.conflicts.count) kept aside"
        return "\((j.project as NSString).lastPathComponent) · \(what) · \(time)\(aside)"
    }
}
