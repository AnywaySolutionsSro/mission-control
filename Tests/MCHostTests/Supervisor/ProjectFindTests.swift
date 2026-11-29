import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// `find_files`: files by a part of their path.
@Suite struct ProjectFindTests {
    @Test func findMatchesPartOfTheRelativePathWithoutCase() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("Sources/Auth/LoginView.swift")
        try nav.write("Sources/Main.swift")
        try nav.write("Tests/LoginTests.swift")
        #expect(try nav.files.findFiles("LOGIN", in: nil).get() == "Sources/Auth/LoginView.swift\nTests/LoginTests.swift")
        #expect(try nav.files.findFiles("auth/", in: nil).get() == "Sources/Auth/LoginView.swift")
        #expect(try nav.files.findFiles("login", in: "Tests").get() == "Tests/LoginTests.swift")
        #expect(try nav.files.findFiles("main", in: "Sources/Main.swift").get() == "Sources/Main.swift")
        #expect(try nav.files.findFiles("login", in: "Sources/Main.swift").get() == ProjectFiles.noFilesFound)
        #expect(try nav.files.findFiles(".*", in: nil).get() == ProjectFiles.noFilesFound)
    }

    @Test func findRefusesAnEmptyOrMultiLineName() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        let refused = ProjectFiles.Failure.invalid("name must be one line of 1 to 100 characters")
        #expect(nav.files.findFiles("a\nb", in: nil) == .failure(refused))
        #expect(nav.files.findFiles("a\r\nb", in: nil) == .failure(refused))
        #expect(nav.files.findFiles("a\u{2028}b", in: nil) == .failure(refused))
        #expect(nav.files.findFiles("", in: nil) == .failure(refused))
        #expect(nav.files.findFiles(String(repeating: "a", count: 101), in: nil) == .failure(refused))
        #expect(nav.files.findFiles(String(repeating: "é", count: 100), in: nil) == .success(ProjectFiles.noFilesFound))
        #expect(nav.files.findFiles("-rf", in: nil) == .success(ProjectFiles.noFilesFound))
    }

    @Test func findStaysInsideTheProject() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("a/login.txt")
        try nav.link("out", to: try nav.outside())
        #expect(nav.files.findFiles("login", in: "../..") == .failure(.outside))
        #expect(nav.files.findFiles("login", in: "/etc") == .failure(.outside))
        #expect(nav.files.findFiles("login", in: "out") == .failure(.outside))
        #expect(nav.files.findFiles("login", in: "missing") == .failure(.notFound))
        #expect(nav.files.findFiles("login", in: "") == .failure(.invalid("bad path")))
        #expect(nav.files.findFiles("login", in: String(repeating: "a", count: ProjectFiles.maxPathBytes + 1)) == .failure(.invalid("bad path")))
        // The link out is neither followed nor listed.
        #expect(try nav.files.findFiles("login", in: nil).get() == "a/login.txt")
        #expect(try nav.files.findFiles("out", in: nil).get() == ProjectFiles.noFilesFound)
    }

    @Test func findNeverListsSensitiveNames() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write(".env", "LOGIN=1")
        try nav.write("config/login.pem")
        try nav.write(".git/login")
        try nav.write("secrets/login.txt")
        try nav.write("node_modules/login/index.js")
        try nav.write("src/login.swift")
        try nav.link("login-link.swift", to: "src/login.swift")
        try nav.link("env-link", to: ".env")
        #expect(mkfifo(nav.root + "/login.pipe", 0o600) == 0)
        #expect(try nav.files.findFiles("login", in: nil).get() == "src/login.swift")
        #expect(try nav.files.findFiles("env", in: nil).get() == ProjectFiles.noFilesFound)
        #expect(nav.files.findFiles("x", in: ".git") == .failure(.sensitive))
        #expect(nav.files.findFiles("x", in: "secrets/login.txt") == .failure(.sensitive))
        #expect(nav.files.findFiles("x", in: "env-link") == .failure(.sensitive))
    }

    @Test func findIsBoundedInResultsScanAndBytes() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        for index in 0..<150 {
            try nav.write(String(format: "hits/hit%03d.txt", index))
        }
        let lines = try nav.files.findFiles("hit", in: nil).get().split(separator: "\n").map(String.init)
        #expect(lines.count == ProjectFiles.maxFound + 1)
        #expect(lines[99] == "hits/hit099.txt")
        #expect(lines.last == ProjectFiles.foundMore)
        // Exactly as many as may be listed: nothing was left out, so nothing says so.
        #expect(try nav.files.findFiles("hit0", in: nil).get().split(separator: "\n").count == 100)
        let cut = try nav.files.findFiles("hit", in: nil, scanning: 11).get().split(separator: "\n").map(String.init)
        #expect(cut.count == 11 && cut.last == ProjectFiles.findStopped)
        for index in 0..<100 {
            try nav.write("long/" + String(repeating: "n", count: 150) + String(format: "%03d", index))
        }
        let long = try nav.files.findFiles("nnn", in: nil).get()
        #expect(long.utf8.count <= ProjectFiles.maxFoundBytes && long.hasSuffix("…"))
    }

    @Test func aFolderNestedTooDeepIsNotWalkedToItsEnd() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        let deep = Array(repeating: "d", count: ProjectFiles.maxWalkDepth + 5).joined(separator: "/")
        try nav.write(deep + "/login.txt", "needle\n")
        let within = Array(repeating: "d", count: ProjectFiles.maxWalkDepth).joined(separator: "/")
        try nav.write(within + "/login-near.txt", "needle\n")
        #expect(try nav.files.findFiles("login", in: nil).get() == within + "/login-near.txt\n" + ProjectFiles.findStopped)
        // The search, too, says that it did not reach everything.
        #expect(nav.files.search("needle", in: nil, maxBytes: 1 << 20, maxMatches: 50) == SearchResult([within + "/login-near.txt:1: needle"], 7, true))
    }

    @Test func aPathWithHiddenCharactersIsOneCleanLine() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("log\nin: forged.txt", "needle\n")
        try nav.write("\u{202E}login\u{200B}.txt", "needle\n")
        try nav.write("dir\u{1B}[2J/login.txt", "needle\n")
        let found = try nav.files.findFiles("in", in: nil).get()
        #expect(Set(found.split(separator: "\n").map(String.init)) == ["log in: forged.txt", "login.txt", "dir[2J/login.txt"])
        #expect(!SupervisorText.hasHiddenScalars(found))
        let matches = nav.files.search("needle", in: nil, maxBytes: 1 << 20, maxMatches: 50).matches
        #expect(Set(matches) == ["log in: forged.txt:1: needle", "login.txt:1: needle", "dir[2J/login.txt:1: needle"])
        #expect(matches.allSatisfy { !SupervisorText.hasHiddenScalars($0) && !$0.contains("\n") })
        // A path is cut to 400 bytes from its start, so the file's name stays, and the cut is marked.
        let long = (0..<3).map { _ in String(repeating: "p", count: 200) }.joined(separator: "/")
        try nav.write(long + "/login.txt")
        let cut = try nav.files.findFiles("ppp", in: nil).get()
        #expect(cut.utf8.count == ProjectFiles.maxShownPathBytes && cut.hasPrefix("…p") && cut.hasSuffix("ppp/login.txt"))
        #expect(ProjectFiles.shownPath("short/login.txt") == "short/login.txt")
    }
}

