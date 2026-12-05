import Foundation

/// File paths an agent writes in its messages (A2): the host lists the ones inside the
/// project or the session's scratchpad as artifacts, and the client puts chips under the
/// message for those the host listed. Only candidates are found here; whether a path may
/// be served is the host's `ArtifactScope` check, every time.
///
/// A candidate is a token with at least two components whose last one has an extension:
/// absolute (`/…`), home-relative (`~/…`) or relative to the project (`docs/report.md`,
/// `./out/x.pdf`). `file://` is dropped, and so are trailing punctuation and a `:line`
/// suffix. URLs, `..` and control characters are never candidates.
public enum MentionedPaths {
    /// Candidates taken from one text.
    public static let maxPerText = 32
    static let maxExtensionLength = 12
    static let separators: Set<Character> = [
        " ", "\n", "\t", "\r", "`", "\"", "'", "<", ">", "(", ")", "[", "]", "{", "}", "|", "*", ",",
    ]
    static let trailing: Set<Character> = [".", ":", ";", "!", "?"]
    static let fileScheme = "file://"

    /// The distinct candidates in `text`, in order of appearance.
    public static func extract(from text: String) -> [String] {
        var seen: Set<String> = []
        var found: [String] = []
        for token in text.split(whereSeparator: separators.contains) {
            guard found.count < maxPerText else { break }
            if let path = candidate(String(token)), seen.insert(path).inserted {
                found.append(path)
            }
        }
        return found
    }

    /// The path a token names, or nil when it is not a candidate.
    static func candidate(_ token: String) -> String? {
        let bare = token.hasPrefix(fileScheme) ? String(token.dropFirst(fileScheme.count)) : token
        var path = trimmed(withoutLine(trimmed(bare)))
        if path.hasPrefix("./") { path = String(path.dropFirst(2)) }
        guard (1...ArtifactLimits.maxPathBytes).contains(path.utf8.count), !path.contains("://"),
              !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { return nil }
        let parts = path.split(separator: "/")
        guard parts.count >= 2, !parts.contains(".."), hasExtension(parts[parts.count - 1]) else { return nil }
        // `~user/…` is someone else's home.
        return path.hasPrefix("~") && !path.hasPrefix("~/") ? nil : path
    }

    private static func trimmed(_ text: String) -> String {
        var text = Substring(text)
        while let last = text.last, trailing.contains(last) { text = text.dropLast() }
        return String(text)
    }

    /// `path:12` or `path:12:4` without the line (and column).
    private static func withoutLine(_ text: String) -> String {
        guard let match = text.firstMatch(of: /:[0-9]+(:[0-9]+)?$/) else { return text }
        return String(text[..<match.range.lowerBound])
    }

    /// `name.ext` with 1...12 letters or digits after the last dot, the name not empty.
    static func hasExtension(_ name: Substring) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        let ext = name[name.index(after: dot)...]
        return (1...maxExtensionLength).contains(ext.count) && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
}
