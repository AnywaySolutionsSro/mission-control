import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The supervisor's only git: fixed read-only subcommands over commits, the options each
/// takes, the model's values after `--end-of-options` or as relative paths.
@Suite(.realProcesses) struct SupervisorGitReadingTests {
    typealias Request = SupervisorGitRequest

    @Test func onlyCommitReadingSubcommandsExist() {
        #expect(Request.Subcommand.allCases.map(\.rawValue)
            == ["log", "show", "diff", "rev-parse", "ls-tree", "for-each-ref", "merge-base"])
        #expect(Request.Subcommand.allCases.filter(\.readsBlobs) == [.log, .show, .diff])
    }

    @Test func everyOptionIsAFixedFlag() {
        let options: [(Request.Option, String)] = [
            (.noColor, "--no-color"), (.oneline, "--oneline"), (.stat, "--stat"), (.numstat, "--numstat"),
            (.nameOnly, "--name-only"), (.nameStatus, "--name-status"), (.noPatch, "--no-patch"),
            (.noRenames, "--no-renames"), (.abbrevRef, "--abbrev-ref"), (.recursive, "-r"),
            (.maxCount(5), "--max-count=5"), (.maxCount(-3), "--max-count=1"), (.unified(3), "--unified=3"),
            (.unified(-1), "--unified=0"), (.format("%h %s"), "--format=%h %s"),
        ]
        for (option, argument) in options {
            #expect(option.argument == argument)
        }
    }

    @Test func optionsBelongToTheirSubcommand() {
        #expect(Request(subcommand: .log, options: [.unified(3)]).arguments == nil)
        #expect(Request(subcommand: .revParse, options: [.format("%s")], revisions: ["HEAD"]).arguments == nil)
        #expect(Request(subcommand: .lsTree, options: [.maxCount(1)], revisions: ["HEAD"]).arguments == nil)
        #expect(Request(subcommand: .show, options: [.unified(1)], revisions: ["HEAD"]).arguments != nil)
        // `diff` always prints something: no `--no-patch`; `log` takes it and `--no-renames`.
        #expect(Request(subcommand: .diff, options: [.noPatch], revisions: ["a", "b"]).arguments == nil)
        #expect(Request(subcommand: .log, options: [.noPatch, .noRenames]).arguments
            == ["log", "--no-mailmap"] + Request.blobGuards + ["--no-patch", "--no-renames", "--"])
        #expect(Request(subcommand: .forEachRef, options: [.format("%(refname)")], revisions: ["refs/heads"]).arguments
            == ["for-each-ref", "--format=%(refname)", "--end-of-options", "refs/heads"])
    }

    @Test func blobReadersSwitchOffDriversAndAlwaysEndTheirRevisions() {
        let guards = Request.blobGuards
        #expect(guards == ["--no-ext-diff", "--no-textconv", "--submodule=short"])
        #expect(Request(subcommand: .show, options: [.stat], revisions: ["HEAD~1"], paths: ["src/a.swift"]).arguments
            == ["show", "--no-mailmap"] + guards + ["--stat", "--end-of-options", "HEAD~1", "--", "src/a.swift"])
        #expect(Request(subcommand: .log, options: [.oneline]).arguments == ["log", "--no-mailmap"] + guards + ["--oneline", "--"])
        // diff is diff-tree: a patch unless a summary was asked for.
        #expect(Request(subcommand: .diff, revisions: ["a", "b"]).arguments
            == ["diff-tree", "-r", "-p"] + guards + ["--end-of-options", "a", "b", "--"])
        #expect(Request(subcommand: .diff, options: [.numstat], revisions: ["a", "b"]).arguments
            == ["diff-tree", "-r"] + guards + ["--numstat", "--end-of-options", "a", "b", "--"])
        #expect(Request(subcommand: .revParse, revisions: ["HEAD"]).arguments == ["rev-parse", "--verify", "--end-of-options", "HEAD"])
        #expect(Request(subcommand: .lsTree, options: [.recursive], revisions: ["HEAD"], paths: ["src"]).arguments
            == ["ls-tree", "-r", "--end-of-options", "HEAD", "src"])
    }

    @Test func nothingReadsTheWorkingTreeOrLeavesTheRepository() {
        let refused: [Request] = [
            // diff against the working tree or the index, or of two files.
            Request(subcommand: .diff), Request(subcommand: .diff, revisions: ["HEAD"]),
            Request(subcommand: .diff, revisions: ["a", "b", "c"]),
            Request(subcommand: .diff, revisions: ["/etc/hosts", "/dev/null"]),
            Request(subcommand: .diff, revisions: ["../outside", "../other"]),
            Request(subcommand: .lsTree), Request(subcommand: .lsTree, revisions: ["HEAD", "main"]),
            Request(subcommand: .log, paths: ["/etc/hosts"]), Request(subcommand: .log, paths: ["src/../../x"]),
            Request(subcommand: .log, paths: ["~/x"]), Request(subcommand: .show, revisions: ["HEAD:../outside.txt"]),
            Request(subcommand: .show, revisions: ["HEAD:a/../../x"]), Request(subcommand: .log, paths: ["-p"]),
            Request(subcommand: .revParse, revisions: ["HEAD"], paths: ["a"]),
            // rev-parse takes exactly one revision, always verified: never a file test.
            Request(subcommand: .revParse), Request(subcommand: .revParse, revisions: ["HEAD", "main"]),
            // The index: `:path`, `:0:path`, `:/text`.
            Request(subcommand: .show, revisions: [":a.txt"]), Request(subcommand: .show, revisions: [":0:a.txt"]),
            Request(subcommand: .log, revisions: [":/fix"]), Request(subcommand: .lsTree, revisions: [":0:src"]),
            Request(subcommand: .log, paths: [":(top)a"]),
            // diff and ls-tree take commits and trees, never `rev:path`.
            Request(subcommand: .diff, revisions: ["HEAD:src", "HEAD~1:src"]),
            Request(subcommand: .lsTree, revisions: ["HEAD:src"]),
            Request(subcommand: .forEachRef, paths: ["a"]),
        ]
        for request in refused {
            #expect(request.arguments == nil)
        }
        #expect(Request.staysInside("src/a..b/c.swift"))
        #expect(Request.staysInside("HEAD~2:src/a.swift"))
    }

    @Test func hostileValuesNeverReachGit() {
        let hostile: [Request] = [
            Request(subcommand: .log, revisions: ["--output=/tmp/x"]), Request(subcommand: .log, revisions: ["-n"]),
            Request(subcommand: .log, revisions: ["main\nHEAD"]), Request(subcommand: .log, revisions: [""]),
            Request(subcommand: .show, paths: ["a\u{0}b"]),
            Request(subcommand: .show, paths: [String(repeating: "a", count: Request.maxValueBytes + 1)]),
            Request(subcommand: .log, options: [.format("%s\n%x00")]),
            Request(subcommand: .log, revisions: Array(repeating: "HEAD", count: Request.maxValues + 1)),
        ]
        for request in hostile {
            #expect(request.arguments == nil)
        }
        #expect(Request(subcommand: .log, revisions: Array(repeating: "HEAD", count: Request.maxValues)).arguments != nil)
    }

    /// A real folder the fakes call the project's own repository.
    static let repo: URL = {
        let folder = URL(fileURLWithPath: ProjectFiles.realPath(realTemporaryDirectory()) ?? "/")
            .appendingPathComponent("mc-sup-git-" + UUID().uuidString.prefix(8))
        for name in ["objects", "refs"] {
            try? FileManager.default.createDirectory(
                at: folder.appendingPathComponent(".git/" + name), withIntermediateDirectories: true)
        }
        return URL(fileURLWithPath: ProjectFiles.realPath(folder.path) ?? folder.path)
    }()

    /// A runner that answers the ownership check with `repo`'s own `.git`, and the rest with `respond`.
    static func own(_ respond: @escaping @Sendable ([String]) -> ProcessResult) -> SupervisorFakeGit {
        SupervisorFakeGit { args in
            args.contains("--absolute-git-dir")
                ? ProcessResult(status: 0, stdout: Data((repo.path + "/.git\n" + repo.path + "/.git\n").utf8), stderr: Data())
                : respond(args)
        }
    }

    static func ok(_ text: String, status: Int32 = 0) -> ProcessResult {
        ProcessResult(status: status, stdout: Data(text.utf8), stderr: Data())
    }

    @Test func aReadRunsHardenedGitAndRefusesBeforeAnyProcess() async {
        let fake = Self.own { _ in Self.ok("main\n") }
        let git = HardenedSupervisorGit(runner: fake, tools: .fake)
        let repo = Self.repo
        let request = Request(subcommand: .revParse, options: [.abbrevRef], revisions: ["HEAD"])
        #expect(await git.read(request, in: repo) == .success("main\n"))
        // GH1: each goes through `HardenedGit` as a read of history alone, in the sandbox.
        let source = "--attr-source=" + HardenedSupervisorGit.emptyTreeSHA1
        #expect(fake.recorded.map { GitPreflight.command($0) } == [
            [source, "rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir"],
            [source, "rev-parse", "--verify", "--abbrev-ref", "--end-of-options", "HEAD"],
        ])
        for call in fake.recorded {
            #expect(call[0] == GitHardening.sandbox.path && call[1] == "-p" && call[3] == GitHardening.env.path)
            #expect(Array(call[4...5]) == ["-C", repo.path])
            #expect(call.contains("GIT_NO_REPLACE_OBJECTS=1"))
            #expect(call.contains("GIT_CEILING_DIRECTORIES=" + repo.deletingLastPathComponent().path))
            #expect(call.contains("--git-dir=" + repo.path + "/.git") && call.contains("--work-tree=" + repo.path))
            for setting in ["core.pager=cat", "mailmap.file=/dev/null", "mailmap.blob=", "diff.submodule=short"] {
                #expect(call.contains(setting), "\(setting)")
            }
        }
        #expect(await git.read(Request(subcommand: .log, revisions: ["-p"]), in: repo) == .failure(Request.invalid))
        #expect(fake.recorded.count == 2)
        #expect(await HardenedSupervisorGit(runner: Self.own { _ in Self.ok("", status: 128) }, tools: .fake).read(request, in: repo)
            == .failure(Request.failed))
        #expect(await HardenedSupervisorGit(runner: ThrowingRunner(), tools: .fake).read(request, in: repo) == .failure(HardenedSupervisorGit.notOwn))
        // A folder that does not exist has no real path; its ceiling is its parent as given.
        #expect(HardenedSupervisorGit.ceiling(URL(fileURLWithPath: "/p/demo")) == "/p")
        for name in [
            "GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
            "GIT_INDEX_FILE", "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_COUNT",
            "GIT_CONFIG_PARAMETERS", "GIT_EXTERNAL_DIFF", "GIT_NAMESPACE", "GIT_EXEC_PATH", "GIT_PAGER",
            "GIT_REPLACE_REF_BASE", "GIT_GRAFT_FILE", "GIT_SHALLOW_FILE",
        ] {
            #expect(GitHardening.unset.contains(name), "\(name)")
        }
    }

    @Test func showDiffAndLsTreeGetOnlyResolvedObjectIds() async {
        let id = String(repeating: "c", count: 40)
        let fake = Self.own { args in
            if args.contains("rev-parse") { return Self.ok(id + "\n") }
            // No filter configured.
            if args.contains("config") { return Self.ok("", status: 1) }
            return Self.ok("ok")
        }
        let git = HardenedSupervisorGit(runner: fake, tools: .fake)
        let repo = Self.repo
        #expect(await git.read(Request(subcommand: .diff, revisions: ["HEAD~1", "HEAD"]), in: repo) == .success("ok"))
        let calls = fake.recorded
        #expect(calls[1].suffix(5) == ["rev-parse", "--verify", "--quiet", "--end-of-options", "HEAD~1^{commit}"])
        #expect(calls[2].last == "HEAD^{commit}")
        #expect(calls.last?.suffix(4) == ["--end-of-options", id, id, "--"])
        #expect(await git.resolve(Request(subcommand: .lsTree, revisions: ["main"]), in: repo)?.revisions == [id])
        #expect(fake.recorded.last?.last == "main^{tree}")
        _ = await git.resolve(Request(subcommand: .show, revisions: ["HEAD:a.txt", "v1"]), in: repo)
        #expect(fake.recorded.suffix(2).map(\.last) == ["HEAD:a.txt", "v1^{commit}"])
        // log passes its revisions as given; a revision that resolves to nothing (`^@`) or to
        // something that is not an id fails before the command runs.
        #expect(await git.resolve(Request(subcommand: .log, revisions: ["main"]), in: repo)?.revisions == ["main"])
        let empty = Self.own { _ in Self.ok("", status: 1) }
        #expect(await HardenedSupervisorGit(runner: empty, tools: .fake).read(Request(subcommand: .show, revisions: ["HEAD^@"]), in: repo)
            == .failure(Request.failed))
        #expect(empty.recorded.count == 2)
        let odd = SupervisorFakeGit { _ in Self.ok("HEAD\n") }
        #expect(await HardenedSupervisorGit(runner: odd, tools: .fake).resolve(Request(subcommand: .show, revisions: ["x"]), in: repo) == nil)
    }

    @Test func aBlobReadEmptiesEveryConfiguredFilter() async {
        // What `HardenedGit` lists before every command names two filters and SHA-256 objects.
        func listing(_ entries: [String]) -> ProcessResult {
            ProcessResult(status: 0, stdout: Data(entries.flatMap { Array("local".utf8) + [0] + Array($0.utf8) + [0] }), stderr: Data())
        }
        func runner(_ listed: ProcessResult) -> RecordingRunner {
            RecordingRunner { args in
                if GitPreflight.command(args) == HardenedGit.listing { return listed }
                if args.contains("--git-common-dir") {
                    return .ok(Self.repo.path + "/.git\n" + Self.repo.path + "/.git\n")
                }
                return GitPreflight.answer(args) ?? .ok("ok")
            }
        }
        let fake = runner(listing(["filter.lfs.clean\ngit-lfs clean", "filter.evil.process\nx", "filter.a=b.smudge\ny", "extensions.objectformat\nsha256"]))
        let repo = Self.repo
        #expect(await HardenedSupervisorGit(runner: fake, tools: .fake).read(Request(subcommand: .log), in: repo) == .success("ok"))
        let last = fake.calls.last ?? []
        // Any name is safe to pass back: the settings go through the environment.
        for name in ["a=b", "evil", "lfs"] {
            for setting in ["clean", "smudge", "process", "required"] {
                #expect(last.contains { $0.hasSuffix("=filter.\(name).\(setting)") }, "\(name).\(setting)")
            }
        }
        #expect(last.contains("--attr-source=" + HardenedSupervisorGit.emptyTreeSHA256))
        // Nothing configured, SHA-1 named or a bare key: the SHA-1 empty tree.
        for entries in [[], ["extensions.objectformat\nsha1"], ["extensions.objectformat"]] {
            let plain = runner(listing(entries))
            #expect(await HardenedSupervisorGit(runner: plain, tools: .fake).read(Request(subcommand: .log), in: repo) == .success("ok"))
            #expect(plain.calls.last?.contains("--attr-source=" + HardenedSupervisorGit.emptyTreeSHA1) == true)
        }
        // A config that cannot be listed, or cannot be answered in full, refuses the read.
        for listed in [ProcessResult.fail("fatal: bad config", status: 128), .ok("local")] {
            let unreadable = runner(listed)
            #expect(await HardenedSupervisorGit(runner: unreadable, tools: .fake).read(Request(subcommand: .log), in: repo)
                == .failure(HardenedSupervisorGit.notOwn))
            #expect(!unreadable.calls.contains { $0.contains("log") })
        }
        let broken = Self.own { _ in Self.ok("", status: 128) }
        #expect(await HardenedSupervisorGit(runner: broken, tools: .fake).read(Request(subcommand: .show), in: repo) == .failure(Request.failed))
        #expect(broken.recorded.count == 2)
    }

    @Test func onlyTheProjectsOwnGitDirectoriesCount() async throws {
        let lab = try TempProject()
        defer { lab.cleanup() }
        let root = try #require(ProjectFiles.realPath(lab.root.path))
        let own = root + "/.git"
        #expect(HardenedSupervisorGit.isOwn(gitDir: own, common: own, root: root))
        #expect(!HardenedSupervisorGit.isOwn(gitDir: own, common: "/other/repo/.git", root: root))
        #expect(!HardenedSupervisorGit.isOwn(gitDir: "/other/repo/.git", common: "/other/repo/.git", root: root))
        // A linked worktree: `<main>/.git/worktrees/<name>`, back-pointer naming this project.
        let main = lab.base.appendingPathComponent("main")
        let worktree = main.appendingPathComponent(".git/worktrees/demo")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let common = try #require(ProjectFiles.realPath(main.appendingPathComponent(".git").path))
        let back = worktree.appendingPathComponent("gitdir")
        #expect(!HardenedSupervisorGit.isOwn(gitDir: worktree.path, common: common, root: root))
        try Data().write(to: back)
        #expect(!HardenedSupervisorGit.isOwn(gitDir: worktree.path, common: common, root: root))
        try Data("/somewhere/else/.git\n".utf8).write(to: back)
        #expect(!HardenedSupervisorGit.isOwn(gitDir: worktree.path, common: common, root: root))
        try Data((own + "\n").utf8).write(to: back)
        // The project's `.git` must be a regular file: absent, or a symlink to another worktree's, it is refused.
        #expect(!HardenedSupervisorGit.isOwn(gitDir: worktree.path, common: common, root: root))
        let elsewhere = lab.base.appendingPathComponent("elsewhere.git")
        try Data("gitdir: \(worktree.path)\n".utf8).write(to: elsewhere)
        try FileManager.default.createSymbolicLink(atPath: own, withDestinationPath: elsewhere.path)
        try Data((elsewhere.path + "\n").utf8).write(to: back)
        #expect(!HardenedSupervisorGit.isOwn(gitDir: worktree.path, common: common, root: root))
        try FileManager.default.removeItem(atPath: own)
        try lab.write(".git", "gitdir: \(worktree.path)\n")
        try Data((own + "\n").utf8).write(to: back)
        #expect(HardenedSupervisorGit.isOwn(gitDir: worktree.path, common: common, root: root))
        // The common directory must be the one around the worktrees folder, a real `.git`.
        #expect(!HardenedSupervisorGit.isOwn(gitDir: worktree.path, common: "/other/repo/.git", root: root))
        let fake = lab.base.appendingPathComponent("fake/worktrees/demo")
        try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        try Data((own + "\n").utf8).write(to: fake.appendingPathComponent("gitdir"))
        let fakeCommon = try #require(ProjectFiles.realPath(lab.base.appendingPathComponent("fake").path))
        #expect(!HardenedSupervisorGit.isOwn(gitDir: fake.path, common: fakeCommon, root: root))
        #expect(!HardenedSupervisorGit.isOwn(gitDir: fake.path, common: common, root: root))
        // A back-pointer that is a symlink, or a folder, is never opened.
        try FileManager.default.removeItem(at: back)
        try FileManager.default.createSymbolicLink(atPath: back.path, withDestinationPath: own)
        #expect(!HardenedSupervisorGit.isOwn(gitDir: worktree.path, common: common, root: root))
        try FileManager.default.removeItem(at: back)
        try FileManager.default.createDirectory(at: back, withIntermediateDirectories: true)
        #expect(!HardenedSupervisorGit.isOwn(gitDir: worktree.path, common: common, root: root))
        // Not a `worktrees` folder at all.
        let module = main.appendingPathComponent(".git/modules/demo").path
        #expect(!HardenedSupervisorGit.isOwn(gitDir: module, common: common, root: root))
        // A colon in the parent, a missing folder, git failing or odd output: refused before any read.
        let colon = lab.base.appendingPathComponent("co:lon/demo")
        try FileManager.default.createDirectory(at: colon, withIntermediateDirectories: true)
        let reader = HardenedSupervisorGit(runner: Self.own { _ in Self.ok("ok") }, tools: .fake)
        #expect(await reader.read(Request(subcommand: .log), in: colon) == .failure(HardenedSupervisorGit.notOwn))
        #expect(await reader.read(Request(subcommand: .log), in: lab.base.appendingPathComponent("gone")) == .failure(HardenedSupervisorGit.notOwn))
        for answer in [Self.ok("", status: 128), Self.ok(own + "\n"), Self.ok(own + "\n/nowhere/.git\n")] {
            let odd = HardenedSupervisorGit(runner: SupervisorFakeGit { _ in answer }, tools: .fake)
            #expect(await odd.read(Request(subcommand: .log), in: lab.root) == .failure(HardenedSupervisorGit.notOwn))
        }
    }

    @Test func theObjectAndRefStoresMustBeTheRepositorysOwn() throws {
        let lab = try TempProject()
        defer { lab.cleanup() }
        let common = lab.base.appendingPathComponent("store/.git")
        let elsewhere = lab.base.appendingPathComponent("elsewhere")
        let fm = FileManager.default
        for name in ["objects/pack", "objects/info", "refs"] {
            try fm.createDirectory(at: common.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: elsewhere.appendingPathComponent("file"))
        let store = common.path
        #expect(HardenedSupervisorGit.hasOwnStore(store))
        try Data("# pack-refs\n".utf8).write(to: common.appendingPathComponent("packed-refs"))
        #expect(HardenedSupervisorGit.hasOwnStore(store))
        // Each borrowed part refuses; putting it back accepts again.
        let plants: [(String, URL)] = [
            ("packed-refs", elsewhere.appendingPathComponent("file")), ("objects/pack", elsewhere),
            ("objects", elsewhere), ("refs", elsewhere),
        ]
        for (name, target) in plants {
            let path = common.appendingPathComponent(name)
            let saved = lab.base.appendingPathComponent("saved")
            try fm.moveItem(at: path, to: saved)
            try fm.createSymbolicLink(at: path, withDestinationURL: target)
            #expect(!HardenedSupervisorGit.hasOwnStore(store), "\(name)")
            try fm.removeItem(at: path)
            try fm.moveItem(at: saved, to: path)
            #expect(HardenedSupervisorGit.hasOwnStore(store), "\(name)")
        }
        // No pack folder at all is fine; alternates of either kind are not.
        try fm.removeItem(at: common.appendingPathComponent("objects/pack"))
        #expect(HardenedSupervisorGit.hasOwnStore(store))
        for name in ["alternates", "http-alternates"] {
            let file = common.appendingPathComponent("objects/info/" + name)
            try Data("/elsewhere\n".utf8).write(to: file)
            #expect(!HardenedSupervisorGit.hasOwnStore(store), "\(name)")
            try fm.removeItem(at: file)
        }
        #expect(HardenedSupervisorGit.hasOwnStore(store))
    }

    @Test func mergeBaseTakesTwoCommitsAndNothingElse() {
        #expect(Request(subcommand: .mergeBase, revisions: ["main", "topic"]).arguments
            == ["merge-base", "--end-of-options", "main", "topic"])
        for request in [
            Request(subcommand: .mergeBase, revisions: ["main"]), Request(subcommand: .mergeBase, revisions: ["a", "b", "c"]),
            Request(subcommand: .mergeBase, revisions: ["main", "topic"], paths: ["a"]),
            Request(subcommand: .mergeBase, options: [.oneline], revisions: ["main", "topic"]),
            Request(subcommand: .mergeBase, revisions: ["HEAD:a", "main"]),
        ] {
            #expect(request.arguments == nil)
        }
        #expect(Request.Subcommand.mergeBase.target(of: "main") == "main^{commit}")
        #expect(!Request.Subcommand.mergeBase.readsBlobs)
    }

    @Test func anAnswerOverTheCapIsRefused() async {
        let huge = String(repeating: "x", count: HardenedSupervisorGit.maxOutputBytes + 1)
        let big = HardenedSupervisorGit(runner: Self.own { args in args.contains("config") ? Self.ok("", status: 1) : Self.ok(huge) }, tools: .fake)
        #expect(await big.read(Request(subcommand: .log), in: Self.repo) == .failure(HardenedSupervisorGit.tooLarge))
        let exact = String(repeating: "x", count: HardenedSupervisorGit.maxOutputBytes)
        let fits = HardenedSupervisorGit(runner: Self.own { args in args.contains("config") ? Self.ok("", status: 1) : Self.ok(exact) }, tools: .fake)
        #expect(await fits.read(Request(subcommand: .log), in: Self.repo) == .success(exact))
        // The runner's own limit reads the same.
        let limited = HardenedSupervisorGit(runner: LimitedRunner(), tools: .fake)
        #expect(await limited.read(Request(subcommand: .forEachRef), in: Self.repo) == .failure(HardenedSupervisorGit.tooLarge))
        // Any other runner failure reads as git failing.
        let broken = HardenedSupervisorGit(runner: LimitedRunner(failure: URLError(.cannotOpenFile)), tools: .fake)
        #expect(await broken.read(Request(subcommand: .forEachRef), in: Self.repo) == .failure(Request.failed))
    }

    @Test func mailmapPlaceholdersAreRefused() {
        for format in ["%aN", "x %cE", "%aL", "%(authorname:mailmap)"] {
            #expect(Request(subcommand: .log, options: [.format(format)]).arguments == nil)
        }
        #expect(Request(subcommand: .log, options: [.format("%an %ae %cn")]).arguments != nil)
    }
}

/// A runner that answers the ownership check, then fails every command: by default it hits
/// its output limit.
struct LimitedRunner: ProcessRunning {
    var failure: any Error & Sendable = ProcessRunnerError.outputTooLarge

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        // What `HardenedGit` asks first is answered as for any fake.
        if let answer = GitPreflight.answer(args) { return answer }
        guard args.contains("--absolute-git-dir") else { throw failure }
        let own = SupervisorGitReadingTests.repo.path + "/.git\n"
        return ProcessResult(status: 0, stdout: Data((own + own).utf8), stderr: Data())
    }
}

/// A runner whose process cannot start.
struct ThrowingRunner: ProcessRunning {
    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        throw URLError(.cannotOpenFile)
    }
}
