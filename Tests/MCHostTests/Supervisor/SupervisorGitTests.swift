import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// A git facade that records the requests it is given and answers with canned text. A
/// request for a commit's shape is answered by `shape` (an ordinary commit, `tip`, unless
/// a test gives its own).
final class RecordingSupervisorGit: SupervisorGitReading, Sendable {
    static let tip = String(repeating: "d", count: 40)
    static let ordinary: @Sendable (String) -> Result<String, ToolRefusal> = { _ in .success("\(tip)\u{1f}\u{1f}an ordinary commit\n") }

    private let seen = Mutex<[SupervisorGitRequest]>([])
    private let shape: @Sendable (String) -> Result<String, ToolRefusal>
    private let respond: @Sendable (SupervisorGitRequest) -> Result<String, ToolRefusal>

    init(
        respond: @escaping @Sendable (SupervisorGitRequest) -> Result<String, ToolRefusal> = { _ in .success("") },
        shape: @escaping @Sendable (String) -> Result<String, ToolRefusal> = RecordingSupervisorGit.ordinary
    ) {
        self.shape = shape
        self.respond = respond
    }

    static func isShape(_ request: SupervisorGitRequest) -> Bool {
        request.options.contains(.format(SupervisorGit.shapeFormat))
    }

    var requests: [SupervisorGitRequest] { seen.withLock { $0 } }
    /// The requests other than those for a commit's shape.
    var reads: [SupervisorGitRequest] { requests.filter { !Self.isShape($0) } }

    func read(_ request: SupervisorGitRequest, in repo: URL) async -> Result<String, ToolRefusal> {
        seen.withLock { $0.append(request) }
        return Self.isShape(request) ? shape(request.revisions[0]) : respond(request)
    }
}

/// The supervisor's git reads, against a recording facade: what is asked of git, what is
/// refused before git is asked anything, and how git's text is cut and cleaned.
@Suite struct SupervisorGitTests {
    typealias Request = SupervisorGitRequest
    static let root = URL(fileURLWithPath: "/nonexistent/project")
    static let unit = "\u{1f}"
    static let shaA = String(repeating: "a", count: 40)
    static let shaB = String(repeating: "b", count: 40)
    static let shaC = String(repeating: "c", count: 40)
    static let tip = RecordingSupervisorGit.tip

    static func make(_ respond: @escaping @Sendable (Request) -> Result<String, ToolRefusal> = { _ in .success("") })
        -> (git: SupervisorGit, facade: RecordingSupervisorGit) {
        let facade = RecordingSupervisorGit(respond: respond)
        return (SupervisorGit(git: facade, root: root), facade)
    }

    // MARK: - Requests

    /// Branches go newest first; two of the same date keep git's order, and an unreadable date goes last.
    @Test func branchesAreListedNewestFirstAndTiesKeepTheirOrder() {
        let u = "\u{1f}"
        let raw = ["b\(u)\(u)\(u)abc\(u)100\(u)one", "a\(u)\(u)\(u)abc\(u)100\(u)two",
                   "d\(u)\(u)\(u)abc\(u)soon\(u)four", "c\(u)\(u)\(u)abc\(u)200\(u)three"].joined(separator: "\n")
        let names = SupervisorGit.branchesText(raw).split(separator: "\n").map { $0.prefix { $0 != " " } }
        #expect(names == ["c", "b", "a", "d"])
    }

