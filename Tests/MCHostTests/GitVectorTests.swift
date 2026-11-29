import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// GH1: a repository an agent has written (its config, the files its config includes, its
/// attributes, its hooks, and the hooks of a destination on this Mac) names a program for
/// everything git can be made to start. Every git operation the host performs is then run
/// against it with the real git: the program never runs, and the answers are still right.
struct GitVectorTests {
    static let session = "3f2a9c1b-1111-4222-8333-444455556666"
    static let hooks = [
        "pre-push", "post-checkout", "reference-transaction", "post-index-change", "pre-auto-gc", "pre-receive", "update",
        "post-receive", "post-update", "pre-commit", "post-commit",
    ]

    /// A fixture whose repository runs `program` (which appends to `marker`) wherever it can.
    struct Planted {
        let f: GitFixture
        let marker: String
        let program: String

        var ran: String? { try? String(contentsOfFile: marker, encoding: .utf8) }
        func forget() { try? FileManager.default.removeItem(atPath: marker) }
        var runner: GitRunner { GitRunner(runner: SystemProcessRunner(timeout: .seconds(30)), tools: GitTools(git: GitFixture.git, gh: f.gh)) }
        var hardened: HardenedGit { HardenedGit(runner: SystemProcessRunner(timeout: .seconds(30)), git: GitFixture.git) }
    }

    func withPlanted(_ body: (Planted) async throws -> Void) async throws {
        let f = try GitFixture()
        defer { f.cleanup() }
        try await body(try plant(f))
    }

