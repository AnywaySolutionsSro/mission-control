import Foundation
import Testing
@testable import MCHost

/// S18: the host's diff of a config change, and its replay on the file it was made from.
@Suite struct UnifiedDiffTests {
    @Test func theDiffIsTheHostsAndShowsEveryChangedLine() {
        #expect(UnifiedDiff.make(old: "a\nb\n", new: "a\nc\n", path: "~/.codex/hooks.json")
            == "--- ~/.codex/hooks.json\n+++ ~/.codex/hooks.json\n@@ -1,2 +1,2 @@\n a\n-b\n+c\n")
    }

    @Test func aNewFileIsAllInsertedAndAnEmptySideNamesTheLineBefore() {
        #expect(UnifiedDiff.make(old: "", new: "x\ny\n", path: "f") == "--- f\n+++ f\n@@ -0,0 +1,2 @@\n+x\n+y\n")
        #expect(UnifiedDiff.make(old: "x\n", new: "", path: "f") == "--- f\n+++ f\n@@ -1 +0,0 @@\n-x\n")
        let lines = (1...9).map { "l\($0)\n" }.joined()
        let inserted = UnifiedDiff.make(old: lines, new: lines.replacingOccurrences(of: "l5\n", with: "l5\nnew\n"), path: "f", context: 0)
        #expect(inserted == "--- f\n+++ f\n@@ -5,0 +6 @@\n+new\n")
    }

    @Test func farChangesAreTwoHunksAndNearOnesShareOne() {
        let old = (1...20).map { "l\($0)\n" }.joined()
        let far = old.replacingOccurrences(of: "l2\n", with: "x\n").replacingOccurrences(of: "l19\n", with: "y\n")
        #expect(UnifiedDiff.make(old: old, new: far, path: "f").components(separatedBy: "@@ -").count == 3)
        let near = old.replacingOccurrences(of: "l2\n", with: "x\n").replacingOccurrences(of: "l7\n", with: "y\n")
        #expect(UnifiedDiff.make(old: old, new: near, path: "f").components(separatedBy: "@@ -").count == 2)
    }

    @Test func aMissingLastLineBreakIsMarked() {
        let diff = UnifiedDiff.make(old: "a\nb", new: "a\nb\n", path: "f")
        #expect(diff == "--- f\n+++ f\n@@ -1,2 +1,2 @@\n a\n-b\n\\ No newline at end of file\n+b\n")
        #expect(UnifiedDiff.apply(diff, to: "a\nb") == "a\nb\n")
        let back = UnifiedDiff.make(old: "a\nb\n", new: "a\nb", path: "f")
        #expect(UnifiedDiff.apply(back, to: "a\nb\n") == "a\nb")
    }

    @Test func linesAreComparedByteForByte() {
        let composed = "caf\u{E9}\n", decomposed = "cafe\u{301}\n"
        #expect(UnifiedDiff.changed(old: composed, new: decomposed) == ([0], [0]))
        #expect(UnifiedDiff.lines("a\r\nb\n").map(\.text) == ["a\r", "b"])
    }

    @Test func replayingTheDiffGivesTheNewFileEvenWhenUnchangedLinesAreRedacted() {
        let old = (1...30).map { "line \($0) secret-\($0)\n" }.joined()
        var new = old.replacingOccurrences(of: "line 3 secret-3\n", with: "three\n")
        new = new.replacingOccurrences(of: "line 20 secret-20\n", with: "")
        new += "tail"
        let diff = UnifiedDiff.render(old: old, new: new, path: "f") { _, _ in "‹redacted›" }
        #expect(!diff.contains("secret-1\n") && diff.contains(" ‹redacted›"))
        #expect(UnifiedDiff.apply(diff, to: old) == new)
    }

    @Test func aDiffThatDoesNotFitTheFileIsNotReplayed() {
        let diff = UnifiedDiff.make(old: "a\nb\n", new: "a\nc\n", path: "f")
        #expect(UnifiedDiff.apply(diff, to: "a\nB\n") == nil)          // the deleted line differs
        #expect(UnifiedDiff.apply(diff, to: "a\n") == nil)             // too short
        #expect(UnifiedDiff.apply("garbage", to: "a\n") == nil)
        #expect(UnifiedDiff.apply("--- f\n+++ f\n@@ nonsense @@\n", to: "a\n") == nil)
        #expect(UnifiedDiff.apply("--- f\n+++ f\n@@ -1 +1 @@\n?a\n", to: "a\n") == nil)
        #expect(UnifiedDiff.apply("--- f\n+++ f\n@@ -1,2 +1 @@\n a\n", to: "a\n") == nil)   // counts do not add up
        #expect(UnifiedDiff.apply("--- f\n+++ f\n@@ -3 +3 @@\n x\n", to: "a\n") == nil)      // starts past the end
        #expect(UnifiedDiff.apply("--- f\n+++ f\n@@ -1,2 +1,2 @@\n a\n b\n", to: "a\n") == nil) // context past the end
        #expect(UnifiedDiff.apply("--- f\n+++ f\n@@ -2 +2 @@\n-b\n@@ -1 +1 @@\n-a\n", to: "a\nb\n") == nil) // out of order
        #expect(UnifiedDiff.apply("--- f\n+++ f", to: "a\n") == nil)
    }

    @Test func aContextLinesMarkerKeepsTheOldLinesEnd() {
        let diff = "--- f\n+++ f\n@@ -1,2 +1,2 @@\n-a\n+z\n b\n\\ No newline at end of file\n"
        #expect(UnifiedDiff.apply(diff, to: "a\nb") == "z\nb")
    }

    @Test func aLongRewriteStillDiffsCorrectly() {
        let old = (0..<1_500).map { "a\($0)\n" }.joined(), new = (0..<1_500).map { "b\($0)\n" }.joined()
        let diff = UnifiedDiff.make(old: old, new: new, path: "f")
        #expect(UnifiedDiff.apply(diff, to: old) == new)
        let mixed = (0..<300).map { $0 % 3 == 0 ? "x\($0)\n" : "a\($0)\n" }.joined()
        let base = (0..<300).map { "a\($0)\n" }.joined()
        #expect(UnifiedDiff.apply(UnifiedDiff.make(old: base, new: mixed, path: "f"), to: base) == mixed)
        #expect(UnifiedDiff.steps([], []) == [])
    }
}
