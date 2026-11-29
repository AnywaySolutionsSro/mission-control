import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

enum GitFixtures {
    static let session = GitTarget.session(id: "s-7f3a")
    static let project = GitTarget.project(path: "/Users/me/code/gallery")

    static let pr = PullRequestInfo(
        number: 128, title: "Lazy-load the gallery hero images", state: .open, url: "https://github.com/o/gallery/pull/128",
        reviewDecision: .reviewRequired, mergeable: .mergeable)

    static let checks = [
        CICheck(name: "build (macos-26)", state: .passed, url: "https://github.com/o/gallery/actions/runs/1"),
        CICheck(name: "unit tests", state: .failed, url: "https://github.com/o/gallery/actions/runs/2"),
        CICheck(name: "lint", state: .pending, url: nil),
        CICheck(name: "deploy preview", state: .skipped, url: nil),
    ]

    static let commits = [
        GitCommit(sha: "4be1c0d", subject: "Lazy-load hero images below the fold", author: "Claude", date: Fixtures.now),
        GitCommit(sha: "9a03f7e", subject: "Measure LCP on the gallery page", author: "Claude", date: Fixtures.now),
    ]

    static func info(
        _ target: GitTarget = session, branch: String? = "mc/7f3a1c2e-lazy-load-hero", pr: PullRequestInfo? = pr,
        checks: [CICheck] = checks, github: GitHubAccess = .available, worktree: String? = "/Users/me/Library/Application Support/MissionControl/worktrees/2c64629c7ecee0e3/s-7f3a",
        kept: [KeptWorktree] = [], problem: String? = nil, upstream: String? = "origin/mc/7f3a1c2e-lazy-load-hero"
    ) -> GitInfo {
        GitInfo(
            target: target, branch: branch, headSha: "4be1c0d9a03f", upstream: upstream, ahead: 2, behind: 1,
            changedFiles: 3, commits: commits, pullRequest: pr, checks: checks, github: github,
            githubProblem: github == .failed ? "HTTP 502: GitHub is unavailable" : nil, worktreePath: worktree,
            keptWorktrees: kept, problem: problem, refreshedAt: Fixtures.now)
    }

    static let kept = [
        KeptWorktree(sessionId: "s-11aa", branch: "mc/11aa0000-fix-flaky-test", path: "/w/s-11aa", changedFiles: 2, unmergedCommits: 0),
        KeptWorktree(sessionId: "s-22bb", branch: "mc/22bb0000-docs", path: "/w/s-22bb", changedFiles: 0, unmergedCommits: 3),
    ]

    static let preview = GitActionPreview(
        token: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!, action: .push, target: session,
        directory: "/Users/me/Library/Application Support/MissionControl/worktrees/2c64629c7ecee0e3/s-7f3a",
        command: ["git", "push", "-u", "origin", "mc/7f3a1c2e-lazy-load-hero"], expiresAt: Fixtures.now.addingTimeInterval(120))
}

/// G9 in the client: the Git panel model, its wording, and the views in dark and light.
@MainActor
@Suite(.snapshots(record: .missing))
struct GitPanelTests {
    let sent = SentMessages()

    func makeModel() -> AppModel {
        let sent = sent
        let model = Models.typical()
        model.onSend = { sent.record($0) }
        return model
    }

    // MARK: Model

