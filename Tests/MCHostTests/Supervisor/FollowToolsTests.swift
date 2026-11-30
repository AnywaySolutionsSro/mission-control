import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The follow group: the checks a session ran, whether a checkout is ready to ship, and what
/// needs the user. Host lines over what the engine holds; agent text quoted and bounded.
@Suite struct FollowToolsTests {
    // MARK: Fixtures

    static let base = Date(timeIntervalSince1970: 1_800_000_000)

    static func at(_ minutes: Double) -> Date {
        base.addingTimeInterval(minutes * 60)
    }

    func session(
        _ id: String = "s", status: SessionStatus = .working, project: String = "/p/demo", title: String? = "Login fix",
        lastActivity: Date = base, needsTerminal: Bool? = nil
    ) -> SessionInfo {
        SessionInfo(
            id: id, name: "demo-" + id, projectPath: project, status: status, lastActivity: lastActivity, task: nil,
            agent: .claude, needsTerminal: needsTerminal, title: title, drive: .structured)
    }

    func call(
        _ name: String, _ summary: String, at minutes: Double, status: ToolCall.Status = .succeeded, ms: Int? = nil,
        detail: String? = nil, whole: Bool? = true
    ) -> TimelineItem {
        TimelineItem(
            id: UUID().uuidString, at: Self.at(minutes),
            kind: .toolCall(ToolCall(
                toolUseId: "t", name: name, summary: summary, detail: detail, status: status, durationMs: ms, summaryIsWhole: whole)))
    }

    func git(
        changed: Int = 0, ahead: Int = 1, behind: Int = 0, upstream: String? = "origin/fix", branch: String? = "fix",
        pull: PullRequestInfo? = nil, checks: [CICheck] = [], github: GitHubAccess = .unknown, problem: String? = nil
    ) -> GitInfo {
        GitInfo(
            target: .session(id: "s"), branch: branch, headSha: "abc1234", upstream: upstream, ahead: ahead, behind: behind,
            changedFiles: changed, commits: [], pullRequest: pull, checks: checks, github: github, githubProblem: nil,
            worktreePath: nil, keptWorktrees: [], problem: problem, refreshedAt: Self.base)
    }

    func decision(_ session: String, _ headline: String, at minutes: Double, status: DecisionStatus = .pending) -> DecisionRecord {
        DecisionRecord(
            id: UUID(), sessionId: session, requestId: UUID().uuidString, toolName: "Bash", headline: headline, detail: "{}",
            status: status, decidedBy: nil, reason: nil, createdAt: Self.at(minutes), decidedAt: nil)
    }

    func context(
        _ app: SupervisorAppAccess = SupervisorAppAccess(), sessions: [SessionInfo]? = nil, decisions: [DecisionRecord] = [],
        thread: Bool = false, project: String = "/p/demo", reads: SupervisorSelfReads = SupervisorSelfReads()
    ) -> ToolContext {
        ToolContext(
            kind: .chat, projectPath: project, isProjectThread: thread, sessions: sessions ?? [session()], decisions: decisions,
            app: app, reads: reads)
    }

    func work(_ calls: [TimelineItem], opened: Date? = nil) -> SupervisorAppAccess {
        var app = SupervisorAppAccess()
        app.sessionWork = { _ in SupervisorSessionWork(calls: calls, reviewOpenedAt: opened) }
        return app
    }

    func call(_ name: String, _ input: [String: JSONValue] = [:], _ context: ToolContext) async -> ToolOutcome {
        var allowance = RunAllowance(kind: .chat)
        return await SupervisorTools.registry.call(name, input: .object(input), context: context, allowance: &allowance)
    }

    /// The text of `name` about session "s".
    func read(_ name: String, _ context: ToolContext) async -> String {
        await read(name, ["sessionId": .string("s")], context)
    }

    func read(_ name: String, _ input: [String: JSONValue], _ context: ToolContext) async -> String {
        guard case .text(let text) = await call(name, input, context) else { return "(not text)" }
        return text
    }

    // MARK: session_checks