    func executable(_ path: String, _ script: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    func plant(_ f: GitFixture) throws -> Planted {
        let marker = f.base.appendingPathComponent("program-ran").path
        let program = f.base.appendingPathComponent("bin/program").path
        let script = "#!/bin/sh\necho \"$0 $*\" >> '\(marker)'\nexit 0\n"
        try executable(program, script)
        for hook in Self.hooks {
            try executable(f.base.appendingPathComponent("hooks/" + hook).path, script)
            try executable(f.origin + "/hooks/" + hook, script)
        }
        // Tracked files that attributes hand to a filter and a diff driver, committed on the
        // branch the host may publish, before the config that makes them run a program.
        try f.write(".gitattributes", "*.txt filter=ev diff=ev\n*.cfg filter=inc\n")
        try f.write("a.txt", "one\n")
        try f.write("b.cfg", "k=1\n")
        try f.git(["add", "."])
        try f.git(["commit", "-q", "-m", "Tracked"])
        try f.git(["checkout", "-q", "-b", GitFixture.workBranch])
        try f.write("attributes", "README.md filter=proc diff=ev\n", in: f.repo + "/.git/info")
        try f.write("extra.config", "[filter \"inc\"]\n\tclean = \(program)\n\tsmudge = \(program)\n", in: f.base.path)
        let settings = [
            "core.fsmonitor": program, "core.hooksPath": f.base.appendingPathComponent("hooks").path,
            "core.sshCommand": program, "core.pager": program, "pager.log": program, "pager.diff": program,
            "pager.status": program, "core.editor": program, "sequence.editor": program, "core.askPass": program,
            "core.gitProxy": program, "core.alternateRefsCommand": program, "credential.helper": program,
            "gpg.program": program, "gpg.ssh.defaultKeyCommand": program, "log.showSignature": "true",
            "diff.external": program, "diff.ev.textconv": program, "diff.ev.command": program,
            "filter.ev.clean": program, "filter.ev.smudge": program, "filter.ev.required": "true",
            "filter.proc.process": program, "filter.proc.required": "true",
            "alias.status": "!" + program, "alias.log": "!" + program, "alias.diff": "!" + program,
            "remote.origin.receivepack": program, "remote.origin.uploadpack": program,
            "uploadpack.packObjectsHook": program, "include.path": f.base.appendingPathComponent("extra.config").path,
        ]
        for (key, value) in settings { try f.git(["config", key, value]) }
        // Same sizes as committed: only reading the files (through the filter) shows the change.
        try f.write("a.txt", "two\n")
        try f.write("b.cfg", "k=2\n")
        try f.write("README.md", "HELLO\n")
        return Planted(f: f, marker: marker, program: program)
    }

    func place(_ f: GitFixture) -> GitService.Place { GitService.Place(directory: f.repo, worktree: nil, isLive: true) }

    // MARK: - Every operation

    @Test func theVectorsAreLive() async throws {
        try await withPlanted { p in
            // git as an agent or the user would run it: the planted program runs.
            _ = try? p.f.git(["status", "--porcelain"])
            #expect(p.ran?.contains("program") == true)
            p.forget()
            _ = try? p.f.git(["diff"])
            #expect(p.ran?.contains("program") == true)
            p.forget()
            _ = try? p.f.git(["push", "-q", p.f.origin, "HEAD:refs/heads/control"])
            #expect(p.ran?.contains("hooks/") == true)
        }
    }

    @Test func thePanelAndTheReviewRunNoProgramAndStillReadTheRepository() async throws {
        try await withPlanted { p in
            let f = p.f
            let info = await f.service().info(target: .project(path: f.repo), directory: f.repo, worktreePath: nil, keptFor: f.repo)
            #expect(info.problem == nil)
            #expect(info.branch == GitFixture.workBranch)
            #expect(info.changedFiles == 3)
            #expect(info.commits.map(\.subject) == ["Tracked", "First"])
            #expect(info.github == .available)

            let review = ChangeReview(git: GitFixture.git)
            let root = URL(fileURLWithPath: f.repo)
            let listing = try await review.changes(root: root, base: .head, startCommit: nil)
            #expect(Set(listing.files.map(\.path)) == ["README.md", "a.txt", "b.cfg"])
            let diff = try await review.fileDiff(
                sessionId: "s", root: root, path: "a.txt", base: .head, startCommit: nil,
                reader: ReviewFileReader(home: f.base.path))
            #expect(diff.hunks.flatMap(\.lines).map(\.text) == ["one", "two"])
            let head = try #require(await review.head(root: root))
            #expect(try await review.changes(root: root, base: .sessionStart, startCommit: head).files.count == 3)
            await #expect(throws: ReviewError.noUpstream) { try await review.changes(root: root, base: .upstream, startCommit: nil) }

            let runner = SystemProcessRunner(timeout: .seconds(30))
            let artifacts = await ArtifactLister(runner: runner, home: f.base.path, maxBytes: 1 << 20).list(project: f.repo, pins: [])
            #expect(artifacts.map(\.relativePath).contains("a.txt"))
            let context = await ProjectContextGatherer(runner: runner).gather(repo: root, sessions: [], timeline: [])
            #expect(context.branch == GitFixture.workBranch)
            #expect(context.commits.count == 2)
            #expect(p.ran == nil)
        }
    }

    @Test func aSessionsWorktreeIsMadeReadAndRemovedWithoutRunningAProgram() async throws {
        try await withPlanted { p in
            let f = p.f
            let service = f.service()
            let path = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "Work")
            // Checked out as committed: no smudge filter, no post-checkout hook.
            #expect(try String(contentsOfFile: path + "/a.txt", encoding: .utf8) == "one\n")
            let record = try #require(service.registry.record(for: Self.session))
            #expect(await service.pendingWork(record) == GitService.PendingWork(changed: 0, unmerged: 0))
            let worktreeInfo = await service.info(target: .project(path: path), directory: path, worktreePath: path, keptFor: nil)
            #expect(worktreeInfo.problem == nil && worktreeInfo.changedFiles == 0)

            let scope = DiskScope(home: f.base.path, projects: [f.repo], appSupport: f.hostRoot.path, scratchRoot: f.base.path + "/scratch")
            let scanner = LeftoverScanner(
                git: p.runner, scope: scope, liveDirectories: [], now: Date().addingTimeInterval(30 * 86_400), deadline: .distantFuture)
            let found = await scanner.scan(projects: [f.repo]).found
            #expect(found.contains { $0.item.path == path && $0.item.isSafe })

            #expect(await service.removeIfClean(record) == .success("Removed the worktree and its merged branch \(record.branch)."))
            #expect(!FileManager.default.fileExists(atPath: path))

            // Housekeeping removes one the same way.
            let second = try await service.createWorktree(sessionId: "9" + Self.session.dropFirst(), repoPath: f.repo, title: "More")
            let leftover = try #require(await scanner.scan(projects: [f.repo]).found.first { $0.item.path == second })
            #expect(await LeftoverCleaner(git: p.runner, trash: { _ in false }).remove(leftover) == nil)
            #expect(!FileManager.default.fileExists(atPath: second))
            #expect(p.ran == nil)
        }
    }

