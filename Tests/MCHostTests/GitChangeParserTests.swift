import Foundation
import MCProtocol
import Testing
@testable import MCHost

@Suite struct GitChangeParserTests {
    static func z(_ tokens: [String]) -> Data {
        Data(tokens.joined(separator: "\0").utf8) + Data([0])
    }

    @Test func rawAndNumstatJoinByPath() {
        let output = Self.z([
            ":100644 100644 aaaa bbbb M", "x.txt",
            ":100644 100644 aaaa bbbb R087", "old.txt", "new.txt",
            ":000000 100644 0000 cccc A", "added.txt",
            ":100644 000000 dddd 0000 D", "gone.txt",
            ":100644 100644 eeee ffff C100", "src.txt", "copy.txt",
            ":100644 120000 eeee ffff T", "link",
            ":100644 100644 eeee ffff U", "conflict",
            ":100644 100644 eeee ffff X", "odd",
            ":100644 100644 aaaa bbbb M", "b.bin",
            "1\t1\tx.txt",
            "2\t3\t", "old.txt", "new.txt",
            "4\t0\tadded.txt",
            "0\t9\tgone.txt",
            "-\t-\tb.bin",
            "garbage-without-tabs",
        ])
        let files = GitChangeParser.changes(output)
        #expect(files.map(\.path) == ["x.txt", "new.txt", "added.txt", "gone.txt", "copy.txt", "link", "conflict", "odd", "b.bin"])
        #expect(files.map(\.status) == [.modified, .renamed, .added, .deleted, .copied, .typeChanged, .unmerged, .unknown, .modified])
        #expect(files[0] == ChangedFile(path: "x.txt", status: .modified, added: 1, removed: 1))
        #expect(files[1] == ChangedFile(path: "new.txt", oldPath: "old.txt", status: .renamed, added: 2, removed: 3))
        #expect(files[4].oldPath == "src.txt")
        #expect(files[5].added == nil)
        #expect(files[8] == ChangedFile(path: "b.bin", status: .modified, binary: true))
    }

    @Test func hostileNamesStayVerbatim() {
        let names = ["new\nline.txt", "tab\there", "\u{1B}[31mred", ":colon-first", "1\t2\tlooks-like-numstat"]
        var tokens: [String] = []
        for name in names { tokens += [":100644 100644 a b M", name] }
        for name in names { tokens += ["1\t0\t" + name] }
        let files = GitChangeParser.changes(Self.z(tokens))
        #expect(files.map(\.path) == names)
        #expect(files.allSatisfy { $0.added == 1 && $0.removed == 0 })
    }

    @Test func truncatedOutputStopsCleanly() {
        #expect(GitChangeParser.changes(Data(":100644 100644 a b R100\0only-old".utf8)).isEmpty)
        #expect(GitChangeParser.changes(Data(":100644 100644 a b M".utf8)).isEmpty)
        let renameStat = Data(":100644 100644 a b M\0x\0" .utf8) + Data("1\t1\t\0old".utf8)
        #expect(GitChangeParser.changes(renameStat) == [ChangedFile(path: "x", status: .modified)])
        #expect(GitChangeParser.changes(Data()).isEmpty)
        // A metadata token without a status letter.
        #expect(GitChangeParser.changes(Data(":\0name\0".utf8)).first?.status == .unknown)
    }

    @Test func untrackedNames() {
        #expect(GitChangeParser.names(Self.z(["a", "b\nc"])) == ["a", "b\nc"])
        #expect(GitChangeParser.names(Data()).isEmpty)
    }

    // MARK: - Patch

    static let patch = """
        diff --git a/x.txt b/x.txt
        index 1111111..2222222 100644
        --- a/x.txt
        +++ b/x.txt
        @@ -1,3 +1,3 @@ func main()
         a
        -b
        +B
         c
        @@ -10 +10,2 @@
        -old
        +new
        +diff --git a/fake b/fake
        \\ No newline at end of file

        """

