import Foundation
import MCProtocol

/// `ship_readiness`: what stands between a checkout and shipping, from git (never GitHub)
/// and the checks the host saw. It only reports; shipping stays a proposal the user clicks.
extension FollowTools {
    /// Bytes of a `ship_readiness` answer.
    static let maxReadinessBytes = 2 << 10
    /// Failing CI checks named at most.
    static let maxFailingChecks = 8
    static let noCheckAfterChange = "no check seen after the last change"
    static let needsTarget = ToolRefusal("refused: name a session (sessionId), or ask from a project's thread")
    static let noGit = ToolRefusal("refused: the host could not read this checkout's git")

    /// What `ship_readiness` reads for one checkout.
    struct Readiness {
        let git: GitInfo
        /// Tool calls of the sessions working in that checkout, oldest first.
        let calls: [TimelineItem]
        let runners: [[String]]
        /// When a client last opened the review of one of those sessions.
        let reviewOpenedAt: Date?
    }

    /// The handler: a session's checkout, or (no `sessionId`) the project's own with the
    /// sessions that work in it rather than in a worktree of their own.
    @Sendable static func readiness(_ input: JSONValue, _ context: ToolContext) async -> Result<String, ToolRefusal> {
        let sessions: [SessionInfo]
        let git: GitInfo?
        let project: String
        if input["sessionId"] != nil {
            guard let session = AppReadTools.session(input, context) else { return .failure(AppReadTools.unknownSession) }
            (sessions, project) = ([session], session.projectPath)
            git = await context.app.sessionGit(session.id)
        } else {
            guard !context.projectPath.isEmpty else { return .failure(needsTarget) }
            var shared: [SessionInfo] = []
            for session in context.readableSessions where session.projectPath == context.projectPath {
                if await context.app.sessionDirectory(session.id) == nil { shared.append(session) }
            }
            (sessions, project) = (shared, context.projectPath)
            git = await context.app.gitState(context.projectPath)
        }
        guard let git else { return .failure(noGit) }
        var calls: [TimelineItem] = []
        var opened: [Date] = []
        for session in sessions.prefix(SessionReadTools.maxListed) {
            let work = await context.app.sessionWork(session.id)
            calls += work?.calls ?? []
            opened += work?.reviewOpenedAt.map { [$0] } ?? []
        }
        let notes = await context.reads.notes(project)
        return .success(describe(Readiness(
            git: git, calls: calls.sorted { $0.at < $1.at }, runners: knownRunners + noteRunners(notes),
            reviewOpenedAt: opened.max())))
    }

    /// The verdict first, then one line each: tree, branch and sync, checks, review, pull
    /// request, failing CI checks. At most `maxReadinessBytes`; times are `timeZone`'s.
    static func describe(_ facts: Readiness, timeZone: TimeZone = .current) -> String {
        let git = facts.git
        if let problem = git.problem {
            return SupervisorText.bounded(
                "not ready: git could not be read: " + SessionReadTools.quoted(problem, maxBytes: SessionReadTools.maxSummaryBytes),
                maxBytes: maxReadinessBytes)
        }
        let change = lastChange(facts.calls)
        // A check that started after the last change saw it.
        let after = checkRuns(facts.calls, runners: facts.runners).filter { run in change.map { run.at > $0 } ?? true }
        let passed = after.last { $0.status == .succeeded }
        let failing = git.checks.filter { $0.state == .failed }
        var blockers: [String] = []
        if git.changedFiles > 0 { blockers.append("\(git.changedFiles) changed files not committed") }
        if git.behind > 0 { blockers.append("behind its upstream by \(git.behind)") }
        if passed == nil { blockers.append(after.isEmpty ? noCheckAfterChange : "no check passed after the last change") }
        if !failing.isEmpty { blockers.append("\(failing.count) failing CI checks") }
        let verdict = blockers.isEmpty ? "ready as far as the host can see" : "not ready: " + blockers.joined(separator: "; ")
        let lines = [
            verdict,
            git.changedFiles == 0 ? "tree: clean" : "tree: \(git.changedFiles) changed files",
            branch(git),
            checksLine(passed: passed, after: after, change: change, timeZone),
            reviewLine(facts.reviewOpenedAt, change: change),
            pullRequestLine(git),
        ] + (failing.isEmpty ? [] : [
            "failing CI checks: " + failing.prefix(maxFailingChecks).map { SessionReadTools.quoted($0.name) }.joined(separator: ", "),
        ])
        return SupervisorText.bounded(lines.joined(separator: "\n"), maxBytes: maxReadinessBytes)
    }

    /// `branch "x" · 2 ahead, 0 behind "origin/x"`, or `· no upstream`, or a detached HEAD.
    private static func branch(_ git: GitInfo) -> String {
        let name = git.branch.map { "branch " + SessionReadTools.quoted($0) }
            ?? "detached at " + SessionReadTools.quoted(git.headSha ?? "unknown")
        guard let upstream = git.upstream else { return name + " · no upstream" }
        return name + " · \(git.ahead) ahead, \(git.behind) behind " + SessionReadTools.quoted(upstream)
    }

    private static func checksLine(passed: CheckRun?, after: [CheckRun], change: Date?, _ timeZone: TimeZone) -> String {
        let since = change.map { " (last change \(time($0, timeZone)))" } ?? " (no change seen)"
        guard let run = passed ?? after.last else { return "checks: " + noCheckAfterChange + since }
        let name = run.headline.map { SessionReadTools.quoted($0) } ?? SessionReadTools.withheld
        return "checks: " + name + " " + words(run.status) + " at " + time(run.at, timeZone) + since
    }

    private static func reviewLine(_ opened: Date?, change: Date?) -> String {
        guard let opened else { return "review: never opened" }
        guard let change else { return "review: opened" }
        return opened > change ? "review: opened after the last change" : "review: not opened since the last change"
    }

    /// The pull request and its checks as `GitInfo` carries them. This tool reads git
    /// without GitHub, so the host has usually not asked.
    private static func pullRequestLine(_ git: GitInfo) -> String {
        guard let pull = git.pullRequest else {
            return git.github == .available ? "pull request: none" : "pull request: not read here (pull_request asks GitHub)"
        }
        return "pull request: #\(pull.number) " + SessionReadTools.quoted(pull.title) + " · " + pull.state.rawValue
            + " · review " + pull.reviewDecision.rawValue + " · " + pull.mergeable.rawValue
    }
}
