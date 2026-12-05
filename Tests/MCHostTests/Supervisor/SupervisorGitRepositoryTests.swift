import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The supervisor's git reads against real repositories in temporary folders, through the
/// real hardened facade: what is shown, what never is (uncommitted work, a secret file's
/// content, the files under a folder), and that no program of a hostile repository runs.
@Suite(.realProcesses) struct SupervisorGitRepositoryTests {
    typealias Hostile = SupervisorGitHostileRepoTests
    static let session = "SESSION-0001"
    static let uncommitted = ["UNCOMMITTED-MARK", "UNTRACKED-MARK", "STAGED-MARK", "untracked.txt", "staged.txt"]

    /// A project on branch `feat`, two commits after `main`'s second commit, while `main`
    /// has moved on in a linked worktree. The work tree then holds uncommitted, staged and
    /// untracked work, and `status.showUntrackedFiles=no`.
    struct Repo {
        let project: TempProject
        var root: URL { project.root }
        var git: SupervisorGit { SupervisorGit(git: HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools()), root: root) }

        init() async throws {
            project = try TempProject()
            let root = project.root
            try project.write("a.txt", "one\n")
            try project.write("b.txt", "two\n")
            try project.write(".env", "SECRET=1\n")
            try project.write("config/id_rsa", "PRIVATE-KEY-1\n")
            try project.write("big.txt", "small\n")
            try await Hostile.git(root, ["init", "-q", "-b", "main"])
            try await Hostile.git(root, ["add", "-f", "."])
            try await Hostile.git(root, Hostile.commit + ["-m", "first"])
            try project.write("a.txt", "one\nsecond\n")
            try await Hostile.git(root, Hostile.commit + ["-a", "-m", "sub\u{1b}[31mject \u{202e}two\u{200b}\n\nbody of the second"])
            try await Hostile.git(root, ["checkout", "-q", "-b", "feat"])
            try project.write("a.txt", "one\nsecond\nfeat line\n")
            try project.write("new.txt", "brand new\n")
            try project.write(".env", "SECRET=2\n")
            try project.write("big.txt", String(repeating: "a long line of the big file\n", count: 4_000))
            try await Hostile.git(root, ["add", "-f", "."])
            try await Hostile.git(root, Hostile.commit + ["-m", "feat work"])
            let other = project.base.appendingPathComponent(SupervisorGitRepositoryTests.session)
            try await Hostile.git(root, ["worktree", "add", "-q", other.path, "main"])
            try Data("two\nmain only\n".utf8).write(to: other.appendingPathComponent("b.txt"))
            try await Hostile.git(other, Hostile.commit + ["-a", "-m", "main moves"])
            try project.write("a.txt", "UNCOMMITTED-MARK\n")
            try project.write("untracked.txt", "UNTRACKED-MARK\n")
            try project.write("staged.txt", "STAGED-MARK\n")
            try await Hostile.git(root, ["add", "staged.txt"])
            try await Hostile.git(root, ["config", "status.showUntrackedFiles", "no"])
        }

