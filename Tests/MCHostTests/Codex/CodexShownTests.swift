import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// X2: the text bounds every Codex string passes through, and the bounded table the mapper
/// keeps its ids in.
struct CodexShownTests {
    @Test func aLineIsTheFirstNonEmptyLinePlainAndBounded() {
        #expect(CodexShown.line("\n\n  first \u{1B}[31mred\u{1B}[0m\u{202E} line \nsecond") == "first red line")
        #expect(CodexShown.line("") == "")
        #expect(CodexShown.line(String(repeating: "a", count: 10_000)).count == CodexShown.summaryLength)
        #expect(CodexShown.line("abcdef", maxLength: 3) == "ab…")
    }

    @Test func aBlockKeepsLinesAndIndentationAndIsCutAtTheEnd() {
        #expect(CodexShown.block("a\n\n  \tb \u{1B}[1mbold\u{1B}[0m\r\n   \nc\n", maxBytes: 100) == "a\n\n  \tb bold\n\nc\n")
        let long = String(repeating: "line\n", count: 100)
        let cut = CodexShown.block(long, maxBytes: 32)
        #expect(cut.utf8.count <= 32)
        #expect(cut.hasPrefix("line\nline\n"))
        #expect(cut.hasSuffix("…"))
        // Many lines of escapes only: nothing is read past twice the limit.
        #expect(CodexShown.block(String(repeating: "\u{202E}\n", count: 1_000), maxBytes: 16).utf8.count <= 16)
        // A multi-byte scalar is never split.
        #expect(CodexShown.block(String(repeating: "é", count: 40), maxBytes: 9) == "ééé…")
        #expect(CodexShown.head("aé", maxBytes: 2) == "a")
        #expect(CodexShown.head("aé", maxBytes: 3) == "aé")
    }

    @Test func aTailKeepsTheEnd() {
        #expect(CodexShown.tail("hi\n", maxBytes: 100) == "hi\n")
        let long = (1...100).map { "line \($0)" }.joined(separator: "\n")
        let cut = CodexShown.tail(long, maxBytes: 32)
        #expect(cut.utf8.count <= 32)
        #expect(cut.hasPrefix("…"))
        #expect(cut.hasSuffix("line 99\nline 100"))
        // The raw end fits twice the limit, yet cleaned it is still too long: cut again.
        #expect(CodexShown.tail(String(repeating: "x", count: 50), maxBytes: 32) == "…" + String(repeating: "x", count: 29))
        #expect(CodexShown.end("éa", maxBytes: 2) == "a")
        #expect(CodexShown.end("éa", maxBytes: 3) == "éa")
    }

    @Test func blankTextIsNothingAndCleanTextHasNothingHidden() {
        #expect(CodexShown.nonBlank(" \n\t") == nil)
        #expect(CodexShown.nonBlank(" a ") == " a ")
        #expect(CodexShown.isClean("/ws/a b.txt", maxLength: 20))
        #expect(!CodexShown.isClean("", maxLength: 20))
        #expect(!CodexShown.isClean("a\u{202E}b", maxLength: 20))
        #expect(!CodexShown.isClean("a\nb", maxLength: 20))
        #expect(!CodexShown.isClean("abcdef", maxLength: 3))
    }

    @Test func onlyALiteralCommandIsUnwrapped() {
        #expect(CodexShown.command("/bin/zsh -lc 'touch b.txt'") == "touch b.txt")
        #expect(CodexShown.command("bash -c 'ls -la'") == "ls -la")
        #expect(CodexShown.command("/bin/sh -lc 'echo \"$HOME\"'") == "echo \"$HOME\"")
        // A quote inside, more after the quote, another shell, or nothing inside: shown whole.
        for whole in [
            "/bin/zsh -lc 'echo '\"'\"'hi'\"'\"''", "/bin/zsh -lc 'ls' ; rm -rf /", "/bin/zsh -lc 'ls' 'x'", "/bin/zsh -lc \"ls\"",
            "/usr/bin/fish -c 'ls'", "/bin/zsh -lc ''", "/bin/zsh -lc ' \t'", "/bin/zsh -lc '", "ls -la", "",
            // A combining mark fused with the quote is not the quote.
            "/bin/zsh -lc 'ls'\u{301}",
        ] {
            #expect(CodexShown.command(whole) == whole)
        }
    }

    @Test func jsonIsCompactAndSortedAndLinesAreCounted() {
        #expect(CodexShown.json(["b": 1, "a": ["x", true, .null]]) == #"{"a":["x",true,null],"b":1}"#)
        #expect(CodexShown.json(.number(.infinity)) == "")
        #expect(CodexShown.lineCount("") == 0)
        #expect(CodexShown.lineCount("a") == 1)
        #expect(CodexShown.lineCount("a\nb\n") == 2)
        #expect(CodexShown.lineCount("a\nb") == 2)
    }

    // MARK: The table

    @Test func theTableForgetsItsOldestEntry() {
        var table = CodexRecentTable<Int>(limit: 2)
        #expect(table.set("a", 1) == nil)
        #expect(table.set("b", 2) == nil)
        // Setting a key again changes its value, not its age.
        #expect(table.set("a", 10) == nil)
        let forgotten = table.set("c", 3)
        #expect(forgotten?.key == "a")
        #expect(forgotten?.value == 10)
        #expect(table.count == 2)
        #expect(table.value("a") == nil)
        #expect(table.entries.map(\.key) == ["b", "c"])
        #expect(table.entries.map(\.value) == [2, 3])
    }

    @Test func aRemovedKeyIsNotForgottenTwice() {
        var table = CodexRecentTable<Int>(limit: 2)
        table.set("a", 1)
        table.set("b", 2)
        #expect(table.remove("a") == 1)
        #expect(table.remove("a") == nil)
        table.update("b") { $0 += 40 }
        table.update("a") { $0 += 40 }
        #expect(table.value("b") == 42)
        #expect(table.value("a") == nil)
        table.update("b") { $0 = 2 }
        // "a" comes back as the newest: "b" is now the oldest.
        table.set("a", 3)
        #expect(table.entries.map(\.key) == ["b", "a"])
        #expect(table.set("c", 4)?.key == "b")
        #expect(table.entries.map(\.key) == ["a", "c"])
        table.removeAll()
        #expect(table.count == 0)
        #expect(table.entries.isEmpty)
        #expect(table.set("d", 5) == nil)
    }

    @Test func theTableStaysBoundedThroughAnyNumberOfKeys() {
        var table = CodexRecentTable<Int>(limit: 4)
        for index in 0..<1_000 {
            table.set("k\(index)", index)
            if index.isMultiple(of: 3) { table.remove("k\(index)") }
        }
        #expect(table.count <= 4)
        #expect(table.entries.map(\.value) == table.entries.map(\.value).sorted())
        #expect(table.entries.last?.key == "k998")
        // Keys that come and go without ever filling the table do not pile up either.
        var roomy = CodexRecentTable<Int>(limit: 100)
        for index in 0..<1_000 {
            roomy.set("k\(index)", index)
            roomy.remove("k\(index)")
        }
        #expect(roomy.count == 0)
        #expect(roomy.entries.isEmpty)
    }
}
