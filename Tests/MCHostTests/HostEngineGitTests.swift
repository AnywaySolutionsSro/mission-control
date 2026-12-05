import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// G9 through the engine: worktree sessions, the Git panel's requests and their targets.
@Suite(.realProcesses) struct HostEngineGitTests {
    /// A harness whose projects folder also holds `real`, a git repository with a commit and
    /// a bare origin, and whose engine runs git for real and a fake gh that is signed out.
    struct Rig {
        let h: EngineHarness
        let repo: String
        let fixture: GitFixture
        let logs = GitLog()

        init(
            respond: @escaping @Sendable ([String]) -> ProcessResult = { _ in .ok() },
            scripts: [String: AgentScript] = DriveScripts.idle, timeline: TimelineService? = nil
        ) throws {
            let fixture = try GitFixture()
            try fixture.setGh("auth-status", "1")
            self.fixture = fixture
            let logs = logs
            h = try EngineHarness(respond: respond, log: logs.append, timeline: timeline, git: { root in
                GitService(hostRoot: root, tools: GitTools(git: GitFixture.git, gh: fixture.gh, ghPrograms: GitFixture.ghPrograms, installs: GitFixture.installs), log: logs.append)
            }, alsoProjects: ["real"], review: ChangeReview(tools: GitFixture.tools()), scripts: scripts)
            repo = h.base.appendingPathComponent("projects/real").path
            try FileManager.default.moveItem(atPath: fixture.repo, toPath: repo)
        }

        func git(_ args: [String], in directory: String? = nil) throws -> String {
            try fixture.git(args, in: directory ?? repo)
        }

        func cleanup() {
            h.cleanup()
            fixture.cleanup()
        }

        /// Starts a worktree session in `real` and returns it.
        func startIsolated(prompt: String? = "fix the bug") async throws -> SessionInfo {
            let replies = await h.engine.handle(.startSession(
                projectPath: repo, prompt: prompt, permissionMode: .rules, isolation: .worktree))
            #expect(replies.isStarted)
            return try #require(try h.store.sessions().first { $0.projectPath == repo })
        }
    }

    func withRig(
        respond: @escaping @Sendable ([String]) -> ProcessResult = { _ in .ok() },
        scripts: [String: AgentScript] = DriveScripts.idle, _ body: (Rig) async throws -> Void
    ) async throws {
        let rig = try Rig(respond: respond, scripts: scripts)
        defer { rig.cleanup() }
        try await body(rig)
    }

    /// `propose_git_action` reads the project's git state and kept worktrees without `gh`.
    @Test func theSupervisorsProposalReadsGitWithoutGitHub() async throws {
        try await withRig { r in
            let engine = r.h.engine
            let panel = try #require(await engine.supervisorGit(projectPath: r.repo))
            #expect(panel.github == .signedOut)
            let state = try #require(await engine.supervisorGitState(projectPath: r.repo))
            #expect(state.github == .unknown && state.pullRequest == nil && state.problem == nil)
            #expect(state.target == .project(path: r.repo) && state.branch == panel.branch && state.keptWorktrees == panel.keptWorktrees)
            #expect(await engine.supervisorGitState(projectPath: "/nowhere") == nil)
            #expect(await SupervisorAppAccess.reading({ engine }, studio: .none).gitState(r.repo)?.github == .unknown)
            #expect(await SupervisorAppAccess.reading({ nil }, studio: .none).gitState(r.repo) == nil)
            #expect(await SupervisorAppAccess().gitState(r.repo) == nil)
        }
    }

