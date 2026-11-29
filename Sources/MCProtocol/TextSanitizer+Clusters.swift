/// Bounds grapheme clusters, so one Character can never draw as a long unbreakable run
/// (190 conjoining jamo, a base with hundreds of spacing marks, a run of Prepend scalars)
/// that a text view clips at its edge instead of wrapping.
extension TextSanitizer {
    /// Scalars one Character keeps; further scalars are dropped (`plain`, `multiline`) or
    /// shown as `\u{XXXX}` tokens (`reveal`).
    public static let maxScalarsPerCharacter = 8
    /// Prepend scalars (Grapheme_Cluster_Break=Prepend) one Character keeps.
    static let maxPrependPerCharacter = 1

    /// Grapheme_Cluster_Break=Prepend (Unicode 15.1).
    private static let prependRanges: [ClosedRange<UInt32>] = [
        0x0600...0x0605, 0x06DD...0x06DD, 0x070F...0x070F, 0x0890...0x0891, 0x08E2...0x08E2,
        0x0D4E...0x0D4E, 0x110BD...0x110BD, 0x110CD...0x110CD, 0x111C2...0x111C3, 0x1193F...0x1193F,
        0x11941...0x11941, 0x11A3A...0x11A3A, 0x11A84...0x11A89, 0x11D46...0x11D46, 0x11F02...0x11F02,
    ]

    static func isPrepend(_ scalar: Unicode.Scalar) -> Bool {
        prependRanges.contains { $0.contains(scalar.value) }
    }

    /// True when sanitizing `s` would drop scalars to bound a Character: the text the user
    /// would see is not the text that was given, so an action on it must not count it as whole.
    public static func hasOverlongClusters(_ s: String) -> Bool {
        var filter = ScalarFilter()
        var kept = String.UnicodeScalarView()
        for scalar in s.unicodeScalars where filter.classify(scalar) != .hidden {
            kept.append(scalar)
        }
        return bounded(String(kept), overflow: { _ in "" }).changed
    }

    /// `s` with every Character cut to `maxScalarsPerCharacter` scalars and
    /// `maxPrependPerCharacter` Prepend scalars; each removed scalar is replaced by
    /// `overflow(scalar)`.
    static func bounded(_ s: String, overflow: (Unicode.Scalar) -> String) -> (text: String, changed: Bool) {
        var output = ""
        var changed = false
        for character in s {
            let scalars = character.unicodeScalars
            guard scalars.count > maxScalarsPerCharacter || scalars.filter(isPrepend).count > maxPrependPerCharacter else {
                output.append(character)
                continue
            }
            changed = true
            var kept = String.UnicodeScalarView()
            var spill = ""
            var prepends = 0
            for scalar in scalars {
                let prepend = isPrepend(scalar)
                if kept.count < maxScalarsPerCharacter, !prepend || prepends < maxPrependPerCharacter {
                    kept.append(scalar)
                    prepends += prepend ? 1 : 0
                } else {
                    spill += overflow(scalar)
                }
            }
            output += String(kept) + spill
        }
        return (output, changed)
    }
}
