import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The supervisor's only git: fixed read-only subcommands and flags, the model's values
/// after `--end-of-options` or `--`, through the hardened environment.
@Suite struct SupervisorGitReadingTests {
    typealias Request = SupervisorGitRequest

    @Test func onlyReadingSubcommandsExist() {
        #expect(Request.Subcommand.allCases.map(\.rawValue)
            == ["log", "show", "diff", "status", "rev-parse", "ls-tree", "for-each-ref"])
    }

    @Test func everyOptionIsAFixedFlag() {
        let options: [(Request.Option, String)] = [
            (.noColor, "--no-color"), (.oneline, "--oneline"), (.stat, "--stat"), (.numstat, "--numstat"),
            (.nameOnly, "--name-only"), (.nameStatus, "--name-status"), (.noPatch, "--no-patch"),
            (.noRenames, "--no-renames"), (.porcelain, "--porcelain=v1"), (.branch, "--branch"),
            (.abbrevRef, "--abbrev-ref"), (.verify, "--verify"), (.recursive, "-r"), (.maxCount(5), "--max-count=5"),
            (.maxCount(-3), "--max-count=1"), (.unified(3), "--unified=3"), (.unified(-1), "--unified=0"),
            (.format("%h %s"), "--format=%h %s"),
        ]
        for (option, argument) in options {
            #expect(option.argument == argument)
        }
    }

    @Test func valuesGoAfterTheirSeparators() {
        #expect(Request(subcommand: .status, options: [.porcelain]).arguments == ["status", "--porcelain=v1"])
        #expect(Request(subcommand: .show, options: [.stat], revisions: ["HEAD~1"], paths: ["src/a.swift"]).arguments
            == ["show", "--stat", "--end-of-options", "HEAD~1", "--", "src/a.swift"])
        #expect(Request(subcommand: .diff, paths: ["-x"]).arguments == ["diff", "--", "-x"])
    }

    @Test func hostileValuesNeverReachGit() {
        let hostile: [Request] = [
            Request(subcommand: .log, revisions: ["--output=/tmp/x"]),
            Request(subcommand: .log, revisions: ["-n"]),
            Request(subcommand: .log, revisions: ["main\nHEAD"]),
            Request(subcommand: .log, revisions: [""]),
            Request(subcommand: .show, paths: ["a\u{0}b"]),
            Request(subcommand: .show, paths: [String(repeating: "a", count: Request.maxValueBytes + 1)]),
            Request(subcommand: .log, options: [.format("%s\n%x00")]),
            Request(subcommand: .log, revisions: Array(repeating: "HEAD", count: Request.maxValues + 1)),
        ]
        for request in hostile {
            #expect(request.arguments == nil)
        }
        #expect(Request.isPlain("HEAD~3"))
        #expect(Request(subcommand: .log, revisions: Array(repeating: "HEAD", count: Request.maxValues)).arguments != nil)
    }

    @Test func aReadRunsHardenedGitAndRefusesBeforeAnyProcess() async {
        let fake = SupervisorFakeGit { _ in ProcessResult(status: 0, stdout: Data("main\n".utf8), stderr: Data()) }
        let git = HardenedSupervisorGit(runner: fake)
        let repo = URL(fileURLWithPath: "/p/demo")
        let request = Request(subcommand: .revParse, options: [.abbrevRef], revisions: ["HEAD"])
        #expect(await git.read(request, in: repo) == .success("main\n"))
        #expect(fake.recorded == [[GitHardening.env.path]
            + ProjectContextGatherer.gitArguments(repo: repo, ["rev-parse", "--abbrev-ref", "--end-of-options", "HEAD"])])
        #expect(await git.read(Request(subcommand: .log, revisions: ["-p"]), in: repo) == .failure(Request.invalid))
        #expect(fake.recorded.count == 1)
        let failing = HardenedSupervisorGit(runner: SupervisorFakeGit { _ in
            ProcessResult(status: 128, stdout: Data(), stderr: Data("fatal".utf8))
        })
        #expect(await failing.read(request, in: repo) == .failure(Request.failed))
        #expect(await HardenedSupervisorGit(runner: ThrowingRunner()).read(request, in: repo) == .failure(Request.failed))
    }

    @Test func aRealRepositoryAnswersAndOptionsAfterTheSeparatorAreOnlyNames() async throws {
        let project = try TempProject()
        defer { project.cleanup() }
        let runner = SystemProcessRunner()
        let git = URL(fileURLWithPath: "/usr/bin/git")
        let setup = [
            ["init", "-q"], ["add", "."],
            ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "first"],
        ]
        for step in setup {
            _ = try await runner.run(git, ["-C", project.root.path] + step, stdin: nil)
        }
        let reader = HardenedSupervisorGit(runner: runner)
        let log = await reader.read(Request(subcommand: .log, options: [.format("%s")], revisions: ["HEAD"]), in: project.root)
        #expect(log == .success("first\n"))
        // A revision that looks like an option is a name after --end-of-options: git finds no such revision.
        let output = project.base.appendingPathComponent("leak")
        let request = Request(subcommand: .log, revisions: ["HEAD"], paths: ["--output=\(output.path)"])
        _ = await reader.read(request, in: project.root)
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }
}

/// A runner whose process cannot start.
private struct ThrowingRunner: ProcessRunning {
    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        throw URLError(.cannotOpenFile)
    }
}