    @Test func aPushToARepositoryOnThisMacRunsNoHookOnEitherSide() async throws {
        try await withPlanted { p in
            let f = p.f
            let service = f.service()
            let head = try f.git(["rev-parse", "HEAD"])
            let preview = try await service.preview(.push, target: .project(path: f.repo), place: place(f)).get()
            #expect(preview.command == ["git", "push", f.origin, head + ":refs/heads/" + GitFixture.workBranch])
            let result = try await service.execute(try await service.redeem(preview.token).get(), place: place(f)).get()
            #expect(result.succeeded, "\(result.message)")
            #expect(try f.run(["--git-dir", f.origin, "rev-parse", "refs/heads/" + GitFixture.workBranch]) == head)
            #expect(try f.git(["rev-parse", "--abbrev-ref", "@{upstream}"]) == "origin/" + GitFixture.workBranch)
            #expect(p.ran == nil)
        }
    }

    @Test func gitsStartedByGhRunNoProgramEither() async throws {
        try await withPlanted { p in
            let f = p.f
            // A gh that, like the real one, runs git in the checkout it is started in.
            let installed = try String(contentsOf: f.gh, encoding: .utf8)
            let probing = installed.replacingOccurrences(
                of: "#!/bin/sh\n",
                with: "#!/bin/sh\n/usr/bin/git status --porcelain > '\(f.ghDir.path)/status.out' 2>&1\n/usr/bin/git log -1 > /dev/null 2>&1\n")
            try executable(f.gh.path, probing)
            let facts = await f.service().gitHub(branch: GitFixture.workBranch, in: f.repo)
            #expect(facts.access == .available)
            // Its git read this checkout (three files changed) with the filters emptied.
            let status = try String(contentsOfFile: f.ghDir.path + "/status.out", encoding: .utf8)
            #expect(status.split(separator: "\n").count == 3, "\(status)")
            #expect(p.ran == nil)
        }
    }

    // MARK: - Reading outside the repository

    @Test func aWorkTreeNamedByTheConfigIsNotRead() async throws {
        try await withPlanted { p in
            let f = p.f
            let elsewhere = f.base.appendingPathComponent("elsewhere").path
            try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
            try f.write("secret.txt", "secret\n", in: elsewhere)
            try f.git(["config", "--unset", "core.fsmonitor"])
            try f.git(["config", "core.worktree", elsewhere])
            // Live: git's own status now reads the other folder.
            #expect(try f.run(["-c", "core.hooksPath=/dev/null", "-C", f.repo, "status", "--porcelain"]).contains("secret.txt"))
            p.forget()

            let status = try await f.service().status(in: f.repo).get()
            #expect(status.changedFiles == 3)
            let listing = try await ChangeReview(git: GitFixture.git).changes(root: URL(fileURLWithPath: f.repo), base: .head, startCommit: nil)
            #expect(Set(listing.files.map(\.path)) == ["README.md", "a.txt", "b.cfg"])
            let pinned = try await p.hardened.run(["rev-parse", "--show-toplevel"], in: f.repo)
            #expect(pinned.stdoutText == f.repo + "\n")
            #expect(p.ran == nil)
        }
    }

