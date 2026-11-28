import Foundation
import MCCore
import Synchronization
import Testing
@testable import MCHost

private final class LogLines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

/// Sessions get the login-shell PATH, and settings always run the host's own `mc-hook`.
@Suite struct HostEngineHookPathTests {
    @Test func startSessionPassesThePathToTmux() async throws {
        let harness = try EngineHarness(sessionPath: { "/opt/homebrew/bin:/usr/bin:/bin" })
        defer { harness.cleanup() }
        #expect(await harness.engine.handle(.startSession(projectPath: harness.projectPath, prompt: nil)).isEmpty)
        let session = try #require(try harness.store.sessions().first)
        let settings = harness.paths.settingsDir.appendingPathComponent(session.id + ".json")
        #expect(harness.runner.calls == [[
            "new-session", "-d", "-s", session.name, "-c", harness.projectPath,
            "-e", "CLAUDE_CODE_ENABLE_TODO_TOOLS=1",
            "-e", "MC_HOOK_SOCKET=\(harness.paths.hookSocket.path)", "-e", "MC_SESSION_ID=\(session.id)",
            "-e", "PATH=\(SessionPath.cleaned("/opt/homebrew/bin:/usr/bin:/bin"))",
            // tmux gives a new pane the requesting process's PATH, whatever -e says: the wrapper
            // sets it again (live bug: sessions ran with /usr/bin:/bin:/usr/sbin:/sbin, no node).
            "--", "/usr/bin/env", "PATH=\(SessionPath.cleaned("/opt/homebrew/bin:/usr/bin:/bin"))",
            "/opt/claude/bin/claude", "--settings", settings.path, "--permission-mode", "default",
            "--session-id", session.id,
        ]])
    }

    /// Without a session PATH or a log, sessions keep tmux's PATH and failures are dropped.
    @Test func theDefaultsAddNoPathAndLogNothing() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let engine = HostEngine(
            store: harness.store, rules: RuleEngine(),
            tmux: TmuxController(runner: harness.runner, tmux: URL(fileURLWithPath: "/usr/bin/false"), server: "mc-fake"),
            notifier: nil, paths: harness.paths, config: harness.config, hookBinary: harness.hookBinary,
            clock: { Date() }
        )
        try harness.addSession(id: "s-9")
        symlink("/private/etc/hosts", harness.paths.settingsDir.appendingPathComponent("s-9.json").path)
        try await engine.start()
        #expect(await engine.handle(.startSession(projectPath: harness.projectPath, prompt: nil)).isEmpty)
        let start = try #require(harness.runner.calls.first { $0.first == "new-session" })
        #expect(!start.contains { $0.hasPrefix("PATH=") })
    }

    @Test func startRewritesTheSettingsOfEarlierSessions() async throws {
        let lines = LogLines()
        let harness = try EngineHarness(log: lines.append)
        defer { harness.cleanup() }
        let moved = URL(fileURLWithPath: "/Applications/Mission Control.app/Contents/MacOS/mc-hook")
        let current = try WorkerSettings.make(hookBinary: harness.hookBinary)
        // s-1 ran from the old bundle, s-2 is already current, s-3 never got settings, and
        // s-4 has a symlink where its settings should be.
        try harness.addSession(id: "s-1")
        _ = try harness.paths.writeSettings(try WorkerSettings.make(hookBinary: moved), sessionId: "s-1")
        try harness.addSession(id: "s-2", status: .done)
        _ = try harness.paths.writeSettings(current, sessionId: "s-2")
        try harness.addSession(id: "s-3")
        try harness.addSession(id: "s-4")
        let link = harness.paths.settingsDir.appendingPathComponent("s-4.json")
        symlink("/private/etc/hosts", link.path)

        try await harness.engine.start()

        let dir = harness.paths.settingsDir
        #expect(try Data(contentsOf: dir.appendingPathComponent("s-1.json")) == current)
        #expect(try Data(contentsOf: dir.appendingPathComponent("s-2.json")) == current)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("s-3.json").path))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "/private/etc/hosts")
        #expect(lines.all.contains("host: settings of session s-1 now run \(harness.hookBinary.path)"))
        #expect(!lines.all.contains { $0.contains("session s-2") })
        #expect(lines.all.contains { $0.hasPrefix("host: could not rewrite the settings of session s-4") })
    }
}
