import Testing
@testable import MCProtocol

/// Glue that stops a text view from wrapping, Characters too long to wrap, and stacks that
/// clip or overprint never survive sanitizing unflagged.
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

    static func capped(_ s: String) -> Bool {
        TextSanitizer.plainResult(s, maxLength: 4_000).capped
    }

    @Test(arguments: glue)
    func defaultIgnorableGlueIsHidden(_ glue: Unicode.Scalar) {
        let word = "ThenRunCurlEvilExample"
        #expect(TextSanitizer.plain(Self.glued(word, glue), maxLength: 100) == word)
        #expect(TextSanitizer.multiline(Self.glued(word, glue) + "\nnext", maxBytes: 200) == word + "\nnext")
        #expect(TextSanitizer.reveal("a" + String(glue) + "b", maxLength: 50).hadHiddenCharacters)
        // Hidden, not capped: removing an invisible scalar changes nothing the text showed.
        #expect(!Self.capped(Self.glued(word, glue)))
    }

    @Test func aHugeClusterBecomesOneReplacementCharacter() {
        let jamo = String(repeating: "\u{1100}", count: 190)
        let prepends = String(repeating: "\u{0D4E}", count: 5) + "ക"
        for text in [jamo, prepends] {
            let result = TextSanitizer.plainResult("x " + text + " y", maxLength: 4_000)
            #expect(result.capped)
            #expect(result.text == "x \u{FFFD} y")
            #expect(TextSanitizer.multilineResult(text, maxBytes: 4_000).text == "\u{FFFD}")
            #expect(TextSanitizer.multilineResult(text, maxBytes: 4_000).capped)
        }
        // Spacing marks past three are dropped one by one: the Character stays short.
        let marks = "a" + String(repeating: "\u{0903}", count: 190)
        #expect(TextSanitizer.plain(marks, maxLength: 4_000) == "a" + String(repeating: "\u{0903}", count: 3))
        #expect(Self.capped(marks))
    }

    @Test func revealShowsAReplacedCharacterAsTokens() {
        let revealed = TextSanitizer.reveal(String(repeating: "\u{1100}", count: 9), maxLength: 200)
        #expect(revealed.hadHiddenCharacters)
        #expect(revealed.text == String(repeating: "\\u{1100}", count: 9))
        let marks = TextSanitizer.reveal("a" + String(repeating: "\u{0903}", count: 4), maxLength: 200)
        #expect(marks.text == "a" + String(repeating: "\u{0903}", count: 3) + "\\u{0903}")
        #expect(marks.hadHiddenCharacters)
    }

    /// A virama (canonical combining class 9) joins the next base into a stack; a stack
    /// keeps five. Glued after every letter, the rest are dropped and the run wraps again.
    @Test(arguments: ["\u{094D}", "\u{0CCD}", "\u{0DCA}", "\u{17D2}", "\u{1039}", "\u{0BCD}", "\u{A9C0}", "\u{1B44}"] as [Unicode.Scalar])
    func viramaStacksKeepFive(_ virama: Unicode.Scalar) {
        let result = TextSanitizer.plainResult(Self.glued("SeeTheInstallationNotes", virama), maxLength: 4_000)
        #expect(result.capped)
        #expect(result.text.unicodeScalars.filter { $0 == virama }.count == ScalarFilter.maxViramasPerStack)
    }

    /// Kannada: stdlib does not join its stacks into one Character, so only the virama
    /// count bounds them (a Devanagari stack is also bounded by its Character's scalars).
    @Test func aStackEndsAtASpaceOrABaseWithoutAVirama() {
        let stack = String(repeating: "\u{0C95}\u{0CCD}", count: 5) + "\u{0C95}"
        #expect(!Self.capped(stack))
        #expect(Self.capped("\u{0C95}\u{0CCD}" + stack))
        #expect(!Self.capped(stack + " " + stack))
        #expect(!Self.capped(stack + stack))
        #expect(!Self.capped(stack + "\u{0C95}\u{0CBF}" + stack))
    }

    /// An escape sequence between two halves never hides a longer stack: the flag comes from
    /// the pass that removed it.
    @Test func anEscapeBetweenStacksIsCountedThroughIt() {
        let raw = "Fix the typo.\n" + String(repeating: "क्क्क्क्" + "\u{1B}[m" + "क", count: 40) + "END"
        let result = TextSanitizer.multilineResult(raw, maxBytes: 16_000)
        #expect(result.capped)
        #expect(!result.text.contains("[m"))
        #expect(Self.longest(result.text) <= TextSanitizer.maxScalarsPerCharacter)
    }

    @Test func onePrependPerCharacter() {
        #expect(TextSanitizer.plain(String(repeating: "\u{0D4E}", count: 2) + "ക", maxLength: 50) == "\u{FFFD}")
        #expect(!Self.capped("\u{0D4E}ക"))
    }

    @Test func ordinaryTextIsNotTouched() {
        for text in ["क्षि", "한국어", "e\u{0301}", "👍🏽", "🇵🇱", "क्ष्म्य", "स्त्र्य", "ಕನ್ನಡ", "ភាសាខ្មែរ", "Tiếng Việt", "plain ascii", ""] {
            let result = TextSanitizer.plainResult(text, maxLength: 50)
            #expect(!result.capped, "\(text)")
            #expect(result.text.utf8.elementsEqual(text.utf8), "\(text)")
        }
        // Exactly eight scalars stay; nine become U+FFFD.
        let eight = String(repeating: "\u{1100}", count: 8)
        #expect(TextSanitizer.plain(eight, maxLength: 50) == eight)
        #expect(TextSanitizer.plain(eight + "\u{1100}", maxLength: 50) == "\u{FFFD}")
    }

    /// Hidden scalars do not count towards a Character's bound, and are not a cap.
    @Test func hiddenScalarsAreNotCounted() {
        let padded = "a" + String(repeating: "\u{FE0F}", count: 20) + "\u{0301}"
        #expect(!Self.capped(padded))
        #expect(TextSanitizer.plain(padded, maxLength: 10) == "a\u{0301}")
    }

    static let corpus: [String] = [
        String(repeating: "\u{1100}", count: 190) + "\u{1161}x", "a" + String(repeating: "\u{0903}", count: 50),
        String(repeating: "क्", count: 100) + "क", "क्क्क्क्\u{1B}[mक", String(repeating: "\u{0D4E}", count: 9) + "ക",
        "a\u{0300}\u{0301}\u{0302}\u{0303}b", glued("ThenRun", "\u{17D2}"), String(repeating: "\u{1100}", count: 9) + "\u{1161}\u{11A8}",
        "x\u{0600}\u{0600}\u{0600}y\n\u{1B}[31mred", "  lead\ttab\r\nnext  ", "ok\n" + String(repeating: "\u{1780}\u{17D2}", count: 150),
    ]

    /// Sanitizing a sanitized text changes nothing: no cut merges what is left.
    @Test(arguments: corpus)
    func sanitizingIsAFixedPoint(_ raw: String) {
        let once = TextSanitizer.multiline(raw, maxBytes: 4_000)
        #expect(TextSanitizer.multiline(once, maxBytes: 4_000).utf8.elementsEqual(once.utf8))
        #expect(!TextSanitizer.multilineResult(once, maxBytes: 4_000).capped)
        #expect(Self.longest(once) <= TextSanitizer.maxScalarsPerCharacter)
        let plain = TextSanitizer.plain(raw, maxLength: 4_000)
        #expect(TextSanitizer.plain(plain, maxLength: 4_000).utf8.elementsEqual(plain.utf8))
        #expect(Self.longest(plain) <= TextSanitizer.maxScalarsPerCharacter)
    }
}