    @Test func filesOutsideTheRepositoryAreNeverCompared() async throws {
        try await withPlanted { p in
            let f = p.f
            let outside = f.base.appendingPathComponent("outside.txt").path
            try f.write("outside.txt", "secret-outside\n", in: f.base.path)
            // Live: git compares two files outside any repository when asked like this.
            #expect((try? f.run(["-C", f.repo, "-c", "diff.external=", "diff", "--no-ext-diff", "--", outside, "/dev/null"])) == nil)
            p.forget()
            let head = try f.git(["rev-parse", "HEAD"])
            for command in [
                ["diff", "--", outside, "/dev/null"], ["diff", outside, "/dev/null"], ["diff", "--", "../outside.txt", "a.txt"],
                ["diff", "../outside.txt", "a.txt"], ["diff", "--no-index", "--", "a.txt", "b.cfg"], ["log", "--", outside],
                ["diff", "--output=" + f.base.path + "/written", head], ["ls-files", "--", "/etc"], ["diff", "a.txt", "README.md"],
            ] {
                await #expect(throws: GitToolError.self, "\(command)") { try await p.hardened.run(command, in: f.repo) }
            }
            #expect(!FileManager.default.fileExists(atPath: f.base.path + "/written"))
            #expect(p.ran == nil)
        }
    }

