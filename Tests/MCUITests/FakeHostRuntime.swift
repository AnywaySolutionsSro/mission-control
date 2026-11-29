import Foundation
import MCHost
@testable import MCUI

/// An ntfy stream that never has a reply and never opens a connection.
struct NoReplies: NtfyStreaming {
    func read(_ url: URL, onByte: (UInt8) async -> Void) async throws {
        try await Task.sleep(for: .seconds(3_600))
    }
}

extension HostRuntime {
    /// The tmux server every test host names. Nothing ever runs it: the runner is a fake.
    nonisolated static let fakeTmuxServer = "mc-fake"
    /// The boot time a test host reads.
    nonisolated static let fakeBootTime = Date(timeIntervalSince1970: 1_790_000_000)

    /// A host for tests. Everything that would reach the real system is a fake unless the
    /// test passes its own: no process runs, no git (`GitTools.none`), nothing is posted, the Keychain is a box in
    /// memory, no login shell is asked, nothing keeps the Mac awake, no agent can start
    /// and no process can be killed. Its home is a folder beside the host folder.
    ///
    /// The one place in `Tests/` that builds a `HostRuntime` (`LiveDefaultsTests`).
    @MainActor static func fake(
        paths: HostPaths,
        hookBinary: URL?,
        tmuxServer: String = HostRuntime.fakeTmuxServer,
        home: String? = nil,
        runner: any ProcessRunning = NoTmuxRunner(),
        updateRunner: any ProcessRunning = NoTmuxRunner(),
        git: GitTools = .none,
        http: any HTTPPosting = NoHTTP(),
        replies: any NtfyStreaming = NoReplies(),
        secrets: any PhoneSecretStoring = InMemorySecrets(),
        loginItem: LoginItem? = nil,
        loginPath: LoginShellPath? = nil,
        keys: any APIKeyProvider = NoAPIKey(),
        powerAssertions: any PowerAssertions = NoPowerAssertions(),
        bootTime: @escaping @Sendable () -> Date? = { HostRuntime.fakeBootTime },
        agentRuntime: AgentRuntime = .unavailable,
        orphanProbe: OrphanReaper.Probe = .none,
        runsInitiative: Bool = false,
        log: (@Sendable (String) -> Void)? = nil
    ) -> HostRuntime {
        HostRuntime(
            paths: paths, hookBinary: hookBinary, tmuxServer: tmuxServer,
            home: home ?? paths.root.deletingLastPathComponent().appendingPathComponent("fake-home").path,
            runner: runner, updateRunner: updateRunner, git: git, hookProcesses: NoHookProcesses(), portRunner: runner, http: http, replies: replies, secrets: secrets,
            loginItem: loginItem, loginPath: loginPath, keys: keys, powerAssertions: powerAssertions, bootTime: bootTime,
            agentRuntime: agentRuntime, orphanProbe: orphanProbe, runsInitiative: runsInitiative, log: log)
    }
}

/// Runs no hook test: every call reads as a hook that never started.
struct NoHookProcesses: HookProcessRunning {
    func run(_ call: HookProcessCall, timeout: Duration, maxOutputBytes: Int) async -> HookProcessOutput {
        HookProcessOutput(status: nil, timedOut: false, stdout: Data(), stderr: Data())
    }
}
