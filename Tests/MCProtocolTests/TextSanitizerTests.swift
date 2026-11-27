import Testing
@testable import MCProtocol

@Suite struct TextSanitizerTests {
    @Test func stripsAnsiBidiAndControlsThenTruncates() {
        let input = "\u{1B}[31mred\u{1B}[0m\u{202E}evil\nx"
        #expect(TextSanitizer.plain(input, maxLength: 8) == "redevil …")
    }

    @Test func shortTextIsUnchanged() {
        #expect(TextSanitizer.plain("hello world", maxLength: 11) == "hello world")
    }

    @Test func collapsesAndTrimsWhitespace() {
        #expect(TextSanitizer.plain("  a \t\r\n  b  ", maxLength: 50) == "a b")
    }

    @Test func stripsOscTerminatedByBelAndSt() {
        #expect(TextSanitizer.plain("a\u{1B}]0;title\u{07}b", maxLength: 50) == "ab")
        #expect(TextSanitizer.plain("a\u{1B}]8;;http://x\u{1B}\\link\u{1B}]8;;\u{1B}\\b", maxLength: 50) == "alinkb")
    }

    @Test func stripsDcsAndApcStrings() {
        #expect(TextSanitizer.plain("a\u{1B}Pq#0\u{1B}\\b", maxLength: 50) == "ab")
        #expect(TextSanitizer.plain("a\u{9F}payload\u{9C}b", maxLength: 50) == "ab")
    }

    @Test func nextLineBecomesSpace() {
        #expect(TextSanitizer.plain("a\u{85}b", maxLength: 50) == "a b")
    }

    @Test func stripsC1CsiAndOsc() {
        #expect(TextSanitizer.plain("a\u{9B}1;2Hb", maxLength: 50) == "ab")
        #expect(TextSanitizer.plain("a\u{9D}0;t\u{9C}b", maxLength: 50) == "ab")
    }

    @Test func stripsOtherEscapesAndControls() {
        #expect(TextSanitizer.plain("a\u{1B}cb", maxLength: 50) == "ab")
        #expect(TextSanitizer.plain("a\u{0}\u{7}\u{7F}\u{80}\u{9A}b", maxLength: 50) == "ab")
        #expect(TextSanitizer.plain("a\u{1B}(Bb", maxLength: 50) == "ab")
        #expect(TextSanitizer.plain("a\u{1B}(", maxLength: 50) == "a")
        #expect(TextSanitizer.plain("a\u{1B}", maxLength: 50) == "a")
    }

    @Test func unterminatedSequencesAreDropped() {
        #expect(TextSanitizer.plain("a\u{1B}[31", maxLength: 50) == "a")
        #expect(TextSanitizer.plain("a\u{1B}]0;never ends", maxLength: 50) == "a")
        #expect(TextSanitizer.plain("a\u{1B}]0;x\u{1B}", maxLength: 50) == "a")
    }

    @Test func stripsAllBidiOverridesAndIsolates() {
        let bidi = (0x202A...0x202E).map { Character(Unicode.Scalar($0)!) }
            + (0x2066...0x2069).map { Character(Unicode.Scalar($0)!) }
        #expect(TextSanitizer.plain("a" + String(bidi) + "b", maxLength: 50) == "ab")
    }

    @Test func zeroOrNegativeMaxLengthGivesEllipsisOnly() {
        #expect(TextSanitizer.plain("abc", maxLength: 0) == "…")
        #expect(TextSanitizer.plain("abc", maxLength: -1) == "…")
        #expect(TextSanitizer.plain("", maxLength: 0) == "")
    }

    @Test func handlesLargeInput() {
        let input = String(repeating: "\u{1B}[1mx", count: 200_000)
        let output = TextSanitizer.plain(input, maxLength: 120)
        #expect(output == String(repeating: "x", count: 120) + "…")
    }
}