    @Test func hunksWithLinesAndMarkers() {
        let parsed = GitChangeParser.patch(Data(Self.patch.utf8))
        #expect(!parsed.binary)
        #expect(parsed.hunks.count == 2)
        let first = parsed.hunks[0]
        #expect(first.header == "@@ -1,3 +1,3 @@ func main()")
        #expect(first.lines.map(\.kind) == [.context, .removed, .added, .context])
        #expect(first.lines.map(\.text) == ["a", "b", "B", "c"])
        let second = parsed.hunks[1]
        #expect((second.oldStart, second.oldCount, second.newStart, second.newCount) == (10, 1, 10, 2))
        #expect(second.lines.map(\.kind) == [.removed, .added, .added, .noNewline])
        #expect(second.lines[2].text == "diff --git a/fake b/fake")
        #expect(second.header == "@@ -10,1 +10,2 @@")
    }

    static let own = "diff --git a/conf b/conf\ndeleted file mode 100644\n--- a/conf\n+++ /dev/null\n@@ -1 +0,0 @@\n-one\n"
    static let other = "diff --git a/conf/.env b/conf/.env\nnew file mode 100644\n--- /dev/null\n+++ b/conf/.env\n@@ -0,0 +1 @@\n+TOKEN=x\n"

    func texts(_ patch: String, of names: [String]) -> (lines: [String], others: Bool) {
        let parsed = GitChangeParser.patch(Data(patch.utf8), of: names)
        return (parsed.hunks.flatMap(\.lines).map(\.text), parsed.others)
    }

    @Test func onlyTheFilesOwnSectionsAreParsed() {
        #expect(texts(Self.own, of: ["conf"]) == (["one"], false))
        // Another file's section is dropped wherever it stands, and said to be.
        #expect(texts(Self.own + Self.other, of: ["conf"]) == (["one"], true))
        #expect(texts(Self.other + Self.own, of: ["conf"]) == (["one"], true))
        #expect(texts(Self.other + Self.own + Self.other + Self.own, of: ["conf"]) == (["one", "one"], true))
        #expect(texts(Self.other, of: ["conf"]) == ([], true))
        // A binary marker in another file's section says nothing about this file.
        let binary = "diff --git a/conf/logo.png b/conf/logo.png\nBinary files /dev/null and b/conf/logo.png differ\n"
        #expect(!GitChangeParser.patch(Data((Self.own + binary).utf8), of: ["conf"]).binary)
        #expect(GitChangeParser.patch(Data("diff --git a/b b/b\nBinary files a/b and b/b differ\n".utf8), of: ["b"]).binary)
        // A change of type prints the header twice; a rename names both paths.
        #expect(texts(Self.own + Self.own, of: ["conf"]) == (["one", "one"], false))
        let rename = "diff --git a/old.txt b/new.txt\nsimilarity index 90%\n@@ -1 +1 @@\n-a\n+b\n"
        #expect(texts(rename, of: ["old.txt", "new.txt"]) == (["a", "b"], false))
        #expect(texts(rename, of: ["new.txt"]) == ([], true))
        // A line of a hunk never counts as a header: the existing fixture is one file's.
        #expect(GitChangeParser.patch(Data(("diff --git a/x.txt b/x.txt\n" + Self.patch).utf8), of: ["x.txt"]).hunks.count == 2)
        #expect(!GitChangeParser.patch(Data(("diff --git a/x.txt b/x.txt\n" + Self.patch).utf8), of: ["x.txt"]).others)
    }

    @Test func aFilesOwnSectionsAreCutOutAndSayAChangeOfMode() {
        let cut = GitChangeParser.sections(Data((Self.other + Self.own + Self.other).utf8), of: ["conf"])
        #expect(String(decoding: cut.own, as: UTF8.self) == Self.own && cut.others)
        #expect(GitChangeParser.sections(Data(), of: ["conf"]) == (Data(), false))
        let mode = "diff --git a/run.sh b/run.sh\nold mode 100644\nnew mode 100755\n"
        #expect(GitChangeParser.modeChanged(Data(mode.utf8)))
        #expect(!GitChangeParser.modeChanged(Data(Self.own.utf8)))
        // A line of a hunk that reads like one is content.
        #expect(!GitChangeParser.modeChanged(Data("diff --git a/a b/a\n@@ -1 +1 @@\n-old mode 100644\n+ old mode 1\n".utf8)))
    }

