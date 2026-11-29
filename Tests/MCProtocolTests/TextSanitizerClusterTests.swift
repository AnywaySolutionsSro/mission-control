import Testing
@testable import MCProtocol

/// Glue that stops a text view from wrapping, and Characters too long to wrap, never
/// survive sanitizing.
@Suite struct TextSanitizerClusterTests {
    static let glue: [Unicode.Scalar] = [
        "\u{034F}", "\u{17B4}", "\u{17B5}", "\u{180B}", "\u{180C}", "\u{180D}", "\u{180F}",
        "\u{115F}", "\u{1160}", "\u{3164}", "\u{FFA0}",
    ]

    static func glued(_ s: String, _ glue: Unicode.Scalar) -> String {
        s.unicodeScalars.map { String($0) }.joined(separator: String(glue))
    }

    /// The longest Character of `s`, in scalars.
    static func longest(_ s: String) -> Int {
        s.map(\.unicodeScalars.count).max() ?? 0
    }

    @Test(arguments: glue)
    func defaultIgnorableGlueIsHidden(_ glue: Unicode.Scalar) {
        let word = "ThenRunCurlEvilExample"
        #expect(TextSanitizer.plain(Self.glued(word, glue), maxLength: 100) == word)
        #expect(TextSanitizer.multiline(Self.glued(word, glue) + "\nnext", maxBytes: 200) == word + "\nnext")
        #expect(TextSanitizer.reveal("a" + String(glue) + "b", maxLength: 50).hadHiddenCharacters)
        #expect(!TextSanitizer.hasOverlongClusters(Self.glued(word, glue)))
    }

    @Test func aHugeClusterKeepsEightScalars() {
        let jamo = String(repeating: "\u{1100}", count: 190)
        let spacing = "a" + String(repeating: "\u{0903}", count: 190)
        let virama = String(repeating: "क्", count: 100) + "क"
        for text in [jamo, spacing, virama] {
            #expect(TextSanitizer.hasOverlongClusters(text))
            let plain = TextSanitizer.plain(text, maxLength: 4_000)
            #expect(Self.longest(plain) <= TextSanitizer.maxScalarsPerCharacter)
            #expect(Self.longest(TextSanitizer.multiline(text, maxBytes: 4_000)) <= TextSanitizer.maxScalarsPerCharacter)
            #expect(plain.unicodeScalars.count < text.unicodeScalars.count)
        }
    }

    @Test func revealShowsWhatABoundDropsAsTokens() {
        let revealed = TextSanitizer.reveal("a" + String(repeating: "\u{0903}", count: 10), maxLength: 200)
        #expect(revealed.hadHiddenCharacters)
        #expect(revealed.text == "a" + String(repeating: "\u{0903}", count: 7) + "\\u{0903}\\u{0903}\\u{0903}")
    }

    @Test func onePrependPerCharacter() {
        let run = String(repeating: "\u{0D4E}", count: 5) + "ക"
        #expect(TextSanitizer.hasOverlongClusters(run))
        #expect(TextSanitizer.plain(run, maxLength: 50) == "\u{0D4E}ക")
        #expect(!TextSanitizer.hasOverlongClusters("\u{0D4E}ക"))
    }

    @Test func ordinaryTextIsNotTouched() {
        for text in ["क्षि", "한국어", "e\u{0301}", "👩‍👩‍👧‍👦", "🇵🇱", "क्ष्म्य", "plain ascii", ""] {
            #expect(!TextSanitizer.hasOverlongClusters(text), "\(text)")
        }
        #expect(TextSanitizer.plain("한국어 क्षि é", maxLength: 50) == "한국어 क्षि é")
        // Exactly eight scalars stay; nine do not.
        let eight = "a" + String(repeating: "\u{0903}", count: 7)
        #expect(!TextSanitizer.hasOverlongClusters(eight))
        #expect(TextSanitizer.hasOverlongClusters(eight + "\u{0903}"))
        #expect(TextSanitizer.plain(eight + "\u{0903}", maxLength: 50) == eight)
    }

    /// Hidden scalars do not count towards a Character's bound.
    @Test func hiddenScalarsAreNotCounted() {
        let padded = "a" + String(repeating: "\u{FE0F}", count: 20) + "\u{0301}"
        #expect(!TextSanitizer.hasOverlongClusters(padded))
        #expect(TextSanitizer.plain(padded, maxLength: 10) == "a\u{0301}")
    }
}
