import SwiftUI
import AppKit

/// One thing on the Dashboard summary: what is wrong, why, and the one button that goes to the fix.
struct DashboardIssue: Identifiable {
    enum Level { case bad, warn, tip }
    let id: String
    var level: Level
    var title: String
    var detail: String
    var button: String
    var action: () -> Void
    var dismiss: (() -> Void)? = nil
}

struct DashboardView: View {
    @State private var monitor = SystemMonitor.shared
    @State private var battery = BatteryMonitor.shared
    @State private var health = HealthMonitor.shared
    @State private var guardEngine = GuardEngine.shared
    @State private var cleaner = CleanerEngine.shared
    @State private var updates = AppUpdatesEngine.shared
    @State private var awake = ToolsKeepAwake.shared
    @State private var restartSnoozeTick = 0
    @State private var confirmTrash = false
    @State private var note: String?
    @AppStorage("mm.dashboard.showAll") private var showAll = false
    private let info = SystemInfo.current

    var body: some View {
        let all = issues()
        let attention = all.filter { $0.level != .tip }
        let tips = all.filter { $0.level == .tip }
        Page(spacing: 14) {
            PageHeader(title: info.hostName,
                       subtitle: "\(info.chip) · \(Fmt.memory(info.memory)) · \(info.osVersion) · up \(Fmt.duration(SystemInfo.uptime))",
                       symbol: MacIdentity.symbol(modelIdentifier: info.modelIdentifier, hasBattery: battery.reading.isPresent),
                       colors: Theme.Palette.dashboard)

            summaryCard(attention: attention, tips: tips)
            metricsRow
            quickActions

            DisclosureGroup(isExpanded: $showAll) {
                DashboardLauncher().padding(.top, 8)
            } label: {
                SectionTitle(text: "All features")
            }
        }
        .confirmationDialog("Empty the Trash?", isPresented: $confirmTrash, titleVisibility: .visible) {
            Button("Empty Trash", role: .destructive) { emptyTrash() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Everything in the Trash is deleted for good. This can't be undone.") }
    }

    // MARK: Summary

    private func issues() -> [DashboardIssue] {
        _ = restartSnoozeTick
        var out: [DashboardIssue] = []
        let disk = monitor.disk
        let freeFrac = disk.total > 0 ? Double(disk.available) / Double(disk.total) : 1
        if freeFrac < 0.10 || disk.available < 15_000_000_000 {
            out.append(.init(id: "disk", level: freeFrac < 0.05 ? .bad : .warn, title: "Your disk is nearly full",
                             detail: "\(Fmt.bytes(Int64(disk.available))) free. Macs slow down when storage runs out.",
                             button: "Free up space") { open(.cleaner) })
        }
        if monitor.memory.pressureLevel >= 2 {
            out.append(.init(id: "mem", level: monitor.memory.pressureLevel >= 4 ? .bad : .warn, title: "Memory is under pressure",
                             detail: "Apps are competing for RAM. Quit apps you aren't using.",
                             button: "See memory use") { open(.cleaner) })
        }
        let r = battery.reading
        if r.isPresent, r.health < 0.8 {
            out.append(.init(id: "battery", level: .warn, title: "Battery has worn down",
                             detail: "It holds \(Int((r.health * 100).rounded()))% of its original charge.",
                             button: "Battery details") { open(.battery) })
        }
        if guardEngine.condition == .hot {
            out.append(.init(id: "hot", level: .warn, title: "Your Mac is running hot",
                             detail: guardEngine.statusSentence, button: "Open Performance Guard") { open(.guard) })
        }
        let problems = health.issues.filter { $0.severity >= .warning }.sorted { $0.severity > $1.severity }
        for p in problems.prefix(3) {
            out.append(.init(id: "h:" + p.key, level: p.severity == .critical ? .bad : .warn, title: p.title,
                             detail: p.detail, button: "Review") { open(.health) })
        }
        if problems.count > 3 {
            out.append(.init(id: "h:more", level: .warn, title: "\(problems.count - 3) more problems found",
                             detail: "Health Monitor lists them all.", button: "Open Health") { open(.health) })
        }
        // Restart suggestion: up for a week and leaning on swap. Dismissible for three days.
        let snoozed = (UserDefaults.standard.object(forKey: "mm.dashboard.restartSnooze") as? Date).map { $0 > Date() } ?? false
        if SystemInfo.uptime > 7 * 86_400, monitor.memory.swapUsed > 2_000_000_000, !snoozed {
            let days = Int(SystemInfo.uptime / 86_400)
            out.append(.init(id: "restart", level: .warn, title: "A restart would help",
                             detail: "Up for \(days) days and using \(Fmt.bytes(Int64(monitor.memory.swapUsed))) of swap. Restarting clears it.",
                             button: "Restart…", action: { restartMac() }, dismiss: {
                UserDefaults.standard.set(Date().addingTimeInterval(3 * 86_400), forKey: "mm.dashboard.restartSnooze")
                restartSnoozeTick += 1
            }))
        }
        // Tips: worth knowing, but they don't mean something is wrong.
        if cleaner.lastScan != nil, cleaner.totalReclaimable > 2_000_000_000 {
            out.append(.init(id: "junk", level: .tip, title: "\(Fmt.bytes(cleaner.totalReclaimable)) of junk can be cleaned",
                             detail: "Found by the last Smart Scan. You pick what goes.", button: "Review") { open(.cleaner) })
        }
        if updates.lastChecked != nil, updates.updateCount > 0 {
            let n = updates.updateCount
            out.append(.init(id: "updates", level: .tip, title: "\(n) app update\(n == 1 ? "" : "s") available",
                             detail: "Newer versions fix bugs and security problems.", button: "Update apps") { open(.updates) })
        }
        if guardEngine.isEnabled, !guardEngine.slowed.isEmpty {
            let n = guardEngine.slowed.count
            out.append(.init(id: "guard", level: .tip, title: "Performance Guard is slowing \(n) background app\(n == 1 ? "" : "s")",
                             detail: "It keeps your Mac cool and eases off when things settle.", button: "See which") { open(.guard) })
        }
        return out
    }

    private func summaryCard(attention: [DashboardIssue], tips: [DashboardIssue]) -> some View {
        let worst: Color = attention.contains { $0.level == .bad } ? Theme.bad : attention.isEmpty ? Theme.good : Theme.warn
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: attention.isEmpty ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 22)).foregroundStyle(worst)
                VStack(alignment: .leading, spacing: 2) {
                    Text(attention.isEmpty ? "Your Mac is fine"
                         : "\(attention.count) thing\(attention.count == 1 ? " needs" : "s need") attention")
                        .font(.system(size: 17, weight: .semibold))
                    Text(attention.isEmpty
                         ? "Storage, memory, battery and background checks all look normal."
                         : "Each one has a button that takes you to the fix.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button { open(.health) } label: { Text("Run checkup") }.buttonStyle(.mmSecondary)
            }
            .padding(14)
            ForEach(attention) { row($0) }
            if !tips.isEmpty {
                Divider()
                Text("Also worth a look").font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 2)
                ForEach(tips) { row($0) }
            }
        }
        .card(padding: 0)
    }

    private func row(_ i: DashboardIssue) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Circle().fill(i.level == .bad ? Theme.bad : i.level == .warn ? Theme.warn : Color.secondary.opacity(0.5))
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text(i.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    Text(i.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                if let dismiss = i.dismiss { Button("Not now", action: dismiss).buttonStyle(.mmGhost) }
                Button(i.button, action: i.action).buttonStyle(.mmSecondary)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
        }
    }

    // MARK: Numbers

    /// Four plain meters. Color only appears when a value needs attention.
    private var metricsRow: some View {
        let r = battery.reading
        let d = monitor.disk
        let usedFrac = d.total > 0 ? 1 - Double(d.available) / Double(d.total) : 0
        return HStack(alignment: .top, spacing: 0) {
            metric("Storage", "\(Fmt.bytes(Int64(d.available))) free", "of \(Fmt.bytes(d.total))", usedFrac, Theme.gaugeColor(usedFrac, warn: 0.9, critical: 0.95)) { open(.cleaner) }
            Divider().padding(.vertical, 2)
            metric("Memory", Fmt.percent(monitor.memory.usedFraction), "of \(Fmt.memory(info.memory))", monitor.memory.usedFraction, Theme.gaugeColor(monitor.memory.usedFraction)) { open(.cleaner) }
            Divider().padding(.vertical, 2)
            metric("Processor", Fmt.percent(monitor.cpu.total), "\(info.logicalCores) cores", monitor.cpu.total, Theme.gaugeColor(monitor.cpu.total)) { open(.stats) }
            if r.isPresent {
                Divider().padding(.vertical, 2)
                metric("Battery", Fmt.percent(r.percent), BatteryFormat.shortStatus(r), r.percent,
                       r.percent <= 0.2 && !r.isPluggedIn ? Theme.bad : Theme.accent) { open(.battery) }
            }
        }
        .card(padding: 2)
    }

    private func metric(_ title: String, _ value: String, _ caption: String, _ fraction: Double, _ color: Color,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.system(size: 15, weight: .semibold)).monospacedDigit().contentTransition(.numericText())
                CapsuleBar(fraction: fraction, color: color, height: 3)
                Text(caption).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.mmCard)
    }

    // MARK: Quick actions

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(text: "Quick actions")
            HStack(spacing: 8) {
                quick("Smart Scan", "sparkles", "Look for junk files to clean") { cleaner.scan(); open(.cleaner) }
                quick("Free up RAM", "memorychip", "Clear cached memory (asks for your password)") { cleaner.freeRAM(); note = nil }
                quick("Empty Trash", "trash", "Permanently delete what's in the Trash") { confirmTrash = true }
                quick(awake.isActive ? "Awake: on" : "Keep Awake", awake.isActive ? "cup.and.heat.waves.fill" : "cup.and.saucer",
                      awake.isActive ? "Click to let your Mac sleep again" : "Stop your Mac from sleeping", on: awake.isActive) { awake.toggle() }
                quick("Lock Screen", "lock", "Lock your Mac now") { Task { await PowerActions.lock() } }
            }
            if let m = cleaner.ramMessage ?? note {
                Text(m).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func quick(_ title: String, _ symbol: String, _ help: String, on: Bool = false,
                       perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            VStack(spacing: 5) {
                Image(systemName: SymbolKit.resolve(symbol)).font(.system(size: 14, weight: .regular))
                Text(title).font(.caption).lineLimit(1)
            }
            .foregroundStyle(on ? Theme.accent : Color.primary)
            .frame(maxWidth: .infinity).padding(.vertical, 9)
            .contentShape(Rectangle())
            .card(padding: 0)
        }
        .buttonStyle(.mmCard)
        .help(help)
    }

    // MARK: Helpers

    private func emptyTrash() {
        Task.detached {
            _ = Shell.run("/usr/bin/osascript", ["-e", "tell application \"Finder\" to empty trash"], timeout: 120)
        }
        note = "Emptying the Trash…"
    }

    private func restartMac() {
        guard HealthConfirm.ask("Restart your Mac?", "Apps will be asked to quit. Save your work first.", confirm: "Restart", destructive: false) else { return }
        Task { await PowerActions.restart(confirmed: true) }
    }

    private func open(_ s: AppSection) { NotificationCenter.default.post(name: .openSection, object: s.rawValue) }
}

