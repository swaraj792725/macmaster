import Foundation

/// Turns what a person typed into a link that can be opened.
enum URLText {
    /// Keeps real schemes as they are (`tel:`, `mailto:`, `obsidian:`, `x-apple.systempreferences:`),
    /// and puts `https://` in front of a bare address such as `example.com/page` or `example.com:8080`.
    /// Addresses on this Mac or the local network (`localhost:3000`, `192.168.1.5`, `nas.local`) get `http://`.
    static func url(from raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.contains("://") { return URL(string: text) }
        if hasScheme(text) { return URL(string: text) }
        let host = hostPart(of: text)
        return URL(string: (isLocal(host) ? "http://" : "https://") + text)
    }

    /// `name:rest` is a scheme unless `rest` starts like a port number (`localhost:3000`, `example.com:8080/x`).
    private static func hasScheme(_ text: String) -> Bool {
        guard let colon = text.firstIndex(of: ":") else { return false }
        let name = text[text.startIndex..<colon]
        guard let first = name.unicodeScalars.first, first.isASCII, CharacterSet.letters.contains(first),
              name.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "+-.".unicodeScalars.contains($0)) })
        else { return false }
        let rest = text[text.index(after: colon)...]
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        let afterDigits = rest.dropFirst(digits.count).first
        let looksLikePort = !digits.isEmpty && digits.count <= 5 && (afterDigits == nil || "/?#".contains(afterDigits!))
        let looksLikeHost = name.contains(".") || name.lowercased() == "localhost"
        return !(looksLikePort && looksLikeHost)
    }

    private static func hostPart(of text: String) -> String {
        let end = text.firstIndex(where: { "/?#:".contains($0) }) ?? text.endIndex
        return String(text[text.startIndex..<end]).lowercased()
    }

    private static func isLocal(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".localhost") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, let a = Int(parts[0]), let b = Int(parts[1]),
              parts.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) else { return false }
        return a == 10 || a == 127 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) || (a == 169 && b == 254)
    }
}
