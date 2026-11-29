import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// Starting a broker: what the launcher program is given, what its status means to the
/// host, and the installed copies of the program.
@Suite(.realProcesses) struct BrokerLauncherTests {
    private typealias F = TransportFixture

    private func failure(_ launcher: BrokerLauncher, _ arguments: BrokerArguments, build: String = FakeBroker.build) async -> BrokerLaunchFailure? {
        do {
            try await launcher.launch(arguments, build: build)
            return nil
        } catch {
            return error
        }
    }

    private func arguments(
        _ f: F, agent: String = "/bin/sh", _ agentArguments: [String] = ["-c", "cat"], environment: [String: String] = [:],
        sessionId: String = F.id, dataRoot: URL? = nil
    ) -> BrokerArguments {
        BrokerArguments(
            sessionId: sessionId, dataRoot: dataRoot ?? f.root.url,
            agent: TransportSpec(
                executable: URL(fileURLWithPath: agent), arguments: agentArguments, environment: environment,
                workingDirectory: URL(fileURLWithPath: "/tmp", isDirectory: true)),
            ephemeralPrefixes: [Data(#"{"type":"stream_event""#.utf8)], keepAwake: true, detach: false)
    }

    /// Replaces the installed program of the fixture with a shell script.
    private func script(_ f: F, _ body: String) throws {
        let binary = f.paths.installedBinary(build: FakeBroker.build)
        try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: binary)
        chmod(binary.path, 0o700)
    }

    // MARK: What the launcher is given

    @Test func theAgentsEnvironmentGoesThroughTheLaunchersEnvironmentNeverItsArguments() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let arguments = arguments(
            f,
            environment: [
                "PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "ANTHROPIC_API_KEY": "sk-ant-placeholder-0001", "OPENAI_API_KEY": "sk-placeholder-0002",
                "CODEX_API_KEY": "placeholder-0003", "CODEX_HOME": "/Users/someone/.codex-other", "CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work",
                "CLAUDECODE": "1", "MC_SESSION_ID": "s",
            ])
        #expect(await failure(f.launcher, arguments) == nil)
        let request = try #require(f.launches.requests.first)
        #expect(f.launches.requests.count == 1)
        #expect(request.executable.path == f.paths.installedBinary(build: FakeBroker.build).path)
        #expect(request.arguments == arguments.argv(detach: true))
        #expect(request.arguments.last == "--detach")
        // Subscriptions only: no API key and no other home reaches the agent. Claude's own folder stays.
        #expect(request.environment == ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work"])
        #expect(!request.arguments.contains { $0.contains("placeholder") || $0.contains("/Users/someone") })
        // The wait for the launcher is over: nothing sleeps on.
        #expect(await eventually { f.clock.sleepers == 0 })
    }

    @Test func theLaunchersStatusSaysWhyNoBrokerStarted() async throws {
        let f = try F()
        defer { f.cleanUp() }
        for status in [BrokerStatus.usage, BrokerStatus.notReady, BrokerStatus.agentFailed, BrokerStatus.spawnFailed, BrokerStatus.unusable,
                       BrokerStatus.journalFailed, BrokerStatus.busy, 137, -1] {
            f.launches.answer([.success(status)])
            #expect(await failure(f.launcher, arguments(f)) == .status(status))
        }
        f.launches.answer([.failure(.spawnFailed(errno: EAGAIN))])
        #expect(await failure(f.launcher, arguments(f)) == .launcher(.spawnFailed(errno: EAGAIN)))
    }

    @Test func aLauncherThatDoesNotReturnIsNotWaitedForAndIsEnded() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let cancelled = Mutex(false)
        let launcher = BrokerLauncher(
            paths: f.paths,
            runner: { _ in
                try? await Task.sleep(for: .seconds(86_400))
                cancelled.withLock { $0 = Task.isCancelled }
                return .success(BrokerStatus.ok)
            }, clock: f.clock.clock, timeout: .seconds(15))
        let arguments = arguments(f)
        let launch = Task { await failure(launcher, arguments) }
        #expect(await f.clock.waitForSleepers())
        f.clock.advance(by: .seconds(14))
        #expect(f.clock.sleepers == 1)
        f.clock.advance(by: .seconds(1))
        #expect(await launch.value == .timedOut)
        #expect(await eventually { cancelled.withLock { $0 } })
    }