/// The bounded form of `search`, which the cross-project search and the project's own search share.
@Suite struct BoundedSearchTests {
    @Test func aSearchReadsNoMoreThanItsCeiling() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        for name in ["a", "b", "c"] {
            try nav.write("big/\(name).txt", String(repeating: "filler line\n", count: 100))
        }
        try nav.write("big/z.txt", "needle\n")
        // a.txt is read whole (1200 bytes), b.txt up to the ceiling, and nothing after it.
        #expect(nav.files.search("needle", in: nil, maxBytes: 2_000, maxMatches: 50) == SearchResult([], 2_000, true))
        #expect(nav.files.search("needle", in: nil, maxBytes: 1_200, maxMatches: 50) == SearchResult([], 1_200, true))
        #expect(nav.files.search("needle", in: nil, maxBytes: 1 << 20, maxMatches: 50) == SearchResult(["big/z.txt:1: needle"], 3_607, false))
        #expect(nav.files.search("filler", in: nil, maxBytes: 1 << 20, maxMatches: 7).matches.count == 7)
        for bound in [0, -1, Int.min] {
            #expect(nav.files.search("needle", in: nil, maxBytes: bound, maxMatches: 50) == SearchResult([], 0, true))
            #expect(nav.files.search("needle", in: nil, maxBytes: 1 << 20, maxMatches: bound) == SearchResult([], 0, false))
        }
        #expect(nav.files.search("needle", in: nil, maxBytes: Int.max, maxMatches: Int.max).matches == ["big/z.txt:1: needle"])
    }

    @Test func linesEndAtTheNewlineByteSoWindowsFilesHaveLines() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("crlf.txt", "first\r\nthe needle here\r\nlast needle\r\n")
        try nav.write("cr-only.txt", "one\rneedle\rthree")
        #expect(nav.files.search("needle", in: "crlf.txt", maxBytes: 1 << 20, maxMatches: 50).matches
            == ["crlf.txt:2: the needle here", "crlf.txt:3: last needle"])
        // `read_file` numbers lines the same way, so a hit's line is the line read.
        #expect(try nav.files.readFile("crlf.txt", offset: 2, limit: 1).get() == "     2\tthe needle here")
        #expect(try nav.files.readFile("crlf.txt", offset: nil, limit: nil).get()
            == "     1\tfirst\n     2\tthe needle here\n     3\tlast needle\n     4\t")
        #expect(try nav.files.readFile("cr-only.txt", offset: 2, limit: nil).get() == "(no lines at offset 2; the file has 1)")
        // Without a newline byte the file is one line.
        #expect(nav.files.search("needle", in: "cr-only.txt", maxBytes: 1 << 20, maxMatches: 50).matches == ["cr-only.txt:1: one needle three"])
    }

    @Test func lettersOutsideASCIIMatchOnlyAsWritten() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("pl.txt", "Żółw idzie\nżółw śpi\nZOLW\n")
        let search = { (pattern: String) in nav.files.search(pattern, in: nil, maxBytes: 1 << 20, maxMatches: 50).matches }
        #expect(search("żółw") == ["pl.txt:2: żółw śpi"])
        #expect(search("Żółw IDZIE") == ["pl.txt:1: Żółw idzie"])
        #expect(search("zolw") == ["pl.txt:3: ZOLW"])
        // A name is matched in composed form, however the file system or the caller spells it.
        try nav.write("Żółw.txt")
        #expect(try nav.files.findFiles("żółw", in: nil).get() == ProjectFiles.noFilesFound)
        let found = try nav.files.findFiles("Żółw.TXT", in: nil).get()
        #expect(found.precomposedStringWithCanonicalMapping == "Żółw.txt".precomposedStringWithCanonicalMapping)
        #expect(try nav.files.findFiles("Żółw".decomposedStringWithCanonicalMapping, in: nil).get() == found)
        #expect(LiteralMatcher("é").isFound(in: "cafe\u{301}") && LiteralMatcher("e\u{301}").isFound(in: "caf\u{E9}"))
    }

    @Test func aSearchStopsWhenItsTimeIsUp() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        for name in ["a", "b", "c"] {
            try nav.write("\(name).txt", "needle\n")
        }
        #expect(nav.files.search("needle", in: nil, maxBytes: 1 << 20, maxMatches: 50, overdue: { true }) == SearchResult([], 0, true))
        // Asked before each file: two files are read, the third is not.
        var asked = 0
        let found = nav.files.search("needle", in: nil, maxBytes: 1 << 20, maxMatches: 50) {
            asked += 1
            return asked > 2
        }
        #expect(found == SearchResult(["a.txt:1: needle", "b.txt:1: needle"], 14, true))
        #expect(ProjectFiles.deadline(after: 0)())
        #expect(!ProjectFiles.deadline(after: 3_600)())
        #expect(ProjectFiles.maxSearchSeconds == 10 && CrossProjectSearch.maxSeconds == 20)
    }

    @Test func aPathThatCannotBeUsedFindsNothing() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write(".env", "needle\n")
        try nav.write("a.txt", "needle\n")
        try nav.link("out", to: try nav.outside())
        for path in ["../..", "/etc", "out", ".env", "missing", ""] {
            #expect(nav.files.search("needle", in: path, maxBytes: 1 << 20, maxMatches: 50) == SearchResult([], 0, false), "\(path)")
        }
        #expect(nav.files.search("needle", in: "a.txt", maxBytes: 1 << 20, maxMatches: 50) == SearchResult(["a.txt:1: needle"], 7, false))
    }

    @Test func hugeBinaryAndEmptyFilesAreBoundedOrSkipped() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        // Only the first mebibyte of a file is read: a needle after it is not found.
        try nav.write("huge.txt", String(repeating: "0123456789abcde\n", count: 70_000) + "needle\n")
        try Data([0x6E, 0x65, 0x65, 0x64, 0x6C, 0x65, 0x00]).write(to: URL(fileURLWithPath: nav.root + "/bin.dat"))
        try nav.write("empty.txt", "")
        try nav.write("z.txt", "one\nthe NEEDLE \u{202E}here\u{1B}[0m\n")
        let found = nav.files.search("needle", in: nil, maxBytes: 8 << 20, maxMatches: 50)
        #expect(found == SearchResult(["z.txt:2: the NEEDLE here[0m"], 7 + ProjectFiles.maxFileBytes + 27, false))
        // A line is cut to 200 bytes.
        try nav.write("wide.txt", "needle " + String(repeating: "w", count: 5_000) + "\n")
        let wide = try #require(nav.files.search("needle", in: "wide.txt", maxBytes: 8 << 20, maxMatches: 50).matches.first)
        #expect(wide.utf8.count == "wide.txt:1: ".utf8.count + ProjectFiles.maxMatchLineBytes && wide.hasSuffix("…"))
    }

    @Test func aSearchOpensAtMostTwoThousandFiles() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        for index in 0..<ProjectFiles.maxScannedFiles {
            try nav.write(String(format: "many/f%04d.txt", index), "")
        }
        try nav.write("many/z-last.txt", "needle\n")
        // The file after the two thousandth is not opened, and the search says it stopped.
        #expect(nav.files.search("needle", in: nil, maxBytes: 1 << 20, maxMatches: 50) == SearchResult([], 0, true))
        #expect(try nav.files.search("needle", in: nil).get() == ProjectFiles.searchStopped)
        #expect(nav.files.search("needle", in: "many/z-last.txt", maxBytes: 1 << 20, maxMatches: 50) == SearchResult(["many/z-last.txt:1: needle"], 7, false))
    }

    /// Only a stand-in `realpath` can say this; the real one never returns "..".
    @Test func aResolvedPathIsNeverWalkedUpwards() throws {
        let nav = try NavProject(resolveLinks: { ProjectFiles.realPath($0).map { $0 + "/../../outside" } })
        defer { nav.cleanup() }
        try nav.write("a/x.txt", "needle\n")
        _ = try nav.outside()
        #expect(nav.files.tree("a", depth: 1) == .failure(.notADirectory))
        #expect(nav.files.findFiles("login", in: "a") == .success(ProjectFiles.noFilesFound))
        #expect(nav.files.search("needle", in: "a", maxBytes: 1 << 20, maxMatches: 50) == SearchResult([], 0, false))
        #expect(nav.files.openBelowRoot(nav.root + "/a/./x.txt").type == 0)
        #expect(nav.files.openBelowRoot(nav.root + "/a/x.txt").type == S_IFREG)
    }

    @Test func theProjectsOwnSearchKeepsItsRulesAndSaysWhenItStopped() throws {
        let nav = try NavProject()
        defer { nav.cleanup() }
        try nav.write("a.txt", "needle\n")
        #expect(try nav.files.search("NEEDLE", in: nil).get() == "a.txt:1: needle")
        let refused = ProjectFiles.Failure.invalid("pattern must be one line of 1 to 200 characters")
        #expect(nav.files.search("a\r\nb", in: nil) == .failure(refused))
        #expect(ProjectFiles.invalidPattern("needle") == nil)
        #expect(ProjectFiles.invalidPattern("") == refused)
    }
}

