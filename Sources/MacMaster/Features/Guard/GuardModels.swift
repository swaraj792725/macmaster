import Foundation

/// How eagerly the guard steps in.
enum GuardMode: String, CaseIterable, Identifiable, Codable {
    case balanced, coolQuiet

    var id: String { rawValue }
    var title: String { self == .balanced ? "Balanced" : "Cool & Quiet" }
    var detail: String {
        switch self {
        case .balanced: "Steps in when the Mac gets warm or stays busy. Background work keeps most of its speed until it is really hot."
        case .coolQuiet: "Steps in before the Mac heats up and holds background work to a small share of the CPU. Builds, tests and scripts take longer."
        }
    }

    /// Fraction of all cores that counts as maxed out when held for `saturationSeconds`.
    var saturation: Double { self == .balanced ? 0.85 : 0.70 }
    static let saturationSeconds: TimeInterval = 10
    /// CPU die temperature (°C) that counts as warm. Only used when a sensor is readable.
    var warmTemperature: Double { self == .balanced ? 90 : 80 }
    /// Sustained CPU (1.0 = one core) before a background app is worth slowing.
    var heavyCPU: Double { self == .balanced ? 0.5 : 0.3 }
    /// Calm time before an app starts getting its speed back.
    var calmSeconds: TimeInterval { self == .balanced ? 45 : 30 }
    /// Average CPU over a minute that counts as "busy long enough to heat up".
    var longLoad: Double { self == .balanced ? 0.65 : 0.45 }
    /// Pausing in short bursts is allowed from this point on. Below it, only a lower priority.
    var pausesFrom: GuardStress { self == .balanced ? .warm : .busy }
}

enum GuardCondition: Equatable {
    case off, paused, cool, busy, warm, hot
}

/// One app, or one kind of job an app started, that the guard is slowing right now.
struct GuardSlowedApp: Identifiable, Equatable {
    var id: String                 // GuardUnit.id
    var pid: pid_t                 // for the icon: the app, or the app that started the job
    var name: String               // "node", "Chrome"
    var hostName: String?          // "Claude" for a job Claude started
    var task: String?              // "next build"
    var isJob: Bool
    var importance: GuardImportance
    var duty: Double               // share of the time it may run
    var since: Date
    var wanted: Double             // what it would use at full speed, in cores
    var cpuNow: Double
    var quietScans = 0
    var logID: UUID

    var logName: String { hostName.map { "\(name) (started by \($0))" } ?? name }
}

/// Something busy the guard leaves alone, and why.
struct GuardSpared: Identifiable, Equatable {
    var id: String
    var name: String
    var why: String
    var cpu: Double
}

struct GuardLogEntry: Codable, Identifiable, Equatable {
    var id: UUID
    var start: Date
    var app: String
    var why: String                // "Mac was hot (serious)"
    var cpuPercent: Int
    var end: Date?
    var endNote: String?           // nil when released because things calmed down

    /// "14:02 Slowed Chrome: Mac was hot (serious), using 180% CPU in the background. Released 14:06."
    var text: String {
        var s = "Slowed \(app): \(why), using \(cpuPercent)% CPU in the background."
        if let end {
            s += " Released \(end.formatted(date: .omitted, time: .shortened))"
            s += endNote.map { ", \($0)." } ?? "."
        }
        return s
    }
}

struct GuardNeverSlowApp: Codable, Identifiable, Equatable {
    var id: String                 // bundle id, else bundle path
    var name: String
}

/// Who the guard never touches, however busy they are.
enum GuardProtection {
    /// Input tools, VPNs, remote access, calls and recording: freezing them hurts more than the heat does.
    private static let always = [
        "karabiner", "bettertouchtool", "rectangle", "magnet", "alfred", "raycast", "hammerspoon", "1password",
        "bitwarden", "vpn", "tailscale", "wireguard", "cloudflare", "teamviewer", "anydesk", "screensharing", "vnc",
        "logitech", "steelseries", "razer", "obsproject", "screenflow", "loom", "zoom", "teams", "webex", "facetime",
        "macmaster",
    ]
    /// Fine to slow gently, never to pause: they hold live sessions, databases or whole virtual machines.
    private static let noPause = [
        "terminal", "iterm", "ghostty", "kitty", "alacritty", "wezterm", "hyper", "tabby", "ssh", "parallels",
        "vmware", "virtualbox", "utm", "docker", "orbstack", "qemu",
        "postgres", "mysqld", "mariadbd", "mongod", "redis-server", "clickhouse", "rsync", "tmutil",
    ]

    static func isAlwaysProtected(bundleID: String?, name: String) -> Bool {
        matches(always, bundleID: bundleID, name: name)
    }

    static func canPause(bundleID: String?, name: String) -> Bool {
        !matches(noPause, bundleID: bundleID, name: name)
    }

    private static func matches(_ list: [String], bundleID: String?, name: String) -> Bool {
        let hay = ((bundleID ?? "") + " " + name).lowercased()
        return list.contains { hay.contains($0) }
    }
}
