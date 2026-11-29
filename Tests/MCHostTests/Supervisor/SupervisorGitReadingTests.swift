import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The supervisor's only git: fixed read-only subcommands over commits, the options each
/// takes, the model's values after `--end-of-options` or as relative paths.
@Suite struct SupervisorGitReadingTests {
    typealias Request = SupervisorGitRequest

    @Test func onlyCommitReadingSubcommandsExist() {
        #expect(Request.Subcommand.allCases.map(\.rawValue) == ["log", "show", "diff", "rev-parse", "ls-tree", "for-each-ref"])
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
        #expect(Request(subcommand: .forEachRef, options: [.format("%(refname)")], revisions: ["refs/heads"]).arguments
            == ["for-each-ref", "--format=%(refname)", "--end-of-options", "refs/heads"])
    }

    @Test func blobReadersSwitchOffDriversAndAlwaysEndTheirRevisions() {
        let guards = Request.blobGuards
        #expect(guards == ["--no-ext-diff", "--no-textconv", "--submodule=short", "--ignore-submodules=all"])
        #expect(Request(subcommand: .show, options: [.stat], revisions: ["HEAD~1"], paths: ["src/a.swift"]).arguments
            == ["show"] + guards + ["--stat", "--end-of-options", "HEAD~1", "--", "src/a.swift"])
        #expect(Request(subcommand: .log, options: [.oneline]).arguments == ["log"] + guards + ["--oneline", "--"])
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

    @Test func filterNamesArePassedBackOnlyWhenSafe() {
        #expect(HardenedSupervisorGit.filterName("filter.lfs.clean") == "lfs")
        #expect(HardenedSupervisorGit.filterName("filter.a.b.smudge") == "a.b")
        for key in ["filter.x", "filter..clean", "filter.a=b.clean", "diff.x.command", "filter.\u{1}.clean"] {
            #expect(HardenedSupervisorGit.filterName(key) == nil)
        }
    }

    @Test func aReadRunsHardenedGitAndRefusesBeforeAnyProcess() async {
        let fake = SupervisorFakeGit { _ in ProcessResult(status: 0, stdout: Data("main\n".utf8), stderr: Data()) }
        let git = HardenedSupervisorGit(runner: fake)
        let repo = URL(fileURLWithPath: "/p/demo")
        let request = Request(subcommand: .revParse, options: [.abbrevRef], revisions: ["HEAD"])
        #expect(await git.read(request, in: repo) == .success("main\n"))
        #expect(fake.recorded == [[GitHardening.env.path, "GIT_CEILING_DIRECTORIES=/p"] + GitHardening.arguments(
            git: HardenedSupervisorGit.git, [
                "-C", "/p/demo", "--no-pager", "-c", "core.pager=cat", "--work-tree=/p/demo",
                "-c", "mailmap.file=/dev/null", "-c", "mailmap.blob=", "-c", "diff.submodule=short",
                "rev-parse", "--verify", "--abbrev-ref", "--end-of-options", "HEAD",
            ])])
        #expect(await git.read(Request(subcommand: .log, revisions: ["-p"]), in: repo) == .failure(Request.invalid))
        #expect(fake.recorded.count == 1)
        let failing = HardenedSupervisorGit(runner: SupervisorFakeGit { _ in
            ProcessResult(status: 128, stdout: Data(), stderr: Data("fatal".utf8))
        })
        #expect(await failing.read(request, in: repo) == .failure(Request.failed))
        #expect(await HardenedSupervisorGit(runner: ThrowingRunner()).read(request, in: repo) == .failure(Request.failed))
    }

    @Test func showDiffAndLsTreeGetOnlyResolvedObjectIds() async {
        let id = String(repeating: "c", count: 40)
        let fake = SupervisorFakeGit { args in
            if args.contains("rev-parse") { return ProcessResult(status: 0, stdout: Data((id + "\n").utf8), stderr: Data()) }
            // No filter configured.
            if args.contains("config") { return ProcessResult(status: 1, stdout: Data(), stderr: Data()) }
            return ProcessResult(status: 0, stdout: Data("ok".utf8), stderr: Data())
        }
        let git = HardenedSupervisorGit(runner: fake)
        let repo = URL(fileURLWithPath: "/p/demo")
        #expect(await git.read(Request(subcommand: .diff, revisions: ["HEAD~1", "HEAD"]), in: repo) == .success("ok"))
        let calls = fake.recorded
        #expect(calls[0].suffix(5) == ["rev-parse", "--verify", "--quiet", "--end-of-options", "HEAD~1^{commit}"])
        #expect(calls[1].last == "HEAD^{commit}")
        #expect(calls.last?.suffix(4) == ["--end-of-options", id, id, "--"])
        #expect(await git.resolve(Request(subcommand: .lsTree, revisions: ["main"]), in: repo)?.revisions == [id])
        #expect(fake.recorded.last?.last == "main^{tree}")
        _ = await git.resolve(Request(subcommand: .show, revisions: ["HEAD:a.txt", "v1"]), in: repo)
        #expect(fake.recorded.suffix(2).map(\.last) == ["HEAD:a.txt", "v1^{commit}"])
        // log passes its revisions as given; a revision that resolves to nothing (`^@`) or to
        // something that is not an id fails before the command runs.
        #expect(await git.resolve(Request(subcommand: .log, revisions: ["main"]), in: repo)?.revisions == ["main"])
        let empty = SupervisorFakeGit { _ in ProcessResult(status: 1, stdout: Data(), stderr: Data()) }
        #expect(await HardenedSupervisorGit(runner: empty).read(Request(subcommand: .show, revisions: ["HEAD^@"]), in: repo)
            == .failure(Request.failed))
        #expect(empty.recorded.count == 1)
        let odd = SupervisorFakeGit { _ in ProcessResult(status: 0, stdout: Data("HEAD\n".utf8), stderr: Data()) }
        #expect(await HardenedSupervisorGit(runner: odd).resolve(Request(subcommand: .show, revisions: ["x"]), in: repo) == nil)
    }

    @Test func aBlobReadEmptiesEveryConfiguredFilter() async {
        let config = "filter.lfs.clean\ngit-lfs clean\u{0}filter.evil.process\nx\u{0}extensions.objectformat\nsha256\u{0}"
        let fake = SupervisorFakeGit { args in
            args.contains("config") ? ProcessResult(status: 0, stdout: Data(config.utf8), stderr: Data())
                : ProcessResult(status: 0, stdout: Data("ok".utf8), stderr: Data())
        }
        let repo = URL(fileURLWithPath: "/p/demo")
        #expect(await HardenedSupervisorGit(runner: fake).read(Request(subcommand: .log), in: repo) == .success("ok"))
        let last = fake.recorded.last ?? []
        for name in ["evil", "lfs"] {
            for setting in ["clean=", "smudge=", "process=", "required=false"] {
                #expect(last.contains("filter.\(name).\(setting)"))
            }
        }
        #expect(last.contains("--attr-source=" + HardenedSupervisorGit.emptyTreeSHA256))
        // Nothing configured (git exits 1): the SHA-1 empty tree; an unreadable or unsafe config refuses.
        let none = SupervisorFakeGit { args in ProcessResult(status: args.contains("config") ? 1 : 0, stdout: Data(), stderr: Data()) }
        #expect(await HardenedSupervisorGit(runner: none).blobGuards(repo) == ["--attr-source=" + HardenedSupervisorGit.emptyTreeSHA1])
        let sha1 = SupervisorFakeGit { _ in ProcessResult(status: 0, stdout: Data("extensions.objectformat\nsha1\u{0}".utf8), stderr: Data()) }
        #expect(await HardenedSupervisorGit(runner: sha1).blobGuards(repo) == ["--attr-source=" + HardenedSupervisorGit.emptyTreeSHA1])
        let bare = SupervisorFakeGit { _ in ProcessResult(status: 0, stdout: Data("extensions.objectformat\u{0}".utf8), stderr: Data()) }
        #expect(await HardenedSupervisorGit(runner: bare).blobGuards(repo) == ["--attr-source=" + HardenedSupervisorGit.emptyTreeSHA1])
        let broken = SupervisorFakeGit { _ in ProcessResult(status: 128, stdout: Data(), stderr: Data()) }
        #expect(await HardenedSupervisorGit(runner: broken).read(Request(subcommand: .show), in: repo) == .failure(Request.failed))
        #expect(broken.recorded.count == 1)
        let unsafe = SupervisorFakeGit { _ in ProcessResult(status: 0, stdout: Data("filter.a=b.clean\nx\u{0}".utf8), stderr: Data()) }
        #expect(await HardenedSupervisorGit(runner: unsafe).blobGuards(repo) == nil)
    }
}

/// A runner whose process cannot start.
struct ThrowingRunner: ProcessRunning {
    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        throw URLError(.cannotOpenFile)
    }
}
