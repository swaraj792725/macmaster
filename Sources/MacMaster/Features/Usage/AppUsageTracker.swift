import SwiftUI
import AppKit

/// Per-day frontmost-app time. Event driven (app activation, screen sleep/lock/wake): no polling.
/// Stored as small JSON in Application Support; 7 days are kept.
@Observable
@MainActor
final class AppUsageTracker {
    static let shared = AppUsageTracker()

    private struct Days: Codable {
        var days: [String: [String: Double]] = [:]   // yyyy-MM-dd -> bundle id -> seconds
        var names: [String: String] = [:]            // bundle id -> display name
    }

    private static let file = "app-usage.json"
    @ObservationIgnored private var store = Store.load(Days.self, from: file) ?? Days()
    /// Bumps on every change so views refresh.
    private(set) var revision = 0

    @ObservationIgnored private var currentID: String?
    @ObservationIgnored private var since: Date?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var saveItem: DispatchWorkItem?

    private init() {}

    // MARK: lifecycle

    func start() {
        guard !started else { return }
        started = true
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.activated(app) }
        }
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pause() }
            }
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resume() }
            }
        }
        let dc = DistributedNotificationCenter.default()
        dc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }
        }
        dc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resume() }
        }
        activated(NSWorkspace.shared.frontmostApplication)
    }

    func stop() {
        pause()
        saveNow()
    }

    // MARK: tracking

    private func activated(_ app: NSRunningApplication?) {
        commit()
        guard let app, !FrontAppTracker.isSelf(app) else { currentID = nil; since = nil; return }
        let id = app.bundleIdentifier ?? app.localizedName ?? "unknown"
        if let n = app.localizedName, store.names[id] != n { store.names[id] = n }
        currentID = id
        since = Date()
    }

    private func pause() { commit(); currentID = nil; since = nil }
    private func resume() { activated(NSWorkspace.shared.frontmostApplication) }

    /// Adds the running interval to the day(s) it covers and restarts it.
    private func commit() {
        guard let id = currentID, let start = since else { return }
        let end = Date()
        since = end
        guard end > start else { return }
        var cursor = start
        let cal = Calendar.current
        while cursor < end {
            let nextMidnight = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: cursor)) ?? end
            let stop = min(end, nextMidnight)
            store.days[Self.key(cursor), default: [:]][id, default: 0] += stop.timeIntervalSince(cursor)
            cursor = stop
        }
        prune()
        revision += 1
        scheduleSave()
    }

    private func prune() {
        let keep = Set((0..<7).compactMap { Calendar.current.date(byAdding: .day, value: -$0, to: Date()) }.map(Self.key))
        guard store.days.keys.contains(where: { !keep.contains($0) }) else { return }
        store.days = store.days.filter { keep.contains($0.key) }
        let used = Set(store.days.values.flatMap(\.keys))
        store.names = store.names.filter { used.contains($0.key) }
    }

    private func scheduleSave() {
        guard saveItem == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveNow() }
        }
        saveItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: item)
    }

    private func saveNow() {
        saveItem?.cancel(); saveItem = nil
        let snapshot = store
        DispatchQueue.global(qos: .utility).async { Store.save(snapshot, to: Self.file) }
    }

    // MARK: queries

    nonisolated static func key(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    struct Row: Identifiable {
        let id: String
        let name: String
        let seconds: Double
    }

    /// Apps for a day, longest first. `daysAgo == 0` includes the interval still running.
    func apps(daysAgo: Int = 0) -> [Row] {
        _ = revision
        let day = Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        var m = store.days[Self.key(day)] ?? [:]
        if daysAgo == 0, let id = currentID, let s = since {
            m[id, default: 0] += max(0, Date().timeIntervalSince(s))
        }
        return m.map { Row(id: $0.key, name: store.names[$0.key] ?? $0.key, seconds: $0.value) }
            .sorted { $0.seconds > $1.seconds }
    }

    func total(daysAgo: Int) -> Double { apps(daysAgo: daysAgo).reduce(0) { $0 + $1.seconds } }
}

// MARK: - Views

private enum UsageIcon {
    @MainActor static var cache: [String: NSImage] = [:]
    @MainActor static func icon(_ id: String) -> NSImage? {
        if let c = cache[id] { return c }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        img.size = NSSize(width: 18, height: 18)
        cache[id] = img
        return img
    }
}

private func usageText(_ s: Double) -> String {
    s < 60 ? "<1m" : Fmt.duration(s)
}

struct AppUsageCard: View {
    private var t: AppUsageTracker { .shared }
    /// Re-render a few times a minute while visible so the running app's time ticks.
    @State private var tick = Date()

    var body: some View {
        let _ = tick
        let today = t.apps()
        let total = today.reduce(0) { $0 + $1.seconds }
        let top = Array(today.prefix(6))
        let maxS = max(1, top.first?.seconds ?? 1)
        let week = (0..<7).reversed().map { (ago: $0, secs: t.total(daysAgo: $0)) }
        let weekMax = max(1, week.map(\.secs).max() ?? 1)

        GroupedSection("App Usage", symbol: "hourglass",
                       footer: "Time each app was in front today. Stored on this Mac, last 7 days.") {
            HStack {
                Text("Active today").font(.callout)
                Spacer()
                Text(total > 0 ? usageText(total) : "—").font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            if top.isEmpty {
                Text("Nothing recorded yet today.").font(.callout).foregroundStyle(.secondary)
            } else {
                ForEach(top) { r in
                    HStack(spacing: 10) {
                        if let img = UsageIcon.icon(r.id) {
                            Image(nsImage: img).resizable().frame(width: 18, height: 18)
                        } else {
                            Image(systemName: "app").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 18, height: 18)
                        }
                        Text(r.name).font(.callout).lineLimit(1).frame(width: 130, alignment: .leading)
                        CapsuleBar(fraction: r.seconds / maxS, color: .secondary.opacity(0.7), height: 4)
                        Text(usageText(r.seconds)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(week, id: \.ago) { d in
                    VStack(spacing: 3) {
                        Text(d.secs > 0 ? usageText(d.secs) : " ").font(.system(size: 9)).foregroundStyle(.tertiary).lineLimit(1)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.secondary.opacity(d.ago == 0 ? 0.8 : 0.4))
                            .frame(height: max(2, 36 * d.secs / weekMax))
                        Text(Self.weekday(d.ago)).font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .bottom)
                }
            }
            .frame(height: 64, alignment: .bottom)
        }
        .onAppear { AppUsageTracker.shared.start() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(20))
                tick = Date()
            }
        }
    }

    private static func weekday(_ ago: Int) -> String {
        let d = Calendar.current.date(byAdding: .day, value: -ago, to: Date()) ?? Date()
        return d.formatted(.dateTime.weekday(.abbreviated))
    }
}
