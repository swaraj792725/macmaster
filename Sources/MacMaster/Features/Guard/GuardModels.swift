import Foundation

/// How eagerly the guard steps in.
enum GuardMode: String, CaseIterable, Identifiable, Codable {
    case balanced, coolQuiet

    var id: String { rawValue }
    var title: String { self == .balanced ? "Balanced" : "Cool & Quiet" }
    var detail: String {
        switch self {
        case .balanced: "Steps in only when the Mac is warm or maxed out. Gentle slowdown; firm only when it is really hot."
        case .coolQuiet: "Steps in earlier and may pause heavy apps in short bursts to keep fans quiet."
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
    /// Firm slowdown (pausing in bursts) is allowed from the start of a hot spell, not just when serious.
    var allowsFirmWhenWarm: Bool { self == .coolQuiet }
}

enum GuardCondition: Equatable {
    case off, paused, cool, warm, hot
}

/// One app the guard is slowing right now.
struct GuardSlowedApp: Identifiable, Equatable {
    var id: String                 // MemoryGroup.id
    var pid: pid_t                 // main process, for the icon
    var name: String
    var isTerminalKind: Bool       // stand-alone process (no app icon)
    var level: GuardLevel
    var since: Date
    var levelChangedAt: Date
    var cpuBefore: Double          // 1.0 = one core
    var cpuNow: Double
    var quietScans = 0
    var logID: UUID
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
    /// Fine to slow gently, never to pause: they hold live sessions or whole virtual machines.
    private static let noPause = [
        "terminal", "iterm", "ghostty", "kitty", "alacritty", "wezterm", "hyper", "tabby", "ssh", "parallels",
        "vmware", "virtualbox", "utm", "docker", "orbstack", "qemu",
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