    @Test func aWorktreeSessionRunsInItsOwnCheckout() async throws {
        try await withRig { r in
            let session = try await r.startIsolated()
            let path = try #require(await r.h.engine.git.worktreePath(of: session.id))
            #expect(path.hasPrefix(r.h.paths.root.path + "/worktrees/"))
            #expect(r.h.recorder.specs.map(\.workingDirectory.path) == [path])
            #expect(try r.git(["branch", "--show-current"], in: path) == "mc/" + session.id.prefix(8) + "-fix-the-bug")
            #expect(await r.h.engine.checkoutRoot(of: session).path == path)
            // The supervisor's worktree list names the session by this directory.
            let engine = r.h.engine
            #expect(await engine.supervisorSessionDirectory(sessionId: session.id) == path)
            #expect(await SupervisorAppAccess.reading({ engine }, studio: .none).sessionDirectory(session.id) == path)
            #expect(await engine.supervisorSessionDirectory(sessionId: "no-such-session") == nil)
            // The review shows the worktree's changes, not the project's.
            #expect(await r.h.engine.reviewRoot(of: session).path == path)
            try "draft".write(toFile: path + "/review-me.txt", atomically: true, encoding: .utf8)
            guard case .changes(let list)? = await r.h.engine.handle(.listChanges(sessionId: session.id, base: .head)).first else {
                Issue.record("no change list"); return
            }
            #expect(list.files.map(\.path) == ["review-me.txt"])
            try FileManager.default.removeItem(atPath: path + "/review-me.txt")
            // The session's Git panel reads the worktree.
            let replies = await r.h.engine.handle(.gitStatus(target: .session(id: session.id)))
            guard case .gitInfo(let info)? = replies.first else { Issue.record("no info"); return }
            #expect(info.worktreePath == path && info.branch?.hasPrefix("mc/") == true && info.github == .signedOut)
            // Ending a clean session removes its worktree and branch.
            #expect(await r.h.engine.handle(.retire(sessionId: session.id)).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: path))
            #expect(try r.git(["branch", "--format=%(refname:short)"]) == "main")
        }
    }

