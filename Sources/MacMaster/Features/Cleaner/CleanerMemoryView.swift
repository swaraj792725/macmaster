import SwiftUI

/// Cleaner › Memory: shows which apps hold RAM and quits the ones the user picks.
struct CleanerMemoryView: View {
    @State private var model = MemoryCleaner.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let snap = model.snapshot {
                summary(snap)
                if snap.loginMemory >= 200 << 20 { loginCard(snap) }
                appList(snap)
            } else {
                HStack { Spacer(); ProgressView("Reading memory…"); Spacer() }
                    .padding(40).card()
            }
        }
        .searchAnchor("cleaner.memory")
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    // MARK: Summary

    private func summary(_ s: MemorySnapshot) -> some View {
        let r = s.reading
        let apps = s.groups.reduce(UInt64(0)) { $0 + $1.memory }
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 18) {
                RingGauge(fraction: r.usedFraction, lineWidth: 9, colors: Theme.Palette.purple,
                          label: "Used", valueText: Fmt.percent(r.usedFraction))
                    .frame(width: 92, height: 92)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("\(Fmt.bytes(r.used)) of \(Fmt.bytes(r.total)) in use").font(.title3.weight(.semibold))
                        pressurePill(r.pressureLevel)
                    }
                    Text(explanation(r))
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            StatsStackedBar(segments: [
                .init(label: "Apps", value: Double(apps), color: Theme.Palette.memory),
                .init(label: "macOS & wired", value: Double(s.system), color: .blue),
                .init(label: "Cached files", value: Double(r.cached), color: .teal),
                .init(label: "Free", value: Double(r.free), color: .gray.opacity(0.5)),
            ])
        }
        .card()
    }

    private func pressurePill(_ level: Int) -> some View {
        switch level {
        case 4: StatusPill(text: "Pressure: high", color: .red)
        case 2: StatusPill(text: "Pressure: elevated", color: .orange)
        default: StatusPill(text: "Pressure: normal", color: .green)
        }
    }

    private func explanation(_ r: MemoryReading) -> String {
        if r.pressureLevel <= 1 {
            return "macOS keeps RAM busy on purpose, so a high number alone is fine. Memory only comes back when the apps holding it quit. Quit the ones you don't need below."
        }
        return "Your Mac is short on memory and may slow down. Quit apps you aren't using below to give it room."
    }

    // MARK: Login items

    private func loginCard(_ s: MemorySnapshot) -> some View {
        let names = s.groups.filter { $0.startedAtLogin && !$0.isSelf }.prefix(4).map(\.name).joined(separator: ", ")
        return HStack(spacing: 14) {
            IconTile(symbol: "power", colors: Theme.Palette.cleaner, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(Fmt.bytes(s.loginMemory)) opened at login").font(.headline)
                Text("\(names) started when you logged in. Remove the ones you don't need from Login Items so RAM stays free after a restart.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Open Login Items") { NSWorkspace.shared.open(MemoryCleaner.loginItemsURL) }
                .buttonStyle(.mmSecondary(tint: Theme.Palette.cleaner.last ?? .teal))
        }
        .card()
    }

    // MARK: App list

    private func appList(_ s: MemorySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button("Select idle apps") { model.selectIdle() }
                    .buttonStyle(.mmSecondary(tint: Theme.Palette.memory))
                if !model.selection.isEmpty {
                    Button("Clear") { model.selection.removeAll() }.buttonStyle(.link)
                }
                Spacer()
                Toggle("Also clear file cache", isOn: $model.alsoPurge)
                    .toggleStyle(.checkbox)
                    .help("Runs the system purge tool. Needs your password. Frees cached files, not app memory.")
                Button {
                    model.freeSelected()
                } label: {
                    if model.isFreeing { ProgressView().controlSize(.small) }
                    else { Text(model.selection.isEmpty ? "Free up memory" : "Quit \(model.selection.count) · free ~\(Fmt.bytes(model.selectedBytes))") }
                }
                .buttonStyle(.mmPrimary(tint: Theme.Palette.memory))
                .disabled(model.isFreeing || (model.selection.isEmpty && !model.alsoPurge))
            }
            if let p = model.progress {
                Text(p).font(.caption).foregroundStyle(.secondary)
            } else if let m = model.resultMessage {
                Label(m, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
            }
            GroupedSection("Using memory", symbol: "memorychip",
                           footer: "Quitting is graceful: apps can ask to save first. Background items marked Login may come back after a restart unless removed from Login Items.") {
                if s.groups.isEmpty {
                    EmptyStateView(symbol: "memorychip", title: "Nothing to show")
                } else {
                    ForEach(s.groups.prefix(30)) { row($0) }
                }
            }
        }
    }

    private func row(_ g: MemoryGroup) -> some View {
        let selected = Binding(
            get: { model.selection.contains(g.id) },
            set: { on in if on { model.selection.insert(g.id) } else { model.selection.remove(g.id) } })
        return HStack(spacing: 10) {
            Toggle("", isOn: selected).toggleStyle(.checkbox).labelsHidden().disabled(!g.canQuit)
            if g.kind == .process {
                Image(systemName: "terminal").foregroundStyle(.secondary).frame(width: 22, height: 22)
            } else {
                StatsAppIcon(pid: g.pid, size: 22)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(g.name).lineLimit(1)
                    if g.isFrontmost { badge("In use", .blue) }
                    else if g.isIdle && g.canQuit { badge("Idle", .green) }
                    if g.startedAtLogin { badge("Login", .orange) }
                }
                Text(detail(g)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(Fmt.bytes(g.memory)).font(.body.monospacedDigit().weight(.medium))
            Button("Quit") { model.quitOne(g) }
                .buttonStyle(.borderless)
                .disabled(!g.canQuit || model.isFreeing)
        }
    }

    private func detail(_ g: MemoryGroup) -> String {
        var parts: [String] = []
        switch g.kind {
        case .app: parts.append("App")
        case .backgroundApp: parts.append("Menu bar / background app")
        case .process: parts.append("Background process")
        }
        if g.processCount > 1 { parts.append("\(g.processCount) processes") }
        parts.append("CPU \(Fmt.percent(min(g.cpu, 9.99)))")
        return parts.joined(separator: " · ")
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(color)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
    }
}
