import SwiftUI

/// Central design tokens. Every feature uses these so the app feels like one product.
enum Theme {
    /// Liquid Glass can't be captured by `cacheDisplay`; debug snapshots fall back to material.
    static let glassEnabled = ProcessInfo.processInfo.environment["MM_SNAPSHOT_DIR"] == nil

    static let cornerRadius: CGFloat = 14
    static let smallRadius: CGFloat = 10
    static let spacing: CGFloat = 16
    static let pagePadding: CGFloat = 24

    /// Radius scale (continuous corners everywhere).
    enum Radius {
        static let small: CGFloat = 8
        static let medium: CGFloat = 12
        static let card: CGFloat = 14
        static let hero: CGFloat = 20
    }

    /// Spacing scale.
    enum Space {
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
    }

    /// The one accent of the app: the user's macOS accent color.
    static let accent = Color.accentColor

    /// Neutral ink for decorative glyphs and fills: dark gray in light mode, light gray in dark mode.
    static let ink = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.82, alpha: 1)
            : NSColor(white: 0.30, alpha: 1)
    })

    /// Color pairs for `IconTile`, gauges and tints. The app is monochrome: every decorative hue is the
    /// same neutral ink, so color only ever means status (green good, orange warning, red problem).
    enum Palette {
        static let neutral = [Theme.ink, Theme.ink]

        // Status hues: the only real colors.
        static let green   = [Color(hex: 0x30B455), Color(hex: 0x30B455)]
        static let orange  = [Color(hex: 0xF0900A), Color(hex: 0xF0900A)]
        static let red     = [Color(hex: 0xF0453A), Color(hex: 0xF0453A)]
        static let yellow  = [Color(hex: 0xE0A800), Color(hex: 0xE0A800)]

        // Decorative hues, kept as names so call sites still read well. All neutral.
        static let blue    = neutral
        static let purple  = neutral
        static let pink    = neutral
        static let gray    = neutral
        static let teal    = neutral
        static let indigo  = neutral
        static let mint    = neutral

        // Feature areas
        static let uninstaller = neutral
        static let cleaner     = neutral
        static let battery     = neutral
        static let stats       = neutral
        static let health      = neutral
        static let mouse       = neutral
        static let windows     = neutral
        static let tools       = neutral
        static let dashboard   = neutral

        // Metric colors: one accent for every chart, heat is the only exception.
        static let cpu     = Theme.accent
        static let memory  = Theme.accent
        static let disk    = Theme.accent
        static let network = Theme.accent
        static let gpu     = Theme.accent
        static let thermal = Color.primary.opacity(0.45)
    }

    static let good = Color(hex: 0x30B455)
    static let warn = Color(hex: 0xF0900A)
    static let bad = Color(hex: 0xF0453A)

    /// Level → status color (good / warn / bad). Use where the color itself is the message.
    static func levelColor(_ fraction: Double, warn: Double = 0.7, critical: Double = 0.9) -> Color {
        if fraction >= critical { return bad }
        if fraction >= warn { return Theme.warn }
        return good
    }

    /// Level → gauge color: accent while fine, orange and red only when the level needs attention.
    static func gaugeColor(_ fraction: Double, warn: Double = 0.8, critical: Double = 0.92) -> Color {
        if fraction >= critical { return bad }
        if fraction >= warn { return Theme.warn }
        return accent
    }

    /// True for the status hues (ours and SwiftUI's). Everything else is decoration and renders neutral.
    static func isStatus(_ c: Color) -> Bool {
        c == good || c == warn || c == bad || c == Palette.yellow[0]
            || c == .red || c == .orange || c == .green || c == .yellow
    }

    /// One accent ramp for multi-part bars: decorative colors become steps of the accent, status colors are kept.
    static func ramp(_ colors: [Color]) -> [Color] {
        let steps: [Double] = [1, 0.6, 0.36, 0.2, 0.12]
        var n = 0
        return colors.map { c in
            if isStatus(c) { return c }
            defer { n += 1 }
            return accent.opacity(steps[min(n, steps.count - 1)])
        }
    }

    /// Tint for filled controls: status colors pass through, anything decorative becomes the accent.
    static func controlTint(_ c: Color) -> Color { isStatus(c) ? c : accent }

    static func gradient(_ colors: [Color]) -> LinearGradient {
        LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// Top → bottom gradient, as used by System Settings icons.
    static func verticalGradient(_ colors: [Color]) -> LinearGradient {
        LinearGradient(colors: colors.isEmpty ? [.gray] : colors, startPoint: .top, endPoint: .bottom)
    }

    /// Card fill: near-white in light mode, a faint lift in dark mode.
    static let cardFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.06)
            : NSColor(white: 1, alpha: 0.78)
    })

    /// Hairline stroke / separator color for both appearances.
    static let hairline = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.09)
            : NSColor(white: 0, alpha: 0.07)
    })
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }

    /// Mix toward white (amount 0…1).
    func lighter(_ amount: Double) -> Color {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? NSColor(self)
        let a = max(0, min(1, amount))
        return Color(.sRGB,
                     red: Double(ns.redComponent) + (1 - Double(ns.redComponent)) * a,
                     green: Double(ns.greenComponent) + (1 - Double(ns.greenComponent)) * a,
                     blue: Double(ns.blueComponent) + (1 - Double(ns.blueComponent)) * a,
                     opacity: Double(ns.alphaComponent))
    }

    /// Mix toward black (amount 0…1).
    func darker(_ amount: Double) -> Color {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? NSColor(self)
        let f = 1 - max(0, min(1, amount))
        return Color(.sRGB,
                     red: Double(ns.redComponent) * f,
                     green: Double(ns.greenComponent) * f,
                     blue: Double(ns.blueComponent) * f,
                     opacity: Double(ns.alphaComponent))
    }
}

