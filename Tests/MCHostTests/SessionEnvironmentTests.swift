import Foundation
import Testing
@testable import MCHost

@Suite struct SessionPathTests {
    @Test func dropsPerShellMissingAndDuplicateFoldersAndAddsHomebrew() {
        let existing: Set<String> = ["/Users/u/.local/bin", "/usr/bin", "/bin", "/opt/homebrew/bin", "/opt/homebrew/sbin"]
        let path = "/Users/u/.local/state/fnm_multishells/75904_1/bin:/Users/u/.local/bin::/gone:/usr/bin:/usr/bin:/bin"
        #expect(SessionPath.cleaned(path, isDirectory: existing.contains)
            == "/Users/u/.local/bin:/usr/bin:/bin:/opt/homebrew/bin:/opt/homebrew/sbin")
        #expect(SessionPath.cleaned("/opt/homebrew/bin:/bin", isDirectory: existing.contains) == "/opt/homebrew/bin:/bin:/opt/homebrew/sbin")
    }

    @Test func theDefaultCheckSeesRealFolders() {
        #expect(SessionPath.cleaned("/usr/bin:/definitely/not/here").hasPrefix("/usr/bin"))
    }
}

@Suite struct LeakedVariableTests {
    @Test(arguments: [
        "CLAUDE_CODE_CHILD_SESSION", "CLAUDECODE", "CLAUDE_CODE_MESSAGING_TOKEN", "CODEX_HOME", "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY", "GITHUB_TOKEN", "AWS_SECRET_ACCESS_KEY", "DB_PASSWORD", "SOME_APIKEY", "AI_AGENT",
    ])
    func agentAndSecretVariablesLeak(_ name: String) {
        #expect(TmuxController.isLeakedVariable(name))
    }

    @Test(arguments: ["PATH", "HOME", "MC_SESSION_ID", "MC_HOOK_SOCKET", "LANG", "TERM"])
    func ordinaryVariablesDoNot(_ name: String) {
        #expect(!TmuxController.isLeakedVariable(name))
    }

    @Test func aSessionStartsWithoutTheLeakedVariablesAndTheServerIsScrubbed() async throws {
        let runner = FakeProcessRunner(results: [FakeProcessRunner.ok("CLAUDE_CODE_CHILD_SESSION=1\n=\nPATH=/x\n-CLAUDE_GONE\nGITHUB_TOKEN=t\n")])
        let tmux = TmuxController(
            runner: runner, tmux: URL(fileURLWithPath: "/t"), server: "s",
            appEnvironment: ["CLAUDECODE": "1", "HOME": "/h", "MC_SESSION_ID": "x"], scrubsServerEnvironment: true)
        try await tmux.start(name: "s1", cwd: URL(fileURLWithPath: "/p"), env: ["MC_SESSION_ID": "s1"], command: ["claude"])
        let calls = runner.calls.map(\.args)
        #expect(calls.contains(["-L", "s", "set-environment", "-g", "-u", "CLAUDE_CODE_CHILD_SESSION"]))
        #expect(calls.contains(["-L", "s", "set-environment", "-g", "-u", "GITHUB_TOKEN"]))
        let start = try #require(calls.last)
        #expect(Array(start.suffix(9)) == [
            "--", "/usr/bin/env", "-u", "CLAUDECODE", "-u", "CLAUDE_CODE_CHILD_SESSION", "-u", "GITHUB_TOKEN", "claude",
        ])
    }

    /// A restart or resume in the session's pane runs under the same scrubbing as its start.
    @Test func aRespawnedPaneRunsWithoutTheLeakedVariablesToo() async throws {
        let runner = FakeProcessRunner(results: [FakeProcessRunner.ok("CLAUDE_CODE_CHILD_SESSION=1\nPATH=/x\n")])
        let tmux = TmuxController(
            runner: runner, tmux: URL(fileURLWithPath: "/t"), server: "s",
            appEnvironment: ["ANTHROPIC_API_KEY": "k", "CLAUDE_CODE_ENABLE_TODO_TOOLS": "0"], scrubsServerEnvironment: true)
        try await tmux.respawn(
            name: "s1", cwd: URL(fileURLWithPath: "/p"),
            env: ["CLAUDE_CODE_ENABLE_TODO_TOOLS": "1", "MC_SESSION_ID": "s1"], command: ["claude", "--resume", "c"])
        let calls = runner.calls.map(\.args)
        #expect(calls.contains(["-L", "s", "set-environment", "-g", "-u", "CLAUDE_CODE_CHILD_SESSION"]))
        let respawn = try #require(calls.last)
        #expect(respawn.contains("respawn-pane"))
        // What the session is given on purpose stays; everything else that leaks is unset.
        #expect(respawn.contains("CLAUDE_CODE_ENABLE_TODO_TOOLS=1"))
        #expect(Array(respawn.suffix(9)) == [
            "--", "/usr/bin/env", "-u", "ANTHROPIC_API_KEY", "-u", "CLAUDE_CODE_CHILD_SESSION", "claude", "--resume", "c",
        ])

        let plain = FakeProcessRunner()
        try await TmuxController(runner: plain, tmux: URL(fileURLWithPath: "/t"), server: "s")
            .respawn(name: "s1", cwd: URL(fileURLWithPath: "/p"), env: [:], command: ["claude"])
        #expect(plain.calls.last?.args.suffix(2) == ["--", "claude"])
    }

    @Test func nothingToScrubKeepsTheCommandAsIs() async throws {
        let runner = FakeProcessRunner()
        let tmux = TmuxController(runner: runner, tmux: URL(fileURLWithPath: "/t"), server: "s")
        try await tmux.start(name: "s1", cwd: URL(fileURLWithPath: "/p"), env: [:], command: ["claude"])
        #expect(runner.calls.last?.args.suffix(2) == ["--", "claude"])
    }
}