    /// REV2: an export is written to the project, never the worktree; one left in the
    /// worktree (by an earlier build) is moved to the project when the session ends.
    @Test func endingAWorktreeSessionKeepsEveryExport() async throws {
        let r = try Rig(timeline: DriveScripts.timeline())
        defer { r.cleanup() }
        do {
            let session = try await r.startIsolated()
            let path = try #require(await r.h.engine.git.worktreePath(of: session.id))
            let name = SessionExport.fileName(sessionId: session.id, at: r.h.clock.now)
            let reply = await r.h.engine.handle(.runCommand(sessionId: session.id, command: .export))
            #expect(reply == [.commandOutput(
                sessionId: session.id, command: .export, output: .text("Exported to .octopod/exports/\(name) in the project folder"))])
            #expect(FileManager.default.fileExists(atPath: r.repo + "/.octopod/exports/" + name))
            #expect(!FileManager.default.fileExists(atPath: path + "/.octopod"))
            #expect(try r.git(["status", "--porcelain"]) == "")
            // An older build's export in the worktree, with the same name as the new one.
            #expect(SessionExport.write("old", name: name, checkout: path) == .success(".octopod/exports/" + name))
            #expect(await r.h.engine.handle(.retire(sessionId: session.id)).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: path))
            let kept = try FileManager.default.contentsOfDirectory(atPath: r.repo + "/.octopod/exports").sorted()
            let renamed = (name as NSString).deletingPathExtension + "-2.md"
            #expect(kept == [name, renamed].sorted())
            #expect(try String(contentsOfFile: r.repo + "/.octopod/exports/" + renamed, encoding: .utf8) == "old")
            #expect(r.logs.contains("git: moved 1 exports of \(session.id) to the project's .octopod/exports"))
        }
    }

    /// Crash recovery goes back to the worktree, not the project.
    @Test func aWorktreeSessionResumesInItsWorktree() async throws {
        try await withRig { r in
            let session = try await r.startIsolated()
            let path = try #require(await r.h.engine.git.worktreePath(of: session.id))
            #expect(try r.h.store.launchRecord(sessionId: session.id)?.workingDirectory == path)
            // Interrupted by a restart (its agent is gone): its worktree stays, and the resume runs there.
            await r.h.engine.stopAgent(of: session.id)
            try r.h.store.upsert(session.with(status: .interrupted, lastActivity: session.lastActivity))
            await r.h.engine.sweepWorktrees()
            #expect(FileManager.default.fileExists(atPath: path))
            #expect(await r.h.engine.resumeInterrupted(session.id).isEmpty)
            #expect(r.h.recorder.specs.map(\.workingDirectory.path) == [path, path])
        }
    }

    @Test func aSessionWithoutIsolationRunsInTheProject() async throws {
        try await withRig { r in
            #expect(await r.h.engine.handle(.startSession(projectPath: r.repo, prompt: nil, permissionMode: .rules)).isStarted)
            let session = try #require(try r.h.store.sessions().first)
            #expect(await r.h.engine.git.worktreePath(of: session.id) == nil)
            #expect(await r.h.engine.checkoutRoot(of: session).path == r.repo)
            #expect(r.h.recorder.specs.map(\.workingDirectory.path) == [r.repo])
        }
    }

    @Test func aWorktreeThatCannotBeMadeStopsTheStart() async throws {
        try await withRig { r in
            // `demo` is not a real repository: it has no commit to branch from.
            let replies = await r.h.engine.handle(.startSession(
                projectPath: r.h.projectPath, prompt: nil, permissionMode: .rules, isolation: .worktree))
            #expect(replies.map(\.errorText) == ["could not start session: the project has no commit to branch from"])
            let sessions = try r.h.store.sessions()
            #expect(sessions.isEmpty)
            #expect(r.h.recorder.specs.isEmpty)
        }
    }

    @Test func anAgentThatCannotStartDiscardsTheNewWorktree() async throws {
        let dying = AgentScript(steps: [.expectAny(capture: [:]), .exit(1, stderr: "boom")])
        try await withRig(scripts: ["claude": dying]) { r in
            let replies = await r.h.engine.handle(.startSession(
                projectPath: r.repo, prompt: nil, permissionMode: .rules, isolation: .worktree))
            #expect(replies.isStartFailure())
            #expect(await r.h.engine.git.registry.all.isEmpty)
            let worktrees = try r.git(["worktree", "list", "--porcelain"])
            #expect(worktrees.components(separatedBy: "worktree ").count == 2)
            let branches = try r.git(["branch", "--format=%(refname:short)"])
            #expect(branches == "main")
        }
    }

    @Test func aWorktreeWithWorkIsKeptAndRemovedOnlyOnConfirmation() async throws {
        try await withRig { r in
            let session = try await r.startIsolated()
            let path = try #require(await r.h.engine.git.worktreePath(of: session.id))
            try "draft".write(toFile: path + "/draft.txt", atomically: true, encoding: .utf8)
            _ = await r.h.engine.handle(.retire(sessionId: session.id))
            #expect(FileManager.default.fileExists(atPath: path + "/draft.txt"))
            // The project's panel lists it.
            guard case .gitInfo(let info)? = await r.h.engine.handle(.gitStatus(target: .project(path: r.repo))).first else {
                Issue.record("no info"); return
            }
            #expect(info.keptWorktrees.map(\.sessionId) == [session.id])
            #expect(info.keptWorktrees.first?.changedFiles == 1)
            // The ended session's target still resolves to its kept worktree.
            guard case .gitInfo(let kept)? = await r.h.engine.handle(.gitStatus(target: .session(id: session.id))).first else {
                Issue.record("no info"); return
            }
            #expect(kept.worktreePath == path)
            try FileManager.default.removeItem(atPath: path + "/draft.txt")
            let target = GitTarget.session(id: session.id)
            guard case .gitActionPreview(let preview)? = await r.h.engine.handle(.previewGitAction(target: target, action: .removeWorktree)).first
            else { Issue.record("no preview"); return }
            #expect(preview.command == ["git", "worktree", "remove", path])
            #expect(FileManager.default.fileExists(atPath: path))
            let replies = await r.h.engine.handle(.confirmGitAction(token: preview.token))
            #expect(replies.first == .gitActionResult(GitActionResult(
                action: .removeWorktree, target: target, succeeded: true,
                message: "Removed the worktree and its merged branch mc/\(session.id.prefix(8))-fix-the-bug.",
                url: nil)))
            // Then the project's panel, without the worktree.
            guard case .gitInfo(let after)? = replies.last else { Issue.record("no refresh"); return }
            #expect(after.target == .project(path: r.repo) && after.keptWorktrees.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: path))
            #expect(await r.h.engine.handle(.gitStatus(target: target)) == [.error("unknown session")])
        }
    }

    @Test func pushGoesThroughPreviewAndConfirmation() async throws {
        try await withRig { r in
            let target = GitTarget.project(path: r.repo)
            // The default branch is never published.
            #expect(await r.h.engine.handle(.previewGitAction(target: target, action: .push))
                == [.error(GitService.defaultBranchRefusal)])
            let head = try r.fixture.startWork(in: r.repo)
            guard case .gitActionPreview(let preview)? = await r.h.engine.handle(.previewGitAction(target: target, action: .push)).first
            else { Issue.record("no preview"); return }
            #expect(preview.command == ["git", "push", r.fixture.origin, head + ":refs/heads/mc/work"] && preview.directory == r.repo)
            #expect(preview.destination == r.fixture.origin)
            let remote = try r.git(["ls-remote", "origin"])
            #expect(remote == "")
            let replies = await r.h.engine.handle(.confirmGitAction(token: preview.token))
            #expect(replies.first == .gitActionResult(GitActionResult(
                action: .push, target: target, succeeded: true, message: "Pushed mc/work to origin.", url: nil)))
            guard case .gitInfo(let info)? = replies.last else { Issue.record("no refresh"); return }
            #expect(info.upstream == "origin/mc/work")
            #expect(await r.h.engine.handle(.confirmGitAction(token: preview.token))
                == [.error("This confirmation expired or was already used: preview it again.")])
            #expect(await r.h.engine.handle(.previewGitAction(target: target, action: .createDraftPR))
                .first.map { if case .gitActionPreview = $0 { true } else { false } } == true)
        }
    }

    @Test func aConfirmationWhoseTargetVanishedIsRefused() async throws {
        try await withRig { r in
            try r.fixture.startWork(in: r.repo)
            let target = GitTarget.project(path: r.repo)
            guard case .gitActionPreview(let preview)? = await r.h.engine.handle(.previewGitAction(target: target, action: .push)).first
            else { Issue.record("no preview"); return }
            try FileManager.default.moveItem(atPath: r.repo, toPath: r.repo + "-moved")
            #expect(await r.h.engine.handle(.confirmGitAction(token: preview.token)) == [.error("The session or project is gone.")])
        }
    }

    @Test func targetsMustBeKnown() async throws {
        try await withRig { r in
            let engine = r.h.engine
            #expect(await engine.handle(.gitStatus(target: .session(id: "nope"))) == [.error("unknown session")])
            #expect(await engine.handle(.gitStatus(target: .project(path: "/etc"))) == [.error("unknown project")])
            // P1: a repository the source only suggests is no project.
            let suggested = try r.h.makeFolder("projects/suggested", git: true)
            #expect(await engine.handle(.gitStatus(target: .project(path: suggested))) == [.error("unknown project")])
            #expect(await engine.handle(.previewGitAction(target: .project(path: r.repo + "/../real"), action: .push))
                == [.error("unknown project")])
            #expect(await engine.handle(.previewGitAction(target: .session(id: "nope"), action: .push)) == [.error("unknown session")])
            #expect(await engine.handle(.previewGitAction(target: .project(path: r.repo), action: .removeWorktree))
                == [.error("This session has no worktree.")])
            // A known session without a worktree reads its project.
            try r.h.addSession(id: "s-1")
            guard case .gitInfo(let info)? = await engine.handle(.gitStatus(target: .session(id: "s-1"))).first else {
                Issue.record("no info"); return
            }
            #expect(info.problem != nil && info.worktreePath == nil)
            try FileManager.default.removeItem(at: r.h.base.appendingPathComponent("projects"))
            #expect(await engine.handle(.gitStatus(target: .project(path: r.repo))) == [.error("unknown project")])
            try r.h.store.rawDatabase.execute("DROP TABLE sessions")
            #expect(await engine.handle(.gitStatus(target: .session(id: "s-1"))) == [.error("store failure")])
            await engine.sweepWorktrees()
            #expect(r.logs.contains("not sweeping worktrees"))
        }
    }

    @Test func maintenanceSweepsWorktreesOfGoneSessions() async throws {
        try await withRig { r in
            let gone = "cccccccc-0000-4000-8000-000000000003"
            let path = try await r.h.engine.git.createWorktree(sessionId: gone, repoPath: r.repo, title: "x")
            await r.h.engine.git.forgetStarted(gone)
            let engine = r.h.engine
            let task = Task { await engine.maintain(every: .milliseconds(5)) }
            try await Task.sleep(for: .milliseconds(30))
            #expect(FileManager.default.fileExists(atPath: path))
            r.h.clock.advance(by: HostEngine.worktreeSweepInterval)
            #expect(await eventually { !FileManager.default.fileExists(atPath: path) })
            task.cancel()
            await task.value
        }
    }

    @Test func startSweepsToo() async throws {
        try await withRig { r in
            let gone = "dddddddd-0000-4000-8000-000000000004"
            let path = try await r.h.engine.git.createWorktree(sessionId: gone, repoPath: r.repo, title: "x")
            await r.h.engine.git.forgetStarted(gone)
            try await r.h.engine.start()
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }
}
