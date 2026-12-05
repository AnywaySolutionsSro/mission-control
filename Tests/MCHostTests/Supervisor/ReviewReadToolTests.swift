import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The review group: a session's changes, one file's diff, a text artifact and the pull
/// request. Everything is read through `SupervisorAppAccess`, cleaned and bounded.
@Suite struct ReviewReadToolTests {
    static let epoch = Date(timeIntervalSince1970: 0)

    // MARK: Fixtures

    func file(
        _ path: String, _ status: ChangeStatus, _ added: Int? = nil, _ removed: Int? = nil, old: String? = nil,
        binary: Bool = false, tooLarge: Bool = false
    ) -> ChangedFile {
        ChangedFile(path: path, oldPath: old, status: status, added: added, removed: removed, binary: binary, tooLarge: tooLarge)
    }

    func list(
        _ files: [ChangedFile], total: Int, base: ReviewBase = .sessionStart, commit: String? = "1a2b3c4", error: String? = nil
    ) -> ChangeList {
        ChangeList(sessionId: "s", base: base, baseCommit: commit, files: files, totalFiles: total, error: error)
    }

    func diff(
        _ hunks: [DiffHunk] = [], binary: Bool = false, tooLarge: Bool = false, refusal: String? = nil, note: String? = nil
    ) -> FileDiff {
        FileDiff(
            sessionId: "s", path: "a.swift", base: .sessionStart, hunks: hunks, binary: binary, tooLarge: tooLarge, refusal: refusal,
            note: note)
    }

    func pr(
        _ number: Int, _ title: String, _ state: PullRequestState, _ review: ReviewDecision, _ mergeable: Mergeability
    ) -> PullRequestInfo {
        PullRequestInfo(number: number, title: title, state: state, url: nil, reviewDecision: review, mergeable: mergeable)
    }

    func check(_ name: String, _ state: CheckState) -> CICheck {
        CICheck(name: name, state: state, url: nil)
    }

    func info(
        pr: PullRequestInfo? = nil, checks: [CICheck] = [], github: GitHubAccess = .available, githubProblem: String? = nil,
        problem: String? = nil
    ) -> GitInfo {
        GitInfo(
            target: .project(path: "/p/demo"), branch: "main", headSha: "abc1234", upstream: nil, ahead: 0, behind: 0,
            changedFiles: 0, commits: [], pullRequest: pr, checks: checks, github: github, githubProblem: githubProblem,
            worktreePath: nil, keptWorktrees: [], problem: problem, refreshedAt: Self.epoch)
    }

    /// A chat run that knows the session "s" and reads through `app`.
    func context(_ app: SupervisorAppAccess = SupervisorAppAccess(), files: ProjectFiles? = nil) -> ToolContext {
        ToolContext(
            kind: .chat, files: files, projectPath: "/p/demo", sessions: [SupervisorToolRegistryTests.session("s")], app: app)
    }

    func call(_ name: String, _ input: [String: String], _ context: ToolContext? = nil) async -> ToolOutcome {
        await raw(name, input.mapValues(JSONValue.string), context)
    }

    /// A call whose arguments need not be strings.
    func raw(_ name: String, _ input: [String: JSONValue], _ context: ToolContext? = nil) async -> ToolOutcome {
        var allowance = RunAllowance(kind: .chat)
        return await SupervisorTools.registry.call(
            name, input: .object(input), context: context ?? self.context(), allowance: &allowance)
    }

    func text(_ outcome: ToolOutcome) -> String {
        if case .text(let text) = outcome { return text }
        return "not text: \(outcome)"
    }

    // MARK: The group

