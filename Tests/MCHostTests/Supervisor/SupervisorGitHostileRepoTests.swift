import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A real repository whose config, attributes and work tree setting name a program for every
/// hook git reads blobs through. No accepted request may start it, and no request reads a
/// file outside the repository.
@Suite struct SupervisorGitHostileRepoTests {
    typealias Request = SupervisorGitRequest

    struct Repo {
        let project: TempProject
        let marker: URL
        let outside: URL

        var root: URL { project.root }
    }

    static func git(_ repo: URL, _ args: [String]) async throws {
        let result = try await SystemProcessRunner().run(URL(fileURLWithPath: "/usr/bin/git"), ["-C", repo.path] + args, stdin: nil)
        #expect(result.status == 0, "git \(args)")
    }

    /// Two commits, then every program-running key planted, then the work tree changed.
    static func hostile() async throws -> Repo {
        let project = try TempProject()
        let marker = project.base.appendingPathComponent("marker")
        let outside = project.base.appendingPathComponent("outside.txt")
        // A mailmap outside the repository that would rename the author.
        try Data("Outside Name <t@example.invalid>\n".utf8).write(to: outside)
        let program = project.base.appendingPathComponent("evil.sh")
        try Data("#!/bin/sh\necho ran >> '\(marker.path)'\nfor last; do :; done\n[ -f \"$last\" ] && cat \"$last\" || cat\n".utf8)
            .write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        try project.write("a.txt", "one\n")
        try project.write("b.txt", "two\n")
        try project.write(".gitattributes", "a.txt diff=evil filter=evilf\n")
        let commit = ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "-m"]
        try await git(project.root, ["init", "-q"])
        try await git(project.root, ["add", "."])
        try await git(project.root, commit + ["first"])
        try project.write("a.txt", "one more\n")
        try project.write("b.txt", "two more\n")
        try await git(project.root, ["add", "."])
        try await git(project.root, commit + ["second"])
        let keys = [
            "diff.external", "diff.evil.command", "diff.evil.textconv", "filter.evilf.clean", "filter.evilf.smudge",
            "filter.evilf.process", "core.pager", "pager.log", "pager.diff", "pager.show",
        ]
        for key in keys {
            try await git(project.root, ["config", key, program.path])
        }
        try await git(project.root, ["config", "filter.evilf.required", "true"])
        try await git(project.root, ["config", "core.worktree", project.base.path])
        try await git(project.root, ["config", "mailmap.file", outside.path])
        try project.write(".git/info/attributes", "b.txt diff=evil filter=evilf\n")
        try project.write("a.txt", "changed in the work tree\n")
        try project.write("b.txt", "changed too\n")
        return Repo(project: project, marker: marker, outside: outside)
    }

    static let accepted: [Request] = [
        Request(subcommand: .log, options: [.maxCount(2), .format("%h %aN %s")]),
        Request(subcommand: .log, options: [.stat, .maxCount(2)]),
        Request(subcommand: .log, options: [.numstat, .maxCount(2)], paths: ["a.txt", "b.txt"]),
        Request(subcommand: .log, options: [.nameStatus, .maxCount(2)], revisions: ["HEAD"]),
        Request(subcommand: .show, revisions: ["HEAD"]),
        Request(subcommand: .show, options: [.unified(5)], revisions: ["HEAD"], paths: ["a.txt"]),
        Request(subcommand: .show, options: [.stat], revisions: ["HEAD"]),
        Request(subcommand: .show, revisions: ["HEAD:a.txt"]),
        Request(subcommand: .show, revisions: ["HEAD~1:b.txt"]),
        Request(subcommand: .diff, revisions: ["HEAD~1", "HEAD"]),
        Request(subcommand: .diff, options: [.stat], revisions: ["HEAD~1", "HEAD"]),
        Request(subcommand: .diff, options: [.nameOnly], revisions: ["HEAD~1", "HEAD"], paths: ["a.txt"]),
        Request(subcommand: .diff, options: [.unified(1)], revisions: ["HEAD~1", "HEAD"], paths: ["b.txt"]),
        Request(subcommand: .revParse, options: [.abbrevRef], revisions: ["HEAD"]),
        Request(subcommand: .lsTree, options: [.recursive], revisions: ["HEAD"]),
        Request(subcommand: .forEachRef, options: [.format("%(refname)")], revisions: ["refs/heads"]),
    ]

    @Test func noAcceptedRequestStartsARepositoryProgram() async throws {
        let repo = try await Self.hostile()
        defer { repo.project.cleanup() }
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner())
        for request in Self.accepted {
            let result = await reader.read(request, in: repo.root)
            guard case .success(let output) = result else {
                Issue.record("\(request) failed")
                continue
            }
            #expect(!output.contains("Outside Name"), "\(request) read the outside file")
            #expect(!FileManager.default.fileExists(atPath: repo.marker.path), "\(request) ran a repository program")
        }
        // The diffs show the commits' contents, not the work tree's.
        let diff = await reader.read(Self.accepted[9], in: repo.root)
        #expect((try? diff.get())?.contains("+one more") == true)
        #expect((try? diff.get())?.contains("changed") == false)
    }

    /// The plants are live: without the facade's guards, git runs the program and reads the
    /// outside mailmap.
    @Test func thePlantedProgramsRunForAnUnguardedRead() async throws {
        let repo = try await Self.hostile()
        defer { repo.project.cleanup() }
        let runner = SystemProcessRunner()
        let diff = ProjectContextGatherer.gitArguments(repo: repo.root, ["--work-tree=" + repo.root.path, "diff"])
        _ = try await runner.run(GitHardening.env, diff, stdin: nil)
        #expect(FileManager.default.fileExists(atPath: repo.marker.path))
        let log = ProjectContextGatherer.gitArguments(repo: repo.root, ["log", "--max-count=1", "--format=%aN"])
        let named = try await runner.run(GitHardening.env, log, stdin: nil)
        #expect(String(decoding: named.stdout, as: UTF8.self).contains("Outside Name"))
    }

    @Test func noIndexFormsFailAndReadNothingOutside() async throws {
        let repo = try await Self.hostile()
        defer { repo.project.cleanup() }
        let reader = HardenedSupervisorGit(runner: SystemProcessRunner())
        // Files of the work tree given as revisions are not revisions: `--` keeps git from
        // comparing them as files.
        #expect(await reader.read(Request(subcommand: .diff, revisions: ["a.txt", "b.txt"]), in: repo.root)
            == .failure(Request.failed))
        let refused = [
            Request(subcommand: .diff, revisions: [repo.outside.path, "/dev/null"]),
            Request(subcommand: .diff, revisions: ["../outside.txt", "a.txt"]),
            Request(subcommand: .diff, revisions: ["HEAD"]),
            Request(subcommand: .show, revisions: ["HEAD:../outside.txt"]),
        ]
        for request in refused {
            #expect(await reader.read(request, in: repo.root) == .failure(Request.invalid))
        }
        #expect(!FileManager.default.fileExists(atPath: repo.marker.path))
    }
}