    // MARK: What is never started

    @Test func argumentsThatAreNotABrokersStartNothing() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let elsewhere = URL(fileURLWithPath: realTemporaryDirectory(), isDirectory: true).appendingPathComponent("elsewhere", isDirectory: true)
        let refused = [
            arguments(f, dataRoot: elsewhere), arguments(f, agent: "/bin/s\u{7}h"), arguments(f, agent: "/bin/../bin/sh"),
            arguments(f, sessionId: "not-a-session"), arguments(f, sessionId: ""),
            arguments(f, Array(repeating: "x", count: 1_025)), arguments(f, [String(repeating: "x", count: (128 << 10) + 1)]),
        ]
        for arguments in refused {
            #expect(await failure(f.launcher, arguments) == .invalidArguments)
        }
        // A NUL would cut a string short, and a name with `=` would set another variable.
        let malformed = [
            arguments(f, ["a\u{0}b"]), arguments(f, environment: ["A=B": "x"]), arguments(f, environment: ["": "x"]),
            arguments(f, environment: ["A": "x\u{0}y"]), arguments(f, environment: ["A\u{0}": "x"]),
        ]
        for arguments in malformed {
            #expect(await failure(f.launcher, arguments) == .invalidArguments)
        }
        #expect(f.launches.requests.isEmpty)
        // The real runner refuses the same by itself: Foundation would end the app on a NUL.
        let request = BrokerLaunchRequest(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["sh", "-c", "exit 0\u{0}"], environment: [:])
        #expect(await BrokerLauncher.run(request) == .failure(.spawnFailed(errno: EINVAL)))
    }

    @Test func aCredentialInAnAgentArgumentStartsNothing() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let environment = ["ANTHROPIC_API_KEY": "sk-ant-placeholder-0001", "GH_TOKEN": "placeholder-token-0002", "DB_PASSWORD": "short", "PATH": "/usr/bin:/bin"]
        let refused: [[String]] = [
            ["--api-key", "sk-ant-placeholder-0001"], ["--header=Authorization: Bearer placeholder-token-0002"],
            ["ANTHROPIC_API_KEY=anything"], ["-c", "ok", "OPENAI_API_KEY="], ["CODEX_API_KEY=x"], ["ANTHROPIC_AUTH_TOKEN=x"],
        ]
        for agentArguments in refused {
            #expect(await failure(f.launcher, arguments(f, agentArguments, environment: environment)) == .secretInArguments)
        }
        #expect(f.launches.requests.isEmpty)
        // No credential: an option about tokens, a name that only looks alike, a value too short to tell.
        let allowed: [[String]] = [
            ["--max-tokens=1000"], ["MONKEY=1"], ["CLAUDE_CONFIG_DIR=/Users/someone/.claude-work"], ["PATH_KEY=1"], ["--note", "short"],
            ["--plain"], ["=", ""], ["🙂=\u{202E}"],
        ]
        for agentArguments in allowed {
            #expect(await failure(f.launcher, arguments(f, agentArguments, environment: environment)) == nil)
        }
        #expect(f.launches.requests.count == allowed.count)
        for (name, isSecret) in [("ANTHROPIC_API_KEY", true), ("gh_token", true), ("AWS_SECRET_ACCESS_KEY", true), ("CREDENTIALS", true),
                                 ("MONKEY", false), ("TOKENIZER_PATH", false), ("", false), ("PATH", false)] {
            #expect(BrokerLauncher.isSecretName(name) == isSecret)
        }
    }

    @Test func onlyAnInstalledProgramOfThisUserIsStarted() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let missing = f.paths.installedBinary(build: "9.9.9")
        #expect(await failure(f.launcher, arguments(f), build: "9.9.9") == .notInstalled(missing.path))
        // A link, a folder and a file that may not be run are no installed program.
        try FileManager.default.createSymbolicLink(at: missing, withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        #expect(await failure(f.launcher, arguments(f), build: "9.9.9") == .notInstalled(missing.path))
        let folder = f.paths.installedBinary(build: "8.8.8")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(await failure(f.launcher, arguments(f), build: "8.8.8") == .notInstalled(folder.path))
        let plain = f.paths.installedBinary(build: "7.7.7")
        try Data("#!/bin/sh\n".utf8).write(to: plain)
        chmod(plain.path, 0o600)
        #expect(await failure(f.launcher, arguments(f), build: "7.7.7") == .notInstalled(plain.path))
        // A program that others may change, or a folder that others may enter.
        let loose = f.paths.installedBinary(build: "6.6.6")
        try Data("#!/bin/sh\n".utf8).write(to: loose)
        chmod(loose.path, 0o777)
        #expect(await failure(f.launcher, arguments(f), build: "6.6.6") == .notInstalled(loose.path))
        let installed = f.paths.installedBinary(build: FakeBroker.build)
        chmod(installed.deletingLastPathComponent().path, 0o755)
        #expect(await failure(f.launcher, arguments(f)) == .notInstalled(installed.path))
        chmod(installed.deletingLastPathComponent().path, 0o700)
        // A build name never leaves the folder of the installed programs.
        let escaped = "../../" + FakeBroker.build
        #expect(await failure(f.launcher, arguments(f), build: escaped) == .notInstalled(f.paths.installedBinary(build: escaped).path))
        #expect(f.paths.installedBinary(build: escaped).deletingLastPathComponent().lastPathComponent == "bin")
        #expect(f.launches.requests.isEmpty)
    }

    // MARK: The real program

    @Test func theRealLauncherGetsTheArgumentsAndOnlyTheScrubbedEnvironment() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let out = f.root.url.appendingPathComponent("out").path
        try script(f, "env > '\(out).env'\npwd > '\(out).cwd'\nprintf '%s\\n' \"$@\" > '\(out).args'\nexit 73")
        let arguments = arguments(
            f, environment: ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone", "ANTHROPIC_API_KEY": "sk-ant-placeholder-0001", "CLAUDE_CONFIG_DIR": "/Users/someone/.claude-work"])
        // 73: this is how a folder that already holds a journal reaches the host.
        #expect(await failure(BrokerLauncher(paths: f.paths), arguments) == .status(BrokerStatus.unusable))
        let environment = Set(try String(contentsOfFile: out + ".env", encoding: .utf8).split(separator: "\n").map(String.init))
        #expect(environment.contains("HOME=/Users/someone"))
        #expect(environment.contains("CLAUDE_CONFIG_DIR=/Users/someone/.claude-work"))
        #expect(!environment.contains { $0.hasPrefix("ANTHROPIC") || $0.contains("placeholder") })
        // Nothing of the test's own environment leaks in.
        #expect(environment.filter { !$0.hasPrefix("PWD=") && !$0.hasPrefix("SHLVL=") && !$0.hasPrefix("_=") && !$0.hasPrefix("OLDPWD=") }.count == 3)
        #expect(try String(contentsOfFile: out + ".cwd", encoding: .utf8) == "/\n")
        #expect(try String(contentsOfFile: out + ".args", encoding: .utf8).split(separator: "\n").map(String.init) == Array(arguments.argv(detach: true).dropFirst()))
    }

    @Test func theRealLauncherReportsASignalAndAProgramThatCannotRun() async throws {
        let f = try F()
        defer { f.cleanUp() }
        try script(f, "kill -9 $$")
        #expect(await failure(BrokerLauncher(paths: f.paths), arguments(f)) == .status(128 + SIGKILL))
        let missing = URL(fileURLWithPath: f.root.url.path + "/nothing-here")
        let request = BrokerLaunchRequest(executable: missing, arguments: ["octopod-agentd"], environment: [:])
        #expect(await BrokerLauncher.run(request) == .failure(.notExecutable(missing.path)))
    }

    @Test func theRealLauncherIsEndedWhenItsTimeIsUpAndNeverStartedOnceCancelled() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let pidFile = f.root.url.appendingPathComponent("pid").path
        try script(f, "echo $$ > '\(pidFile)'\nexec /bin/sleep 600")
        let launcher = BrokerLauncher(paths: f.paths, clock: f.clock.clock, timeout: .seconds(15))
        let arguments = arguments(f)
        let launch = Task { await failure(launcher, arguments) }
        #expect(await eventually { (try? String(contentsOfFile: pidFile, encoding: .utf8))?.hasSuffix("\n") == true })
        let pid = try #require(Int32(try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(await f.clock.waitForSleepers())
        f.clock.advance(by: .seconds(15))
        #expect(await launch.value == .timedOut)
        #expect(await eventually { kill(pid, 0) != 0 })

        // A task that is already cancelled starts no program.
        let marker = f.root.url.appendingPathComponent("started").path
        try script(f, "touch '\(marker)'")
        let request = BrokerLaunchRequest(executable: f.paths.installedBinary(build: FakeBroker.build), arguments: ["octopod-agentd"], environment: [:])
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await BrokerLauncher.run(request)
        }.value
        #expect(result == .failure(.spawnFailed(errno: ECANCELED)))
        #expect(!FileManager.default.fileExists(atPath: marker))
    }

    // MARK: The installed copies

    private func inode(_ url: URL) -> ino_t {
        var info = stat()
        lstat(url.path, &info)
        return info.st_ino
    }

    @Test func installCopiesTheBinaryOncePerBuild() throws {
        let root = try BrokerRoot()
        defer { root.cleanUp() }
        let launcher = BrokerLauncher(paths: BrokerPaths(dataRoot: root.url))
        let bundled = root.url.appendingPathComponent("bundled")
        try Data("first program".utf8).write(to: bundled)
        let installed = try launcher.install(bundled: bundled, build: "1.4.0-312")
        #expect(installed.path == root.url.path + "/bin/octopod-agentd-1.4.0-312")
        #expect(try Data(contentsOf: installed) == Data("first program".utf8))
        #expect(TempDir.mode(installed) == 0o700)
        #expect(TempDir.mode(installed.deletingLastPathComponent()) == 0o700)
        // The same build again writes nothing: a broker that runs this file is left alone.
        let first = inode(installed)
        #expect(try launcher.install(bundled: bundled, build: "1.4.0-312").path == installed.path)
        #expect(inode(installed) == first)
        // Another build is installed beside it.
        let next = try launcher.install(bundled: bundled, build: "1.5.0-320")
        #expect(next.path == root.url.path + "/bin/octopod-agentd-1.5.0-320")
        #expect(FileManager.default.fileExists(atPath: installed.path))
        // A changed program, or a changed mode, is put right through a new file.
        try Data("second program".utf8).write(to: bundled)
        #expect(try launcher.install(bundled: bundled, build: "1.4.0-312").path == installed.path)
        #expect(try Data(contentsOf: installed) == Data("second program".utf8))
        #expect(inode(installed) != first)
        chmod(installed.path, 0o755)
        try launcher.install(bundled: bundled, build: "1.4.0-312")
        #expect(TempDir.mode(installed) == 0o700)

        launcher.removeUnusedBinaries(inUse: ["1.4.0-312"])
        #expect(FileManager.default.fileExists(atPath: installed.path))
        #expect(!FileManager.default.fileExists(atPath: next.path))
    }

    @Test func installRefusesWhatItCannotTrust() throws {
        let root = try BrokerRoot()
        defer { root.cleanUp() }
        let launcher = BrokerLauncher(paths: BrokerPaths(dataRoot: root.url))
        let bundled = root.url.appendingPathComponent("bundled")
        try Data("program".utf8).write(to: bundled)
        // A source that is missing, empty, a folder, or longer than a broker.
        #expect(throws: HostPathsError.unreadableSource(root.url.path + "/missing")) {
            try launcher.install(bundled: root.url.appendingPathComponent("missing"), build: "1")
        }
        let empty = root.url.appendingPathComponent("empty")
        try Data().write(to: empty)
        #expect(throws: HostPathsError.unreadableSource(empty.path)) { try launcher.install(bundled: empty, build: "1") }
        #expect(throws: HostPathsError.unreadableSource(root.url.path)) { try launcher.install(bundled: root.url, build: "1") }
        #expect(throws: HostPathsError.unreadableSource(bundled.path)) { try BrokerLauncher.readProgram(bundled, limit: 6) }
        #expect(try BrokerLauncher.readProgram(bundled, limit: 7) == Data("program".utf8))

        // A link where the copy would go is refused, and what it points at is not written.
        let target = root.url.appendingPathComponent("bin/octopod-agentd-1")
        let victim = root.url.appendingPathComponent("victim")
        try Data("untouched".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: victim)
        #expect(throws: HostPathsError.refusedFile(target.path)) { try launcher.install(bundled: bundled, build: "1") }
        #expect(try Data(contentsOf: victim) == Data("untouched".utf8))

        // A build name is a file name and nothing more.
        let hostile = try launcher.install(bundled: bundled, build: "../../evil")
        #expect(hostile.path == root.url.path + "/bin/octopod-agentd-.._.._evil")
        for (build, name) in [("1.4.0-312", "1.4.0-312"), ("", "dev"), ("-rf", "-rf"), ("v1🙂", "v1____"), ("a\u{0}b\nc", "a_b_c"),
                              (String(repeating: "9", count: 100), String(repeating: "9", count: 64))] {
            #expect(BrokerLauncher.buildName(build) == name)
            #expect(BrokerProtocol.isBuild(BrokerLauncher.buildName(build)))
        }

        // A folder for the copies that others can enter is not used.
        let open = try BrokerRoot()
        defer { open.cleanUp() }
        try FileManager.default.createDirectory(at: open.url.appendingPathComponent("bin"), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        #expect(throws: HostPathsError.insecureDirectory(open.url.path + "/bin")) {
            try BrokerLauncher(paths: BrokerPaths(dataRoot: open.url)).install(bundled: bundled, build: "1")
        }
    }

    @Test func removeUnusedBinariesKeepsBuildsInUseAndEverythingThatIsNoCopy() throws {
        let root = try BrokerRoot()
        defer { root.cleanUp() }
        let launcher = BrokerLauncher(paths: BrokerPaths(dataRoot: root.url))
        // Nothing to look at yet.
        launcher.removeUnusedBinaries(inUse: [])
        let bundled = root.url.appendingPathComponent("bundled")
        try Data("program".utf8).write(to: bundled)
        let bin = root.url.appendingPathComponent("bin", isDirectory: true)
        for build in ["1.0", "2.0", "3.0"] { try launcher.install(bundled: bundled, build: build) }
        try Data("relay".utf8).write(to: bin.appendingPathComponent("mc-relay"))
        try FileManager.default.createDirectory(at: bin.appendingPathComponent("octopod-agentd-folder"), withIntermediateDirectories: false)
        let victim = root.url.appendingPathComponent("victim")
        try Data("untouched".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("octopod-agentd-link"), withDestinationURL: victim)
        try Data("half".utf8).write(to: bin.appendingPathComponent("octopod-agentd-2.0.tmp"))

        // A folder others can enter is not cleaned.
        chmod(bin.path, 0o755)
        launcher.removeUnusedBinaries(inUse: ["2.0"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: bin.path).count == 7)
        chmod(bin.path, 0o700)

        launcher.removeUnusedBinaries(inUse: ["2.0", "never-installed"])
        #expect(
            Set(try FileManager.default.contentsOfDirectory(atPath: bin.path))
                == ["octopod-agentd-2.0", "mc-relay", "octopod-agentd-folder", "octopod-agentd-link"])
        #expect(try Data(contentsOf: victim) == Data("untouched".utf8))
    }
}