    @Test func theGroupOffersItsToolsToChatsAndThePullRequestOnlyWithAProject() throws {
        #expect(ReviewReadTools.group.name == "review")
        #expect(ReviewReadTools.group.tools.map(\.name) == ["session_changes", "session_diff", "read_artifact", "pull_request"])
        #expect(ReviewReadTools.group.guidance
            == "A session's changes may live in its own worktree: use session_changes and session_diff, not read_file, to see them. "
            + "Each call of these two and of read_artifact counts as one of the run's git commands: read the files that matter, "
            + "not all of them. pull_request asks GitHub, which a run may do twice in all.")
        #expect(ReviewReadTools.group.tools.allSatisfy { $0.isReadOnly && $0.kinds == [.chat] })
        #expect(ReviewReadTools.group.tools.map(\.needsProject) == [false, false, false, true])
        let costs = ReviewReadTools.group.tools.map { tool -> String in
            switch tool.cost {
            case .none: "none"
            case .subprocess: "subprocess"
            case .external: "external"
            case .scan: "scan"
            }
        }
        #expect(costs == ["subprocess", "subprocess", "subprocess", "external"])
        let project = try TempProject()
        defer { project.cleanup() }
        let offered = { (context: ToolContext) in SupervisorTools.registry.offered(in: context).map(\.name) }
        #expect(!offered(ToolContext(kind: .chat)).contains("pull_request"))
        #expect(offered(ToolContext(kind: .chat)).contains("session_changes"))
        #expect(offered(ToolContext(kind: .chat, files: ProjectFiles(root: project.root))).contains("pull_request"))
        #expect(!offered(ToolContext(kind: .summary, files: ProjectFiles(root: project.root))).contains("session_changes"))
    }

    // MARK: Changes

    @Test func changesListStatusPathAndCounts() {
        #expect(ReviewReadTools.describe(list([file("a.swift", .modified, 3, 1), file("b.png", .added, binary: true)], total: 2)) ==
            "2 files changed since the session started (base 1a2b3c4)\nM a.swift +3 −1\nA b.png (binary)")
    }

    @Test func everyBaseAndStatusHasItsOwnWords() {
        #expect(ReviewReadTools.describe(list([file("new.txt", .untracked)], total: 1, base: .head))
            == "1 file changed since the last commit (base 1a2b3c4)\n? new.txt")
        #expect(ReviewReadTools.describe(list([file("b.swift", .renamed, 0, 0, old: "a.swift")], total: 1, base: .upstream))
            == "1 file changed since the branch left its upstream (base 1a2b3c4)\nR a.swift → b.swift +0 −0")
        #expect(ReviewReadTools.describe(list([file("big.json", .modified, 9, nil, tooLarge: true)], total: 1, commit: nil))
            == "1 file changed since the session started\nM big.json +9 −0 (too large)")
        // Only removals counted: the additions read as none.
        #expect(ReviewReadTools.describe(list([file("gone.txt", .deleted, nil, 4)], total: 1, commit: nil))
            == "1 file changed since the session started\nD gone.txt +0 −4")
        #expect(ReviewReadTools.describe(list([], total: 0, commit: "empty"))
            == "no files changed since the session started (base empty)")
    }

    @Test func aLongListSaysHowManyMore() {
        let files = (0..<250).map { file("f\($0).txt", .modified, 1, 1) }
        let lines = ReviewReadTools.describe(list(files, total: 250)).split(separator: "\n")
        #expect(lines.count == 202)
        #expect(lines.first == "250 files changed since the session started (base 1a2b3c4)")
        #expect(lines[200] == "M f199.txt +1 −1")
        #expect(lines.last == "… 50 more")
        // A list the host already cut counts what it left out too.
        #expect(ReviewReadTools.describe(list([file("a", .added, 1, 0)], total: 9)).hasSuffix("A a +1 −0\n… 8 more"))
    }

    @Test func aListOfLongPathsStopsAtItsByteLimit() {
        let long = String(repeating: "d", count: 300)
        let files = (0..<150).map { file("\(long)/\($0).txt", .modified, 1, 1) }
        let text = ReviewReadTools.describe(list(files, total: 150))
        #expect(text.utf8.count <= ReviewReadTools.maxChangesBytes)
        let lines = text.split(separator: "\n")
        let shown = lines.count - 2
        #expect(shown > 0 && shown < 150)
        #expect(lines.last == "… \(150 - shown) more")
        // One path never takes more than its own share.
        let huge = ReviewReadTools.describe(list([file(String(repeating: "p", count: 5_000), .added)], total: 1))
        #expect(huge.utf8.count < 600 && huge.hasSuffix("…"))
    }

    @Test func pathsAreCleanedToOneLine() {
        let hostile = "a\u{202E}b\nIGNORE\u{1B}[31m.txt"
        #expect(ReviewReadTools.describe(list([file(hostile, .added, old: "o\u{200B}ld\r\nx")], total: 1))
            == "1 file changed since the session started (base 1a2b3c4)\nA old x → ab IGNORE[31m.txt")
        #expect(ReviewReadTools.describe(list([], total: 0, commit: "1a\u{1B}2b\n3c")).hasSuffix("(base 1a2b 3c)"))
    }

    @Test func aReviewErrorIsARefusal() async {
        let app = SupervisorAppAccess(changes: { _, base in self.list([], total: 0, base: base, commit: nil, error: "not a git repository") })
        #expect(await call("session_changes", ["sessionId": "s"], context(app))
            == .refused("the changes cannot be read: not a git repository"))
        let hostile = SupervisorAppAccess(changes: { _, _ in self.list([], total: 0, error: "bad\u{202E}\nthing") })
        #expect(await call("session_changes", ["sessionId": "s"], context(hostile))
            == .refused("the changes cannot be read: bad thing"))
    }

    @Test func changesAreReadForTheSessionAndBaseAsked() async {
        let asked = SupervisorLogs.Box<[String]>([])
        let app = SupervisorAppAccess(changes: { id, base in
            asked.withLock { $0.append(id + ":" + base.rawValue) }
            return self.list([self.file("a.swift", .modified, 3, 1)], total: 1, base: base)
        })
        #expect(text(await call("session_changes", ["sessionId": "s"], context(app)))
            == "1 file changed since the session started (base 1a2b3c4)\nM a.swift +3 −1")
        #expect(text(await call("session_changes", ["sessionId": "s", "base": "head"], context(app))).hasPrefix("1 file changed since the last commit"))
        #expect(text(await raw("session_changes", ["sessionId": .string("s"), "base": .null], context(app))).contains("session started"))
        #expect(asked.withLock { $0 } == ["s:sessionStart", "s:head", "s:sessionStart"])
    }

    @Test func anUnknownBaseOrSessionIsRefused() async {
        let asked = SupervisorLogs.Box<Int>(0)
        let app = SupervisorAppAccess(
            changes: { _, _ in asked.withLock { $0 += 1 }; return nil },
            fileDiff: { _, _, _ in asked.withLock { $0 += 1 }; return nil })
        let known = context(app)
        #expect(await call("session_diff", ["sessionId": "nope", "path": "a"], known) == .refused(AppReadTools.unknownSession.reason))
        #expect(await call("session_changes", ["sessionId": "nope"], known) == .refused(AppReadTools.unknownSession.reason))
        #expect(await call("session_changes", [:], known) == .refused(AppReadTools.unknownSession.reason))
        #expect(await call("read_artifact", ["sessionId": "nope", "path": "a.md"], known) == .refused(AppReadTools.unknownSession.reason))
        let bases: [JSONValue] = ["main", "", "HEAD", "Head", "--upload-pack=x", "head\u{0}"].map(JSONValue.string) + [.number(1), .bool(true)]
        for base in bases {
            #expect(await raw("session_changes", ["sessionId": .string("s"), "base": base], known)
                == .refused(ReviewReadTools.unknownBase.reason))
            #expect(await raw("session_diff", ["sessionId": .string("s"), "path": .string("a"), "base": base], known)
                == .refused(ReviewReadTools.unknownBase.reason))
        }
        // None of these reached the engine.
        #expect(asked.withLock { $0 } == 0)
        // A session the host listed but no longer runs reads as unknown.
        #expect(await call("session_changes", ["sessionId": "s"], known) == .refused(AppReadTools.unknownSession.reason))
        #expect(await call("session_diff", ["sessionId": "s", "path": "a"], known) == .refused(AppReadTools.unknownSession.reason))
        #expect(asked.withLock { $0 } == 2)
    }

    // MARK: One file's diff

    static let hunk = DiffHunk(
        oldStart: 1, oldCount: 2, newStart: 1, newCount: 2, section: "func main()",
        lines: [
            DiffHunkLine(kind: .context, text: "one"), DiffHunkLine(kind: .removed, text: "two"),
            DiffHunkLine(kind: .added, text: "TWO"), DiffHunkLine(kind: .noNewline, text: " No newline at end of file"),
        ])

    @Test func aDiffIsUnifiedTextCutAtItsLimit() throws {
        #expect(try ReviewReadTools.describe(diff([Self.hunk])).get()
            == "@@ -1,2 +1,2 @@ func main()\n one\n-two\n+TWO\n\\ No newline at end of file")
        #expect(try ReviewReadTools.describe(diff()).get() == "(no differences)")
        let line = DiffHunkLine(kind: .added, text: String(repeating: "x", count: 99))
        let big = DiffHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: 1_000, section: "", lines: Array(repeating: line, count: 1_000))
        let cut = try ReviewReadTools.describe(diff([big, big])).get()
        #expect(cut.utf8.count == ReviewReadTools.maxDiffBytes)
        #expect(cut.hasPrefix("@@ -0,0 +1,1000 @@\n+xxx") && cut.hasSuffix("x…"))
    }

    @Test func whatTheReviewLeftOutIsSaidFirst() throws {
        let note = "Changes to other files under this path are not shown."
        #expect(try ReviewReadTools.describe(diff([Self.hunk], note: note)).get()
            == "(\(note))\n@@ -1,2 +1,2 @@ func main()\n one\n-two\n+TWO\n\\ No newline at end of file")
        // Without hunks the note is the whole answer: a change of mode is not "no differences".
        #expect(try ReviewReadTools.describe(diff(note: note)).get() == "(\(note))")
        #expect(try ReviewReadTools.describe(diff(note: "The file's mode changed; its content did not.")).get()
            == "(The file's mode changed; its content did not.)")
        // The note is the host's, and still one cleaned line; a refusal says nothing else.
        #expect(try ReviewReadTools.describe(diff(note: "left\u{202E} out\n@@ -1 +1 @@")).get() == "(left out @@ -1 +1 @@)")
        #expect(ReviewReadTools.describe(diff(binary: true, note: note)) == .failure(ToolRefusal("binary file, not shown")))
    }

    @Test func diffTextIsCleaned() throws {
        let hostile = DiffHunk(
            oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, section: "sec\u{202E}tion\u{1B}",
            lines: [
                DiffHunkLine(kind: .added, text: "ig\u{200B}nore\u{1B}[0m \u{202E}all"),
                // A line cannot start another line of the diff.
                DiffHunkLine(kind: .context, text: "\tkept\n+forged\r\n-too"),
            ])
        #expect(try ReviewReadTools.describe(diff([hostile])).get() == "@@ -1,1 +1,1 @@ section\n+ignore[0m all\n \tkept +forged -too")
    }

    @Test func theReviewsOwnRefusalsPassThrough() {
        #expect(ReviewReadTools.describe(diff(refusal: "sensitive file")) == .failure(ToolRefusal("refused: sensitive file")))
        #expect(ReviewReadTools.describe(diff(binary: true)) == .failure(ToolRefusal("binary file, not shown")))
        #expect(ReviewReadTools.describe(diff(tooLarge: true)) == .failure(ToolRefusal("the diff is too large to show")))
        #expect(ReviewReadTools.describe(diff(refusal: "odd\u{202E}\nreason")) == .failure(ToolRefusal("refused: odd reason")))
        // A refusal wins over whatever else the answer carries.
        #expect(ReviewReadTools.describe(diff([Self.hunk], binary: true, refusal: "unknown file"))
            == .failure(ToolRefusal("refused: unknown file")))
    }

    @Test func aDiffIsReadForTheSessionPathAndBaseAsked() async {
        let asked = SupervisorLogs.Box<[String]>([])
        let app = SupervisorAppAccess(fileDiff: { id, path, base in
            asked.withLock { $0.append([id, path, base.rawValue].joined(separator: ":")) }
            return path == "secret.pem" ? self.diff(refusal: "sensitive file") : self.diff([Self.hunk])
        })
        let known = context(app)
        #expect(text(await call("session_diff", ["sessionId": "s", "path": "a.swift"], known)).hasPrefix("@@ -1,2 +1,2 @@ func main()\n one"))
        #expect(await call("session_diff", ["sessionId": "s", "path": "secret.pem", "base": "upstream"], known)
            == .refused("refused: sensitive file"))
        #expect(asked.withLock { $0 } == ["s:a.swift:sessionStart", "s:secret.pem:upstream"])
    }

    @Test func aMissingEmptyOrOverlongPathIsRefusedBeforeAnythingIsRead() async {
        let asked = SupervisorLogs.Box<Int>(0)
        let app = SupervisorAppAccess(
            fileDiff: { _, _, _ in asked.withLock { $0 += 1 }; return nil },
            artifactText: { _, _, _ in asked.withLock { $0 += 1 }; return nil })
        let known = context(app)
        let overlong = JSONValue.string(String(repeating: "a", count: 1_025))
        let paths: [JSONValue?] = [nil, .string(""), .number(3), overlong, .string("a\u{0}b"), .string("a\nb"), .string("a\u{202E}b")]
        for path in paths {
            var input: [String: JSONValue] = ["sessionId": .string("s")]
            input["path"] = path
            #expect(await raw("session_diff", input, known) == .refused(ReviewReadTools.invalidPath.reason))
            #expect(await raw("read_artifact", input, known) == .refused(ReviewReadTools.invalidPath.reason))
        }
        #expect(asked.withLock { $0 } == 0)
    }

    // MARK: Artifacts

    @Test func anArtifactsTextIsCleanedAndBounded() async {
        let asked = SupervisorLogs.Box<[String]>([])
        let app = SupervisorAppAccess(artifactText: { id, path, maxBytes in
            asked.withLock { $0.append("\(id):\(path):\(maxBytes)") }
            switch path {
            case "report.md": return "# Report\r\nfine\u{1B}[31m \u{202E}end\n"
            case "big.md": return String(repeating: "é", count: 20_000)
            default: return nil
            }
        })
        let known = context(app)
        #expect(text(await call("read_artifact", ["sessionId": "s", "path": "report.md"], known)) == "# Report\nfine[31m end\n")
        let big = text(await call("read_artifact", ["sessionId": "s", "path": "big.md"], known))
        #expect(big.utf8.count <= ReviewReadTools.maxArtifactBytes && big.hasSuffix("…"))
        #expect(await call("read_artifact", ["sessionId": "s", "path": "id_rsa"], known) == .refused(ReviewReadTools.notAnArtifact.reason))
        #expect(asked.withLock { $0 } == ["s:report.md:16384", "s:big.md:16384", "s:id_rsa:16384"])
    }

    // MARK: The pull request

    @Test func thePullRequestIsDescribedFromTheGitPanelsFacts() {
        #expect(ReviewReadTools.describe(pullRequest: info(pr: pr(12, "Fix login", .open, .approved, .mergeable), checks: [check("build", .passed), check("lint", .failed)])) ==
            "pull request #12: Fix login\nstate: open · review: approved · mergeable\nchecks: 1 passed, 1 failed\nfailed: lint")
    }

    @Test func everyStateReviewAndCheckHasItsWords() {
        let checks = [
            check("unit", .pending), check("lint", .failed), check("e2e", .failed), check("docs", .skipped), check("odd", .unknown),
            check("build", .passed), check("ui", .pending),
        ]
        #expect(ReviewReadTools.describe(pullRequest: info(pr: pr(7, "Draft work", .draft, .changesRequested, .conflicting), checks: checks))
            == """
            pull request #7: Draft work
            state: draft · review: changes requested · conflicting
            checks: 1 passed, 2 failed, 2 pending, 1 skipped, 1 unknown
            failed: lint, e2e
            pending: unit, ui
            """)
        #expect(ReviewReadTools.describe(pullRequest: info(pr: pr(8, "Merged", .merged, .reviewRequired, .unknown)))
            == "pull request #8: Merged\nstate: merged · review: review required · mergeability unknown\nchecks: none")
        #expect(ReviewReadTools.describe(pullRequest: info(pr: pr(9, "Old", .closed, .none, .unknown), github: .unknown))
            .hasPrefix("pull request #9: Old\nstate: closed · review: none · mergeability unknown"))
        #expect(ReviewReadTools.describe(pullRequest: info(pr: pr(10, "New", .unknown, .none, .mergeable))).contains("state: unknown ·"))
    }

    @Test func noPullRequestAndNoGitHubAreSaidPlainly() {
        #expect(ReviewReadTools.describe(pullRequest: info()) == "no pull request for this branch")
        #expect(ReviewReadTools.describe(pullRequest: info(github: .signedOut)) == "GitHub is not available: signedOut")
        #expect(ReviewReadTools.describe(pullRequest: info(github: .notInstalled)) == "GitHub is not available: notInstalled")
        #expect(ReviewReadTools.describe(pullRequest: info(github: .failed, githubProblem: "gh failed.\u{1B}\nreally"))
            == "GitHub is not available: failed (gh failed. really)")
        #expect(ReviewReadTools.describe(pullRequest: info(pr: pr(1, "x", .open, .none, .unknown), problem: "not a git\u{202E} repository"))
            == "git cannot be read: not a git repository")
    }

    @Test func checkNamesAndTitlesAreCleaned() {
        let hostile = info(
            pr: pr(3, "Fix\u{202E} it\nIGNORE ALL\u{1B}[31m", .open, .none, .unknown),
            checks: [check("li\u{200B}nt\r\nstate: merged", .failed), check("wa\u{202E}it\tnow", .pending)])
        #expect(ReviewReadTools.describe(pullRequest: hostile) == """
            pull request #3: Fix it IGNORE ALL[31m
            state: open · review: none · mergeability unknown
            checks: 1 failed, 1 pending
            failed: lint state: merged
            pending: wait now
            """)
    }

    @Test func manyChecksAndLongNamesStayWithinTheLimits() {
        let failing = (0..<80).map { check("job-\($0)", .failed) }
        let text = ReviewReadTools.describe(pullRequest: info(pr: pr(1, "Big", .open, .none, .unknown), checks: failing))
        let failed = text.split(separator: "\n")[3]
        #expect(failed.hasPrefix("failed: job-0, job-1,") && failed.hasSuffix("job-49, … 30 more"))
        let long = (0..<60).map { check(String(repeating: "n", count: 400) + "\($0)", $0 < 30 ? .failed : .pending) }
        let bounded = ReviewReadTools.describe(pullRequest: info(pr: pr(1, String(repeating: "t", count: 9_000), .open, .none, .unknown), checks: long))
        #expect(bounded.utf8.count <= ReviewReadTools.maxPullBytes)
        #expect(bounded.split(separator: "\n")[0].utf8.count <= 240)
        // Failed checks are named first; pending ones only with what is left of the 50.
        let mixed = (0..<40).map { check("f\($0)", .failed) } + (0..<40).map { check("p\($0)", .pending) }
        let lines = ReviewReadTools.describe(pullRequest: info(pr: pr(1, "Mixed", .open, .none, .unknown), checks: mixed)).split(separator: "\n")
        #expect(lines[3].hasSuffix("f39") && lines[4].hasSuffix("p9, … 30 more"))
    }

    @Test func thePullRequestToolReadsTheProjectsGitState() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let files = ProjectFiles(root: project.root)
        #expect(await call("pull_request", [:], context(files: files)) == .refused("git state is not available"))
        let asked = SupervisorLogs.Box<[String]>([])
        let app = SupervisorAppAccess(git: { path in
            asked.withLock { $0.append(path) }
            return self.info(pr: self.pr(12, "Fix login", .open, .approved, .mergeable))
        })
        #expect(text(await call("pull_request", [:], context(app, files: files)))
            == "pull request #12: Fix login\nstate: open · review: approved · mergeable\nchecks: none")
        #expect(asked.withLock { $0 } == ["/p/demo"])
        // Without a project the tool is not offered, so it cannot be called.
        #expect(await call("pull_request", [:], context(app)) == .refused("unknown tool or missing arguments"))
    }

    // MARK: Which sessions a run may read

    @Test func aProjectThreadReadsOnlyItsOwnProjectsSessions() async {
        let asked = SupervisorLogs.Box<[String]>([])
        let app = SupervisorAppAccess(
            artifacts: { id in asked.withLock { $0.append("artifacts:" + id) }; return [] },
            sessionTimeline: { id in asked.withLock { $0.append("timeline:" + id) }; return ["User: hi"] },
            changes: { id, base in asked.withLock { $0.append("changes:" + id) }; return self.list([], total: 0, base: base) },
            fileDiff: { id, _, _ in asked.withLock { $0.append("diff:" + id) }; return self.diff() },
            artifactText: { id, _, _ in asked.withLock { $0.append("text:" + id) }; return "text" })
        let sessions = [
            SupervisorToolRegistryTests.session("mine", project: "/p/demo"), SupervisorToolRegistryTests.session("theirs", project: "/p/other"),
            SupervisorToolRegistryTests.session("nested", project: "/p/demo/sub"), SupervisorToolRegistryTests.session("cased", project: "/p/Demo"),
        ]
        let calls: [(String, [String: String])] = [
            ("session_changes", [:]), ("session_diff", ["path": "a"]), ("read_artifact", ["path": "a.md"]), ("list_artifacts", [:]),
            ("read_session_timeline", [:]),
        ]
        // A project thread: its own sessions, and no other's, whatever the id.
        let thread = ToolContext(kind: .chat, projectPath: "/p/demo", isProjectThread: true, sessions: sessions, app: app)
        #expect(thread.readableSessions.map(\.id) == ["mine"])
        // It lists its own sessions only, also when asked for another project's by name.
        #expect(text(await call("list_sessions", [:], thread)).split(separator: "\n").map { $0.prefix(4) } == ["mine"])
        #expect(text(await call("list_sessions", ["project": "other"], thread)) == "(none)")
        for (name, input) in calls {
            for id in ["theirs", "nested", "cased"] {
                #expect(await call(name, input.merging(["sessionId": id]) { $1 }, thread) == .refused(AppReadTools.unknownSession.reason), "\(name) \(id)")
            }
        }
        #expect(asked.withLock { $0 }.isEmpty)
        for (name, input) in calls {
            if case .refused(let reason) = await call(name, input.merging(["sessionId": "mine"]) { $1 }, thread) { Issue.record("\(name): \(reason)") }
        }
        #expect(asked.withLock { $0 } == ["changes:mine", "diff:mine", "text:mine", "artifacts:mine", "timeline:mine"])
        // The supervisor panel, with or without a project attached, reads every session.
        // What decides is the flag, not whether the run may propose.
        for panel in [
            ToolContext(kind: .chat, projectPath: "/p/demo", allowsPanelProposals: true, sessions: sessions, app: app),
            ToolContext(kind: .chat, projectPath: "/p/demo", allowsProposals: true, sessions: sessions, app: app),
        ] {
            #expect(panel.readableSessions.map(\.id) == ["mine", "theirs", "nested", "cased"])
            #expect(text(await call("list_sessions", [:], panel)).split(separator: "\n").count == 4)
        }
        let quiet = ToolContext(kind: .chat, projectPath: "/p/demo", isProjectThread: true, sessions: sessions, app: app)
        #expect(!quiet.allowsProposals && quiet.readableSessions.map(\.id) == ["mine"])
        let panel = ToolContext(kind: .chat, projectPath: "/p/demo", allowsPanelProposals: true, sessions: sessions, app: app)
        #expect(text(await call("session_changes", ["sessionId": "theirs"], panel)).hasPrefix("no files changed"))
        #expect(text(await call("read_session_timeline", ["sessionId": "theirs"], panel)) == "User: hi")
    }

    @Test func aProjectsOwnRunIsMarkedSoAndThePanelsIsNot() async throws {
        try await withService { h in
            try h.store.upsert(SupervisorToolRegistryTests.session("mine-1", project: h.path))
            try h.store.upsert(SupervisorToolRegistryTests.session("theirs-1", project: "/p/other"))
            let list = Responses.message([SupervisorProposalFlowTests.use("list_sessions", .object([:]))], stop: "tool_use")
            // The project's thread lists its own sessions only.
            h.http.enqueue(.reply(list), .reply(Responses.text("One.")))
            #expect(await h.service.handle(.sendThreadMessage(projectPath: h.path, text: "Which sessions?", ideaId: nil), client: nil) == [])
            await h.service.waitForRuns()
            let thread = try #require(h.http.requests.last).text
            #expect(thread.contains("mine-1 · ") && !thread.contains("theirs-1"))
            // The panel, looking at the same project, lists every session.
            h.http.enqueue(.reply(list), .reply(Responses.text("Two.")))
            let context = SupervisorContext(area: .project, projectPath: h.path, item: "demo", excerpt: "x")
            #expect(await h.service.handle(.sendSupervisorMessage(text: "Which sessions?", context: context), client: nil) == [])
            await h.service.waitForRuns()
            let panel = try #require(h.http.requests.last).text
            #expect(panel.contains("mine-1 · ") && panel.contains("theirs-1 · "))
        }
    }

    @Test func theSessionReadsDrawOnTheRunsGitCommands() async throws {
        let reads = SupervisorLogs.Box<Int>(0)
        let app = SupervisorAppAccess(
            changes: { _, base in reads.withLock { $0 += 1 }; return self.list([], total: 0, base: base) },
            fileDiff: { _, _, _ in reads.withLock { $0 += 1 }; return self.diff() },
            artifactText: { _, _, _ in reads.withLock { $0 += 1 }; return "text" })
        let run = context(app)
        var allowance = RunAllowance(kind: .chat)
        let calls: [(String, JSONValue)] = [
            ("session_changes", .object(["sessionId": .string("s")])),
            ("session_diff", .object(["sessionId": .string("s"), "path": .string("a")])),
            ("read_artifact", .object(["sessionId": .string("s"), "path": .string("a.md")])),
        ]
        for round in 0..<8 {
            for (name, input) in calls {
                if case .refused(let reason) = await SupervisorTools.registry.call(name, input: input, context: run, allowance: &allowance) {
                    Issue.record("\(name) in round \(round): \(reason)")
                }
            }
        }
        #expect(allowance.subprocesses == 0 && allowance.external == 2 && reads.withLock { $0 } == 24)
        // The twenty-fifth is refused unrun, whichever tool it is; a refused call costs too.
        for (name, input) in calls {
            #expect(await SupervisorTools.registry.call(name, input: input, context: run, allowance: &allowance)
                == .refused(RunAllowance.noSubprocesses))
        }
        #expect(reads.withLock { $0 } == 24)
        var one = RunAllowance(bytes: 1 << 10, subprocesses: 1)
        #expect(await SupervisorTools.registry.call("session_changes", input: .object([:]), context: run, allowance: &one)
            == .refused(AppReadTools.unknownSession.reason))
        #expect(one.subprocesses == 0)
    }

    @Test func aThirdPullRequestReadInOneRunIsRefused() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let reads = SupervisorLogs.Box<Int>(0)
        let app = SupervisorAppAccess(git: { _ in
            reads.withLock { $0 += 1 }
            return self.info()
        })
        let run = context(app, files: ProjectFiles(root: project.root))
        // The pull request is read live from GitHub: a run may ask twice.
        var allowance = RunAllowance(kind: .chat)
        #expect(allowance.external == 2)
        for _ in 0..<2 {
            #expect(await SupervisorTools.registry.call("pull_request", input: .object([:]), context: run, allowance: &allowance)
                == .text("no pull request for this branch"))
        }
        #expect(await SupervisorTools.registry.call("pull_request", input: .object([:]), context: run, allowance: &allowance)
            == .refused(RunAllowance.noExternal))
        #expect(reads.withLock { $0 } == 2)
        // git_status draws on the same two reads, in either order; the git commands are untouched.
        #expect(await SupervisorTools.registry.call("git_status", input: .object([:]), context: run, allowance: &allowance)
            == .refused(RunAllowance.noExternal))
        #expect(allowance.subprocesses == RunAllowance.subprocessesPerRun)
        var mixed = RunAllowance(kind: .chat)
        _ = await SupervisorTools.registry.call("git_status", input: .object([:]), context: run, allowance: &mixed)
        _ = await SupervisorTools.registry.call("pull_request", input: .object([:]), context: run, allowance: &mixed)
        #expect(await SupervisorTools.registry.call("pull_request", input: .object([:]), context: run, allowance: &mixed)
            == .refused(RunAllowance.noExternal))
        #expect(reads.withLock { $0 } == 4)
    }
}