/// The matcher under every search: linear in the bytes, whatever the pattern.
@Suite struct LiteralMatcherTests {
    private func lines(_ pattern: String, in text: String, atMost limit: Int = 50) -> (found: [String], steps: Int) {
        var steps = 0
        let bytes = Array(text.utf8)
        let found = bytes.withUnsafeBytes { buffer in
            LiteralMatcher(pattern).lines(in: buffer, atMost: limit, steps: &steps).map { line in
                "\(line.number): " + String(decoding: UnsafeRawBufferPointer(rebasing: buffer[line.range]), as: UTF8.self)
            }
        }
        return (found, steps)
    }

    /// The shape that made the old search quadratic: a pattern that almost matches at every byte.
    @Test func aPatternThatAlmostMatchesEverywhereCostsAtMostTwoComparisonsAByte() {
        let pattern = String(repeating: "a", count: 199) + "b"
        let size = 1 << 20
        let hay = String(repeating: "a", count: size)
        let none = lines(pattern, in: hay)
        #expect(none.found.isEmpty)
        #expect(none.steps <= 2 * size)
        // A naive scan would make about 200 comparisons a byte.
        #expect(none.steps >= size)
        let twice = lines(pattern, in: hay + hay)
        #expect(twice.steps <= 2 * 2 * size && twice.steps >= 2 * none.steps - 400)
        let last = lines(pattern, in: hay + "b")
        #expect(last.found.count == 1 && last.steps <= 2 * (size + 1))
    }