// MARK: - Formatting helpers

enum Fmt {
    /// "1 item", "3 items".
    static func count(_ n: Int, _ noun: String, plural: String? = nil) -> String {
        "\(n) \(n == 1 ? noun : plural ?? noun + "s")"
    }

    // Formatters are thread-safe for formatting; reuse them instead of building one per call.
    nonisolated(unsafe) private static let fileFormatter = makeByteFormatter(.file)
    nonisolated(unsafe) private static let decimalFormatter = makeByteFormatter(.decimal)
    private static func makeByteFormatter(_ style: ByteCountFormatter.CountStyle) -> ByteCountFormatter {
        let f = ByteCountFormatter()
        f.countStyle = style
        f.allowsNonnumericFormatting = false   // "0 KB", not "Zero KB"
        return f
    }

    static func bytes(_ value: Int64, style: ByteCountFormatter.CountStyle = .file) -> String {
        switch style {
        case .file: fileFormatter.string(fromByteCount: value)
        case .decimal: decimalFormatter.string(fromByteCount: value)
        default: ByteCountFormatter.string(fromByteCount: value, countStyle: style)
        }
    }
    static func bytes(_ value: UInt64) -> String { bytes(Int64(clamping: value)) }
    /// RAM in binary units, so 16 GiB reads "16 GB" like About This Mac (not "17.18 GB").
    static func memory(_ value: UInt64) -> String { bytes(Int64(clamping: value), style: .memory) }

    /// Throughput like "1.2 MB/s".
    static func rate(_ bytesPerSecond: Double) -> String {
        bytes(Int64(max(0, bytesPerSecond)), style: .decimal) + "/s"
    }

    static func percent(_ fraction: Double, digits: Int = 0) -> String {
        String(format: "%.\(digits)f%%", fraction * 100)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 86_400 ? [.day, .hour] : [.hour, .minute]
        f.unitsStyle = .abbreviated
        return f.string(from: seconds) ?? "—"
    }

    static func temperature(_ celsius: Double) -> String {
        String(format: "%.0f°C", celsius)
    }
}
