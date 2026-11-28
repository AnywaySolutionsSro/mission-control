import Darwin
import Foundation
import MCClient
import MCHost
import MCProtocol
import Synchronization
import Testing
@testable import MCUI

/// A tmux with no server running whose other commands succeed; records each call.
private final class StartingTmuxRunner: ProcessRunning, Sendable {
    private let recorded = Mutex<[[String]]>([])

    var calls: [[String]] { recorded.withLock { $0 } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        recorded.withLock { $0.append(args) }
        if args.contains("list-sessions") {
            return ProcessResult(status: 1, stdout: Data(), stderr: Data("no server running on /tmp/x".utf8))
        }
        return ProcessResult(status: 0, stdout: Data(), stderr: Data())
    }
}

private final class LogLines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

@MainActor
@Suite(.serialized)
struct HostRuntimeHookPathTests {
    @Test func sessionsRunTheInstalledHookWithTheLoginPath() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        let project = root.base.appendingPathComponent("projects/demo")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".git"), withIntermediateDirectories: true)
        let bundled = URL(fileURLWithPath: "/usr/bin/true")
        let runner = StartingTmuxRunner()
        let lines = LogLines()
        let runtime = HostRuntime(
            paths: root.paths, hookBinary: bundled, runner: runner, http: NoHTTP(),
            loginPath: stubLoginPath(), powerAssertions: NoPowerAssertions(), log: lines.append
        )
        try await runtime.start()
        defer { runtime.stop() }
        #expect(try Data(contentsOf: root.paths.installedHook) == Data(contentsOf: bundled))
        #expect(lines.all.contains("host: installed mc-hook at \(root.paths.installedHook.path)"))

        let channel = try LocalSocketChannel(path: runtime.controlSocketPath)
        try await channel.write(LineCodec.encode(ClientMessage.startSession(projectPath: project.path, prompt: nil)))
        var start: [String]?
        for _ in 0..<500 where start == nil {
            start = runner.calls.first { $0.contains("new-session") }
            if start == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        await channel.close()
        let args = try #require(start)
        // R1 G5-1: the server is started with the app's locked configuration, written 0600,
        // and a server already running is given it first.
        let config = root.paths.tmuxConfig.path
        #expect(Array(args.dropFirst(2).prefix(3)) == ["-f", config, "new-session"])
        #expect(try String(contentsOfFile: config, encoding: .utf8) == TmuxLockdown.config)
        var info = stat()
        #expect(lstat(config, &info) == 0 && info.st_mode & 0o7777 == 0o600)
        let sourced = try #require(runner.calls.firstIndex { $0.suffix(2) == ["source-file", config] })
        #expect(sourced < (try #require(runner.calls.firstIndex(of: args))))
        #expect(args.contains("PATH=\(SessionPath.cleaned(stubbedSessionPath))"))
        let settingsPath = try #require(args.firstIndex(of: "--settings").map { args[$0 + 1] })
        #expect(try Data(contentsOf: URL(fileURLWithPath: settingsPath)) == WorkerSettings.make(hookBinary: root.paths.installedHook))
    }

    @Test func aRefusedInstallFallsBackToTheBundledHook() async throws {
        let root = try HostRoot()
        defer { root.cleanUp() }
        try FileManager.default.createDirectory(at: root.paths.binDir, withIntermediateDirectories: false)
        chmod(root.paths.binDir.path, 0o700)
        symlink("/usr/bin/false", root.paths.installedHook.path)
        symlink("/etc/hosts", root.paths.tmuxConfig.path)
        let lines = LogLines()
        let runtime = HostRuntime(
            paths: root.paths, hookBinary: URL(fileURLWithPath: "/usr/bin/true"), runner: NoTmuxRunner(), http: NoHTTP(),
            loginPath: nil, powerAssertions: NoPowerAssertions(), log: lines.append
        )
        try await runtime.start()
        runtime.stop()
        #expect(lines.all.contains { $0.hasPrefix("host: could not install mc-hook") && $0.hasSuffix("sessions run /usr/bin/true") })
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.paths.installedHook.path) == "/usr/bin/false")
        // A planted link where the tmux configuration goes is neither followed nor replaced.
        #expect(lines.all.contains { $0.hasPrefix("host: could not write \(root.paths.tmuxConfig.path)") })
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.paths.tmuxConfig.path) == "/etc/hosts")
    }
}
