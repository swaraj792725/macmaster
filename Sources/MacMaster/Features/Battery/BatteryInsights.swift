import SwiftUI
import AppKit

// MARK: - Time on battery (from the 1-minute battery history)

struct BatteryTimeStats {
    var today: TimeInterval = 0
    var current: TimeInterval?          // run in progress (nil when not on battery)
    var longestWeek: TimeInterval = 0
    var drainPerHourToday: Double?      // fraction of full charge per hour
    var drainPerHourWeek: Double?
    var aboveNinety: TimeInterval = 0   // this week

    private static let sampleInterval: TimeInterval = 60
    /// Longer than this between samples = sleep or app not running: not counted as time on battery.
    private static let maxGap = sampleInterval * 2.5

    static func compute(_ pts: [BatteryPoint], onBatteryNow: Bool) -> BatteryTimeStats {
        var s = BatteryTimeStats()
        let startOfDay = Calendar.current.startOfDay(for: Date())
        var run = 0.0
        var todayDrop = 0.0, todaySecs = 0.0, weekDrop = 0.0, weekSecs = 0.0
        // Plugged in but held (charge limit, optimized charging) reads as "not charging" with a tiny
        // negative flow, so use the recorded power source; old points without it need a clearer drain.
        func onBattery(_ p: BatteryPoint) -> Bool {
            if p.isCharging || p.percent >= 0.995 { return false }
            if let plugged = p.isPluggedIn { return !plugged && p.watts < -0.1 }
            return p.watts < -0.5
        }

        for (a, b) in zip(pts, pts.dropFirst()) {
            let dt = b.date.timeIntervalSince(a.date)
            guard dt > 0 else { continue }
            if a.percent >= 0.9, dt <= maxGap { s.aboveNinety += dt }
            guard onBattery(a), onBattery(b) else {
                s.longestWeek = max(s.longestWeek, run); run = 0
                continue
            }
            guard dt <= maxGap else { continue }          // gap: neither counted nor ends the run
            run += dt
            if b.date >= startOfDay {
                s.today += dt
                if b.percent <= a.percent { todayDrop += a.percent - b.percent; todaySecs += dt }
            }
            if b.percent <= a.percent { weekDrop += a.percent - b.percent; weekSecs += dt }
        }
        s.longestWeek = max(s.longestWeek, run)
        if onBatteryNow { s.current = run }
        if todaySecs >= 600 { s.drainPerHourToday = todayDrop / (todaySecs / 3600) }
        if weekSecs >= 1800 { s.drainPerHourWeek = weekDrop / (weekSecs / 3600) }
        return s
    }
}

private func shortDuration(_ t: TimeInterval) -> String {
    t < 60 ? "0m" : BatteryFormat.minutes(Int(t / 60))
}

struct BatteryTimeCard: View {
    private var monitor: BatteryMonitor { .shared }
    private var limiter: BatteryChargeLimiter { .shared }

    var body: some View {
        let r = monitor.reading
        let onBattery = r.isPresent && !r.isPluggedIn && !r.isCharging
        let s = BatteryTimeStats.compute(monitor.history, onBatteryNow: onBattery)
        let rate = s.drainPerHourToday ?? s.drainPerHourWeek
        let limit = limiter.state.limit

        GroupedSection("Time on battery", symbol: "clock", footer: "From the battery history, sampled each minute. Time asleep isn't counted.") {
            SettingsRow(title: "Today on battery", value: shortDuration(s.today))
            SettingsRow(title: "Since unplugged", value: s.current.map(shortDuration) ?? "Plugged in")
            SettingsRow(title: "Average drain today",
                        value: s.drainPerHourToday.map { String(format: "%.1f%% per hour", $0 * 100) } ?? "Not enough data")
            SettingsRow(title: "Longest stretch this week", value: s.longestWeek >= 60 ? shortDuration(s.longestWeek) : "None yet")
            if let rate, rate > 0.005 {
                SettingsRow(title: "Full charge lasts about", value: BatteryFormat.hours(1 / rate),
                            subtitle: "At your recent average drain")
                if onBattery, r.percent > 0.2 {
                    let secs = (r.percent - 0.2) / rate * 3600
                    SettingsRow(title: "Forecast", value: Date().addingTimeInterval(secs).formatted(date: .omitted, time: .shortened),
                                subtitle: "At this rate you'll reach 20% around")
                }
            }
            SettingsRow(title: "Above 90% this week",
                        value: shortDuration(s.aboveNinety),
                        subtitle: limit.map { $0 < 100 ? "Charge limit is \($0)%" : "No charge limit set. See Charge Limit above." })
        }
    }
}

// MARK: - Biggest energy users

struct BatteryEnergyUsersCard: View {
    private var tracker: EnergyUsageTracker { .shared }
    @State private var days = 7

    var body: some View {
        let (rows, _) = tracker.top(days: days)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.horizontal").font(.system(size: 11, weight: .medium))
                    Text("Biggest energy users").font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.secondary)
                Spacer()
                Picker("Range", selection: $days) {
                    Text("Today").tag(1)
                    Text("7 days").tag(7)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 140).controlSize(.small)
            }
            .padding(.horizontal, 4)

            let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            VStack(alignment: .leading, spacing: 9) {
                if rows.isEmpty {
                    Text("Collected while on battery. Check back after some time unplugged.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(rows) { r in
                        HStack(spacing: 10) {
                            EnergyAppIcon(path: r.appPath)
                            Text(r.name).font(.callout).lineLimit(1).frame(width: 110, alignment: .leading)
                            CapsuleBar(fraction: r.share / max(0.01, rows.first?.share ?? 1), color: .secondary.opacity(0.7), height: 4)
                            Text(String(format: "%.0f%%", r.share * 100))
                                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.cardFill, in: shape)
            .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.5))

            Text("Share of CPU time used while on battery, sampled once a minute. Helper processes are grouped under their app.")
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct EnergyAppIcon: View {
    let path: String?
    var body: some View {
        if let path {
            Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().frame(width: 18, height: 18)
        } else {
            Image(systemName: "gearshape").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18, height: 18)
        }
    }
}