    @Test func theLogRequestIsExact() {
        let request = SupervisorGit.logRequest(ref: "main", since: "v1", path: "Sources/A.swift", limit: 20, skip: 0)
        #expect(request.arguments == SupervisorGitRequest.Subcommand.log.command + SupervisorGitRequest.blobGuards + [
            "--no-color", "--max-count=20", "--format=%h%x1f%as%x1f%an%x1f%s", "--end-of-options", "v1..main", "--", "Sources/A.swift",
        ])
        let skipped = SupervisorGit.logRequest(ref: "HEAD", since: nil, path: nil, limit: 50, skip: 1_000)
        #expect(skipped.options == [.noColor, .maxCount(1_050), .format(SupervisorGit.logFormat)])
        #expect(skipped.revisions == ["HEAD"])
        #expect(skipped.paths.isEmpty)
    }

    @Test func theShowRequestsAreExact() {
        let whole = SupervisorGit.showRequest(commit: "HEAD~3", path: nil)
        #expect(whole == Request(subcommand: .show, options: [.noColor, .numstat, .format("%H%x1f%aI%x1f%an%x1f%B%x1e")], revisions: ["HEAD~3"]))
        let one = SupervisorGit.showRequest(commit: "v1", path: "a.txt")
        #expect(one == Request(subcommand: .show, options: [.noColor, .format("%h")], revisions: ["v1"], paths: ["a.txt"]))
        #expect(whole.arguments != nil && one.arguments != nil)
    }

    @Test func theDiffAndListRequestsAreExact() {
        #expect(SupervisorGit.diffRequest(from: "main", path: nil)
            == Request(subcommand: .diff, options: [.noColor, .numstat], revisions: ["main", "HEAD"]))
        #expect(SupervisorGit.diffRequest(from: Self.shaA, path: "a.txt")
            == Request(subcommand: .diff, options: [.noColor], revisions: [Self.shaA, "HEAD"], paths: ["a.txt"]))
        #expect(SupervisorGit.mergeBaseRequest(base: "main") == Request(subcommand: .mergeBase, revisions: ["main", "HEAD"]))
        #expect(SupervisorGit.mergeBaseRequest(base: "main").arguments == ["merge-base", "--end-of-options", "main", "HEAD"])
        #expect(SupervisorGit.branchesRequest == Request(
            subcommand: .forEachRef,
            options: [.format("%(refname:short)%1f%(upstream:short)%1f%(upstream:track)%1f%(committerdate:short)%1f%(committerdate:unix)%1f%(subject)")],
            revisions: ["refs/heads"]))
        #expect(SupervisorGit.worktreesRequest == Request(
            subcommand: .forEachRef, options: [.format("%(refname:short)%1f%(objectname:short)%1f%(worktreepath)%00")],
            revisions: ["refs/heads"]))
        #expect(SupervisorGit.shapeRequest("main")
            == Request(subcommand: .log, options: [.noColor, .maxCount(1), .format("%H%x1f%P%x1f%s")], revisions: ["main"]))
        for request in [SupervisorGit.shapeRequest("main"), SupervisorGit.diffRequest(from: "main", path: "a.txt"), SupervisorGit.mergeBaseRequest(base: "main"),
                        SupervisorGit.branchesRequest, SupervisorGit.worktreesRequest] {
            #expect(request.arguments != nil)
        }
    }

    @Test func limitsAreClamped() async {
        let (git, facade) = Self.make()
        _ = await git.log(ref: nil, since: nil, path: nil, limit: 500, skip: 5_000)
        _ = await git.log(ref: nil, since: nil, path: nil, limit: 0, skip: -4)
        _ = await git.log(ref: nil, since: nil, path: nil, limit: Int.max, skip: Int.max)
        _ = await git.log(ref: nil, since: nil, path: nil, limit: Int.min, skip: Int.min)
        _ = await git.log(ref: nil, since: nil, path: nil, limit: nil, skip: nil)
        _ = await git.log(ref: nil, since: nil, path: nil, limit: 7, skip: 3)
        let counts = facade.reads.map { request in request.options.compactMap { if case .maxCount(let count) = $0 { count } else { nil } } }
        #expect(counts == [[1_050], [20], [1_050], [20], [20], [10]])
        #expect(facade.reads.allSatisfy { $0.revisions == [Self.tip] })
        #expect(facade.requests.filter(RecordingSupervisorGit.isShape).allSatisfy { $0 == SupervisorGit.shapeRequest("HEAD") })
    }

    // MARK: - Refused before git

    @Test func hostileRefsNeverReachGit() async {
        let (git, facade) = Self.make()
        for bad in ["", "-n", "--output=/tmp/x", "a..b", "a...b", "HEAD@{1}", ".hidden", "a//b", "a/", "x.lock", "a b", "a\nb",
                    "HEAD~1234", "é", "HEAD^@", ":a.txt", "HEAD:a.txt", String(repeating: "a", count: 201)] {
            #expect(await git.log(ref: bad, since: nil, path: nil, limit: nil, skip: nil) == .failure(.badRef))
            #expect(await git.log(ref: nil, since: bad, path: nil, limit: nil, skip: nil) == .failure(.badRef))
            #expect(await git.show(commit: bad, path: nil) == .failure(.badRef))
            #expect(await git.show(commit: bad, path: "a.txt") == .failure(.badRef))
            #expect(await git.diff(base: bad, path: nil) == .failure(.badRef))
        }
        #expect(facade.requests.isEmpty)
    }

    @Test func aSensitiveOrEscapingPathIsRefusedAtAnyRevision() async {
        let (git, facade) = Self.make()
        #expect(await git.show(commit: "HEAD~3", path: ".env") == .failure(.sensitivePath))
        #expect(await git.diff(base: "main", path: "config/id_rsa") == .failure(.sensitivePath))
        #expect(await git.log(ref: nil, since: nil, path: ".env", limit: nil, skip: nil) == .failure(.sensitivePath))
        let escaping = [
            "", "../x", "a/../../x", "/etc/passwd", "~/x", "-x", "--output=x", ":(glob)**", ":/", "a\nb", "a\u{0}b", "a\u{1b}b",
            "*", "*.txt", "a?", "[a]", "a\\b", String(repeating: "a", count: 1_025), ".", "./a.txt", "a/./b", "a//b", "a/", "config/",
        ]
        for bad in escaping {
            #expect(await git.show(commit: "HEAD", path: bad) == .failure(.badPath), "\(bad.debugDescription)")
            #expect(await git.diff(base: "main", path: bad) == .failure(.badPath), "\(bad.debugDescription)")
            #expect(await git.log(ref: nil, since: nil, path: bad, limit: nil, skip: nil) == .failure(.badPath), "\(bad.debugDescription)")
        }
        #expect(facade.requests.isEmpty)
    }

    @Test func uncommittedWorkIsNeverRead() async {
        let (git, facade) = Self.make()
        #expect(await git.diff(base: nil, path: nil) == .failure(.uncommitted))
        #expect(await git.diff(base: nil, path: "a.txt") == .failure(.uncommitted))
        #expect(facade.requests.isEmpty)
    }

    @Test func everyFailureHasItsOwnWords() {
        #expect(SupervisorGit.Failure.badRef.message == "refused: not a branch, tag or commit name")
        #expect(SupervisorGit.Failure.badPath.message == "refused: not a path of one file in the project")
        #expect(SupervisorGit.Failure.sensitivePath.message == "refused: the path may hold secrets")
        #expect(SupervisorGit.Failure.uncommitted.message == "refused: uncommitted work is not readable; name a base branch, tag or commit")
        #expect(SupervisorGit.Failure.stash.message == "refused: a stash holds uncommitted work, which is not readable")
        #expect(SupervisorGit.Failure.unavailable("refused: x").message == "refused: x")
    }

    @Test func aFacadeRefusalIsPassedOnAsUnavailable() async {
        let (git, _) = Self.make { _ in .failure(SupervisorGitRequest.failed) }
        let expected = Result<String, SupervisorGit.Failure>.failure(.unavailable(SupervisorGitRequest.failed.reason))
        #expect(await git.log(ref: nil, since: nil, path: nil, limit: nil, skip: nil) == expected)
        #expect(await git.show(commit: "HEAD", path: nil) == expected)
        #expect(await git.show(commit: "HEAD", path: "a.txt") == expected)
        #expect(await git.diff(base: "main", path: nil) == expected)
        #expect(await git.branches() == expected)
        #expect(await git.worktrees(home: "/Users/someone") == expected)
    }

    // MARK: - Log

    @Test func theLogDropsTheSkippedCommitsAndCleansEachLine() async throws {
        let unit = Self.unit
        let raw = [
            "aaa1111\(unit)2026-11-01\(unit)Ann\(unit)first",
            "bbb2222\(unit)2026-11-02\(unit)Bo\u{202e}b\(unit)\u{1b}[31mred\u{1b}[0m \u{202e}subject\(unit)with a unit",
            "garbage without fields",
            "ccc3333\(unit)2026-11-03\(unit)Cy\(unit)" + String(repeating: "x", count: 5_000),
        ].joined(separator: "\n") + "\n"
        let (git, _) = Self.make { _ in .success(raw) }
        let text = try (await git.log(ref: nil, since: nil, path: nil, limit: 5, skip: 1)).get()
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(lines[0] == "bbb2222 2026-11-02 Bob [31mred[0m subjectwith a unit")
        #expect(lines[1].hasPrefix("ccc3333 2026-11-03 Cy xxx") && lines[1].utf8.count <= 320)
        #expect(!SupervisorText.hasHiddenScalars(text))
        let none = Self.make { _ in .success("\n") }.git
        #expect(try (await none.log(ref: nil, since: nil, path: nil, limit: nil, skip: nil)).get() == "(no commits)")
    }

    @Test func aLongListIsCutAtItsLimitAndSaysSo() async throws {
        let unit = Self.unit
        let raw = (0..<50).map { "abc\($0)\(unit)2026-11-01\(unit)Ann\(unit)" + String(repeating: "s", count: 400) }.joined(separator: "\n")
        let (git, _) = Self.make { _ in .success(raw) }
        let text = try (await git.log(ref: nil, since: nil, path: nil, limit: 50, skip: nil)).get()
        #expect(text.utf8.count <= SupervisorGit.maxListBytes)
        #expect(text.hasSuffix("\n(cut)"))
        #expect(text.split(separator: "\n").count > 20)
    }

    // MARK: - Show

    @Test func aWholeCommitIsItsHeaderMessageAndFileCounts() async throws {
        let unit = Self.unit
        let message = "subject \u{202e}line\n\nbody \u{1b}]0;title\u{7}with\(unit)units and \u{1e} records\n"
        let raw = "\(Self.shaA)\(unit)2026-11-29T10:00:00+01:00\(unit)Ann \u{200b}Author\(unit)\(message)\u{1e}\n"
            + "3\t1\ta.txt\n-\t-\tlogo.png\n0\t2\t\"d/\\303\\251.txt\"\nnot a stat line\n1\t0\t.env\n"
        let (git, _) = Self.make { _ in .success(raw) }
        let text = try (await git.show(commit: "HEAD", path: nil)).get()
        #expect(text == """
            commit \(Self.shaA)
            author Ann Author
            date 2026-11-29T10:00:00+01:00

            subject line

            body ]0;titlewithunits and  records

            a.txt | +3 -1
            logo.png | binary
            "d/\\303\\251.txt" | +0 -2
            .env | +1 -0
            4 files changed
            """)
    }

    @Test func aLongMessageAndALongFileListAreCut() async throws {
        let unit = Self.unit
        let files = (0..<300).map { "1\t0\tf\($0).txt" }.joined(separator: "\n")
        let raw = "\(Self.shaA)\(unit)2026-11-29\(unit)Ann\(unit)" + String(repeating: "m", count: 10_000) + "\u{1e}\n" + files
        let (git, _) = Self.make { _ in .success(raw) }
        let text = try (await git.show(commit: "HEAD", path: nil)).get()
        #expect(text.utf8.count <= SupervisorGit.maxListBytes)
        #expect(text.contains(String(repeating: "m", count: 4_000)))
        #expect(!text.contains(String(repeating: "m", count: SupervisorGit.maxMessageBytes + 1)))
        #expect(text.contains("m…\n(cut)\n"))
        let many = "\(Self.shaA)\(unit)2026-11-29\(unit)Ann\(unit)m\u{1e}\n" + files
        let listed = try (await Self.make { _ in .success(many) }.git.show(commit: "HEAD", path: nil)).get()
        #expect(SupervisorGit.maxStatFiles == 100)
        #expect(listed.contains("f99.txt | +1 -0\n") && !listed.contains("f100.txt"))
        #expect(listed.hasSuffix("300 files changed (200 not listed)"))
    }

    @Test func aCommitGitPrintsInAnotherShapeIsUnavailable() async {
        for raw in ["", "no record mark", "\(Self.shaA)\(Self.unit)only two\u{1e}"] {
            let (git, _) = Self.make { _ in .success(raw) }
            #expect(await git.show(commit: "HEAD", path: nil) == .failure(.unavailable(SupervisorGit.unreadable)))
        }
    }

    // MARK: - Patches

    static func patch(_ path: String, _ body: String = "@@ -1 +1 @@\n-one\n+two\n") -> String {
        "diff --git a/\(path) b/\(path)\nindex 1..2 100644\n--- a/\(path)\n+++ b/\(path)\n" + body
    }

    @Test func aPatchOfOnePathIsShownFromItsHeader() async throws {
        let (git, _) = Self.make { _ in .success("abc1234\n\n" + Self.patch("a.txt", "@@ -1 +1 @@\n-one\r\n+t\u{202e}wo\u{1b}[0m\n")) }
        let text = try (await git.show(commit: "HEAD", path: "a.txt")).get()
        #expect(text == Self.patch("a.txt", "@@ -1 +1 @@\n-one\n+two[0m\n"))
        let untouched = Self.make { _ in .success("abc1234\n") }.git
        #expect(try (await untouched.show(commit: "HEAD", path: "a.txt")).get() == "(no changes to that path)")
    }

    @Test func aPatchIsCutAtItsLimitAndSaysSo() async throws {
        for size in [30_000, 400_000] {
            let body = "@@ -1 +1 @@\n" + String(repeating: "+" + String(repeating: "é", count: 60) + "\n", count: size / 122)
            let (git, _) = Self.make { _ in .success("abc1234\n\n" + Self.patch("a.txt", body)) }
            let text = try (await git.show(commit: "HEAD", path: "a.txt")).get()
            #expect(text.utf8.count <= SupervisorGit.maxPatchBytes)
            #expect(text.utf8.count > SupervisorGit.maxPatchBytes - 16)
            #expect(text.hasSuffix("(cut)"))
            #expect(!text.contains("\u{fffd}"))
        }
        let small = Self.make { _ in .success(Self.patch("a.txt")) }.git
        #expect(try (await small.show(commit: "HEAD", path: "a.txt")).get().hasSuffix("+two\n"))
    }

    @Test func aPatchThatIsNotExactlyTheAskedFileIsNeverShown() async {
        let other = Self.patch("config/.env", "@@ -0,0 +1 @@\n+SECRET=1\n")
        let hostile = [
            other,                                                    // a folder path matched a file under it
            Self.patch("config") + other,                             // two files
            Self.patch("config", "+x\r\n") + other,                   // the second header after a CR LF
            other + Self.patch("config"),
            "diff --git a/xconfig b/xconfig\n+SECRET=1\n",            // a prefix set by diff.srcPrefix
            "diff --git a/config b/other\n+SECRET=1\n",
            "diff --cc config/.env\n+SECRET=1\n",
            "diff --weird config\n+SECRET=1\n",
        ]
        for raw in hostile {
            let (git, _) = Self.make { _ in .success(raw) }
            #expect(await git.show(commit: "HEAD", path: "config") == .failure(.unavailable(SupervisorGit.notOneFile)), "\(raw.debugDescription)")
        }
    }

    /// A change of type (a file becomes a symlink) is a deletion and a creation of the same path.
    @Test func theSameHeaderTwiceIsOneFile() async throws {
        let twice = "diff --git a/link b/link\ndeleted file mode 100644\n-text\ndiff --git a/link b/link\nnew file mode 120000\n+target\n"
        let (git, _) = Self.make { _ in .success("abc1234\n\n" + twice) }
        #expect(try (await git.show(commit: "HEAD", path: "link")).get() == twice)
        let mixed = twice + "diff --git a/link b/link2\n+SECRET=1\n"
        #expect(await Self.make { _ in .success(mixed) }.git.show(commit: "HEAD", path: "link") == .failure(.unavailable(SupervisorGit.notOneFile)))
    }

    @Test func headersAreFoundOnlyAtTheStartOfALine() {
        func found(_ text: String) -> [String] {
            let bytes = Array(text.utf8)
            return SupervisorGit.headerLines(bytes).map { String(decoding: bytes[$0], as: UTF8.self) }
        }
        #expect(found("") == [] && found("\n\n") == [] && found(" diff --git x\n+diff --git y\nxdiff --") == [])
        #expect(found("diff --git a b") == ["diff --git a b"])
        #expect(found("diff --a\ndiff --b\n\ndiff --c\r\ndiff --d") == ["diff --a", "diff --b", "diff --c\r", "diff --d"])
        #expect(found("x\rdiff --git a b\n") == [])
    }

    @Test func aDiffsPatchIsCutWithItsNoteInsideTheLimit() async throws {
        let body = "@@ -1 +1 @@\n" + String(repeating: "+" + String(repeating: "x", count: 60) + "\n", count: 1_000)
        let (git, _) = Self.diffing(fork: Self.shaA, diff: Self.patch("a.txt", body))
        let text = try (await git.diff(base: "main", path: "a.txt")).get()
        #expect(text.utf8.count <= SupervisorGit.maxPatchBytes && text.utf8.count > SupervisorGit.maxPatchBytes - 16)
        #expect(text.hasPrefix("changes on HEAD since it left main") && text.hasSuffix("(cut)"))
        let (none, _) = Self.diffing(fork: Self.shaA, diff: "")
        #expect(try (await none.diff(base: "main", path: "a.txt")).get().hasSuffix(")\n(no changes to that path)"))
    }

    // MARK: - Stashes

    @Test func theStashIsRefusedByNameBeforeGit() async {
        let (git, facade) = Self.make()
        for name in ["stash", "refs/stash", "stash~0", "stash~1", "refs/stash~12", "STASH", "Refs/Stash", "refs/STASH~2"] {
            #expect(await git.show(commit: name, path: nil) == .failure(.stash), "\(name)")
            #expect(await git.show(commit: name, path: "a.txt") == .failure(.stash), "\(name)")
            #expect(await git.log(ref: name, since: nil, path: nil, limit: nil, skip: nil) == .failure(.stash), "\(name)")
            #expect(await git.log(ref: nil, since: name, path: nil, limit: nil, skip: nil) == .failure(.stash), "\(name)")
            #expect(await git.diff(base: name, path: nil) == .failure(.stash), "\(name)")
        }
        #expect(facade.requests.isEmpty)
        // Other names that merely hold the word are ordinary.
        #expect(await git.log(ref: "stash-work", since: nil, path: nil, limit: nil, skip: nil) == .success("(no commits)"))
        #expect(await git.log(ref: "refs/heads/stash", since: nil, path: nil, limit: nil, skip: nil) == .success("(no commits)"))
    }

    /// Shapes by the revision asked: `HEAD` and each parent id.
    static func shaped(_ shapes: [String: String]) -> (git: SupervisorGit, facade: RecordingSupervisorGit) {
        let facade = RecordingSupervisorGit(shape: { revision in shapes[revision].map { .success($0) } ?? .failure(SupervisorGitRequest.failed) })
        return (SupervisorGit(git: facade, root: root), facade)
    }

    @Test func aCommitShapedLikeAStashOrOneOfItsPartsIsNeverRead() async {
        let unit = Self.unit
        let (a, b, c, tip) = (Self.shaA, Self.shaB, Self.shaC, Self.tip)
        let stashes: [[String: String]] = [
            ["HEAD": "\(tip)\(unit)\(a) \(b)\(unit)WIP on main: abc subject", b: "\(b)\(unit)\(a)\(unit)index on main: abc subject"],
            ["HEAD": "\(tip)\(unit)\(a) \(b) \(c)\(unit)On main: my own words", b: "\(b)\(unit)\(a)\(unit)index on main: abc subject"],
            ["HEAD": "\(tip)\(unit)\(a) \(b)\(unit)renamed", b: "\(b)\(unit)\(unit)index on (no branch): x"],
            ["HEAD": "\(b)\(unit)\(a)\(unit)index on main: abc subject"],
            ["HEAD": "\(c)\(unit)\(unit)untracked files on main: abc subject"],
        ]
        for shapes in stashes {
            let (git, facade) = Self.shaped(shapes)
            #expect(await git.show(commit: "HEAD", path: nil) == .failure(.stash))
            #expect(await git.show(commit: "HEAD", path: "a.txt") == .failure(.stash))
            #expect(await git.log(ref: nil, since: nil, path: nil, limit: nil, skip: nil) == .failure(.stash))
            // A detached checkout of a stash: HEAD is the stash, and it is not diffed.
            #expect(await git.diff(base: "main", path: nil) == .failure(.stash))
            #expect(await git.diff(base: "main", path: "a.txt") == .failure(.stash))
            #expect(facade.reads.isEmpty)
        }
    }

    @Test func ordinaryCommitsAreReadByTheIdThatWasChecked() async {
        let unit = Self.unit
        let (a, b, c, tip) = (Self.shaA, Self.shaB, Self.shaC, Self.tip)
        let ordinary: [[String: String]] = [
            ["HEAD": "\(tip)\(unit)\(a)\(unit)WIP on the parser"],
            ["HEAD": "\(tip)\(unit)\(unit)index on users added"],                           // a root commit
            ["HEAD": "\(tip)\(unit)\(a) \(b)\(unit)untracked files on disk are listed", b: "\(b)\(unit)\(unit)plain"],  // two parents
            ["HEAD": "\(tip)\(unit)\(a) \(b)\(unit)Merge branch 'x'", b: "\(b)\(unit)\(a)\(unit)the index on main"],
            ["HEAD": "\(tip)\(unit)\(a) \(b) \(c) \(a)\(unit)an octopus"],                  // four parents: no stash
        ]
        for shapes in ordinary {
            let (git, facade) = Self.shaped(shapes)
            #expect(await git.show(commit: "HEAD", path: "a.txt") == .success("(no changes to that path)"))
            #expect(facade.reads == [SupervisorGit.showRequest(commit: tip, path: "a.txt")])
        }
    }

    @Test func aCommitWhoseShapeCannotBeReadIsNotRead() async {
        let unit = Self.unit
        let (a, b, tip) = (Self.shaA, Self.shaB, Self.tip)
        let unreadable: [[String: String]] = [
            ["HEAD": ""], ["HEAD": "\n"], ["HEAD": "not an id\(unit)\(unit)subject"], ["HEAD": "\(tip)\(unit)subject"],
            ["HEAD": "\(tip)\(unit)not-a-parent\(unit)subject"], ["HEAD": "\(tip.uppercased())\(unit)\(unit)subject"],
            ["HEAD": "\(tip)\(unit)\(a) \(b)\(unit)merge", b: "garbage"],
        ]
        for shapes in unreadable {
            let (git, facade) = Self.shaped(shapes)
            #expect(await git.show(commit: "HEAD", path: nil) == .failure(.unavailable(SupervisorGit.unreadable)), "\(shapes)")
            #expect(facade.reads.isEmpty)
        }
        let (git, facade) = Self.shaped(["HEAD": "\(tip)\(unit)\(a) \(b)\(unit)merge"])
        #expect(await git.show(commit: "HEAD", path: nil) == .failure(.unavailable(SupervisorGitRequest.failed.reason)))
        #expect(facade.reads.isEmpty)
    }

    @Test func everyHeaderGitWritesForTheAskedFileIsAccepted() async throws {
        let cases: [(path: String, header: String)] = [
            ("a.txt", "diff --git a/a.txt b/a.txt"),
            ("a.txt", "diff --git a.txt a.txt"),
            ("a.txt", "diff --cc a.txt"),
            ("a.txt", "diff --combined a.txt"),
            ("my file.txt", "diff --git a/my file.txt b/my file.txt"),
            ("d/é.txt", "diff --git \"a/d/\\303\\251.txt\" \"b/d/\\303\\251.txt\""),
            ("d/é.txt", "diff --git a/d/é.txt b/d/é.txt"),
            ("q\"x.txt", "diff --git \"a/q\\\"x.txt\" \"b/q\\\"x.txt\""),
            ("q\"é", "diff --git \"a/q\\\"é\" \"b/q\\\"é\""),
            ("q\"é", "diff --cc \"q\\\"\\303\\251\""),
        ]
        for (path, header) in cases {
            let (git, _) = Self.make { _ in .success(header + "\n+x\n") }
            #expect(try (await git.show(commit: "HEAD", path: path)).get() == header + "\n+x\n", "\(header)")
        }
        // The same letters composed another way are another file.
        let (git, _) = Self.make { _ in .success("diff --git a/e\u{301}.txt b/e\u{301}.txt\n+x\n") }
        #expect(await git.show(commit: "HEAD", path: "\u{e9}.txt") == .failure(.unavailable(SupervisorGit.notOneFile)))
    }

    // MARK: - Diff

    /// A facade that answers `merge-base` with `fork` and every diff with `diff`.
    static func diffing(fork: String, diff: String) -> (git: SupervisorGit, facade: RecordingSupervisorGit) {
        make { $0.subcommand == .mergeBase ? .success(fork) : .success(diff) }
    }

    @Test func aBranchIsComparedWithThePointWhereItLeftItsBase() async throws {
        let (git, facade) = Self.diffing(fork: Self.shaA + "\n", diff: "2\t1\ta.txt\n")
        let text = try (await git.diff(base: "main", path: nil)).get()
        #expect(text == "changes on HEAD since it left main (at aaaaaaaaaaaa)\na.txt | +2 -1\n1 file changed")
        #expect(facade.reads == [SupervisorGit.mergeBaseRequest(base: "main"), SupervisorGit.diffRequest(from: Self.shaA, path: nil)])
        let (one, oneFacade) = Self.diffing(fork: Self.shaA, diff: Self.patch("a.txt"))
        #expect(try (await one.diff(base: "main", path: "a.txt")).get()
            == "changes on HEAD since it left main (at aaaaaaaaaaaa)\n" + Self.patch("a.txt"))
        #expect(oneFacade.requests.last == SupervisorGit.diffRequest(from: Self.shaA, path: "a.txt"))
        let (same, _) = Self.diffing(fork: String(repeating: "0", count: 64), diff: "")
        #expect(try (await same.diff(base: "main", path: nil)).get().hasSuffix("(at 000000000000)\n(no files changed)"))
    }

    @Test func aMergeBaseThatIsNoObjectIdNeverReachesTheDiff() async {
        let odd = ["", "\n", "main", "--output=x", Self.shaA.uppercased(), Self.shaA + " " + Self.shaB, Self.shaA + "\n" + Self.shaB,
                   String(Self.shaA.dropLast()), String(repeating: "\u{ff11}", count: 40), Self.shaA + "x"]
        for fork in odd {
            let (git, facade) = Self.diffing(fork: fork, diff: "9\t9\tnever.txt\n")
            #expect(await git.diff(base: "main", path: nil) == .failure(.unavailable(SupervisorGit.unreadable)), "\(fork.debugDescription)")
            #expect(facade.reads == [SupervisorGit.mergeBaseRequest(base: "main")])
        }
    }

    // MARK: - Branches and worktrees

    @Test func branchesAreListedNewestFirstCleanedAndCapped() async throws {
        let unit = Self.unit
        let lines = [
            "old\(unit)\(unit)\(unit)2026-01-01\(unit)100\(unit)an old one",
            "feat/x\(unit)origin/feat/x\(unit)[ahead 2, behind 1]\(unit)2026-11-29\(unit)300\(unit)newest \u{202e}sub\u{1b}ject\(unit)tail",
            "odd\(unit)\(unit)\(unit)2026-06-01\(unit)not-a-number\(unit)no date",
            "broken line",
            "mid\(unit)origin/mid\(unit)\(unit)2026-06-01\(unit)200\(unit)middle",
        ]
        let raw = lines.joined(separator: "\n") + "\n"
        let (git, _) = Self.make { _ in .success(raw) }
        #expect(try (await git.branches()).get() == """
            feat/x · origin/feat/x [ahead 2, behind 1] · 2026-11-29 · newest subjecttail
            mid · origin/mid · 2026-06-01 · middle
            old · no upstream · 2026-01-01 · an old one
            odd · no upstream · 2026-06-01 · no date
            """)
        let hundred = (0..<100).map { "b\($0)\(unit)\(unit)\(unit)2026-01-01\(unit)\($0)\(unit)s" }.joined(separator: "\n")
        let many = try (await Self.make { _ in .success(hundred) }.git.branches()).get()
        let listed = many.split(separator: "\n")
        #expect(listed.count == SupervisorGit.maxBranches + 1)
        #expect(listed.first?.hasPrefix("b99 ·") == true)
        #expect(listed.last == "(40 more not listed)")
        #expect(try (await Self.make().git.branches()).get() == "(no branches)")
    }

    @Test func worktreePathsUnderHomeAreShownWithATilde() async throws {
        let unit = Self.unit
        let raw = [
            "main\(unit)abc1234\(unit)/Users/someone/code/demo",
            "feat\(unit)def5678\(unit)/Users/someone/Library/wt/SESSION-1",
            "home\(unit)1111111\(unit)/Users/someone",
            "near\(unit)2222222\(unit)/Users/someoneelse/x",
            "evil\(unit)3333333\(unit)/tmp/\u{202e}x\u{1b}[31m\(unit)tail",
            "nowhere\(unit)4444444\(unit)",
            "broken",
            "lines\(unit)5555555\(unit)/tmp/two\nfake\(unit)6666666\(unit)/Users/someone/Library/wt/SESSION-1",
        ].joined(separator: "\u{0}\n") + "\u{0}\n"
        let (git, _) = Self.make { _ in .success(raw) }
        let owners = ["/Users/someone/Library/wt/SESSION-1": "Fix \u{202e}login", "SESSION-1": "by name", "/Users/someone/Library/wt": "parent"]
        let text = try (await git.worktrees(home: "/Users/someone", owners: owners)).get()
        #expect(text == """
            ~/code/demo · main · abc1234
            ~/Library/wt/SESSION-1 · feat · def5678 · session Fix login
            ~ · home · 1111111
            /Users/someoneelse/x · near · 2222222
            /tmp/x[31mtail · evil · 3333333
            /tmp/two fake6666666/Users/someone/Library/wt/SESSION-1 · lines · 5555555
            """)
        #expect(try (await git.worktrees(home: "")).get().hasPrefix("/Users/someone/code/demo · main"))
        #expect(try (await Self.make().git.worktrees(home: "/Users/someone")).get() == "(no worktree has a branch checked out)")
        let many = (0..<50).map { "b\($0)\(unit)abc\(unit)/w/\($0)" }.joined(separator: "\u{0}\n")
        let capped = try (await Self.make { _ in .success(many) }.git.worktrees(home: "")).get().split(separator: "\n")
        #expect(capped.count == SupervisorGit.maxWorktrees + 1)
        #expect(capped.last == "(10 more not listed)")
    }
}
