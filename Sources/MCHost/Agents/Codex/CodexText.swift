import MCProtocol

/// Bounds and cleans the model-written strings of a rollout before they become timeline
/// items. Every function returns a string within its stated limit, whatever the input.
enum CodexText {
    static let summaryLength = 200
    static let nameLength = 64
    static let pathLength = 1024
    static let detailBytes = 4 << 10
    static let assistantBytes = 64 << 10
    static let userBytes = 16 << 10
    static let identifierBytes = 512

    /// Input read per byte of output (`block`) or per Character (`line`): room for escape
    /// sequences and hidden scalars, while a huge string costs no more work than this.
    private static let inputPerOutputByte = 2
    private static let inputPerLineCharacter = 16
    private static let maxIndent = 64
    private static let ellipsis = "…"

    /// The first non-empty line of `s` as one plain line of at most `maxLength` Characters.
    static func line(_ s: String, maxLength: Int = summaryLength) -> String {
        let source = clip(s, maxBytes: maxLength * inputPerLineCharacter)
        let first = source.split(maxSplits: 1, whereSeparator: \.isNewline).first ?? ""
        return TextSanitizer.plain(String(first), maxLength: maxLength)
    }

    /// Multi-line text with escape sequences and hidden scalars removed, leading indentation
    /// kept, and at most `maxBytes` UTF-8 bytes (ending in `…` when cut).
    static func block(_ s: String, maxBytes: Int) -> String {
        let source = clip(s, maxBytes: maxBytes * inputPerOutputByte)
        var output = ""
        for (index, raw) in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            if output.utf8.count > maxBytes { break }
            if index > 0 { output += "\n" }
            output += cleanLine(raw, maxLength: maxBytes)
        }
        guard source.utf8.count < s.utf8.count || output.utf8.count > maxBytes else { return output }
        return clip(output, maxBytes: maxBytes - ellipsis.utf8.count) + ellipsis
    }

    /// `block`, or `nil` when nothing visible is left.
    static func optionalBlock(_ s: String?, maxBytes: Int) -> String? {
        guard let s else { return nil }
        let text = block(s, maxBytes: maxBytes)
        return text.allSatisfy(\.isWhitespace) ? nil : text
    }

    /// An id: kept exactly, only cut to `identifierBytes`.
    static func identifier(_ s: String) -> String {
        clip(s, maxBytes: identifierBytes)
    }

    /// The longest prefix of whole scalars within `maxBytes` UTF-8 bytes. Cutting by bytes,
    /// not Characters, keeps the cost flat even for one huge grapheme cluster.
    static func clip(_ s: String, maxBytes: Int) -> String {
        guard s.utf8.count > maxBytes else { return s }
        guard maxBytes > 0 else { return "" }
        var end = s.utf8.index(s.startIndex, offsetBy: maxBytes)
        while String.Index(end, within: s.unicodeScalars) == nil {
            end = s.utf8.index(before: end)
        }
        return String(s[..<end])
    }

    private static func cleanLine(_ raw: Substring, maxLength: Int) -> String {
        let text = TextSanitizer.plain(String(raw), maxLength: maxLength)
        guard !text.isEmpty else { return "" }
        let indent = raw.prefix { $0 == " " || $0 == "\t" }.prefix(maxIndent)
        return String(indent) + text
    }
}