        func sha(_ revision: String) async throws -> String {
            Hostile.text(try await Hostile.git(root, ["rev-parse", revision]))
        }
    }

    @Test func aWholeCommitShowsNamesAndCountsNotContent() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        let first = try (await repo.git.show(commit: "feat~2", path: nil)).get()
        #expect(first.hasPrefix("commit \(try await repo.sha("feat~2"))\nauthor t\ndate "))
        #expect(first.contains("\n\nfirst\n\n"))
        #expect(first.contains("a.txt | +1 -0") && first.contains(".env | +1 -0") && first.contains("config/id_rsa | +1 -0"))
        #expect(!first.contains("SECRET=1") && !first.contains("PRIVATE-KEY"))
        let feat = try (await repo.git.show(commit: "feat", path: nil)).get()
        #expect(feat.contains("big.txt | +4000 -1") && feat.hasSuffix("4 files changed"))
        #expect(!feat.contains("SECRET=2") && !feat.contains("a long line"))
    }

    @Test func aCommitMessageIsCleaned() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        let second = try (await repo.git.show(commit: "feat~1", path: nil)).get()
        #expect(second.contains("sub[31mject two\n\nbody of the second"))
        #expect(!SupervisorText.hasHiddenScalars(second))
    }

    @Test func oneFilesPatchIsShownAndAFoldersOrASecretsNeverIs() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        let patch = try (await repo.git.show(commit: "feat", path: "a.txt")).get()
        #expect(patch.hasPrefix("diff --git a/a.txt b/a.txt\n") && patch.contains("\n+feat line\n"))
        #expect(await repo.git.show(commit: "feat", path: ".env") == .failure(.sensitivePath))
        #expect(await repo.git.show(commit: "feat~2", path: "config/id_rsa") == .failure(.sensitivePath))
        // The folder's pathspec matches the key under it: git prints that patch, and it is not shown.
        #expect(await repo.git.show(commit: "feat~2", path: "config") == .failure(.unavailable(SupervisorGit.notOneFile)))
        #expect(await repo.git.show(commit: "feat~2", path: "src") == .failure(.unavailable(SupervisorGit.notOneFile)))
        #expect(await repo.git.show(commit: "feat~2", path: "config/") == .failure(.badPath))
        #expect(await repo.git.show(commit: "feat~2", path: ".") == .failure(.badPath))
        #expect(try (await repo.git.show(commit: "feat", path: "b.txt")).get() == "(no changes to that path)")
        #expect(try (await repo.git.show(commit: "feat", path: "missing.txt")).get() == "(no changes to that path)")
    }

    @Test func aFileThatBecomesASymlinkIsStillOneFile() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        let other = repo.project.base.appendingPathComponent(Self.session)
        try FileManager.default.removeItem(at: other.appendingPathComponent("b.txt"))
        try FileManager.default.createSymbolicLink(atPath: other.appendingPathComponent("b.txt").path, withDestinationPath: "a.txt")
        try await Hostile.git(other, Hostile.commit + ["-a", "-m", "b becomes a link"])
        let text = try (await repo.git.show(commit: "main", path: "b.txt")).get()
        #expect(text.components(separatedBy: "diff --git a/b.txt b/b.txt\n").count == 3)
        #expect(text.contains("deleted file mode 100644") && text.contains("new file mode 120000") && text.contains("+a.txt"))
    }

    @Test func aPatchIsCutAtItsLimitAndSaysSo() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        for text in [try (await repo.git.show(commit: "feat", path: "big.txt")).get(),
                     try (await repo.git.diff(base: "main", path: "big.txt")).get()] {
            #expect(text.utf8.count <= SupervisorGit.maxPatchBytes)
            #expect(text.hasSuffix("(cut)"))
            #expect(text.contains("+a long line of the big file"))
        }
    }

    @Test func aBranchIsComparedFromWhereItLeftItsMovedBase() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        let fork = try await repo.sha("feat~1")
        let text = try (await repo.git.diff(base: "main", path: nil)).get()
        #expect(text.hasPrefix("changes on HEAD since it left main (at \(fork.prefix(12)))\n"))
        #expect(text.contains(".env | +1 -1") && text.contains("a.txt | +1 -0") && text.contains("new.txt | +1 -0"))
        #expect(text.hasSuffix("4 files changed"))
        // `main`'s own later change is not part of it, and no content is.
        #expect(!text.contains("b.txt") && !text.contains("SECRET") && !text.contains("brand new"))
        let patch = try (await repo.git.diff(base: "main", path: "a.txt")).get()
        #expect(patch.contains("\n+feat line\n") && !patch.contains("UNCOMMITTED-MARK"))
        #expect(await repo.git.diff(base: "main", path: ".env") == .failure(.sensitivePath))
        let head = try await repo.sha("feat")
        #expect(try (await repo.git.diff(base: "feat", path: nil)).get()
            == "changes on HEAD since it left feat (at \(head.prefix(12)))\n(no files changed)")
        #expect(await repo.git.diff(base: "no-such-branch", path: nil) == .failure(.unavailable(SupervisorGitRequest.failed.reason)))
    }

    @Test func theLogListsCleanedSubjectsWithSinceAPathAndSkip() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        let all = try (await repo.git.log(ref: nil, since: nil, path: nil, limit: nil, skip: nil)).get()
        let lines = all.split(separator: "\n").map(String.init)
        #expect(lines.count == 3)
        #expect(lines[0].hasPrefix(String(try await repo.sha("feat")).prefix(7)) && lines[0].hasSuffix(" t feat work"))
        #expect(lines[1].hasSuffix(" t sub[31mject two"))
        #expect(!SupervisorText.hasHiddenScalars(all))
        #expect(try (await repo.git.log(ref: "feat", since: "main", path: nil, limit: nil, skip: nil)).get().hasSuffix(" t feat work"))
        #expect(try (await repo.git.log(ref: "main", since: "feat", path: nil, limit: nil, skip: nil)).get().hasSuffix(" t main moves"))
        let touching = try (await repo.git.log(ref: "main", since: nil, path: "b.txt", limit: nil, skip: nil)).get()
        #expect(touching.split(separator: "\n").map { $0.hasSuffix("main moves") || $0.hasSuffix("first") } == [true, true])
        #expect(try (await repo.git.log(ref: nil, since: nil, path: nil, limit: 1, skip: 2)).get().hasSuffix(" t first"))
        #expect(try (await repo.git.log(ref: nil, since: nil, path: nil, limit: 5, skip: 3)).get() == "(no commits)")
        #expect(await repo.git.log(ref: "no-such-branch", since: nil, path: nil, limit: nil, skip: nil)
            == .failure(.unavailable(SupervisorGitRequest.failed.reason)))
    }

    @Test func branchesAndWorktreesAreListed() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        let branches = try (await repo.git.branches()).get().split(separator: "\n").map(String.init)
        #expect(branches.count == 2)
        #expect(Set(branches.map { String($0.prefix(4)) }) == ["feat", "main"])
        #expect(branches.allSatisfy { $0.contains(" · no upstream · ") })
        #expect(branches.contains { $0.hasSuffix(" · main moves") } && branches.contains { $0.hasSuffix(" · feat work") })
        let home = repo.project.base.path
        let trees = try (await repo.git.worktrees(home: home, owners: [home + "/" + Self.session: "Fix login", Self.session: "by name"])).get()
        let feat = String(try await repo.sha("feat")).prefix(7)
        let main = String(try await repo.sha("main")).prefix(7)
        #expect(trees == "~/demo · feat · \(feat)\n~/\(Self.session) · main · \(main) · session Fix login")
    }

    @Test func nothingUncommittedStagedOrUntrackedIsEverShown() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        let git = repo.git
        let results = [
            await git.log(ref: nil, since: nil, path: nil, limit: 50, skip: nil),
            await git.log(ref: nil, since: nil, path: "a.txt", limit: nil, skip: nil),
            await git.log(ref: nil, since: nil, path: "untracked.txt", limit: nil, skip: nil),
            await git.show(commit: "HEAD", path: nil), await git.show(commit: "HEAD", path: "a.txt"),
            await git.show(commit: "HEAD", path: "staged.txt"), await git.show(commit: "HEAD", path: "untracked.txt"),
            await git.diff(base: "main", path: nil), await git.diff(base: "main", path: "a.txt"),
            await git.diff(base: "main", path: "staged.txt"), await git.diff(base: "HEAD~1", path: "untracked.txt"),
            await git.branches(), await git.worktrees(home: ""),
        ]
        for result in results {
            let text = try result.get()
            for mark in Self.uncommitted {
                #expect(!text.contains(mark), "\(mark) in \(text.prefix(200))")
            }
        }
        // The plants are real: plain git shows them.
        let plain = Hostile.text(try await Hostile.git(repo.root, ["status", "--porcelain", "--untracked-files=all"]))
        #expect(plain.contains("staged.txt") && plain.contains("untracked.txt"))
        #expect(await git.diff(base: nil, path: nil) == .failure(.uncommitted))
    }

    /// A tag may name any object. One that names a secret file's blob, or a tree, is no commit.
    @Test func aTagOfABlobOrATreeAndAFileNameShowNoContent() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        try await Hostile.git(repo.root, ["tag", "blobtag", try await repo.sha("feat:.env")])
        try await Hostile.git(repo.root, ["tag", "treetag", try await repo.sha("feat^{tree}")])
        let git = repo.git
        for name in ["blobtag", "treetag", "a.txt", "new.txt", "staged.txt", try await repo.sha("feat:.env")] {
            let results = [
                await git.show(commit: name, path: nil), await git.show(commit: name, path: "a.txt"),
                await git.diff(base: name, path: nil), await git.diff(base: name, path: "a.txt"),
                await git.log(ref: name, since: nil, path: nil, limit: nil, skip: nil),
                await git.log(ref: nil, since: name, path: nil, limit: nil, skip: nil),
            ]
            for (index, result) in results.enumerated() {
                let text = (try? result.get()) ?? ""
                #expect(!text.contains("SECRET") && !text.contains("brand new") && !text.contains("MARK"), "\(name) \(index): \(text.prefix(200))")
                if index < 4, case .success = result { Issue.record("\(name) \(index) was read") }
            }
        }
    }

    /// Two real stashes (one with untracked files and its own message), reached by every
    /// name, by id, by the ids of their parts, and through a branch and a tag made of them.
    @Test func aStashIsNeverShownByAnyNameIdOrPart() async throws {
        let repo = try await Repo()
        defer { repo.project.cleanup() }
        let identity = ["-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        try await Hostile.git(repo.root, identity + ["stash", "push", "-q"])
        try repo.project.write("a.txt", "SECOND-STASH-MARK\n")
        try repo.project.write("untracked2.txt", "UNTRACKED-MARK\n")
        try await Hostile.git(repo.root, identity + ["stash", "push", "-q", "-u", "-m", "my own words"])
        let newest = try await repo.sha("refs/stash")
        let older = try await repo.sha("stash@{1}")
        let parts = [try await repo.sha("refs/stash^2"), try await repo.sha("refs/stash^3"), try await repo.sha("stash@{1}^2")]
        try await Hostile.git(repo.root, ["branch", "sneaky", newest])
        try await Hostile.git(repo.root, ["tag", "sneaktag", older])
        try await Hostile.git(repo.root, ["tag", "parttag", parts[1]])
        // The plants are real: plain git shows what the stashes hold.
        #expect(Hostile.text(try await Hostile.git(repo.root, ["diff", older + "^1", older])).contains("UNCOMMITTED-MARK"))
        #expect(Hostile.text(try await Hostile.git(repo.root, ["show", parts[1]])).contains("UNTRACKED-MARK"))
        let marks = Self.uncommitted + ["SECOND-STASH-MARK", "untracked2.txt"]
        let git = repo.git
        for name in ["stash", "refs/stash", "stash~0", "STASH", newest, older, "sneaky", "sneaky~0", "sneaktag", "parttag"] + parts {
            #expect(await git.show(commit: name, path: nil) == .failure(.stash), "\(name)")
            #expect(await git.show(commit: name, path: "a.txt") == .failure(.stash), "\(name)")
            #expect(await git.show(commit: name, path: "untracked2.txt") == .failure(.stash), "\(name)")
            #expect(await git.log(ref: name, since: nil, path: nil, limit: nil, skip: nil) == .failure(.stash), "\(name)")
            #expect(await git.log(ref: name, since: nil, path: "a.txt", limit: nil, skip: nil) == .failure(.stash), "\(name)")
            let others = [
                await git.diff(base: name, path: nil), await git.diff(base: name, path: "a.txt"),
                await git.diff(base: name, path: "staged.txt"), await git.log(ref: nil, since: name, path: nil, limit: nil, skip: nil),
            ]
            for result in others {
                let text = (try? result.get()) ?? ""
                for mark in marks { #expect(!text.contains(mark), "\(name): \(mark) in \(text.prefix(200))") }
            }
        }
        // A detached checkout of a stash is not diffed, by any base.
        try await Hostile.git(repo.root, ["checkout", "-q", "--detach", newest])
        for base in ["main", "feat", "sneaky~1", older] {
            #expect(await git.diff(base: base, path: nil) == .failure(.stash), "\(base)")
            #expect(await git.diff(base: base, path: "a.txt") == .failure(.stash), "\(base)")
        }
        try await Hostile.git(repo.root, ["checkout", "-q", "feat"])
        #expect(try (await git.diff(base: "main", path: nil)).get().hasSuffix("4 files changed"))
        // The commit under the stash is ordinary, and the lists never hold a stash.
        #expect(try (await git.show(commit: "sneaky~1", path: nil)).get().contains("feat work"))
        let branches = try (await git.branches()).get()
        #expect(branches.contains("sneaky") && !marks.contains(where: branches.contains))
    }

    @Test func aFolderThatIsNoRepositoryIsUnavailable() async throws {
        let plain = try TempProject()
        defer { plain.cleanup() }
        let git = SupervisorGit(git: HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools()), root: plain.root)
        for result in [await git.branches(), await git.worktrees(home: ""), await git.show(commit: "HEAD", path: nil),
                       await git.log(ref: nil, since: nil, path: nil, limit: nil, skip: nil), await git.diff(base: "main", path: nil)] {
            #expect(result == .failure(.unavailable(HardenedSupervisorGit.notOwn.reason)))
        }
    }

    // MARK: - Hostile repositories

    /// Every read the tools make, in `repo`.
    static func everyRead(_ repo: URL) async -> [Result<String, SupervisorGit.Failure>] {
        let git = SupervisorGit(git: HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools()), root: repo)
        return [
            await git.log(ref: nil, since: nil, path: nil, limit: nil, skip: nil),
            await git.log(ref: "HEAD", since: "HEAD~1", path: "a.txt", limit: 5, skip: 0),
            await git.show(commit: "HEAD", path: nil), await git.show(commit: "HEAD", path: "a.txt"),
            await git.show(commit: "HEAD", path: "b.txt"), await git.diff(base: "HEAD~1", path: nil),
            await git.diff(base: "HEAD~1", path: "a.txt"), await git.diff(base: "HEAD~1", path: "b.txt"),
            await git.branches(), await git.worktrees(home: ""),
        ]
    }

    static func expectNothingRuns(_ lab: Hostile.Lab, in repo: URL, _ what: String) async {
        for (index, result) in await everyRead(repo).enumerated() {
            #expect((try? result.get()) != nil, "\(what): read \(index) failed: \(result)")
            #expect(!lab.ran, "\(what): read \(index) ran a repository program")
            // The work tree was changed after the last commit; none of it is shown.
            #expect((try? result.get())?.contains("changed in the work tree") != true, "\(what): read \(index) showed the work tree")
        }
    }

    @Test func noProgramOfAHostileRepositoryRunsForAnyTool() async throws {
        let lab = try Hostile.Lab()
        defer { lab.project.cleanup() }
        for (index, vector) in Hostile.vectors(lab.program.path).enumerated() {
            let repo = lab.base.appendingPathComponent("vector\(index)")
            try await Hostile.repository(at: repo)
            for (key, value) in vector.config {
                try await Hostile.git(repo, ["config", key, value])
            }
            try await Hostile.git(repo, ["config", "status.showUntrackedFiles", "no"])
            lab.reset()
            await Self.expectNothingRuns(lab, in: repo, vector.description)
            try await Hostile.unguarded(repo, vector.control)
            #expect(lab.ran, "the \(vector) plant is not live")
        }
    }

    @Test func anIncludedConfigAndEveryPlantAtOnceRunNothing() async throws {
        let lab = try Hostile.Lab()
        defer { lab.project.cleanup() }
        let included = lab.base.appendingPathComponent("included.cfg")
        try Data("[filter \"evilf\"]\n\tclean = \(lab.program.path)\n[diff]\n\texternal = \(lab.program.path)\n".utf8).write(to: included)
        try await Hostile.repository(at: lab.root)
        try await Hostile.git(lab.root, ["config", "include.path", included.path])
        for vector in Hostile.vectors(lab.program.path) {
            for (key, value) in vector.config {
                try await Hostile.git(lab.root, ["config", key, value])
            }
        }
        for key in ["core.pager", "pager.log", "pager.diff", "pager.show"] {
            try await Hostile.git(lab.root, ["config", key, lab.program.path])
        }
        // Prefixes that would make another file's header read like the asked one.
        try await Hostile.git(lab.root, ["config", "diff.srcPrefix", "a/x"])
        try await Hostile.git(lab.root, ["config", "diff.dstPrefix", "b/x"])
        lab.reset()
        let git = SupervisorGit(git: HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools()), root: lab.root)
        for result in await Self.everyRead(lab.root) {
            if case .failure(let failure) = result { #expect(failure == .unavailable(SupervisorGit.notOneFile)) }
            #expect((try? result.get())?.contains("changed in the work tree") != true)
        }
        // GH1: the host overrides `diff.srcPrefix` and `diff.dstPrefix`, so the header reads as
        // asked and the file is shown (before, the read was refused as not one file).
        #expect((try? await git.show(commit: "HEAD", path: "a.txt").get()) != nil)
        #expect(!lab.ran)
        try await Hostile.unguarded(lab.root, ["diff"])
        #expect(lab.ran)
    }

    @Test func aHostileSubmoduleNeverStartsAChildGit() async throws {
        let lab = try Hostile.Lab()
        defer { lab.project.cleanup() }
        let source = lab.base.appendingPathComponent("subsource")
        try await Hostile.repository(at: source)
        try await Hostile.git(source, ["checkout", "-q", "--", "."])
        let root = lab.root
        try await Hostile.git(root, ["init", "-q"])
        try await Hostile.git(root, ["add", "."])
        try await Hostile.git(root, Hostile.commit + ["-m", "init"])
        try await Hostile.git(root, ["submodule", "--quiet", "add", source.path, "sub"])
        try await Hostile.git(root, Hostile.commit + ["-m", "add sub"])
        let sub = root.appendingPathComponent("sub")
        try await Hostile.git(sub, ["checkout", "-q", "HEAD~1"])
        try await Hostile.git(root, Hostile.commit + ["-a", "-m", "move sub back"])
        try await Hostile.git(root, ["config", "diff.submodule", "diff"])
        for key in ["diff.external", "diff.evil.textconv", "diff.evil.command", "filter.evilf.clean", "filter.evilf.smudge"] {
            try await Hostile.git(sub, ["config", key, lab.program.path])
        }
        try Data("dirty in the submodule\n".utf8).write(to: sub.appendingPathComponent("a.txt"))
        lab.reset()
        let git = SupervisorGit(git: HardenedSupervisorGit(runner: SystemProcessRunner(), tools: GitFixture.tools()), root: root)
        let results = [
            await git.show(commit: "HEAD", path: nil), await git.show(commit: "HEAD", path: "sub"),
            await git.diff(base: "HEAD~1", path: nil), await git.diff(base: "HEAD~2", path: "sub"),
            await git.log(ref: nil, since: nil, path: "sub", limit: nil, skip: nil), await git.branches(), await git.worktrees(home: ""),
        ]
        for (index, result) in results.enumerated() {
            #expect((try? result.get()) != nil, "read \(index) failed: \(result)")
            #expect((try? result.get())?.contains("dirty") != true)
            #expect(!lab.ran, "read \(index) started the submodule's program")
        }
        try await Hostile.unguarded(root, ["show", "--no-ext-diff", "--no-textconv", "HEAD", "--"])
        #expect(lab.ran)
    }
}
