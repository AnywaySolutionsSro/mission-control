/// Untrusted text prepared for display with nothing hidden from the reader.
public struct RevealedText: Sendable, Equatable {
    /// Single-line text in which every hidden scalar is a visible token.
    public let text: String
    /// True when any scalar was replaced by a token.
    public let hadHiddenCharacters: Bool
    /// True when `text` was cut and ends with `…`.
    public let truncated: Bool

    public init(text: String, hadHiddenCharacters: Bool, truncated: Bool) {
        self.text = text
        self.hadHiddenCharacters = hadHiddenCharacters
        self.truncated = truncated
    }
}

/// Turns untrusted text into inert, single-line plain text.
///
/// Both functions return at most `maxLength` Characters (including the trailing `…`
/// when truncated) and at most `maxLength * 4` UTF-8 bytes.
public enum TextSanitizer {
    private static let ellipsis: Character = "…"
    private static let bytesPerCharacter = 4

    /// For headlines and notifications. Drops complete escape sequences and every
    /// hidden scalar and every scalar past a per-base limit (see `ScalarFilter`), turns
    /// whitespace runs into one space, trims the ends, and replaces each Character over its
    /// bound (`maxScalarsPerCharacter`) with U+FFFD. Malformed or unterminated sequences lose only their introducer.
    public static func plain(_ s: String, maxLength: Int) -> String {
        plainResult(s, maxLength: maxLength).text
    }

    /// `plain`, with whether a limit changed what the input meant to show
    /// (`SanitizedText.capped`), from the same pass.
    public static func plainResult(_ s: String, maxLength: Int) -> SanitizedText {
        var output = String.UnicodeScalarView()
        var capped = false
        var filter = ScalarFilter()
        var pendingSpace = false
        let scalars = s.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if EscapeSequence.isIntroducer(scalar), let end = EscapeSequence.end(in: scalars, from: index) {
                index = end
                continue
            }
            index = scalars.index(after: index)
            switch filter.classify(scalar) {
            case .whitespace:
                pendingSpace = !output.isEmpty
            case .hidden:
                continue
            case .excess:
                capped = true
            case .visible:
                if pendingSpace { output.append(" ") }
                pendingSpace = false
                output.append(scalar)
            }
        }
        let bound = bounded(String(output), replacement: { _ in replacementCharacter })
        let fitted = fit(bound.text, maxLength: maxLength)
        return SanitizedText(text: fitted.text, capped: capped || bound.changed, truncated: fitted.truncated)
    }

    /// For commands, paths and diffs on decision cards. Drops and consumes nothing:
    /// ESC becomes `␛`, newline `␤`, tab `␉`, and every other hidden scalar, every scalar
    /// past a per-base limit, and every scalar of a Character over its bound
    /// (`maxScalarsPerCharacter`), `\u{XXXX}` (uppercase hex, at least four digits).
    /// Spaces stay as they are.
    public static func reveal(_ s: String, maxLength: Int) -> RevealedText {
        var output = ""
        var filter = ScalarFilter()
        var hadHidden = false
        for scalar in s.unicodeScalars {
            let kind = filter.classify(scalar)
            if kind == .hidden || kind == .excess || (kind == .whitespace && ScalarFilter.isInvisible(scalar)) {
                output += token(for: scalar)
                hadHidden = true
            } else {
                output.unicodeScalars.append(scalar)
            }
        }
        let bound = bounded(output, replacement: { $0.unicodeScalars.map(token(for:)).joined() })
        let fitted = fit(bound.text, maxLength: maxLength)
        return RevealedText(text: fitted.text, hadHiddenCharacters: hadHidden || bound.changed, truncated: fitted.truncated)
    }

    private static func token(for scalar: Unicode.Scalar) -> String {
        switch scalar {
        case "\u{1B}": return "␛"
        case "\n": return "␤"
        case "\t": return "␉"
        default:
            let hex = String(scalar.value, radix: 16, uppercase: true)
            return "\\u{" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex + "}"
        }
    }

    /// Cuts `s` to `maxLength` Characters and `maxLength * 4` bytes, `…` included.
    private static func fit(_ s: String, maxLength: Int) -> (text: String, truncated: Bool) {
        let characterLimit = max(maxLength, 0)
        let byteLimit = characterLimit * bytesPerCharacter
        if s.utf8.count <= byteLimit && s.count <= characterLimit {
            return (s, false)
        }
        guard characterLimit > 0 else { return ("", true) }
        let ellipsisBytes = ellipsis.utf8.count
        var output = ""
        var characters = 0
        var bytes = 0
        for character in s {
            let size = character.utf8.count
            guard characters + 1 < characterLimit, bytes + size + ellipsisBytes <= byteLimit else { break }
            output.append(character)
            characters += 1
            bytes += size
        }
        output.append(ellipsis)
        return (output, true)
    }
}
