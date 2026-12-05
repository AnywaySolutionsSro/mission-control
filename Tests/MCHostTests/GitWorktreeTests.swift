import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// G9: a session's worktree is made, kept while it holds work, and removed only when clean.
@Suite(.realProcesses) struct GitWorktreeTests {
    func withFixture(withGh: Bool = true, commit: Bool = true, _ body: (GitFixture) async throws -> Void) async throws {
        let fixture = try GitFixture(withGh: withGh, commit: commit)
        defer { fixture.cleanup() }
        try await body(fixture)
    }

    static let session = "3f2a9c1b-1111-4222-8333-444455556666"

    @Test func aWorktreeIsMadeOutsideTheRepositoryOnANewBranch() async throws {
        try await withFixture { f in
            let service = f.service()
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "Fix the bug")
            let key = WorktreeRegistry.repoKey(f.repo)
            #expect(path == f.hostRoot.path + "/worktrees/\(key)/\(Self.session)")
            #expect(!path.hasPrefix(f.repo))
            #expect(service.worktreePath(of: Self.session) == path)
            #expect(try f.git(["branch", "--show-current"], in: path) == "mc/3f2a9c1b-fix-the-bug")
            #expect(try f.git(["status", "--porcelain"]) == "")
            let record = try #require(service.registry.record(for: Self.session))
            #expect(record.base == (try f.git(["rev-parse", "HEAD"])))
            #expect(!record.ended)
            // The registry survives a restart.
            #expect(f.service().registry.record(for: Self.session) == record)
            var info = stat()
            #expect(lstat(f.hostRoot.path + "/worktrees/\(key)", &info) == 0 && info.st_mode & 0o777 == 0o700)
        }
    }

    @Test func aCleanWorktreeGoesWhenItsSessionEnds() async throws {
        try await withFixture { f in
            let logs = GitLog()
            let service = f.service(log: logs.append)
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            try f.write("ignored.o", "build output", in: path)
            try f.write(".gitignore", "*.o\n", in: path)
            try f.git(["add", ".gitignore"], in: path)
            try f.git(["commit", "-q", "-m", "Ignore"], in: path)
            // Merged into the project: nothing unmerged is left.
            try f.git(["merge", "-q", "--ff-only", "mc/3f2a9c1b-x"])
            await service.sessionEnded(Self.session)
            #expect(!FileManager.default.fileExists(atPath: path))
            #expect(service.registry.record(for: Self.session) == nil)
            #expect(try f.branches() == ["main"])
            #expect(logs.contains("and its merged branch"))
            await service.sessionEnded(Self.session)
        }
    }

    /// REV2: an export git ignores goes to the project before the worktree; one that cannot
    /// keeps the worktree.
    @Test func exportsLeaveTheWorktreeBeforeItGoes() async throws {
        try await withFixture { f in
            let logs = GitLog()
            let service = f.service(log: logs.append)
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            #expect(SessionExport.write("kept", name: "a.md", checkout: path) == .success(".octopod/exports/a.md"))
            try FileManager.default.createDirectory(atPath: path + "/.octopod/exports/sub", withIntermediateDirectories: true)
            await service.sessionEnded(Self.session)
            let record = try #require(service.registry.record(for: Self.session))
            // The plain file is already safe in the project; the folder keeps the worktree.
            #expect(record.ended && FileManager.default.fileExists(atPath: path + "/.octopod/exports/sub"))
            #expect(try String(contentsOfFile: f.repo + "/.octopod/exports/a.md", encoding: .utf8) == "kept")
            #expect(logs.contains("its exports could not be moved to the project"))
            #expect(await service.removeIfClean(record) == .failure(.refused(GitService.exportsRefusal)))
            try FileManager.default.removeItem(atPath: path + "/.octopod/exports/sub")
            #expect(await service.removeIfClean(record) == .success("Removed the worktree and its merged branch mc/3f2a9c1b-x."))
            #expect(!FileManager.default.fileExists(atPath: path))
            #expect(try String(contentsOfFile: f.repo + "/.octopod/exports/a.md", encoding: .utf8) == "kept")
            #expect(try f.git(["status", "--porcelain"]) == "")
        }
    }

    @Test func aDirtyWorktreeIsKeptUntilTheUserRemovesIt() async throws {
        try await withFixture { f in
            let service = f.service()
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            try f.write("draft.txt", "unsaved", in: path)
            await service.sessionEnded(Self.session)
            #expect(FileManager.default.fileExists(atPath: path + "/draft.txt"))
            #expect(service.registry.record(for: Self.session)?.ended == true)
            // Settling again changes nothing; a sweep keeps it too.
            await service.sweep(live: [])
            #expect(service.registry.record(for: Self.session)?.ended == true)
            let removal = await service.removeIfClean(try #require(service.registry.record(for: Self.session)))
            #expect(removal == .failure(.refused("The worktree has uncommitted changes: commit or discard them in it first.")))
            #expect(FileManager.default.fileExists(atPath: path + "/draft.txt"))
        }
    }

    @Test func unmergedCommitsKeepTheWorktreeAndItsBranch() async throws {
        try await withFixture { f in
            let service = f.service()
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            try f.commit("work", in: path)
            await service.sessionEnded(Self.session)
            let record = try #require(service.registry.record(for: Self.session))
            #expect(record.ended)
            #expect(await service.pendingWork(record) == .init(changed: 0, unmerged: 1))
            // Removing it explicitly keeps the unmerged branch.
            #expect(await service.removeIfClean(record) == .success("Removed the worktree; branch mc/3f2a9c1b-x is kept."))
            #expect(try f.branches().contains("mc/3f2a9c1b-x"))
        }
    }

    @Test func aSweepSettlesSessionsThatAreGoneAndSparesLiveOnes() async throws {
        try await withFixture { f in
            let service = f.service()
            let live = "aaaaaaaa-0000-4000-8000-000000000001"
            let gone = "bbbbbbbb-0000-4000-8000-000000000002"
            let livePath = try await service.createWorktree(sessionId: live, repoPath: f.repo, title: "a")
            let gonePath = try await service.createWorktree(sessionId: gone, repoPath: f.repo, title: "b")
            // Started by this run and not ended: a sweep that read the live sessions too
            // early never takes them.
            await service.sweep(live: [])
            #expect(FileManager.default.fileExists(atPath: gonePath))
            // After a restart only the store's live sessions count.
            let restarted = f.service()
            await restarted.sweep(live: [live])
            #expect(FileManager.default.fileExists(atPath: livePath))
            #expect(!FileManager.default.fileExists(atPath: gonePath))
            #expect(restarted.registry.all.map(\.sessionId) == [live])
        }
    }

    @Test func aWorktreeDeletedByHandIsForgotten() async throws {
        try await withFixture { f in
            let service = f.service()
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            try FileManager.default.removeItem(atPath: path)
            await service.sessionEnded(Self.session)
            let record = try #require(service.registry.record(for: Self.session))
            #expect(await service.pendingWork(record) == nil)
            #expect(await service.removeIfClean(record) == .success("The worktree was already gone; branch mc/3f2a9c1b-x is kept."))
            #expect(service.registry.record(for: Self.session) == nil)
        }
    }

    @Test func aFailedStartDiscardsTheFreshWorktree() async throws {
        try await withFixture { f in
            let service = f.service()
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            await service.discardWorktree(of: Self.session)
            await service.discardWorktree(of: Self.session)
            #expect(!FileManager.default.fileExists(atPath: path))
            #expect(try f.branches() == ["main"])
        }
    }

    // MARK: Refusals

    @Test func noWorktreeWithoutACommitOrAValidSession() async throws {
        try await withFixture(commit: false) { f in
            let service = f.service()
            await #expect(throws: GitServiceError.refused("the project has no commit to branch from")) {
                try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            }
            await #expect(throws: GitServiceError.refused("could not prepare the worktree folder")) {
                try await service.createWorktree(sessionId: "../escape", repoPath: f.repo, title: "x")
            }
            await #expect(throws: GitServiceError.refused("could not read the project's HEAD")) {
                try await f.service(reader: FailingRunner()).createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            }
        }
    }

    @Test func gitFailuresWhileCreatingAreReported() async throws {
        try await withFixture { f in
            await #expect(throws: GitServiceError.refused("could not create the worktree")) {
                try await f.service(writer: FailingRunner()).createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            }
            // The branch already exists.
            try f.git(["branch", "mc/3f2a9c1b-x"])
            await #expect(throws: GitServiceError.refused(
                "could not create the worktree: fatal: a branch named 'mc/3f2a9c1b-x' already exists")) {
                try await f.service().createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            }
        }
    }

    @Test func aWorktreeThatCannotBeRecordedIsRemovedAgain() async throws {
        try await withFixture { f in
            let logs = GitLog()
            let service = f.service(log: logs.append)
            try HostPaths.secureDirectory(f.hostRoot.appendingPathComponent("worktrees").path)
            let registry = f.hostRoot.appendingPathComponent("worktrees/registry.json")
            try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: false)
            await #expect(throws: GitServiceError.refused("could not record the worktree")) {
                try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            }
            #expect(try f.branches() == ["main"])
            #expect(logs.contains("could not remember"))
        }
    }

    @Test func registryWriteFailuresAreLoggedNotFatal() async throws {
        try await withFixture { f in
            let logs = GitLog()
            let service = f.service(log: logs.append)
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            try f.write("draft.txt", "unsaved", in: path)
            let registry = f.hostRoot.appendingPathComponent("worktrees/registry.json")
            try FileManager.default.removeItem(at: registry)
            try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
            await service.sessionEnded(Self.session)
            #expect(logs.contains("could not mark"))
            try FileManager.default.removeItem(atPath: path + "/draft.txt")
            await service.sessionEnded(Self.session)
            #expect(logs.contains("could not forget"))
        }
    }

    @Test func removalFailuresKeepTheWorktree() async throws {
        try await withFixture { f in
            let service = f.service()
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            let record = try #require(service.registry.record(for: Self.session))
            #expect(await f.service(writer: FailingRunner()).removeIfClean(record) == .failure(.refused("Git could not be run.")))
            let refusing = RecordingRunner { _ in .fail() }
            #expect(await f.service(writer: refusing).removeIfClean(record) == .failure(.refused("git worktree remove failed.")))
            #expect(FileManager.default.fileExists(atPath: path))
        }
    }

    @Test func pendingWorkNeedsBothAnswers() async throws {
        try await withFixture { f in
            let service = f.service()
            _ = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "x")
            let record = try #require(service.registry.record(for: Self.session))
            // Status works (real git), the count does not.
            let countFails = RecordingRunner { args in
                args.contains("rev-list") ? .fail() : try SystemProcessRunner().runSync(args)
            }
            #expect(await f.service(reader: countFails).pendingWork(record) == nil)
            let countGarbage = RecordingRunner { args in
                args.contains("rev-list") ? .ok("many") : try SystemProcessRunner().runSync(args)
            }
            #expect(await f.service(reader: countGarbage).pendingWork(record) == nil)
            let countThrows = RecordingRunner { args in
                if args.contains("rev-list") { throw ProcessRunnerError.timedOut }
                return try SystemProcessRunner().runSync(args)
            }
            #expect(await f.service(reader: countThrows).pendingWork(record) == nil)
        }
    }
}

extension SystemProcessRunner {
    /// Runs `/usr/bin/env <args>` (or the sandbox around it, when `args` are its own)
    /// synchronously, for runners that pass some calls through.
    func runSync(_ args: [String]) throws -> ProcessResult {
        let process = Process()
        process.executableURL = args.first == "-p" ? GitHardening.sandbox : GitHardening.env
        process.arguments = args
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProcessResult(status: process.terminationStatus, stdout: data, stderr: errors)
    }
}