// MARK: - Launcher

/// Grid of every feature, grouped like the sidebar, each with a one-line status read from existing state (no extra monitoring).
private struct DashboardLauncher: View {
    var body: some View {
        // Cheap re-read of prefs every few seconds; nothing here polls the system.
        TimelineView(.periodic(from: .now, by: 3)) { _ in
            VStack(alignment: .leading, spacing: 14) {
                ForEach(AppGroup.allCases.filter { $0 != .overview }) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        SectionTitle(text: group.title)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 10)], spacing: 10) {
                            ForEach(group.sections) { s in
                                LauncherTile(section: s, status: LauncherStatus.text(for: s))
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct LauncherTile: View {
    let section: AppSection
    let status: LauncherStatus

    var body: some View {
        Button {
            NotificationCenter.default.post(name: .openSection, object: section.rawValue)
        } label: {
            HStack(spacing: 10) {
                IconTile(symbol: section.symbol, colors: section.colors, size: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(section.title).font(.system(size: 13, weight: .medium))
                    HStack(spacing: 5) {
                        if let dot = status.dot {
                            Circle().fill(dot).frame(width: 6, height: 6)
                        }
                        Text(status.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .card(padding: 10)
        }
        .buttonStyle(.mmCard)
        .help(section.blurb)
    }
}

private struct LauncherStatus {
    let text: String
    var dot: Color? = nil

    private static func flag(_ key: String) -> Bool? {
        UserDefaults.standard.object(forKey: key) as? Bool
    }
    private static func onOff(_ key: String, on: String = "On", off: String = "Off") -> LauncherStatus? {
        guard let v = flag(key) else { return nil }
        return LauncherStatus(text: v ? on : off, dot: v ? Theme.good : nil)
    }

    /// Live status when it is readily available, otherwise the feature's own blurb.
    @MainActor
    static func text(for s: AppSection) -> LauncherStatus {
        let fallback = LauncherStatus(text: s.blurb)
        switch s {
        case .stats:
            let m = SystemMonitor.shared
            return LauncherStatus(text: "CPU \(Fmt.percent(m.cpu.total)) · RAM \(Fmt.percent(m.memory.usedFraction))")
        case .health:
            let h = HealthMonitor.shared
            return LauncherStatus(text: "Score \(h.score) · \(HealthScoring.label(h.score))",
                                  dot: h.score >= 80 ? .green : h.score >= 60 ? .orange : .red)
        case .battery:
            let r = BatteryMonitor.shared.reading
            guard r.isPresent else { return fallback }
            return LauncherStatus(text: BatteryFormat.shortStatus(r), dot: r.isPluggedIn ? .green : nil)
        case .tools:
            return ToolsKeepAwake.shared.isActive ? LauncherStatus(text: "Keep Awake on", dot: .green) : fallback
        case .keyboard:
            let a = KeyboardEngine.shared.activeFeatures
            return a.isEmpty ? fallback : LauncherStatus(text: a.prefix(2).joined(separator: ", ") + (a.count > 2 ? " +\(a.count - 2)" : ""), dot: .green)
        case .tiling:
            return onOff("mm.tiling.enabled") ?? fallback
        case .mouse:
            return onOff("mm.mouse.enabled") ?? fallback
        case .shelf:
            return onOff("mm.shelf.enabled") ?? fallback
        case .appicons:
            return fallback
        case .menubar:
            return onOff("mm.menubarmgr.enabled") ?? fallback
        case .controlcenter:
            return onOff("mm.controlcenter.redirectAppleControlCenter", on: "Redirect on", off: "Apple's own") ?? fallback
        case .clock:
            return onOff("mm.clock.show", on: "Icon shown", off: "Icon hidden") ?? fallback
        case .cleaner:
            if flag("mm.cleaner.auto.enabled") == true { return LauncherStatus(text: "Auto-clean on", dot: .green) }
            return fallback
        case .optimizer:
            if flag("mm.optimizer.auto") == true { return LauncherStatus(text: "Auto-optimize on", dot: .green) }
            return fallback
        case .updates:
            let u = AppUpdatesEngine.shared
            if u.isChecking { return LauncherStatus(text: "Checking for updates…") }
            guard u.lastChecked != nil else { return fallback }
            let n = u.updateCount
            return n == 0 ? LauncherStatus(text: "All apps up to date", dot: .green)
                          : LauncherStatus(text: "\(n) update\(n == 1 ? "" : "s") available", dot: .orange)
        case .sound:
            let snd = SoundEngine.shared
            if snd.micMuted { return LauncherStatus(text: "Mic muted", dot: .red) }
            return snd.defaultOutput.map { LauncherStatus(text: $0.name) } ?? fallback
        case .commandbar:
            guard CommandBarPrefs.enabled else { return fallback }
            let combo = StoredHotKey.load(CommandBarPrefs.hotKeyKey)?.display
            return LauncherStatus(text: combo.map { "On · \($0)" } ?? "On", dot: .green)
        default:
            return fallback
        }
    }
}