    @Test func itFindsEachMatchingLineOnce() {
        #expect(lines("needle", in: "a NEEDLE and a needle\nnone\nNeEdLe").found == ["1: a NEEDLE and a needle", "3: NeEdLe"])
        #expect(lines("aab", in: "aaab").found == ["1: aaab"])
        #expect(lines("abab", in: "abaabab").found == ["1: abaabab"])
        #expect(lines("abcabd", in: "abcabcabd").found == ["1: abcabcabd"])
        // A match never spans a line end.
        #expect(lines("needle", in: "nee\ndle").found.isEmpty)
        #expect(lines("a\nb", in: "a\nb").found.isEmpty)
        #expect(lines("", in: "anything").found.isEmpty)
        #expect(lines("x", in: "").found.isEmpty)
        #expect(lines("x", in: "x\nx\nx", atMost: 2).found == ["1: x", "2: x"])
        #expect(lines("x", in: "x", atMost: 0).found.isEmpty)
        #expect(lines("x", in: "x", atMost: -1).found.isEmpty)
        #expect(lines("[Z@`{", in: "[z@`{").found == ["1: [z@`{"])
        #expect(lines("@", in: "`").found.isEmpty)
    }

    @Test func textIsFoundInAName() {
        #expect(LiteralMatcher("LOGIN").isFound(in: "Sources/Auth/LoginView.swift"))
        #expect(!LiteralMatcher("logout").isFound(in: "Sources/Auth/LoginView.swift"))
        #expect(LiteralMatcher("in").isFound(in: "log\nin"))
        #expect(!LiteralMatcher("x").isFound(in: ""))
    }
}
