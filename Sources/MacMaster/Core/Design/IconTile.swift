import SwiftUI
import AppKit

// MARK: - Symbol safety

/// Resolves SF Symbol names, falling back when a symbol does not exist on the running OS.
enum SymbolKit {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Bool] = [:]

    static func exists(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let hit = cache[name] { return hit }
        let ok = NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        cache[name] = ok
        return ok
    }

    /// First candidate that exists, else `fallback`.
    static func resolve(_ name: String, fallback: String = "square.dashed") -> String {
        exists(name) ? name : fallback
    }

    /// First existing name from a list of candidates (newest first).
    static func firstAvailable(_ names: [String], fallback: String = "square.dashed") -> String {
        names.first(where: exists) ?? fallback
    }
}

// MARK: - Icon tile

enum IconTileStyle {
    /// Soft squircle with the glyph on it. Default.
    case filled
    /// Same as `filled` (kept for call sites).
    case tinted
    /// Just the glyph.
    case plain
}

/// Quiet icon tile: a faint squircle with a single-color SF Symbol. Neutral ink by default;
/// only a status hue (green, orange, red) shows as color.
struct IconTile: View {
    let symbol: String
    var colors: [Color] = Theme.Palette.neutral
    var size: CGFloat = 28
    var style: IconTileStyle = .filled

    /// Big tiles are compressed so hero icons stay modest.
    private var side: CGFloat { size <= 28 ? size : 28 + (size - 28) * 0.3 }
    private var hue: Color {
        guard let c = colors.last, Theme.isStatus(c) else { return Theme.ink }
        return c
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: side * 0.26, style: .continuous)
        let isStatus = hue != Theme.ink
        ZStack {
            if style != .plain {
                shape.fill(isStatus ? hue.opacity(0.14) : Color.primary.opacity(0.06))
            }
            Text(Image(systemName: SymbolKit.resolve(symbol)))
                .font(.system(size: side * (style == .plain ? 0.62 : 0.5), weight: .medium))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .frame(width: side * 0.8, height: side * 0.8)
                .foregroundStyle(hue)
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}