    /// A library added as the submodule `library` with a git that runs nothing planted;
    /// returns the submodule's own git directory.
    func addSubmodule(_ p: Planted) throws -> String {
        let f = p.f
        let source = f.base.appendingPathComponent("library").path
        try f.run(["init", "-q", "-b", "main", source])
        for text in ["one\n", "two\n"] {
            try f.write("lib.dat", text, in: source)
            try f.git(["add", "."], in: source)
            try f.git(["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "-m", "Library"], in: source)
        }
        try f.run(Self.quiet + ["-C", f.repo, "submodule", "--quiet", "add", source, "library"])
        return f.repo + "/.git/modules/library"
    }

    /// Options for the test's own git: nothing of the planted config runs.
    static let quiet = [
        "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "protocol.file.allow=always",
        "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "filter.ev.clean=", "-c", "filter.inc.clean=",
        "-c", "filter.proc.process=", "-c", "filter.proc.required=false", "-c", "filter.ev.required=false",
    ]

    @Test func aSubmodulesOwnFilterDoesNotRun() async throws {
        try await withPlanted { p in
            let f = p.f
            let module = try addSubmodule(p)
            try f.run(["--git-dir", module, "config", "filter.sub.clean", p.program])
            try f.write("attributes", "*.dat filter=sub\n", in: module + "/info")
            try f.write("lib.dat", "TWO\n", in: f.repo + "/library")
            p.forget()
            // Live: the status git runs inside the submodule starts its filter.
            _ = try? f.run(Self.quiet + ["-C", f.repo, "status", "--porcelain"])
            #expect(p.ran?.contains("program") == true)
            p.forget()

            let status = try await f.service().status(in: f.repo).get()
            #expect(status.changedFiles >= 3)
            _ = try await ChangeReview(git: GitFixture.git).changes(root: URL(fileURLWithPath: f.repo), base: .head, startCommit: nil)
            #expect(p.ran == nil)
            // What changed inside the submodule is not looked at; that it now sits at another
            // commit still shows.
            let inside = try await p.hardened.run(["status", "--porcelain"], in: f.repo)
            #expect(!inside.stdoutText.contains(" M library"))
            try f.run(Self.quiet + ["-c", "filter.sub.clean=", "-C", f.repo + "/library", "checkout", "-q", "-f", "--detach", "HEAD~1"])
            p.forget()
            let moved = try await p.hardened.run(["status", "--porcelain"], in: f.repo)
            #expect(moved.stdoutText.contains("library"), "\(moved.stdoutText)")
            #expect(p.ran == nil)
        }
    }

    /// S0 re-review: `diff.submodule=diff` makes a diff start a git inside the submodule,
    /// which obeys the submodule's own config and none of the options of the outer command.
    @Test func aDiffNeverStartsAGitInsideASubmodule() async throws {
        try await withPlanted { p in
            let f = p.f
            let module = try addSubmodule(p)
            // Two commits that move the submodule, a config that asks for its diff inline,
            // and a submodule whose own config names an external diff and a textconv.
            try f.run(Self.quiet + ["-C", f.repo, "commit", "-q", "-m", "Add library"])
            try f.run(Self.quiet + ["-C", f.repo + "/library", "checkout", "-q", "HEAD~1"])
            try f.run(Self.quiet + ["-C", f.repo, "commit", "-q", "-m", "Move library", "library"])
            try f.git(["config", "diff.submodule", "diff"])
            try f.run(["--git-dir", module, "config", "diff.external", p.program])
            try f.run(["--git-dir", module, "config", "diff.lib.textconv", p.program])
            try f.write("attributes", "*.dat diff=lib\n", in: module + "/info")
            let head = try f.git(["rev-parse", "HEAD"])
            let before = try f.git(["rev-parse", "HEAD~1"])
            p.forget()
            // Live: even with the outer command's own options, the inner git runs the program.
            _ = try? f.run(Self.quiet + ["-C", f.repo, "diff", "--no-ext-diff", "--no-textconv", before, head])
            #expect(p.ran?.contains("program") == true)
            p.forget()

            for command in [["diff", before, head], ["show", head], ["log", "-p", "-n", "2"], ["log", "--stat", "-n", "2"]] {
                let result = try await p.hardened.run(command, in: f.repo)
                #expect(result.status == 0, "\(command): \(result.stderrText)")
            }
            let review = ChangeReview(git: GitFixture.git)
            _ = try await review.changes(root: URL(fileURLWithPath: f.repo), base: .sessionStart, startCommit: before)
            #expect(p.ran == nil)
        }
    }

    /// S0 re-review: `<root>^@` names no commit at all, so git would compare the work tree.
    @Test func aRevisionThatExpandsToNothingIsNeverDiffed() async throws {
        try await withPlanted { p in
            let f = p.f
            let root = try f.git(["rev-list", "--max-parents=0", "HEAD"])
            // Live: git's own diff of "two revisions" shows the work tree's changes.
            #expect(try f.run(Self.quiet + ["-C", f.repo, "diff", "--name-only", root + "^@", root + "^@"]).contains("b.cfg"))
            p.forget()
            for command in [["diff", root + "^@", root + "^@"], ["diff", "--stat", root + "^@", "HEAD"], ["diff", "HEAD"]] {
                await #expect(throws: GitToolError.refused("a diff takes full object ids, resolved first"), "\(command)") {
                    try await p.hardened.run(command, in: f.repo)
                }
            }
            // Resolved the way the host resolves every name, it is no commit.
            let resolved = try await p.hardened.run(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", root + "^@^{commit}"], in: f.repo)
            #expect(resolved.status != 0 && resolved.stdout.isEmpty)
            #expect(await ChangeReview(git: GitFixture.git).commit(root: URL(fileURLWithPath: f.repo), root + "^@") == nil)
            #expect(p.ran == nil)
        }
    }

    /// S0 re-review: `rev-parse <name>` without `--verify` answers differently for a file
    /// that exists and one that does not.
    @Test func resolvingANameSaysNothingAboutFiles() async throws {
        try await withPlanted { p in
            let f = p.f
            // Live: git's own rev-parse tells the two apart.
            let existing = try SystemProcessRunner().runSync([GitFixture.git.path, "-C", f.repo, "rev-parse", "a.txt"])
            let missing = try SystemProcessRunner().runSync([GitFixture.git.path, "-C", f.repo, "rev-parse", "nope.txt"])
            #expect(existing.stderrText != missing.stderrText.replacingOccurrences(of: "nope.txt", with: "a.txt"))
            for name in ["a.txt", "nope.txt"] {
                await #expect(throws: GitToolError.refused("a revision that is not verified")) {
                    try await p.hardened.run(["rev-parse", name], in: f.repo)
                }
            }
            let there = try await p.hardened.run(["rev-parse", "--verify", "--end-of-options", "a.txt"], in: f.repo)
            let notThere = try await p.hardened.run(["rev-parse", "--verify", "--end-of-options", "nope.txt"], in: f.repo)
            #expect(there == notThere && there.status != 0 && there.stdout.isEmpty)
        }
    }

    // MARK: - Work that git is told not to see (H2 review)

    /// A session worktree of a fresh fixture, its record, and a housekeeping scanner for which
    /// it is old enough to remove.
    func withWorktree(
        _ body: (GitFixture, GitService, WorktreeRecord, LeftoverScanner, LeftoverCleaner) async throws -> Void
    ) async throws {
        let f = try GitFixture()
        defer { f.cleanup() }
        let service = f.service()
        _ = try await service.createWorktree(sessionId: Self.session, repoPath: f.repo, title: "Work")
        let record = try #require(service.registry.record(for: Self.session))
        let git = GitRunner(runner: SystemProcessRunner(timeout: .seconds(30)), tools: GitTools(git: GitFixture.git, gh: nil))
        let scope = DiskScope(home: f.base.path, projects: [f.repo], appSupport: f.hostRoot.path, scratchRoot: f.base.path + "/scratch")
        let scanner = LeftoverScanner(
            git: git, scope: scope, liveDirectories: [], now: Date().addingTimeInterval(30 * 86_400), deadline: .distantFuture)
        try await body(f, service, record, scanner, LeftoverCleaner(git: git, trash: { _ in false }))
    }

    /// Whatever housekeeping would do with the worktree if it were told it is safe.
    func forced(_ scanner: LeftoverScanner, _ record: WorktreeRecord, in f: GitFixture) async throws -> Leftover {
        let found = try #require(await scanner.scan(projects: [f.repo]).found.first { $0.item.path == record.path })
        #expect(!found.item.isSafe, "\(found.item.note)")
        let item = HousekeepingItem(
            kind: .worktree, path: record.path, bytes: 0, isSafe: true, isAutomatic: true, note: "")
        return Leftover(item: item, project: f.repo, branch: record.branch)
    }

    /// With `status.showUntrackedFiles=no` git's status, and the check `git worktree remove`
    /// makes itself, take a worktree with new files for clean.
    @Test func anUntrackedFileKeepsAWorktreeWhateverTheConfigSays() async throws {
        try await withWorktree { f, service, record, scanner, cleaner in
            try f.git(["config", "status.showUntrackedFiles", "no"])
            try f.write("new-work.txt", "not committed\n", in: record.path)
            // Live: git's own status of the worktree is empty.
            #expect(try f.git(["status", "--porcelain"], in: record.path) == "")

            #expect(await service.pendingWork(record) == GitService.PendingWork(changed: 1, unmerged: 0))
            #expect(await service.removeIfClean(record)
                == .failure(.refused("The worktree has uncommitted changes: commit or discard them in it first.")))
            #expect(await cleaner.remove(try await forced(scanner, record, in: f)) == "git refused to remove the worktree")
            await service.sessionEnded(Self.session)
            await service.sweep(live: [])
            #expect(service.registry.record(for: Self.session)?.ended == true)
            #expect(FileManager.default.fileExists(atPath: record.path + "/new-work.txt"))
        }
    }

