import SwiftUI
import AppKit

struct GuardView: View {
    @State private var engine = GuardEngine.shared

    var body: some View {
        Page(jump: [PageJump("guard.slowed", "Slowed"), PageJump("guard.never", "Never slow"),
                    PageJump("guard.activity", "Activity")]) {
            Color.clear.frame(height: 0).onAppear { engine.loadDemoIfRequested() }
            PageHeader(title: "Performance Guard",
                       subtitle: "Slows heavy background apps when your Mac is hot or busy",
                       symbol: AppSection.guard.symbol, colors: AppSection.guard.colors)
            GuardStatusCard(engine: engine).searchAnchor("guard.status")
            GuardSettingsCard(engine: engine).searchAnchor("guard.settings")
            GuardSlowedCard(engine: engine).searchAnchor("guard.slowed")
            GuardNeverCard(engine: engine).searchAnchor("guard.never")
            GuardActivityCard(engine: engine).searchAnchor("guard.activity")
        }
    }
}

private struct GuardStatusCard: View {
    @Bindable var engine: GuardEngine

    private var tint: Color {
        switch engine.condition {
        case .hot: .red
        case .warm: .orange
        case .cool: .green
        case .off, .paused: .secondary
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(tint).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(engine.statusSentence).font(.headline)
                if engine.isEnabled {
                    Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Spacer(minLength: 12)
            Toggle("Performance Guard", isOn: $engine.isEnabled)
                .labelsHidden().toggleStyle(.switch)
        }
        .card()
    }

    private var detail: String {
        var parts = ["CPU \(Int((engine.cpuTotal * 100).rounded()))%", "Heat: \(engine.thermalState.label.lowercased())"]
        if let t = engine.cpuTemperature { parts.append("\(Int(t)) °C") }
        return parts.joined(separator: "  ·  ")
    }
}

private struct GuardSettingsCard: View {
    @Bindable var engine: GuardEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Mode", selection: $engine.mode) {
                ForEach(GuardMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Text(engine.mode.detail).font(.caption).foregroundStyle(.secondary)
            Divider()
            if engine.hasBattery {
                Toggle("Only when on battery", isOn: $engine.onlyOnBattery)
            }
            Toggle("Tell me the first time an app is slowed", isOn: $engine.notify)
            Text("Never touches the app you are using, music or calls, full-screen apps, or system processes.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(!engine.isEnabled)
        .opacity(engine.isEnabled ? 1 : 0.6)
        .card()
    }
}

private struct GuardSlowedCard: View {
    let engine: GuardEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(text: "Slowed now")
            if engine.slowed.isEmpty {
                Text("Nothing is being slowed.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(engine.slowed) { app in
                    GuardSlowedRow(app: app) { engine.releaseByHand(app.id) }
                    if app.id != engine.slowed.last?.id { Divider() }
                }
            }
        }
        .card()
    }
}

private struct GuardSlowedRow: View {
    let app: GuardSlowedApp
    let release: () -> Void

    private func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }

    var body: some View {
        HStack(spacing: 10) {
            StatsAppIcon(pid: app.pid, size: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).font(.callout).lineLimit(1)
                Text(levelText).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text("\(pct(app.cpuBefore)) → \(pct(app.cpuNow))")
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            Button("Release", action: release).controlSize(.small)
        }
    }

    private var levelText: String {
        switch app.level {
        case .gentle: "Gentle: lower priority"
        case .firm: "Firm: paused half the time"
        case .strict: "Firm: paused most of the time"
        }
    }
}

private struct GuardNeverCard: View {
    let engine: GuardEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle(text: "Never slow")
                Spacer()
                Menu("Add app") {
                    ForEach(candidates, id: \.id) { c in
                        Button(c.name) { engine.addNeverSlow(id: c.id, name: c.name) }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            if engine.neverSlow.isEmpty {
                Text("Apps you add here are always left alone.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(engine.neverSlow) { app in
                    HStack {
                        Text(app.name).font(.callout)
                        Spacer()
                        Button("Remove") { engine.removeNeverSlow(app.id) }.controlSize(.small)
                    }
                }
            }
        }
        .card()
    }

    private var candidates: [GuardNeverSlowApp] {
        let have = Set(engine.neverSlow.map(\.id))
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { a -> GuardNeverSlowApp? in
                guard let id = a.bundleIdentifier ?? a.bundleURL?.path, !have.contains(id), seen.insert(id).inserted else { return nil }
                return GuardNeverSlowApp(id: id, name: a.localizedName ?? id)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

private struct GuardActivityCard: View {
    let engine: GuardEngine

    private static let time: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionTitle(text: "Activity")
                Spacer()
                if engine.log.contains(where: { $0.end != nil }) {
                    Button("Clear") { engine.clearLog() }.controlSize(.small)
                }
            }
            if engine.log.isEmpty {
                Text("Nothing yet.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(engine.log.prefix(12)) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(Self.time.string(from: e.start)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        Text(e.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .card()
    }
}
