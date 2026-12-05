import Testing
@testable import MCProtocol

@Suite struct TextSanitizerMultilineTests {
    @Test func keepsLinesAndTabs() {
        #expect(TextSanitizer.multiline("a\nb\tc", maxBytes: 100) == "a\nb\tc")
    }

    @Test func lineBreaksBecomeNewlines() {
        #expect(TextSanitizer.multiline("a\r\nb\rc\u{0B}d\u{0C}e\u{85}f\u{2028}g\u{2029}h", maxBytes: 100)
            == "a\nb\nc\nd\ne\nf\ng\nh")
    }

    @Test func otherWhitespaceBecomesSpace() {
        #expect(TextSanitizer.multiline("a\u{A0}b\u{2003}c", maxBytes: 100) == "a b c")
    }

    @Test func trimsBothEnds() {
        #expect(TextSanitizer.multiline(" \n\t a b \r\n ", maxBytes: 100) == "a b")
        #expect(TextSanitizer.multiline("\r", maxBytes: 100) == "")
    }

    @Test func dropsEscapesAndHiddenScalars() {
        let input = "\u{1B}[31mred\u{1B}[0m \u{202E}evil\u{200B}\u{0}\u{7}\u{1B}]0;t\u{7}!"
        #expect(TextSanitizer.multiline(input, maxBytes: 100) == "red evil!")
    }

    @Test func unterminatedEscapeLosesOnlyItsIntroducer() {
        #expect(TextSanitizer.multiline("a\u{1B}[31\nb", maxBytes: 100) == "a[31\nb")
    }

    @Test func fitsExactlyAtTheLimit() {
        #expect(TextSanitizer.multiline("abcde", maxBytes: 5) == "abcde")
    }

    @Test func cutsWithEllipsisWithinTheLimit() {
        let output = TextSanitizer.multiline("abcdefghij", maxBytes: 8)
        #expect(output == "abcde…")
        #expect(output.utf8.count <= 8)
    }

    @Test func cutsOnCharacterBoundaries() {
        let output = TextSanitizer.multiline("ééééé", maxBytes: 8)
        #expect(output == "éé…")
        #expect(output.utf8.count <= 8)
    }

    @Test func tinyOrNegativeLimitsGiveEmptyText() {
        #expect(TextSanitizer.multiline("abcdef", maxBytes: 2) == "")
        #expect(TextSanitizer.multiline("abcdef", maxBytes: 0) == "")
        #expect(TextSanitizer.multiline("abcdef", maxBytes: -5) == "")
        #expect(TextSanitizer.multiline("", maxBytes: -5) == "")
    }

    @Test func hugeInputIsBounded() {
        let output = TextSanitizer.multiline(String(repeating: "x", count: 3_000_000), maxBytes: 4096)
        #expect(output.utf8.count <= 4096)
        #expect(output.hasSuffix("…"))
    }

    @Test func longWhitespaceRunBeforeTextIsCut() {
        let output = TextSanitizer.multiline("a" + String(repeating: " ", count: 100) + "b", maxBytes: 10)
        #expect(output == "a      …")
    }

    @Test func longTrailingWhitespaceIsTrimmed() {
        #expect(TextSanitizer.multiline("a" + String(repeating: "\n", count: 100), maxBytes: 10) == "a")
    }

    @Test func excessCombiningMarksAreDropped() {
        let zalgo = "a" + String(repeating: "\u{301}", count: 50)
        #expect(TextSanitizer.multiline(zalgo, maxBytes: 100) == "a\u{301}\u{301}\u{301}\u{301}")
    }
}
