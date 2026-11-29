import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// G9: the Git panel's facts and the two-step writing actions, against temporary repos
/// with a bare `origin` and a fake `gh`.
@Suite(.realProcesses) struct GitServiceTests {
    func withFixture(withGh: Bool = true, _ body: (GitFixture) async throws -> Void) async throws {
        let fixture = try GitFixture(withGh: withGh)
        defer { fixture.cleanup() }
        try await body(fixture)
    }

    static let session = "3f2a9c1b-1111-4222-8333-444455556666"
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let prJSON = #"""
    {"number":7,"title":"Fix it","state":"OPEN","isDraft":false,"url":"https://github.com/o/r/pull/7",
     "reviewDecision":"APPROVED","mergeable":"MERGEABLE",
     "statusCheckRollup":[{"name":"build","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/o/r/runs/1"}]}
    """#

    func place(_ f: GitFixture, live: Bool = true) -> GitService.Place {
        GitService.Place(directory: f.repo, worktree: nil, isLive: live)
    }

    // MARK: Facts

    @Test func aCheckoutWithAnUpstreamAndAPullRequest() async throws {
        try await withFixture { f in
            try f.git(["push", "-q", "-u", "origin", "main"])
            try f.commit("ahead", in: f.repo)
            try f.write("dirty.txt", "x")
            try f.setGh("pr-view.json", Self.prJSON)
            let info = await f.service(clock: { Self.now }).info(
                target: .project(path: f.repo), directory: f.repo, worktreePath: nil, keptFor: f.repo)
            #expect(info.branch == "main" && info.upstream == "origin/main")
            #expect(info.ahead == 1 && info.behind == 0 && info.changedFiles == 1)
            #expect(info.commits.map(\.subject) == ["ahead", "First"])
            #expect(info.github == .available && info.pullRequest?.number == 7)
            #expect(info.checks == [CICheck(name: "build", state: .failed, url: "https://github.com/o/r/runs/1")])
            #expect(info.problem == nil && info.refreshedAt == Self.now && info.keptWorktrees == [])
            #expect(f.ghCalls == [
                "\(f.repo)|auth status --hostname github.com",
                "\(f.repo)|pr view main --json number,title,state,url,isDraft,reviewDecision,mergeable,statusCheckRollup",
            ])
        }
    }

    @Test func gitHubStates() async throws {
        try await withFixture { f in
            let service = f.service()
            #expect(await f.service(gh: false).gitHub(branch: "main", in: f.repo) == .init(access: .notInstalled))
            #expect(await service.gitHub(branch: "main", in: f.repo) == .init(access: .available))
            #expect(await service.gitHub(branch: nil, in: f.repo) == .init(access: .available))
            #expect(await service.gitHub(branch: "bad name", in: f.repo) == .init(access: .available))
            try f.setGh("pr-view.json", "{\"number\":\"x\"}")
            #expect(await service.gitHub(branch: "main", in: f.repo)
                == .init(access: .failed, problem: "GitHub sent a pull request this app cannot read."))
            try f.setGh("auth-status", "1")
            #expect(await service.gitHub(branch: "main", in: f.repo) == .init(access: .signedOut))
            let logs = GitLog()
            #expect(await f.service(reader: FailingRunner(), log: logs.append).gitHub(branch: "main", in: f.repo)
                == .init(access: .failed, problem: "gh could not be run."))
            #expect(logs.contains("gh failed"))
            let broken = RecordingRunner { args in args.contains("view") ? .fail("HTTP 502\n") : GitPreflight.answer(args) ?? .ok() }
            #expect(await f.service(reader: broken).gitHub(branch: "main", in: f.repo) == .init(access: .failed, problem: "HTTP 502"))
            let silent = RecordingRunner { args in args.contains("view") ? .fail() : GitPreflight.answer(args) ?? .ok() }
            #expect(await f.service(reader: silent).gitHub(branch: "main", in: f.repo) == .init(access: .failed, problem: "gh failed."))
        }
    }

    @Test func notACheckoutIsAProblemNotAnError() async throws {
        try await withFixture { f in
            let elsewhere = f.base.appendingPathComponent("gh").path
            let info = await f.service().info(target: .project(path: elsewhere), directory: elsewhere, worktreePath: "/w", keptFor: nil)
            #expect(info.problem?.hasPrefix("fatal: not a git repository") == true)
            #expect(info.worktreePath == "/w" && info.branch == nil && info.github == .unknown)
            let logs = GitLog()
            let failing = await f.service(reader: FailingRunner(), log: logs.append).info(
                target: .project(path: f.repo), directory: f.repo, worktreePath: nil, keptFor: nil)
            #expect(failing.problem == "Git could not be run.")
            #expect(logs.contains("status failed"))
            let silent = await f.service(reader: RecordingRunner { _ in .fail() }).status(in: f.repo)
            #expect(silent == .failure(.refused("Not a git checkout.")))
        }
    }

    @Test func aRepositoryWithoutCommitsHasNoLog() async throws {
        let f = try GitFixture(commit: false)
        defer { f.cleanup() }
        let info = await f.service(gh: false).info(target: .project(path: f.repo), directory: f.repo, worktreePath: nil, keptFor: nil)
        #expect(info.commits == [] && info.branch == "main" && info.headSha == nil)
    }

    @Test func aProjectListsItsKeptWorktrees() async throws {
        try await withFixture { f in
            let service = f.service(gh: false)
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            try f.write("draft.txt", "unsaved", in: path)
            await service.sessionEnded(Self.session)
            let info = await service.info(target: .project(path: f.repo), directory: f.repo, worktreePath: nil, keptFor: f.repo)
            #expect(info.keptWorktrees == [
                KeptWorktree(sessionId: Self.session, branch: "mc/3f2a9c1b-x", path: path, changedFiles: 1, unmergedCommits: 0),
            ])
            try FileManager.default.removeItem(atPath: path)
            let gone = await service.info(target: .project(path: f.repo), directory: f.repo, worktreePath: nil, keptFor: f.repo)
            #expect(gone.keptWorktrees.map(\.changedFiles) == [0])
        }
    }

    // MARK: Two steps

    @Test func pushRunsOnlyAfterItsPreviewIsConfirmed() async throws {
        try await withFixture { f in
            let logs = GitLog()
            let head = try f.startWork()
            let service = f.service(clock: { Self.now }, log: logs.append)
            let preview = try await service.preview(.push, target: .project(path: f.repo), place: place(f)).get()
            // The previewed commit, by hash, and where it goes.
            #expect(preview.command == ["git", "push", f.origin, head + ":refs/heads/mc/work"])
            #expect(preview.destination == f.origin)
            #expect(preview.directory == f.repo && preview.expiresAt == Self.now.addingTimeInterval(120))
            #expect((try? f.git(["ls-remote", "origin"])) == "")
            let pending = try await service.redeem(preview.token).get()
            let result = try await service.execute(pending, place: place(f)).get()
            #expect(result == GitActionResult(
                action: .push, target: .project(path: f.repo), succeeded: true, message: "Pushed mc/work to origin.", url: nil))
            #expect(try f.git(["ls-remote", "origin"]) == head + "\trefs/heads/mc/work")
            #expect(try f.git(["rev-parse", "--abbrev-ref", "mc/work@{u}"]) == "origin/mc/work")
            // Single use.
            #expect(await service.redeem(preview.token) == .failure(.refused(
                "This confirmation expired or was already used: preview it again.")))
            #expect(logs.contains("push of mc/work"))
        }
    }

    @Test func aRejectedPushIsReportedNeverForced() async throws {
        try await withFixture { f in
            try f.startWork()
            try f.git(["push", "-q", "origin", "mc/work"])
            // origin moves on; the local branch diverges.
            let other = f.base.appendingPathComponent("other").path
            try f.run(["clone", "-q", "-b", "mc/work", f.origin, other])
            try f.commit("theirs", in: other)
            try f.git(["push", "-q", "origin", "mc/work"], in: other)
            try f.commit("mine", in: f.repo)
            let service = f.service()
            let preview = try await service.preview(.push, target: .project(path: f.repo), place: place(f)).get()
            let result = try await service.execute(try await service.redeem(preview.token).get(), place: place(f)).get()
            #expect(!result.succeeded)
            #expect(result.message.hasPrefix("error: failed to push some refs"))
            #expect(try f.git(["log", "-1", "--format=%s", "mc/work"], in: other) == "theirs")
            #expect(try f.git(["ls-remote", "origin", "mc/work"]).hasPrefix(try f.git(["rev-parse", "HEAD"], in: other)))
        }
    }

    @Test func createDraftPullRequestRunsGhInTheCheckout() async throws {
        try await withFixture { f in
            try f.setGh("pr-create.out", "Creating draft pull request\nhttps://github.com/o/r/pull/9\n")
            try f.startWork()
            let service = f.service()
            let preview = try await service.preview(.createDraftPR, target: .session(id: "s"), place: place(f)).get()
            // In the repository gh named at preview time, and nowhere else.
            #expect(preview.command == ["gh", "pr", "create", "--fill", "--draft", "--repo", "o/r", "--head", "mc/work"])
            #expect(preview.destination == "o/r on GitHub (not public)")
            let result = try await service.execute(try await service.redeem(preview.token).get(), place: place(f)).get()
            #expect(result == GitActionResult(
                action: .createDraftPR, target: .session(id: "s"), succeeded: true, message: "Draft pull request created.",
                url: "https://github.com/o/r/pull/9"))
            #expect(f.ghCalls.last == "\(f.repo)|pr create --fill --draft --repo o/r --head mc/work")
            try f.setGh("pr-create.out", "")
            try f.setGh("pr-create.status", "1")
            let again = try await service.preview(.createDraftPR, target: .session(id: "s"), place: place(f)).get()
            let failed = try await service.execute(try await service.redeem(again.token).get(), place: place(f)).get()
            #expect(!failed.succeeded && failed.message == "The command failed.")
        }
    }

    @Test func previewsAreRefusedWhenNothingSafeCanRun() async throws {
        try await withFixture(withGh: false) { f in
            let service = f.service(gh: false)
            #expect(await service.preview(.createDraftPR, target: .project(path: f.repo), place: place(f))
                == .failure(.refused("GitHub's gh is not installed on the host.")))
            #expect(await service.preview(.removeWorktree, target: .session(id: "s"), place: place(f))
                == .failure(.refused("This session has no worktree.")))
            let elsewhere = GitService.Place(directory: f.base.path, worktree: nil, isLive: true)
            if case .success = await service.preview(.push, target: .project(path: f.repo), place: elsewhere) {
                Issue.record("a directory that is not a checkout must not be pushable")
            }
            try f.git(["checkout", "-q", "--detach"])
            #expect(await service.preview(.push, target: .project(path: f.repo), place: place(f))
                == .failure(.refused("HEAD is detached: check out a branch first.")))
            try f.git(["checkout", "-q", "-b", "odd@name"])
            #expect(await service.preview(.push, target: .project(path: f.repo), place: place(f))
                == .failure(.refused("This branch name is not one the app will push.")))
        }
    }

    @Test func confirmingAfterTheCheckoutMovedIsRefused() async throws {
        try await withFixture { f in
            try f.startWork()
            let service = f.service()
            let preview = try await service.preview(.push, target: .project(path: f.repo), place: place(f)).get()
            let pending = try await service.redeem(preview.token).get()
            #expect(await service.execute(pending, place: nil) == .failure(.refused("The session or project is gone.")))
            let moved = GitService.Place(directory: "/elsewhere", worktree: nil, isLive: true)
            #expect(await service.execute(pending, place: moved)
                == .failure(.refused("The checkout changed since the preview: preview it again.")))
            try f.git(["checkout", "-q", "-b", "other"])
            #expect(await service.execute(pending, place: place(f))
                == .failure(.refused("The branch changed since the preview: preview it again.")))
            #expect((try? f.git(["ls-remote", "origin"])) == "")
        }
    }

    @Test func anExpiredTokenRunsNothing() async throws {
        try await withFixture { f in
            let clock = TestDate()
            try f.startWork()
            let service = f.service(clock: { clock.now })
            let preview = try await service.preview(.push, target: .project(path: f.repo), place: place(f)).get()
            clock.advance(by: GitConfirmations.lifetime)
            #expect(await service.redeem(preview.token) == .failure(.refused(
                "This confirmation expired or was already used: preview it again.")))
        }
    }

    @Test func aWriterThatCannotRunIsReported() async throws {
        try await withFixture { f in
            let logs = GitLog()
            try f.startWork()
            let service = f.service(writer: FailingRunner(), log: logs.append)
            let preview = try await service.preview(.push, target: .project(path: f.repo), place: place(f)).get()
            let result = try await service.execute(try await service.redeem(preview.token).get(), place: place(f)).get()
            #expect(!result.succeeded && result.message == "The command could not be run.")
            #expect(logs.contains("failed to run"))
        }
    }

    // MARK: Remove worktree

    @Test func aKeptWorktreeIsRemovedOnlyAfterTheSessionEndedAndWhenClean() async throws {
        try await withFixture { f in
            let service = f.service()
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            let target = GitTarget.session(id: Self.session)
            let record = try #require(service.registry.record(for: Self.session))
            let live = GitService.Place(directory: path, worktree: record, isLive: true)
            let ended = GitService.Place(directory: path, worktree: record, isLive: false)
            #expect(await service.preview(.removeWorktree, target: target, place: live)
                == .failure(.refused("End the session before removing its worktree.")))
            let preview = try await service.preview(.removeWorktree, target: target, place: ended).get()
            #expect(preview.command == ["git", "worktree", "remove", path])
            #expect(preview.directory == f.repo)
            // The session came back (or the record changed): refused.
            let pending = try await service.redeem(preview.token).get()
            #expect(await service.execute(pending, place: live)
                == .failure(.refused("The worktree is in use again or already gone.")))
            let unrelated = GitService.Place(directory: f.repo, worktree: nil, isLive: false)
            #expect(await service.execute(pending, place: unrelated)
                == .failure(.refused("The worktree is in use again or already gone.")))
            // A record whose worktree is not the one the preview showed: refused.
            let moved = WorktreeRecord(
                sessionId: record.sessionId, repoPath: record.repoPath, path: record.path + "-other", branch: record.branch,
                base: record.base, createdAt: record.createdAt, ended: true)
            let elsewhere = try await service.preview(.removeWorktree, target: target, place: ended).get()
            #expect(await service.execute(
                try await service.redeem(elsewhere.token).get(), place: GitService.Place(directory: path, worktree: moved, isLive: false))
                == .failure(.refused("The worktree is in use again or already gone.")))
            // Dirty: git refuses and says why.
            try f.write("draft.txt", "unsaved", in: path)
            let dirty = try await service.preview(.removeWorktree, target: target, place: ended).get()
            let refused = try await service.execute(try await service.redeem(dirty.token).get(), place: ended).get()
            #expect(!refused.succeeded && refused.message.hasPrefix("The worktree has uncommitted changes"))
            try FileManager.default.removeItem(atPath: path + "/draft.txt")
            let clean = try await service.preview(.removeWorktree, target: target, place: ended).get()
            let removed = try await service.execute(try await service.redeem(clean.token).get(), place: ended).get()
            #expect(removed == GitActionResult(
                action: .removeWorktree, target: target, succeeded: true,
                message: "Removed the worktree and its merged branch mc/3f2a9c1b-x.", url: nil))
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }

    @Test func defaultRunnersAreBuilt() async {
        let service = GitService(hostRoot: URL(fileURLWithPath: "/nonexistent-mc"), tools: GitTools(git: nil, gh: nil, installs: GitInstalls(known: [])))
        #expect(service.worktreePath(of: "x") == nil)
        #expect(await service.status(in: "/") == .failure(.refused("Git could not be run.")))
    }
}