    /// git does not look at a file marked assume-unchanged or skip-worktree: an edit in one
    /// shows in no status, and `git worktree remove` deletes it without `--force`.
    @Test(arguments: ["--assume-unchanged", "--skip-worktree"])
    func anEditGitWasToldNotToWatchKeepsAWorktree(flag: String) async throws {
        try await withWorktree { f, service, record, scanner, cleaner in
            try f.git(["update-index", flag, "README.md"], in: record.path)
            try f.write("README.md", "work nobody committed\n", in: record.path)
            // Live: git's own status of the worktree is empty.
            #expect(try f.git(["status", "--porcelain"], in: record.path) == "")
            #expect(await service.pendingWork(record) == GitService.PendingWork(changed: 0, unmerged: 0))

            #expect(await service.removeIfClean(record) == .failure(.refused(GitService.hiddenRefusal)))
            #expect(await cleaner.remove(try await forced(scanner, record, in: f)) == "git was told not to watch some of its files")
            // The session ending, and every later sweep, keep it.
            await service.sessionEnded(Self.session)
            await service.sweep(live: [])
            #expect(service.registry.record(for: Self.session)?.ended == true)
            #expect(try String(contentsOfFile: record.path + "/README.md", encoding: .utf8) == "work nobody committed\n")

            // Told to watch again and with the edit undone, it goes as any clean worktree.
            try f.git(["update-index", flag.replacingOccurrences(of: "--", with: "--no-"), "README.md"], in: record.path)
            try f.git(["checkout", "-q", "--", "README.md"], in: record.path)
            await service.sweep(live: [])
            #expect(service.registry.record(for: Self.session) == nil)
            #expect(!FileManager.default.fileExists(atPath: record.path))
        }
    }

