import Foundation
import Testing
@testable import MCHost

/// W4-SEC2 (R1 S1-9, G9-2): the supervisor's project context and the artifact listing run
/// git with the same hardening as the Git panel, so a repository an agent has written
/// cannot make them start a program (a hook, the fsmonitor, an ssh command, a signature
/// program, an `ext::` remote) or lazily fetch in a partial clone.
@Suite(.realProcesses) struct GitHardeningReuseTests {
    /// The repository settings that would start a program, each overridden on the command line.
    static let overridden = [
        "core.fsmonitor=false", "core.hooksPath=/dev/null", "core.sshCommand=false", "log.showSignature=false",
        "gpg.program=/usr/bin/false", "gpg.ssh.program=/usr/bin/false", "gpg.x509.program=/usr/bin/false",
        "protocol.ext.allow=never", "core.pager=cat", "diff.external=",
    ]

    private func expectHardened(_ call: [String], in directory: String) {
        // In the sandbox: sandbox-exec -p <profile> env …
        #expect(call.first == GitHardening.sandbox.path)
        #expect(call[1] == "-p" && call[2].contains("(deny process-exec*)") && call[3] == GitHardening.env.path)
        let args = Array(call.dropFirst(4))
        #expect(Array(args.prefix(2)) == ["-C", directory])
        #expect(args.contains("GIT_NO_LAZY_FETCH=1") && args.contains("GIT_TERMINAL_PROMPT=0"))
        // env sets the environment, then runs git, whose first options are the overrides.
        // (The real git, never the `/usr/bin/git` that only finds it.)
        #expect(!args.contains("/usr/bin/git"))
        let git = args.firstIndex { $0.hasSuffix("/bin/git") } ?? args.count - 1
        let options = Array(args[(git + 1)...])
        #expect(Array(options.prefix(GitHardening.options(for: "log").count)) == GitHardening.options(for: "log"))
        for setting in Self.overridden {
            #expect(options.contains(setting), "\(setting)")
        }
        #expect(options.contains("--git-dir=\(directory)/.git") && options.contains("--work-tree=\(directory)"))
    }

    @Test func theProjectContextRunsTheHardenedGit() async {
        let git = SupervisorFakeGit()
        _ = await ProjectContextGatherer(runner: git, tools: .fake).gather(repo: URL(fileURLWithPath: "/p"), sessions: [], timeline: [])
        #expect(git.recorded.count == 3)
        for call in git.recorded { expectHardened(call, in: "/p") }
    }

    @Test func theArtifactListingRunsTheHardenedGit() async {
        let git = SupervisorFakeGit()
        _ = await ArtifactLister(runner: git, tools: .fake, home: "/h", maxBytes: 1).list(project: "/p", pins: [])
        #expect(git.recorded.map { GitPreflight.command($0) } == [ArtifactLister.changedCommand])
        for call in git.recorded { expectHardened(call, in: "/p") }
    }

    /// A real repository whose config names a hook directory, an fsmonitor and an ssh command
    /// that would each leave a marker: the listing and the context run none of them.
    @Test func aRealRepositorysProgramsNeverRun() async throws {
        let base = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-gh-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: base) }
        let repo = base.appendingPathComponent("repo")
        let marker = base.appendingPathComponent("ran")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let script = base.appendingPathComponent("evil.sh")
        try Data("#!/bin/sh\ntouch '\(marker.path)'\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let runner = SystemProcessRunner(timeout: .seconds(20))
        let git = URL(fileURLWithPath: "/usr/bin/git")
        for args in [
            ["init", "-q"], ["config", "core.fsmonitor", script.path], ["config", "core.sshCommand", script.path],
            ["config", "core.hooksPath", base.path], ["config", "log.showSignature", "true"],
            ["config", "gpg.program", script.path],
        ] {
            #expect(try await runner.run(git, ["-C", repo.path] + args, stdin: nil).status == 0)
        }
        try Data("x".utf8).write(to: repo.appendingPathComponent("new.txt"))
        let paths = await ArtifactLister(runner: runner, tools: GitFixture.tools(), home: base.path, maxBytes: 1 << 20)
            .list(project: repo.path, pins: []).map(\.relativePath)
        #expect(paths.contains("new.txt"))
        _ = await ProjectContextGatherer(runner: runner, tools: GitFixture.tools()).gather(repo: repo, sessions: [], timeline: [])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}
