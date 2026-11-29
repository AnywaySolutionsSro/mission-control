extension TextSanitizer {
    private static let lineBreaks: Set<Unicode.Scalar> = [
        "\n", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}",
    ]

    /// For multi-line bodies (replies, prompts, tool output). Like `plain`, drops complete
    /// escape sequences and every hidden scalar, but keeps the line structure: CR LF and
    /// the line breaks (LF, VT, FF, NEL, U+2028, U+2029, a lone CR) become `\n`, tab stays,
    /// any other whitespace becomes a space. Trims whitespace at both ends. Replaces each
    /// Character over its bound (`maxScalarsPerCharacter`) with U+FFFD.
    ///
    /// Returns at most `maxBytes` UTF-8 bytes, ending with `…` when cut. Stops reading the
    /// input once the limit is passed, so a huge input costs only what is kept.
    public static func multiline(_ s: String, maxBytes: Int) -> String {
        multilineResult(s, maxBytes: maxBytes).text
    }

    /// `multiline`, with whether a limit changed what the input meant to show
    /// (`SanitizedText.capped`), from the same pass.
    public static func multilineResult(_ s: String, maxBytes: Int) -> SanitizedText {
        let byteLimit = max(maxBytes, 0)
        var capped = false
        var output = String.UnicodeScalarView()
        var outputBytes = 0
        var pending = String.UnicodeScalarView()
        var filter = ScalarFilter()
        let scalars = s.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex, outputBytes <= byteLimit {
            let scalar = scalars[index]
            if EscapeSequence.isIntroducer(scalar), let end = EscapeSequence.end(in: scalars, from: index) {
                index = end
                continue
            }
            let next = scalars.index(after: index)
            let isCRLF = scalar == "\r" && next < scalars.endIndex && scalars[next] == "\n"
            index = next
            switch filter.classify(scalar) {
            case .whitespace:
                // Pending whitespace past the limit can only end up cut, so stop growing it.
                if !isCRLF, !output.isEmpty, pending.count <= byteLimit {
                    pending.append(whitespace(scalar))
                }
            case .hidden:
                continue
            case .excess:
                capped = true
            case .visible:
                output.append(contentsOf: pending)
                output.append(scalar)
                outputBytes += pending.count + String(scalar).utf8.count
                pending.removeAll()
            }
        }
        let bound = bounded(String(output), replacement: { _ in replacementCharacter })
        let text = fitBytes(bound.text, byteLimit: byteLimit)
        return SanitizedText(text: text, capped: capped || bound.changed, truncated: text.utf8.count != bound.text.utf8.count)
    }

    private static func whitespace(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        if scalar == "\t" { return "\t" }
        return lineBreaks.contains(scalar) || scalar == "\r" ? "\n" : " "
    }

    /// Cuts `s` on a Character boundary to `byteLimit` UTF-8 bytes, `…` included.
    private static func fitBytes(_ s: String, byteLimit: Int) -> String {
        guard s.utf8.count > byteLimit else { return s }
        let ellipsis = "…"
        var output = ""
        var bytes = ellipsis.utf8.count
        for character in s {
            let size = character.utf8.count
            guard bytes + size <= byteLimit else { break }
            output.append(character)
            bytes += size
        }
        return bytes <= byteLimit ? output + ellipsis : ""
    }
}