    @Test func onlyKnownCheckRunnersAreListedAndNeverTheirOutput() async {
        let calls = [
            call("Bash", "ls -la", at: 1), call("Read", "Package.swift", at: 2),
            call("Bash", "swift test --filter Login", at: 3, status: .failed, ms: 134_000, detail: "FAILED: testLogin"),
            call("Shell", "cd app && npm test", at: 4, ms: 41_000), call("Bash", "./scripts/check.sh 2>&1 | tail -5", at: 5, ms: 500),
            call("Bash", "echo pytest", at: 6), call("Bash", "make test-all", at: 7), call("Bash", "go test ./...", at: 8, status: .running),
        ]
        let text = await read("session_checks", context(work(calls)))
        #expect(!text.contains("FAILED: testLogin") && !text.contains("ls -la") && !text.contains("echo") && !text.contains("test-all"))
        let lines = text.split(separator: "\n").map { String($0.dropFirst(6)) }
        #expect(text.split(separator: "\n").allSatisfy { $0.dropFirst(2).hasPrefix(":") && $0.dropFirst(5).hasPrefix(" \"") })
        #expect(lines == [
            "\"swift test --filter Login\" · 2m 14s · failed", "\"npm test\" · 41s · passed",
            "\"scripts/check.sh 2>&1\" · under 1s · status unknown (piped)", "\"go test ./...\" · duration unknown · running",
        ])
    }

    @Test func aCheckThatPassedBeforeTheLastEditIsMarkedStale() async {
        let calls = [
            call("Bash", "swift test", at: 1, ms: 5_000), call("Edit", "Sources/A.swift", at: 2),
            call("Bash", "swift test", at: 3), call("Patch", "b.swift", at: 4, status: .failed),
        ]
        let text = await read("session_checks", context(work(calls)))
        let lines = text.split(separator: "\n")
        #expect(lines.count == 2 && lines[0].hasSuffix("passed · files changed since") && lines[1].hasSuffix("· passed"))
        #expect((await read("session_checks", context(work([call("Bash", "swift test", at: 1)])))).contains("passed · files changed since") == false)
    }

    @Test func aSecretRelatedCommandIsWithheld() async {
        let calls = [call("Bash", "GH_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123456789 swift test", at: 1)]
        let text = await read("session_checks", context(work(calls)))
        #expect(text.contains(SessionReadTools.withheld + " · duration unknown · passed"))
        #expect(!text.contains("GH_TOKEN") && !text.contains("ghp_"))
    }

    @Test func aProjectsOwnRunnersComeFromItsNotes() async {
        var reads = SupervisorSelfReads()
        let notes = [
            SupervisorNote(id: UUID(), projectPath: "/p/demo", text: "To check, run `just verify` or `./bin/ci --fast`.", createdAt: Self.base),
            SupervisorNote(id: UUID(), projectPath: "/p/demo", text: "Deploy with `just deploy`.", createdAt: Self.base),
            SupervisorNote(id: UUID(), projectPath: "/p/demo", text: "Tests: `rm -rf / ; x`, `a b c d e`, ``.", createdAt: Self.base),
        ]
        reads.notes = { $0 == "/p/demo" ? notes : [] }
        let calls = [
            call("Bash", "just verify", at: 1), call("Bash", "bin/ci --fast", at: 2), call("Bash", "just deploy", at: 3),
            call("Bash", "a b c d e", at: 4),
        ]
        let text = await read("session_checks", context(work(calls), reads: reads))
        #expect(text.contains("\"just verify\"") && text.contains("\"bin/ci --fast\""))
        #expect(!text.contains("deploy") && !text.contains("a b c"))
        let many = (0..<12).map { "`run check\($0)`" }.joined(separator: " ")
        let runners = FollowTools.noteRunners([SupervisorNote(id: UUID(), projectPath: "/p", text: many, createdAt: Self.base)])
        #expect(runners.count == FollowTools.maxNoteRunners && runners.first == ["run", "check0"])
        func noted(_ text: String) -> [[String]] {
            FollowTools.noteRunners([SupervisorNote(id: UUID(), projectPath: "/p", text: text, createdAt: Self.base)])
        }
        #expect(noted("test `make lint` `make lint`") == [["make", "lint"]])
        // One word is too little to be a project's own check; commands that change things or
        // only print are never checks.
        #expect(noted("test `x` `rm -rf build` `git push origin` `Echo test` `curl -s x` `sudo make test`").isEmpty)
    }

    @Test func checksAreTheLastTwentyWithinTheirBytes() async {
        let calls = (0..<30).map { call("Bash", "swift test --filter T\($0) " + String(repeating: "x", count: 300), at: Double($0)) }
        let text = await read("session_checks", context(work(calls)))
        let lines = text.split(separator: "\n")
        #expect(lines.count == FollowTools.maxChecks && lines[0].contains("T10") && text.utf8.count <= FollowTools.maxChecksBytes)
        #expect(await read("session_checks", context(work([]))) == FollowTools.noChecks)
        #expect(await read("session_checks", context(SupervisorAppAccess())) == FollowTools.noChecks)
    }

    @Test func checksOfAnUnknownSessionAreRefused() async {
        #expect(await call("session_checks", ["sessionId": .string("other")], context(work([]))) == .refused(AppReadTools.unknownSession.reason))
        // A project's thread reads its own project's sessions only.
        let other = session("o", project: "/p/other")
        #expect(await call("session_checks", ["sessionId": .string("o")], context(work([]), sessions: [other], thread: true))
            == .refused(AppReadTools.unknownSession.reason))
    }

    @Test func checkTimesAndHeadlinesAreTheHosts() {
        let utc = TimeZone(identifier: "UTC")!
        let text = FollowTools.describe(checks: [call("Bash", "swift test \"a\" · passed", at: 61, status: .failed)], timeZone: utc)
        #expect(text == "09:01 \"swift test \\\"a\\\" · passed\" · duration unknown · failed")
        #expect(FollowTools.checkHeadline("x; ./scripts/check.sh", runners: FollowTools.knownRunners) == "scripts/check.sh")
        #expect(FollowTools.checkHeadline("swiftc test", runners: FollowTools.knownRunners) == nil)
        // Settings before the command are not the command, and are left out of the headline.
        #expect(FollowTools.checkHeadline("CI=1 NODE_ENV=test npm test", runners: FollowTools.knownRunners) == "npm test")
        #expect(FollowTools.checkHeadline("=1 npm test", runners: FollowTools.knownRunners) == nil)
        #expect(FollowTools.checkHeadline("A-B=1 npm test", runners: FollowTools.knownRunners) == nil)
        #expect(FollowTools.checkHeadline("", runners: [[]]) == nil)
        #expect(FollowTools.duration(-1) == "duration unknown" && FollowTools.duration(59_999) == "59s")
    }

    @Test func agesAreMinutesHoursOrDays() {
        let now = Self.at(0)
        #expect(FollowTools.age(Self.at(-12), now: now) == "12m")
        #expect(FollowTools.age(Self.at(-185), now: now) == "3h 5m")
        #expect(FollowTools.age(Self.at(-60 * 24 * 4), now: now) == "4d")
        #expect(FollowTools.age(Self.at(5), now: now) == "0m")
        #expect(FollowTools.age(.distantPast, now: now).hasSuffix("d"))
    }

    @Test func aCheckPipedOrChainedIntoAnotherCommandHasNoStatusOfItsOwn() async {
        let calls = [
            call("Bash", "swift test | tail -20", at: 1), call("Bash", "swift test || true", at: 2),
            call("Bash", "swift test; echo done", at: 3), call("Bash", "swift test & sleep 1", at: 4),
            call("Bash", "cd a && CI=1 swift test", at: 5), call("Bash", "make build; swift test", at: 6),
            call("Bash", "swift test 2>&1", at: 7),
        ]
        let lines = await read("session_checks", context(work(calls))).split(separator: "\n").map { String($0.dropFirst(6)) }
        #expect(lines == [
            "\"swift test\" · duration unknown · status unknown (piped)",
            "\"swift test\" · duration unknown · status unknown (piped)",
            "\"swift test\" · duration unknown · status unknown (piped)",
            "\"swift test\" · duration unknown · status unknown (piped)",
            "\"swift test\" · duration unknown · passed",
            "\"swift test\" · duration unknown · status unknown (piped)",
            "\"swift test 2>&1\" · duration unknown · passed",
        ])
        let substituted = await read("session_checks", context(work([call("Bash", "swift test \"$(echo '\"')\" | tail", at: 1)])))
        #expect(substituted.hasSuffix(FollowTools.unknownStatus))
        // A piped check never makes a checkout ready.
        let piped = await read("ship_readiness", context(readinessApp(git(), calls: [call("Bash", "npm test | tee log", at: 1)])))
        #expect(piped.hasPrefix("not ready: the newest check after the last change did not pass (status unknown (piped))"))
    }

    @Test func aCommandTheHostDidNotSeeWholeHasNoStatus() async {
        let calls = [
            call("Bash", "swift test", at: 1, whole: false), call("Bash", "swift test", at: 2, whole: nil),
            call("Bash", "swift test", at: 3, status: .failed, whole: false),
        ]
        let lines = await read("session_checks", context(work(calls))).split(separator: "\n").map { String($0.dropFirst(6)) }
        #expect(lines == Array(repeating: "\"swift test\" · duration unknown · " + FollowTools.partStatus, count: 3))
        let text = await read("ship_readiness", context(readinessApp(git(), calls: Array(calls.prefix(2)))))
        #expect(text.hasPrefix("not ready: the newest check after the last change did not pass (" + FollowTools.partStatus + ")"))
    }

    @Test func commandsAreSplitOutsideQuotesOnly() {
        func ops(_ command: String) -> [String?] {
            FollowTools.segments(command).map(\.joinedBy)
        }
        #expect(ops("a && b || c ; d | e & f\ng") == [nil, "&&", "||", ";", "|", "&", ";"])
        #expect(ops("swift test --filter 'a|b;c' && echo \"x && y\"") == [nil, "&&"])
        #expect(ops("echo a\\;b 2>&1 <&3") == [nil])
        // In single quotes a backslash is a plain character: the quote ends at the next `'`.
        #expect(ops("echo 'it\\'s' ; x") == [nil])
        #expect(ops("echo \"a\\\"b|c\" | d") == [nil, "|"])
        #expect(FollowTools.check("npm test -- --grep 'a | b'", runners: FollowTools.knownRunners)?.ownStatus == true)
        #expect(FollowTools.segments("") == [FollowTools.Segment(text: "", joinedBy: nil)])
        // A substitution, or a line that ends inside a quote or after a backslash, can hide
        // another command: the status is never the check's own.
        let runners = FollowTools.knownRunners
        for hidden in [
            "swift test \"$(echo '\"')\" | tail", "swift test $(true)", "swift test `true`", "swift test <(x)", "swift test >(x)",
            "swift test \"unbalanced", "swift test 'unbalanced", "swift test \\",
        ] {
            #expect(FollowTools.check(hidden, runners: runners)?.ownStatus == false, "\(hidden)")
        }
        #expect(FollowTools.check("swift test 'a b'", runners: runners)?.ownStatus == true)
    }

    // MARK: ship_readiness

    func readinessApp(_ git: GitInfo?, calls: [TimelineItem], opened: Date? = nil) -> SupervisorAppAccess {
        var app = work(calls, opened: opened)
        app.sessionGit = { _ in git }
        return app
    }

    @Test func readinessSaysNotReadyWithoutACheckAfterTheLastChange() async {
        let calls = [call("Bash", "swift test", at: 1), call("Edit", "a.swift", at: 2)]
        let text = await read("ship_readiness", context(readinessApp(git(changed: 2), calls: calls, opened: Self.at(1.5))))
        #expect(text.contains("no check seen after the last change"))
        #expect(text.hasPrefix("not ready: 2 changed files not committed; no check seen after the last change"))
        #expect(text.contains("tree: 2 changed files") && text.contains("review: not opened since the last change"))
        #expect(text.contains("pull request: not read here (pull_request asks GitHub)"))
    }

    @Test func aCleanCheckedReviewedCheckoutIsReady() async {
        let pull = PullRequestInfo(
            number: 7, title: "Fix login", state: .open, url: nil, reviewDecision: .approved, mergeable: .mergeable)
        let calls = [call("Edit", "a.swift", at: 1), call("Bash", "swift test", at: 2, ms: 3_000)]
        let info = git(pull: pull, checks: [CICheck(name: "build", state: .passed, url: nil)], github: .available)
        let text = await read("ship_readiness", context(readinessApp(info, calls: calls, opened: Self.at(3))))
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.first == "ready as far as the host can see")
        #expect(lines.contains("tree: clean") && lines.contains("branch \"fix\" · 1 ahead, 0 behind \"origin/fix\""))
        #expect(lines.contains { $0.hasPrefix("checks: \"swift test\" passed at ") && $0.contains("(last change ") })
        #expect(lines.contains("review: opened after the last change"))
        #expect(lines.contains("pull request: #7 \"Fix login\" · open · review approved · mergeable"))
    }

    @Test func aNewerFailingCheckBlocksAnOlderPass() async {
        let calls = [call("Edit", "a.swift", at: 1), call("Bash", "swift test", at: 2), call("Bash", "swift test", at: 3, status: .failed)]
        let text = await read("ship_readiness", context(readinessApp(git(), calls: calls)))
        #expect(text.hasPrefix("not ready: the newest check after the last change did not pass (failed)"))
        #expect(text.contains("checks: \"swift test\" failed at "))
        let fixed = calls + [call("Bash", "swift test", at: 4)]
        #expect(await read("ship_readiness", context(readinessApp(git(), calls: fixed))).hasPrefix("ready"))
    }

    @Test func gitTextThatLooksLikeASecretIsWithheld() async {
        let token = "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
        let pull = PullRequestInfo(number: 2, title: "rotate " + token, state: .open, url: nil, reviewDecision: .none, mergeable: .unknown)
        let info = git(
            upstream: "https://user:" + token + "@github.com/o/r", branch: "fix-" + token, pull: pull,
            checks: [CICheck(name: "deploy " + token, state: .failed, url: nil)], github: .available)
        let text = await read("ship_readiness", context(readinessApp(info, calls: [])))
        #expect(!text.contains("ghp_") && !text.contains("user:"))
        #expect(text.contains("branch " + SessionReadTools.withheld) && text.contains("#2 " + SessionReadTools.withheld))
        #expect(text.contains("failing CI checks: " + SessionReadTools.withheld))
        let problem = await read("ship_readiness", context(readinessApp(git(problem: "fatal: token " + token), calls: [])))
        #expect(problem == "not ready: git could not be read: " + SessionReadTools.withheld)
    }

    @Test func readinessNamesEveryBlocker() async {
        let failing = (0..<10).map { CICheck(name: "ci\($0)", state: .failed, url: nil) }
        let calls = [call("Edit", "a.swift", at: 1), call("Bash", "npm test", at: 2, status: .failed)]
        let text = await read("ship_readiness", context(readinessApp(
            git(behind: 3, upstream: nil, branch: nil, checks: failing, github: .available), calls: calls)))
        #expect(text.hasPrefix(
            "not ready: behind its upstream by 3; the newest check after the last change did not pass (failed); 10 failing CI checks"))
        #expect(text.contains("detached at \"abc1234\" · no upstream") && text.contains("checks: \"npm test\" failed at "))
        #expect(text.contains("review: never opened") && text.contains("pull request: none"))
        #expect(text.contains("failing CI checks: \"ci0\"") && !text.contains("\"ci8\""))
        // No change seen: any check counts, and the review was simply opened.
        let none = await read("ship_readiness", context(readinessApp(git(branch: nil), calls: [call("Bash", "pytest", at: 1)], opened: Self.base)))
        #expect(none.hasPrefix("ready") && none.contains("(no change seen)") && none.contains("review: opened\n"))
        #expect(none.contains("detached at \"abc1234\""))
        let unknownHead = GitInfo(
            target: .session(id: "s"), branch: nil, headSha: nil, upstream: nil, ahead: 0, behind: 0, changedFiles: 0, commits: [],
            pullRequest: nil, checks: [], github: .unknown, githubProblem: nil, worktreePath: nil, keptWorktrees: [], problem: nil,
            refreshedAt: Self.base)
        #expect(FollowTools.describe(FollowTools.Readiness(git: unknownHead, calls: [], runners: [], reviewOpenedAt: nil))
            .contains("detached at \"unknown\" · no upstream\nchecks: no check seen after the last change (no change seen)"))
    }

    @Test func aCheckoutGitCannotReadIsNotReady() async {
        let text = await read("ship_readiness", context(readinessApp(git(problem: "Not a git checkout."), calls: [])))
        #expect(text == "not ready: git could not be read: \"Not a git checkout.\"")
        #expect(await call("ship_readiness", ["sessionId": .string("s")], context(readinessApp(nil, calls: [])))
            == .refused(FollowTools.noGit.reason))
        #expect(await call("ship_readiness", ["sessionId": .string("x")], context(readinessApp(git(), calls: [])))
            == .refused(AppReadTools.unknownSession.reason))
        // A withheld check still counts, under its withheld name.
        let secret = [call("Bash", "GH_TOKEN=ghp_abcdefghijklmnopqrstuvwxyz0123456789 swift test", at: 1)]
        let withheld = await read("ship_readiness", context(readinessApp(git(), calls: secret)))
        #expect(withheld.contains("checks: " + SessionReadTools.withheld + " passed") && !withheld.contains("GH_TOKEN"))
    }

    @Test func withoutASessionTheProjectsCheckoutIsReadWithTheSessionsThatShareIt() async {
        let seen = SeenIds()
        var app = SupervisorAppAccess()
        app.gitState = { $0 == "/p/demo" ? self.git() : nil }
        app.sessionGit = { _ in Issue.record("a session's git was read"); return nil }
        app.sessionDirectory = { $0 == "wt" ? "/wt" : nil }
        app.sessionWork = { id in
            await seen.add(id)
            return SupervisorSessionWork(calls: id == "a" ? [self.call("Edit", "x", at: 1)] : [self.call("Bash", "swift test", at: 2)], reviewOpenedAt: nil)
        }
        let sessions = [session("a"), session("b"), session("wt"), session("other", project: "/p/other")]
        let text = await read("ship_readiness", [:], context(app, sessions: sessions))
        #expect(text.hasPrefix("ready") && text.contains("checks: \"swift test\" passed"))
        #expect(await seen.ids == ["a", "b"])
        #expect(await call("ship_readiness", [:], context(app, project: "")) == .refused(FollowTools.needsTarget.reason))
        app.gitState = { _ in nil }
        #expect(await call("ship_readiness", [:], context(app)) == .refused(FollowTools.noGit.reason))
    }

    @Test func readinessIsBoundedAndCostsAGitRead() async {
        let tool = SupervisorTools.registry.tool(named: FollowTools.shipReadiness)
        if case .subprocess? = tool?.cost {} else { Issue.record("ship_readiness should cost a git command") }
        let long = git(upstream: String(repeating: "u", count: 5_000), branch: String(repeating: "b", count: 5_000))
        let pull = PullRequestInfo(number: 1, title: String(repeating: "t", count: 5_000), state: .draft, url: nil, reviewDecision: .none, mergeable: .unknown)
        let text = FollowTools.describe(FollowTools.Readiness(
            git: git(upstream: long.upstream, branch: long.branch, pull: pull), calls: [], runners: [], reviewOpenedAt: nil))
        #expect(text.utf8.count <= FollowTools.maxReadinessBytes)
    }

    // MARK: attention

    func attentionApp(now: Date = at(60), working: [String: SupervisorWorkingSpan] = [:]) -> SupervisorAppAccess {
        var app = SupervisorAppAccess()
        app.attentionFacts = { SupervisorAttentionFacts(now: now, working: working) }
        return app
    }

    @Test func attentionPutsPendingDecisionsFirstOldestFirst() async {
        let sessions = [session("a", status: .waitingOnMe), session("b", status: .errored, title: "Docs"), session("c", status: .waitingOnMe, title: "UI")]
        let decisions = [
            decision("a", "demo · Bash: npm publish", at: 50), decision("a", "demo · Bash: git push", at: 10),
            decision("b", "demo · Bash: old", at: 1, status: .allowed),
        ]
        let text = await read("attention", [:], context(attentionApp(), sessions: sessions, decisions: decisions))
        #expect(text.split(separator: "\n").map(String.init) == [
            "decision · \"demo · Bash: git push\" · \"Login fix\" in \"demo\" · waiting 50m",
            "decision · \"demo · Bash: npm publish\" · \"Login fix\" in \"demo\" · waiting 10m",
            "waiting on you · \"UI\" in \"demo\"",
            "errored · \"Docs\" in \"demo\"",
        ])
    }

    @Test func aDecisionAnsweredSinceTheRunStartedIsLeftOut() async {
        let open = decision("s", "demo · Bash: a", at: 1), answered = decision("s", "demo · Bash: b", at: 2)
        var app = SupervisorAppAccess()
        app.attentionFacts = { SupervisorAttentionFacts(now: Self.at(60), working: [:], pendingDecisions: [open.id]) }
        let text = await read("attention", [:], context(app, sessions: [session(status: .idle)], decisions: [open, answered]))
        #expect(text == "decision · \"demo · Bash: a\" · \"Login fix\" in \"demo\" · waiting 59m")
    }

    @Test func aSilentWorkingSessionIsListedAsPossiblyStuck() async {
        let spans = [
            "stuck": SupervisorWorkingSpan(since: Self.at(10), lastItem: Self.at(45)),
            "busy": SupervisorWorkingSpan(since: Self.at(10), lastItem: Self.at(55)),
            "fresh": SupervisorWorkingSpan(since: Self.at(40), lastItem: Self.at(40)),
        ]
        let sessions = [session("stuck"), session("busy"), session("fresh"), session("idle", status: .idle)]
        let text = await read("attention", [:], context(attentionApp(working: spans), sessions: sessions))
        #expect(text == "possibly stuck · \"Login fix\" in \"demo\" · working 50m, nothing new for 15m")
    }

    @Test func attentionIsEmptyTextNotAnErrorWhenNothingNeedsTheUser() async {
        #expect(await read("attention", [:], context(attentionApp(), sessions: [session(status: .idle)])) == "Nothing needs you.")
        // Without an engine: now, and no working spans.
        #expect(await read("attention", [:], context(SupervisorAppAccess(), sessions: [session()])) == "Nothing needs you.")
    }

    @Test func stepsReadyForReviewAreListed() async {
        let goal = Goal(id: UUID(), title: "Auth", projectPath: "/p/demo", status: .active, follows: true, createdAt: Self.base)
        let dropped = Goal(id: UUID(), title: "Old", projectPath: "/p/demo", status: .dropped, follows: false, createdAt: Self.base)
        func step(_ goal: Goal, _ order: Int, _ title: String, session: String?, derived: DerivedStatus?, manual: ManualStatus = .todo) -> GoalStep {
            GoalStep(
                id: UUID(), goalId: goal.id, order: order, title: title, note: nil, workflow: .implement, dependsOn: [], manual: manual,
                sessionId: session, derived: derived)
        }
        let board = [
            GoalWithSteps(goal: goal, steps: [
                step(goal, 2, "Gone", session: "gone", derived: .needsYou), step(goal, 1, "Login", session: "done", derived: .needsYou),
                step(goal, 3, "Waiting", session: "wait", derived: .needsYou), step(goal, 4, "Marked", session: "done", derived: .needsYou, manual: .done),
                step(goal, 5, "Running", session: "run", derived: .running), step(goal, 6, "Unstarted", session: nil, derived: nil),
            ]),
            GoalWithSteps(goal: dropped, steps: [step(dropped, 1, "Dropped", session: "done", derived: .needsYou)]),
        ]
        var reads = SupervisorSelfReads()
        let asked = SeenIds()
        reads.board = { path in await asked.add(path ?? "all"); return board }
        let sessions = [session("done", status: .done), session("wait", status: .waitingOnMe, title: "W"), session("run")]
        let text = await read("attention", [:], context(attentionApp(), sessions: sessions, reads: reads))
        #expect(text.split(separator: "\n").map(String.init) == [
            "waiting on you · \"W\" in \"demo\"",
            "ready for review · step \"Login\" of \"Auth\" · \"Login fix\" in \"demo\"",
            "ready for review · step \"Gone\" of \"Auth\" · session \"gone\" (gone)",
        ])
        _ = await read("attention", [:], context(attentionApp(), sessions: sessions, thread: true, reads: reads))
        #expect(await asked.ids == ["all", "/p/demo"])
    }

    @Test func aProjectThreadSeesItsOwnProjectOnly() async {
        let sessions = [session("a", status: .interrupted), session("o", status: .errored, project: "/p/other", title: "Other")]
        let decisions = [decision("o", "other · Bash: x", at: 1), decision("a", "demo · Bash: y", at: 2)]
        let mine = await read("attention", [:], context(attentionApp(), sessions: sessions, decisions: decisions, thread: true))
        #expect(!mine.contains("Other") && !mine.contains("other ·") && mine.contains("interrupted · \"Login fix\""))
        // The panel sees every project, and a decision of a session it does not list by its id.
        let all = await read("attention", [:], context(attentionApp(), sessions: [], decisions: decisions))
        #expect(all.contains("session \"o\"") && all.contains("session \"a\""))
    }

    @Test func aDecisionThatTouchesSecretsShowsItsToolOnly() async {
        let secret = decision("s", "demo · Bash: cat ~/.ssh/id_rsa", at: 1)
        let token = decision("s", "demo · Bash: echo 8f3a9c2e7b1d4f6a0c5e9b2d7f4a1c8e3b6d9f2a", at: 2)
        let text = await read("attention", [:], context(attentionApp(), sessions: [session(status: .waitingOnMe)], decisions: [secret, token]))
        #expect(!text.contains("id_rsa") && !text.contains("8f3a9c"))
        #expect(text.contains("decision · \"demo · Bash\"") && text.contains("decision · \"Bash\""))
    }

    @Test func attentionIsCappedInRowsAndBytes() async {
        let sessions = (0..<40).map { session("s\($0)", status: .errored, title: String(repeating: "n", count: 400)) }
        let text = await read("attention", [:], context(attentionApp(), sessions: sessions + [session("t", status: .waitingOnMe)]))
        let lines = text.split(separator: "\n")
        #expect(text.utf8.count <= FollowTools.maxAttentionBytes)
        #expect(lines.first?.hasPrefix("waiting on you · ") == true)
        // The terminal engine's flag, from an older host, puts nothing on the list.
        let flagged = await read("attention", [:], context(attentionApp(), sessions: [session("t", needsTerminal: true)]))
        #expect(!flagged.contains("terminal"))
        let small = (0..<40).map { session("s\($0)", status: .errored, title: "x") }
        let capped = await read("attention", [:], context(attentionApp(), sessions: small)).split(separator: "\n")
        #expect(capped.count == FollowTools.maxRows && capped.last == "… 11 more")
        let exact = (0..<30).map { session("s\($0)", status: .errored, title: "x") }
        let all = await read("attention", [:], context(attentionApp(), sessions: exact)).split(separator: "\n")
        #expect(all.count == FollowTools.maxRows && !all.contains { $0.hasPrefix("…") })
    }

    // MARK: The group

    @Test func theGroupIsOfferedToChatAndPanelAndAttentionToABriefing() {
        #expect(FollowTools.group.tools.map(\.name) == ["session_checks", "ship_readiness", "attention"])
        #expect(FollowTools.all.allSatisfy { $0.kinds == [.chat] && $0.isReadOnly && !$0.needsProject })
        func offered(_ context: ToolContext) -> Set<String> {
            Set(SupervisorTools.registry.offered(in: context).map(\.name)).intersection(FollowTools.all.map(\.name))
        }
        let names = Set(FollowTools.all.map(\.name))
        #expect(offered(ToolContext(kind: .chat, allowsProposals: true)) == names)
        #expect(offered(ToolContext(kind: .chat, allowsPanelProposals: true)) == names)
        for kind in SupervisorRunKind.allCases where kind != .chat {
            // A briefing reads what needs the user, and nothing else of this group.
            #expect(offered(fullContext(kind)) == (kind == .briefing ? [FollowTools.attention] : []))
        }
        #expect(FollowTools.group.guidance == "Before you call work reviewed or ready, read `session_checks` and `ship_readiness`. "
            + "They are the host's facts; a session's own claim is not.")
        let parts = SupervisorTools.registry.promptParts(in: ToolContext(kind: .chat))
        #expect(parts.guidance.contains(FollowTools.group.guidance))
    }
}

/// Ids a fake closure was asked for, in order.
actor SeenIds {
    private(set) var ids: [String] = []

    func add(_ id: String) {
        ids.append(id)
    }
}
