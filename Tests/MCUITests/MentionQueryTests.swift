import Foundation
import Testing
@testable import MCUI

/// `@` at a word start opens the mention picker; anything else does not (spec §8a.3).
struct MentionQueryTests {
    func query(_ text: String, caret: Int? = nil) -> String? {
        MentionQuery.active(in: text, caret: caret ?? text.utf16.count)?.query
    }

    func replaced(_ text: String, caret: Int? = nil) -> String? {
        MentionQuery.active(in: text, caret: caret ?? text.utf16.count).map { String(text[$0.range]) }
    }

    @Test func anAtAfterASpaceIsAMention() {
        #expect(query("see @Sour", caret: 9) == "Sour")
        #expect(replaced("see @Sour", caret: 9) == "@Sour")
    }

    @Test func anAtAtTheStartOrAfterALineIsAMention() {
        #expect(query("@") == "")
        #expect(query("@Host") == "Host")
        #expect(query("first line\n@Ho") == "Ho")
        #expect(query("tab\t@x") == "x")
    }

    @Test func anAtInsideAWordIsNotAMention() {
        #expect(query("a@b.c") == nil)
        #expect(query("(@x") == nil)
        #expect(query("x@a@b") == nil)
    }

    /// A later `@` belongs to the word: scoped package folders can be mentioned.
    @Test func anAtInsideAPathIsPartOfTheQuery() {
        #expect(query("@node_modules/@scope/x") == "node_modules/@scope/x")
        #expect(query("@a@b") == "a@b")
        #expect(replaced("see @a/@b/c", caret: 9) == "@a/@b/c")
    }

    @Test func whitespaceAfterTheAtEndsTheMention() {
        #expect(query("@a b") == nil)
        #expect(query("@a ") == nil)
        #expect(query("plain text") == nil)
        #expect(query("") == nil)
    }

    /// The caret in the middle of the word: the query is what comes before it, and the
    /// range covers the whole word, so accepting leaves nothing of it behind.
    @Test func aCaretInsideTheWordReplacesTheWholeWord() {
        let text = "look at @Sources/MC please"
        #expect(query(text, caret: 12) == "Sou")
        #expect(replaced(text, caret: 12) == "@Sources/MC")
    }

    @Test func aCaretOutsideTheTextOrInsideACharacterIsNothing() {
        #expect(query("@abc", caret: -1) == nil)
        #expect(query("@abc", caret: 5) == nil)
        // "@👍" is 3 UTF-16 units; offset 2 is inside the emoji.
        #expect(query("@👍", caret: 2) == nil)
        #expect(query("@👍", caret: 3) == "👍")
        #expect(query("@e\u{301}") == "e\u{301}")
    }

    @Test func aWordLongerThanTheCapIsNotAMention() {
        let long = String(repeating: "a", count: MentionQuery.maxWordBytes)
        #expect(query("@" + long) == long)
        #expect(query("@" + long + "a") == nil)
        // The word after the caret counts too.
        #expect(query("@" + long + "a", caret: 3) == nil)
    }
}
