/// Text sanitized for display, with what the sanitizer had to change to show it.
public struct SanitizedText: Sendable, Equatable {
    public let text: String
    /// A limit changed what the input meant to show: a scalar past a per-base limit was
    /// dropped (`ScalarFilter`), or a Character over its bound was replaced with U+FFFD.
    /// Dropping hidden scalars and escape sequences is not a cap. An action must not treat
    /// a capped text as the text it was given.
    public let capped: Bool
    /// `text` was cut to the length limit and ends with `…`.
    public let truncated: Bool

    public init(text: String, capped: Bool, truncated: Bool) {
        self.text = text
        self.capped = capped
        self.truncated = truncated
    }
}

/// Bounds grapheme clusters, so one Character can never draw as a long unbreakable run
/// (190 conjoining jamo, a base with hundreds of marks, a run of Prepend scalars) that a
/// text view clips at its edge instead of wrapping.
extension TextSanitizer {
    /// Scalars one Character may have. A longer Character is replaced whole (U+FFFD in
    /// `plain` and `multiline`, its scalars as `\u{XXXX}` tokens in `reveal`), so the cut
    /// never merges what is left with a neighbour: sanitizing twice changes nothing more.
    public static let maxScalarsPerCharacter = 8
    /// Prepend scalars (Grapheme_Cluster_Break=Prepend) one Character may have.
    static let maxPrependPerCharacter = 1
    static let replacementCharacter = "\u{FFFD}"

    /// Grapheme_Cluster_Break=Prepend (Unicode 15.1).
    private static let prependRanges: [ClosedRange<UInt32>] = [
        0x0600...0x0605, 0x06DD...0x06DD, 0x070F...0x070F, 0x0890...0x0891, 0x08E2...0x08E2,
        0x0D4E...0x0D4E, 0x110BD...0x110BD, 0x110CD...0x110CD, 0x111C2...0x111C3, 0x1193F...0x1193F,
        0x11941...0x11941, 0x11A3A...0x11A3A, 0x11A84...0x11A89, 0x11D46...0x11D46, 0x11F02...0x11F02,
    ]

    static func isPrepend(_ scalar: Unicode.Scalar) -> Bool {
        prependRanges.contains { $0.contains(scalar.value) }
    }

    static func isOverlong(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        return scalars.count > maxScalarsPerCharacter || scalars.filter(isPrepend).count > maxPrependPerCharacter
    }

    /// `s` with every overlong Character replaced by `replacement(character)`.
    static func bounded(_ s: String, replacement: (Character) -> String) -> (text: String, changed: Bool) {
        // ASCII Characters have at most two scalars (CR LF) and no Prepend: nothing to bound,
        // and no grapheme breaking to pay for on every streamed delta.
        if s.utf8.allSatisfy({ $0 < 0x80 }) {
            return (s, false)
        }
        var output = ""
        var changed = false
        for character in s {
            if isOverlong(character) {
                output += replacement(character)
                changed = true
            } else {
                output.append(character)
            }
        }
        return (output, changed)
    }
}