    @Test func requestsGoToTheHostAndNothingWritesWithoutConfirm() {
        let model = makeModel()
        let git = model.git
        git.refresh(GitFixtures.session)
        git.requestPreview(.push, for: GitFixtures.session)
        git.confirm()
        model.apply(.gitActionPreview(GitFixtures.preview))
        #expect(git.preview == GitFixtures.preview)
        git.cancelPreview()
        git.confirm()
        model.apply(.gitActionPreview(GitFixtures.preview))
        git.confirm()
        #expect(git.preview == nil)
        #expect(sent.all == [
            .gitStatus(target: GitFixtures.session),
            .previewGitAction(target: GitFixtures.session, action: .push),
            .confirmGitAction(token: GitFixtures.preview.token),
        ])
    }

    @Test func repliesUpdateThePanelAndResultsToast() {
        let model = makeModel()
        model.apply(.gitInfo(GitFixtures.info()))
        #expect(model.git.info[GitFixtures.session] == GitFixtures.info())
        let ok = GitActionResult(action: .push, target: GitFixtures.session, succeeded: true, message: "Pushed main to origin.", url: nil)
        model.apply(.gitActionResult(ok))
        #expect(model.git.lastResult == ok)
        #expect(model.toast?.kind == .info && model.toast?.message == "Pushed main to origin.")
        let failed = GitActionResult(action: .push, target: GitFixtures.session, succeeded: false, message: "rejected", url: nil)
        model.apply(.gitActionResult(failed))
        #expect(model.toast?.kind == .error)
        model.git.apply(.projects([]))
        #expect(model.git.lastResult == failed)
    }

    @Test func onlyGitHubAddressesOpen() {
        let git = GitPanelModel()
        var opened: [URL] = []
        git.openURL = { opened.append($0) }
        #expect(git.open("https://github.com/o/r/pull/1"))
        #expect(!git.open("javascript:alert(1)"))
        #expect(!git.open(nil))
        #expect(opened == [URL(string: "https://github.com/o/r/pull/1")!])
    }

    @Test func refreshingRepeatsUntilCancelled() async {
        let model = makeModel()
        let task = Task { await model.git.keepRefreshed(GitFixtures.project, every: .milliseconds(5)) }
        for _ in 0..<200 where sent.all.count < 2 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await task.value
        #expect(sent.all.count >= 2)
        #expect(sent.all.allSatisfy { $0 == .gitStatus(target: GitFixtures.project) })
    }

    /// A view's refresh task can outlive the app model (a window closing as its model
    /// goes): the Git panel then asks nothing, and nothing crashes.
    @Test func aRefreshAfterTheModelIsGoneSendsNothing() {
        var model: AppModel? = makeModel()
        let git = model!.git
        model = nil
        git.refresh(GitFixtures.project)
        #expect(sent.all.isEmpty)
    }

    @Test func sheetsOpenAndClose() {
        let git = GitPanelModel()
        git.showProject("/p")
        #expect(git.sheet == GitSheet(target: .project(path: "/p")))
        #expect(git.sheet?.id == .project(path: "/p"))
        git.closeSheet()
        #expect(git.sheet == nil)
    }

    @Test func theWorktreeDefaultIsRememberedAndSeedsNewSessions() {
        let scratch = ScratchDefaults()
        let defaults = SessionDefaults(defaults: scratch.defaults)
        #expect(defaults.isolation == .sameCheckout)
        let model = makeModel()
        model.useSessionDefaults(defaults)
        #expect(!model.git.worktreeByDefault)
        model.git.worktreeByDefault = true
        #expect(defaults.isolation == .worktree)
        #expect(scratch.defaults.string(forKey: SessionDefaults.isolationKey) == "worktree")
        model.beginNewSession()
        #expect(model.git.separateWorktree)
        model.newSessionPrompt = "Lazy load the hero images"
        let path = model.newSessionProjectPath ?? ""
        model.submitNewSession()
        #expect(sent.all.last == .startSession(
            projectPath: path, prompt: "Lazy load the hero images", permissionMode: .rules,
            isolation: .worktree))
        // Turning it off for one session leaves the default alone.
        model.beginNewSession()
        model.git.separateWorktree = false
        model.submitNewSession()
        #expect(sent.all.last == .startSession(
            projectPath: path, prompt: nil, permissionMode: .rules, isolation: nil))
        #expect(defaults.isolation == .worktree)
        model.git.worktreeByDefault = false
        #expect(AppModel(now: Fixtures.now).git.defaultIsolation == .sameCheckout)
        scratch.defaults.set("container", forKey: SessionDefaults.isolationKey)
        #expect(defaults.isolation == .sameCheckout)
    }

    // MARK: Wording

    @Test func wordingAndColours() {
        #expect(GitStyle.color(.passed) == Palette.success)
        #expect(GitStyle.color(.pending) == Palette.warning)
        #expect(GitStyle.color(.failed) == Palette.danger)
        #expect(GitStyle.color(.unknown) == Palette.textTertiary)
        #expect(PullRequestState.allCases.map(GitStyle.label) == ["Open", "Draft", "Merged", "Closed", "Unknown"])
        #expect(PullRequestState.allCases.map(GitStyle.tone) == [.success, .neutral, .accent, .neutral, .neutral])
        #expect(ReviewDecision.allCases.map(GitStyle.review) == ["Approved", "Changes requested", "Review required", nil])
        #expect(Mergeability.allCases.map(GitStyle.mergeable) == ["No conflicts", "Has conflicts", nil])
        #expect(GitStyle.branchLabel(GitFixtures.info(branch: nil)) == "detached at 4be1c0d9a03f")
        let bare = GitInfo(
            target: GitFixtures.project, branch: nil, headSha: nil, upstream: nil, ahead: 0, behind: 0, changedFiles: 0,
            commits: [], pullRequest: nil, checks: [], github: .unknown, githubProblem: nil, worktreePath: nil,
            keptWorktrees: [], problem: "fatal: not a git repository", refreshedAt: Fixtures.now)
        #expect(GitStyle.branchLabel(bare) == "Git")
        #expect(GitStyle.sync(ahead: 0, behind: 0) == nil)
        #expect(GitStyle.sync(ahead: 0, behind: 4) == "↓4")
        #expect(GitStyle.upstreamLine(bare) == "No upstream yet")
        #expect(GitStyle.upstreamLine(GitFixtures.info()) == "origin/mc/7f3a1c2e-lazy-load-hero · ↑2 ↓1")
        #expect(GitStyle.upstreamLine(bare.withUpstream()) == "origin/main · in sync")
        #expect([0, 1, 5].map(GitStyle.changedLine) == ["No uncommitted changes", "1 changed file", "5 changed files"])
        #expect(GitStyle.overall([]) == nil)
        #expect(GitStyle.overall(GitFixtures.checks) == .failed)
        #expect(GitStyle.overall(Array(GitFixtures.checks.dropFirst(2))) == .pending)
        #expect(GitStyle.overall([GitFixtures.checks[0]]) == .passed)
        #expect(GitStyle.overall([GitFixtures.checks[3]]) == .skipped)
        #expect(GitStyle.checksSummary(GitFixtures.checks) == "1 passed · 1 failed · 1 pending · 1 skipped")
        #expect(GitStyle.checksSummary([]) == "No checks")
        #expect(GitStyle.gitHubNote(GitFixtures.info(github: .available)) == "No pull request for this branch yet.")
        #expect(GitStyle.gitHubNote(GitFixtures.info(branch: nil)) == "Check out a branch to see its pull request.")
        #expect(GitStyle.gitHubNote(GitFixtures.info(github: .notInstalled)) == "GitHub’s gh isn’t installed on the host.")
        #expect(GitStyle.gitHubNote(GitFixtures.info(github: .signedOut)) == "gh isn’t signed in on the host (gh auth login).")
        #expect(GitStyle.gitHubNote(GitFixtures.info(github: .failed)) == "HTTP 502: GitHub is unavailable")
        #expect(GitStyle.gitHubNote(bare) == "GitHub was not asked.")
        #expect(GitStyle.gitHubNote(bare.withGitHub(.failed)) == "GitHub could not be asked.")
        #expect(GitAction.allCases.map(GitStyle.title) == ["Push branch", "Create draft pull request", "Remove worktree"])
        #expect(GitAction.allCases.allSatisfy { !GitStyle.explanation($0).isEmpty })
        #expect(GitStyle.commandLine(["git", "worktree", "remove", "/Users/me/Library/Application Support/x", "it's"])
            == #"git worktree remove '/Users/me/Library/Application Support/x' 'it'\''s'"#)
    }

    // MARK: Views

    @Test func viewActions() {
        let model = makeModel()
        let git = model.git
        var opened: [URL] = []
        git.openURL = { opened.append($0) }
        let info = GitFixtures.info()
        model.apply(.gitInfo(info))
        let panel = GitPanel(model: git, target: GitFixtures.session, projectPath: "/Users/me/code/gallery")
        panel.refresh()
        panel.push()
        panel.createPullRequest()
        panel.openProject()
        #expect(git.sheet?.target == GitFixtures.project)
        GitPanel(model: git, target: GitFixtures.project, projectPath: nil).openProject()
        GitPullRequestSection(model: git, info: info).openPullRequest()
        GitCheckRow(model: git, check: GitFixtures.checks[0]).openDetails()
        #expect(opened.map(\.absoluteString) == ["https://github.com/o/gallery/pull/128", "https://github.com/o/gallery/actions/runs/1"])
        KeptWorktreeRow(model: git, kept: GitFixtures.kept[0]).remove()
        let sheet = GitConfirmSheet(model: git, preview: GitFixtures.preview)
        model.apply(.gitActionPreview(GitFixtures.preview))
        sheet.cancel()
        #expect(git.preview == nil)
        model.apply(.gitActionPreview(GitFixtures.preview))
        sheet.run()
        ProjectGitCard(model: git, projectPath: "/p").open()
        #expect(git.sheet?.target == .project(path: "/p"))
        GitChip(model: git, info: info, projectPath: "/p").toggle()
        #expect(sent.all == [
            .gitStatus(target: GitFixtures.session),
            .previewGitAction(target: GitFixtures.session, action: .push),
            .previewGitAction(target: GitFixtures.session, action: .createDraftPR),
            .previewGitAction(target: .session(id: "s-11aa"), action: .removeWorktree),
            .confirmGitAction(token: GitFixtures.preview.token),
        ])
    }

    @Test func refreshModifierRefreshesItsTarget() async {
        let model = makeModel()
        let task = Task { await GitRefresh(model: model.git, target: GitFixtures.project).refresh() }
        for _ in 0..<200 where sent.all.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await task.value
        #expect(sent.all.first == .gitStatus(target: GitFixtures.project))
    }

    static let panelSize = CGSize(width: 480, height: 560)

    func panel(_ info: GitInfo?, target: GitTarget = GitFixtures.session, projectPath: String? = "/Users/me/code/gallery") -> some View {
        let model = makeModel()
        if let info { model.apply(.gitInfo(info)) }
        return Canvas(alignment: .top) {
            GitPanel(model: model.git, target: target, projectPath: projectPath).frame(width: 420)
        }
    }

    @Test func sessionPanelWithAPullRequest() {
        assertAppearances(of: panel(GitFixtures.info()), size: Self.panelSize, named: "git-panel-pr")
    }

    @Test func projectPanelWithKeptWorktrees() {
        let info = GitFixtures.info(GitFixtures.project, branch: "main", pr: nil, checks: [], github: .signedOut, worktree: nil,
                                    kept: GitFixtures.kept, upstream: nil)
        assertAppearances(of: panel(info, target: GitFixtures.project, projectPath: nil), size: Self.panelSize, named: "git-panel-project")
    }

    @Test func manyChecksAndProblems() {
        let many = (0..<11).map { CICheck(name: "job \($0)", state: $0 % 2 == 0 ? .passed : .pending, url: nil) }
        let noURL = PullRequestInfo(number: 3, title: "Draft", state: .draft, url: nil, reviewDecision: .none, mergeable: .unknown)
        assertAppearances(of: panel(GitFixtures.info(pr: noURL, checks: many)), size: Self.panelSize, named: "git-panel-many-checks")
        let problem = GitFixtures.info(problem: "fatal: not a git repository (or any of the parent directories): .git")
        assertAppearances(of: panel(problem), size: CGSize(width: 480, height: 160), named: "git-panel-problem")
        assertAppearances(of: panel(nil), size: CGSize(width: 480, height: 120), named: "git-panel-loading")
    }

    @Test func chipsInTheirStates() {
        let model = makeModel()
        let view = Canvas {
            VStack(alignment: .leading, spacing: 12) {
                GitChip(model: model.git, info: GitFixtures.info(), projectPath: "/p")
                GitChip(model: model.git, info: GitFixtures.info(checks: [], worktree: nil), projectPath: "/p")
                GitChip(model: model.git, info: GitFixtures.info(branch: nil, problem: "fatal: not a git repository"), projectPath: "/p")
                ProjectGitCard(model: model.git, projectPath: "/Users/me/code/gallery").frame(width: 360)
                ProjectGitCard(model: model.git, projectPath: "/Users/me/code/unread").frame(width: 360)
            }
        }
        model.apply(.gitInfo(GitFixtures.info(GitFixtures.project, branch: "main")))
        assertAppearances(of: view, size: CGSize(width: 440, height: 300), named: "git-chips")
        _ = GitChip(model: model.git, info: GitFixtures.info(), projectPath: "/p").panel()
    }

    @Test func confirmationSheets() {
        let model = makeModel()
        let remove = GitActionPreview(
            token: UUID(), action: .removeWorktree, target: .session(id: "s-11aa"), directory: "/Users/me/code/gallery",
            command: ["git", "worktree", "remove", "/Users/me/Library/Application Support/MissionControl/worktrees/2c64/s-11aa"],
            expiresAt: Fixtures.now.addingTimeInterval(120))
        assertAppearances(of: GitConfirmSheet(model: model.git, preview: GitFixtures.preview), size: CGSize(width: 480, height: 400), named: "git-confirm-push")
        assertAppearances(of: GitConfirmSheet(model: model.git, preview: remove), size: CGSize(width: 480, height: 400), named: "git-confirm-remove")
        // R1 G9-1/G9-3: the sheet names where the action publishes, and the exact commit.
        let publishing = GitActionPreview(
            token: UUID(), action: .push, target: GitFixtures.session, directory: GitFixtures.preview.directory,
            command: ["git", "push", "origin", "4f0c2a9d7e1b3c5a6f8e9d0c1b2a3f4e5d6c7b8a:refs/heads/mc/7f3a1c2e-lazy-load-hero"],
            expiresAt: Fixtures.now.addingTimeInterval(120), destination: "git@github.com:o/gallery.git")
        assertAppearances(of: GitConfirmSheet(model: model.git, preview: publishing), size: CGSize(width: 480, height: 460), named: "git-confirm-destination")
        let sheets = GitSheets(model: model.git)
        assertAppearances(of: sheets.projectPanel(GitSheet(target: GitFixtures.project)), size: CGSize(width: 480, height: 200), named: "git-project-sheet")
        _ = sheets.confirmation(GitFixtures.preview)
    }

    @Test func worktreeOptions() {
        let model = makeModel()
        model.git.separateWorktree = true
        let view = Canvas(alignment: .top) {
            VStack(alignment: .leading, spacing: 16) {
                WorktreeOptionRow(git: model.git)
                WorktreeDefaultCard(git: model.git)
            }
            .frame(width: 520)
        }
        assertAppearances(of: view, size: CGSize(width: 600, height: 380), named: "git-worktree-options")
    }

    @Test func theSessionHeaderShowsTheChipOnceTheHostAnswers() {
        let model = makeModel()
        let session = model.sessionRows[0]
        model.apply(.gitInfo(GitFixtures.info(.session(id: session.id))))
        let view = Canvas(alignment: .top) {
            SessionHeader(model: model, session: session, isEnded: false, pane: .conversation).frame(height: 120)
        }
        assertAppearances(of: view, size: CGSize(width: 980, height: 180), named: "git-session-header")
    }
}

private extension GitInfo {
    func withUpstream() -> GitInfo {
        GitInfo(
            target: target, branch: "main", headSha: headSha, upstream: "origin/main", ahead: 0, behind: 0, changedFiles: 0,
            commits: [], pullRequest: nil, checks: [], github: github, githubProblem: nil, worktreePath: nil,
            keptWorktrees: [], problem: nil, refreshedAt: refreshedAt)
    }

    func withGitHub(_ access: GitHubAccess) -> GitInfo {
        GitInfo(
            target: target, branch: branch, headSha: headSha, upstream: upstream, ahead: ahead, behind: behind,
            changedFiles: changedFiles, commits: commits, pullRequest: pullRequest, checks: checks, github: access,
            githubProblem: nil, worktreePath: worktreePath, keptWorktrees: keptWorktrees, problem: problem,
            refreshedAt: refreshedAt)
    }
}