    @Test func aHeaderIsComparedWhole() {
        // A longer, shorter, differently prefixed or differently quoted header is another file's.
        for header in [
            "diff --git a/conf b/conf ", "diff --git a/conf b/conf/x", "diff --git a/con b/con", "diff --git conf conf",
            "diff --git c/conf w/conf", "diff --cc conf", "diff --combined conf", "diff --git a/conf b/conf\r", "diff --",
            "diff --git \"a/conf\" \"b/conf\"",
        ] {
            #expect(texts(header + "\n@@ -1 +1 @@\n-a\n+SECRET\n", of: ["conf"]) == ([], true), "\(header)")
        }
    }

    @Test func contentWithNoHeaderIsOfNoKnownFile() {
        #expect(texts("@@ -1 +1 @@\n-a\n+b\n", of: ["conf"]) == ([], true))
        #expect(texts("Submodule sub 1a2b3c4..5d6e7f8:\n", of: ["sub"]) == ([], true))
        // An empty patch is no change, and what git prints before a file's own header is not another file.
        #expect(texts("", of: ["conf"]) == ([], false))
        #expect(texts("\n\n", of: ["conf"]) == ([], false))
        #expect(texts("* Unmerged path conf\n" + Self.own, of: ["conf"]) == (["one"], false))
        #expect(texts("* Unmerged path conf\n" + Self.other + Self.own, of: ["conf"]) == (["one"], true))
    }

    @Test func namesAreQuotedTheWayGitQuotesThem() {
        #expect(GitChangeParser.quoted("a/plain name.txt") == "a/plain name.txt")
        #expect(GitChangeParser.quoted("a/é.txt") == "\"a/\\303\\251.txt\"")
        #expect(GitChangeParser.quoted("b/q\"u\\o") == "\"b/q\\\"u\\\\o\"")
        #expect(GitChangeParser.quoted("\u{07}\u{08}\t\n\u{0B}\u{0C}\r") == "\"\\a\\b\\t\\n\\v\\f\\r\"")
        #expect(GitChangeParser.quoted("\u{01}\u{1F}\u{7F}") == "\"\\001\\037\\177\"")
        #expect(GitChangeParser.headers(for: ["o", "n"]) == [
            "diff --git a/o b/o", "diff --git a/o b/n", "diff --git a/n b/o", "diff --git a/n b/n",
        ])
    }

    @Test func blankLinesInsideAHunkAreContext() {
        let parsed = GitChangeParser.patch(Data("@@ -1,2 +1,2 @@\n\n-x\n+y\n".utf8))
        #expect(parsed.hunks[0].lines.map(\.kind) == [.context, .removed, .added])
    }

    @Test func hostileContentIsRevealed() {
        let parsed = GitChangeParser.patch(Data("@@ -1 +1 @@ \u{1B}[2J\n-\u{1B}]0;title\u{07}\n+\ttab\r\n".utf8))
        let hunk = parsed.hunks[0]
        #expect(!hunk.section.contains("\u{1B}"))
        #expect(hunk.lines.allSatisfy { !$0.text.unicodeScalars.contains { $0.value < 0x20 } })
        #expect(hunk.lines[1].text.hasPrefix("    tab"))
    }

    @Test func binaryPatches() {
        #expect(GitChangeParser.patch(Data("diff --git a/b b/b\nBinary files a/b and b/b differ\n".utf8)).binary)
        #expect(GitChangeParser.patch(Data("GIT binary patch\nliteral 3\n".utf8)).binary)
    }

    @Test func malformedHeadersAreSkipped() {
        for header in ["@@ -a +1 @@", "@@ -1 +1", "@@ -1,2,3 +1 @@", "@@ -1,x +1 @@", "@@ --1 +1 @@", "@@ -1 +1,-2 @@", "@@ nope"] {
            #expect(HunkHeader(Data(header.utf8)) == nil, "\(header)")
        }
        #expect(HunkHeader(Data("@@ -0,0 +1 @@".utf8))?.newCount == 1)
        #expect(GitChangeParser.patch(Data("@@ -1 +1 @@\n".utf8)).hunks[0].lines.map(\.kind) == [.context])
    }

    @Test func statusLetters() {
        #expect(GitChangeParser.status("Z") == .unknown)
        #expect(GitChangeParser.kind(of: nil) == .context)
    }
}
