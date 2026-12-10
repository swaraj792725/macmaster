import SwiftUI

struct DashboardView: View {
    @State private var monitor = SystemMonitor.shared
    @State private var battery = BatteryMonitor.shared
    @State private var health = HealthMonitor.shared
    private let info = SystemInfo.current

    var body: some View {
        Page(spacing: 14) {
            PageHeader(title: info.hostName,
                       subtitle: "\(info.chip) · \(Fmt.memory(info.memory)) · \(info.osVersion)",
                       symbol: MacIdentity.symbol(modelIdentifier: info.modelIdentifier, hasBattery: battery.reading.isPresent),
                       colors: Theme.Palette.dashboard) {
                Text("Up \(Fmt.duration(SystemInfo.uptime))").font(.caption).foregroundStyle(.secondary)
            }

            statusCard
            storageCard

            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: "Quick Actions")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 10)], spacing: 10) {
                    action("Optimize Mac", "Speed up memory, CPU and startup", "gauge.with.dots.needle.67percent", Theme.Palette.neutral) { open(.optimizer) }
                    action("Smart Clean", "Scan caches, logs and dev junk", "sparkles", Theme.Palette.neutral) { open(.cleaner) }
                    action("Leftover Hunter", "Find files of deleted apps", "magnifyingglass", Theme.Palette.neutral) { open(.uninstaller) }
                    action("Health Checkup", "Run a full system checkup", "stethoscope", Theme.Palette.neutral) { open(.health) }
                    KeepAwakeAction()
                }
            }

            DashboardLauncher()
        }
    }

    // MARK: Status

    /// One row of plain numbers: health, CPU, memory, battery. Color appears only when a value needs attention.
    private var statusCard: some View {
        let r = battery.reading
        return HStack(alignment: .top, spacing: 0) {
            statusCell("Health", "\(health.score)", HealthScoring.label(health.score),
                       fraction: Double(health.score) / 100,
                       color: health.score >= 80 ? Theme.accent : health.score >= 60 ? Theme.warn : Theme.bad) { open(.health) }
            Divider().padding(.vertical, 2)
            statusCell("CPU", Fmt.percent(monitor.cpu.total), "\(info.logicalCores) cores",
                       fraction: monitor.cpu.total, color: Theme.gaugeColor(monitor.cpu.total)) { open(.stats) }
            Divider().padding(.vertical, 2)
            statusCell("Memory", Fmt.percent(monitor.memory.usedFraction), "of \(Fmt.memory(info.memory))",
                       fraction: monitor.memory.usedFraction, color: Theme.gaugeColor(monitor.memory.usedFraction)) { open(.cleaner) }
            if r.isPresent {
                Divider().padding(.vertical, 2)
                statusCell("Battery", Fmt.percent(r.percent), BatteryFormat.shortStatus(r),
                           fraction: r.percent,
                           color: r.percent <= 0.2 && !r.isPluggedIn ? Theme.bad : Theme.accent) { open(.battery) }
            }
        }
        .card(padding: 4)
    }

    private func statusCell(_ title: String, _ value: String, _ caption: String, fraction: Double, color: Color,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(value).font(.system(size: 20, weight: .semibold)).monospacedDigit()
                    .contentTransition(.numericText())
                CapsuleBar(fraction: fraction, color: color, height: 4)
                Text(caption).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.mmCard)
    }

    // MARK: Storage

    private var storageCard: some View {
        let total = Double(monitor.disk.total)
        let used = Double(monitor.disk.total &- min(monitor.disk.total, monitor.disk.available))
        let free = Double(monitor.disk.available)
        let usedFrac = total > 0 ? used / total : 0
        let usedColor = usedFrac > 0.92 ? Theme.Palette.red[1] : usedFrac > 0.8 ? Theme.Palette.orange[1] : Theme.Palette.cpu
        let seg = StorageSegment("Used", bytes: used, color: usedColor)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Storage").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(Fmt.bytes(Int64(free))) free of \(Fmt.bytes(monitor.disk.total))")
                    .font(.callout).monospacedDigit()
                    .foregroundStyle(usedFrac > 0.8 ? usedColor : Color.primary)
                Button("Clean…") { open(.cleaner) }.buttonStyle(.mmSecondary)
            }
            SegmentedBar(segments: [seg], total: total, height: 6)
        }
        .card(padding: 14)
    }

    // MARK: Actions

    private func action(_ title: String, _ subtitle: String, _ symbol: String, _ colors: [Color], perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            DashboardActionLabel(title: title, subtitle: subtitle, symbol: symbol, colors: colors)
        }
        .buttonStyle(.mmCard)
    }

    private func open(_ s: AppSection) { NotificationCenter.default.post(name: .openSection, object: s.rawValue) }
}

struct DashboardActionLabel: View {
    let title: String, subtitle: String, symbol: String, colors: [Color]
    var trailing: AnyView? = nil
    var body: some View {
        HStack(spacing: 10) {
            IconTile(symbol: symbol, colors: colors, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let trailing { trailing } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .card(padding: 10)
    }
}

private struct KeepAwakeAction: View {
    @State private var awake = ToolsKeepAwake.shared
    var body: some View {
        Button { awake.toggle() } label: {
            DashboardActionLabel(title: "Keep Awake", subtitle: awake.isActive ? "Mac won't sleep" : "Prevent sleep",
                                 symbol: awake.isActive ? "cup.and.heat.waves.fill" : "cup.and.saucer.fill",
                                 colors: Theme.Palette.neutral,
                                 trailing: AnyView(StatusPill(text: awake.isActive ? "On" : "Off", color: awake.isActive ? .green : .gray)))
        }
        .buttonStyle(.mmCard)
    }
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