    /// H2 re-review: told not to trust the change time, git takes a file of the same size
    /// and modification time for unchanged, so an edit with its mtime put back is invisible.
    @Test(arguments: [["core.trustctime", "false"], ["core.checkStat", "minimal"]])
    func anEditWithItsTimestampPutBackKeepsAWorktree(setting: [String]) async throws {
        try await withWorktree { f, service, record, scanner, cleaner in
            let file = record.path + "/README.md"
            func touch() throws {
                let process = try Process.run(URL(fileURLWithPath: "/usr/bin/touch"), arguments: ["-t", "202001010000.00", file])
                process.waitUntilExit()
                #expect(process.terminationStatus == 0)
            }
            // An old timestamp the index has recorded, so git has no reason to read the file.
            try touch()
            try f.git(["update-index", "--refresh"], in: record.path)
            try f.git(["config", setting[0], setting[1]])
            // git compares the change time in whole seconds: the edit comes a second later.
            try await Task.sleep(for: .milliseconds(1_200))
            // Written in place: the same file, the same size.
            try Data("HELLO\n".utf8).write(to: URL(fileURLWithPath: file))
            try touch()
            // Live: git's own status of the worktree is empty.
            #expect(try f.git(["status", "--porcelain"], in: record.path) == "")

            #expect(await service.pendingWork(record) == GitService.PendingWork(changed: 1, unmerged: 0))
            #expect(await service.removeIfClean(record)
                == .failure(.refused("The worktree has uncommitted changes: commit or discard them in it first.")))
            #expect(await cleaner.remove(try await forced(scanner, record, in: f)) == "git refused to remove the worktree")
            await service.sessionEnded(Self.session)
            await service.sweep(live: [])
            #expect(service.registry.record(for: Self.session)?.ended == true)
            #expect(try String(contentsOfFile: file, encoding: .utf8) == "HELLO\n")
        }
    }

    @Test func anIndexThatCannotBeListedHidesSomething() async {
        let listing = ProcessResult(status: 0, stdout: Data("H a.txt\u{0}H s.txt\u{0}".utf8), stderr: Data())
        func runner(_ answer: @escaping @Sendable () throws -> ProcessResult) -> GitRunner {
            GitRunner(
                runner: FailingRunner(), tools: GitTools(git: GitFixture.git, gh: nil),
                listing: RecordingRunner { args in try GitPreflight.answer(args) ?? answer() })
        }
        #expect(await runner { listing }.hidesNothing(in: "/r"))
        #expect(await runner { .ok() }.hidesNothing(in: "/r"))
        #expect(await runner { .ok("H a.txt\u{0}h b.txt\u{0}") }.hidesNothing(in: "/r") == false)
        #expect(await runner { .ok("S a.txt\u{0}") }.hidesNothing(in: "/r") == false)
        #expect(await runner { .fail("fatal") }.hidesNothing(in: "/r") == false)
        #expect(await runner { throw ProcessRunnerError.outputTooLarge }.hidesNothing(in: "/r") == false)
        // Without a runner of its own for the listing, the one for everything else is used.
        let plain = GitRunner(runner: RecordingRunner { GitPreflight.answer($0) ?? listing }, tools: GitTools(git: GitFixture.git, gh: nil))
        #expect(await plain.hidesNothing(in: "/r"))
        for override in ["status.showUntrackedFiles=all", "core.trustctime=true", "core.checkStat=default"] {
            #expect(GitHardening.overrides.contains(override), "\(override)")
        }
        #expect(GitService.listingLimit > GitService.outputLimit)
    }
}
