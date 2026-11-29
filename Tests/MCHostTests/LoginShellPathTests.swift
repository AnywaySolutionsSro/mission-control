import Foundation
import Synchronization
import Testing
@testable import MCHost

/// Answers the shell probe from a closure and records the call.
private final class ShellRunner: ProcessRunning, Sendable {
    private let recorded = Mutex<[(URL, [String], Data?)]>([])
    private let respond: @Sendable () async throws -> ProcessResult

    init(_ respond: @escaping @Sendable () async throws -> ProcessResult) {
        self.respond = respond
    }

    var calls: [(URL, [String], Data?)] { recorded.withLock { $0 } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        recorded.withLock { $0.append((executable, args, stdin)) }
        return try await respond()
    }
}

private final class Lines: Sendable {
    private let lines = Mutex<[String]>([])
    var all: [String] { lines.withLock { $0 } }
    func append(_ line: String) { lines.withLock { $0.append(line) } }
}

private func output(_ text: String, status: Int32 = 0) -> ProcessResult {
    ProcessResult(status: status, stdout: Data(text.utf8), stderr: Data())
}

private let begin = LoginShellPath.beginMarker
private let end = LoginShellPath.endMarker

@Suite struct LoginShellPathParsingTests {
    @Test func extractsTheValueBetweenTheMarkersDespiteNoise() {
        let text = "Welcome!\n\(begin)\n/opt/homebrew/bin:/usr/bin\n\(end)\nbye\n"
        #expect(LoginShellPath.extract(Data(text.utf8)) == "/opt/homebrew/bin:/usr/bin")
    }

    @Test func theLastBeginMarkerWins() {
        let text = "\(begin)\n/fake\n\(begin)\n/usr/bin\n\(end)\n"
        #expect(LoginShellPath.extract(Data(text.utf8)) == "/usr/bin")
    }

    @Test(arguments: [
        "no markers at all",
        "\(begin)\n/usr/bin\n",
        "/usr/bin\n\(end)\n",
        "\(end)\n/usr/bin\n\(begin)\n",
    ])
    func missingMarkersYieldNothing(_ text: String) {
        #expect(LoginShellPath.extract(Data(text.utf8)) == nil)
    }

    @Test func nonUTF8OrOversizedOutputYieldsNothing() {
        #expect(LoginShellPath.extract(Data([0xFF, 0xFE, 0x00])) == nil)
        let big = "\(begin)\n/usr/bin\n\(end)\n" + String(repeating: "x", count: LoginShellPath.outputLimit)
        #expect(LoginShellPath.extract(Data(big.utf8)) == nil)
    }

    @Test func validationKeepsAbsoluteEntriesInOrder() {
        #expect(LoginShellPath.validate("/opt/homebrew/bin:/usr/bin:/bin") == "/opt/homebrew/bin:/usr/bin:/bin")
        #expect(LoginShellPath.validate("/a b/bin:/usr/bin") == "/a b/bin:/usr/bin")
    }

    @Test func emptyAndRelativeEntriesAreDropped() {
        #expect(LoginShellPath.validate(":/usr/bin::.:bin:./x:/bin:") == "/usr/bin:/bin")
    }

    @Test(arguments: [
        "", ".:bin", "/usr/bin\n/bin", "/usr/bin\0:/bin", "/usr\t/bin", "/usr/bin\u{7F}", "/usr/bin\u{85}", "/usr/bin\r",
    ])
    func invalidValuesAreRejected(_ raw: String) {
        #expect(LoginShellPath.validate(raw) == nil)
    }

    @Test func oversizedValuesAreRejected() {
        let long = "/" + String(repeating: "a", count: LoginShellPath.maxPathBytes)
        #expect(LoginShellPath.validate(long) == nil)
        let many = Array(repeating: "/x", count: LoginShellPath.maxEntries + 1).joined(separator: ":")
        #expect(LoginShellPath.validate(many) == nil)
        let most = Array(repeating: "/x", count: LoginShellPath.maxEntries).joined(separator: ":")
        #expect(LoginShellPath.validate(most) == most)
    }

    @Test func fallbackAddsHomebrewToTheCurrentPath() {
        #expect(LoginShellPath.fallback(currentPath: "/usr/bin:/bin") == "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin")
        #expect(LoginShellPath.fallback(currentPath: "/usr/local/bin:/usr/bin") == "/usr/local/bin:/usr/bin:/opt/homebrew/bin")
    }

    @Test(arguments: [nil, "", "relative:bin", "/usr/bin\n"])
    func anUnusableCurrentPathFallsBackToTheMinimalOne(_ current: String?) {
        #expect(LoginShellPath.fallback(currentPath: current) == "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin")
    }

    @Test func parsesEtcShells() {
        let text = "# List of acceptable shells.\n\n/bin/bash\n  /bin/zsh  \nnot-a-path\n/opt/homebrew/bin/fish\n"
        #expect(LoginShellPath.parseShells(text) == ["/bin/bash", "/bin/zsh", "/opt/homebrew/bin/fish"])
    }

    @Test func readsTheAllowedShellsFile() {
        #expect(LoginShellPath.allowedShells().contains("/bin/zsh"))
        #expect(LoginShellPath.allowedShells(file: "/nonexistent-mc/shells").isEmpty)
    }

    @Test func choosesAListedExecutableShell() {
        let allowed: Set = ["/bin/bash", "/opt/homebrew/bin/fish"]
        #expect(LoginShellPath.chooseShell(candidate: "/bin/bash", allowed: allowed, isExecutable: { _ in true }) == "/bin/bash")
    }

    @Test(arguments: [nil, "bash", "/bin/ksh", "/bin/bash\n"])
    func anythingElseFallsBackToZsh(_ candidate: String?) {
        let allowed: Set = ["/bin/bash", "bash", "/bin/bash\n"]
        #expect(LoginShellPath.chooseShell(candidate: candidate, allowed: allowed, isExecutable: { _ in true }) == "/bin/zsh")
    }

    @Test func aShellThatIsNotExecutableFallsBackToZsh() {
        #expect(LoginShellPath.chooseShell(candidate: "/bin/bash", allowed: ["/bin/bash"], isExecutable: { _ in false }) == "/bin/zsh")
    }

    @Test func readsTheUsersShellFromThePasswordDatabase() {
        let shell = LoginShellPath.passwordDatabaseShell()
        #expect(shell?.hasPrefix("/") == true)
        _ = LoginShellPath.live()
    }
}

@Suite struct LoginShellPathResolveTests {
    @Test func runsTheShellAsALoginInteractiveShellWithAFixedScript() async throws {
        let runner = ShellRunner { output("Last login: today\n\(begin)\n/opt/homebrew/bin:/usr/bin\n\(end)\n") }
        let lines = Lines()
        let probe = LoginShellPath(runner: runner, shell: "/bin/zsh", currentPath: "/usr/bin")
        #expect(await probe.resolve(log: lines.append) == "/opt/homebrew/bin:/usr/bin")
        #expect(lines.all.isEmpty, "\(lines.all)")
        let call = try #require(runner.calls.first)
        #expect(call.0.path == "/bin/zsh")
        #expect(call.1 == ["-l", "-i", "-c", "echo \(begin); /usr/bin/printenv PATH; echo \(end)"])
        #expect(call.2 == nil)
    }

    @Test func aValidValueCountsEvenWhenTheShellExitsNonZero() async {
        let runner = ShellRunner { output("\(begin)\n/usr/bin\n\(end)\n", status: 1) }
        let probe = LoginShellPath(runner: runner, shell: "/bin/zsh", currentPath: nil)
        #expect(await probe.resolve(log: { _ in }) == "/usr/bin")
    }

    @Test func noMarkersFallsBackAndLogsOnce() async {
        let runner = ShellRunner { output("zsh: command not found: printenv\n") }
        let lines = Lines()
        let probe = LoginShellPath(runner: runner, shell: "/bin/zsh", currentPath: "/usr/bin:/bin")
        #expect(await probe.resolve(log: lines.append) == "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin")
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.contains("noValidPath") == true)
    }

    @Test func aRunnerErrorFallsBack() async {
        let runner = ShellRunner { throw ProcessRunnerError.outputTooLarge }
        let lines = Lines()
        let probe = LoginShellPath(runner: runner, shell: "/bin/zsh", currentPath: "/usr/bin")
        #expect(await probe.resolve(log: lines.append) == "/usr/bin:/opt/homebrew/bin:/usr/local/bin")
        #expect(lines.all.first?.contains("outputTooLarge") == true)
    }

    @Test(.timeLimit(.minutes(15))) func aShellThatHangsIsAbandonedAtTheDeadline() async {
        // The shell would hang for an hour. Abandoned means back long before that: the bound
        // is a sixth of the hour, not the 100 ms, which a busy machine can overshoot by seconds.
        let runner = ShellRunner {
            try await Task.sleep(for: .seconds(3_600))
            return output("")
        }
        let lines = Lines()
        let probe = LoginShellPath(runner: runner, shell: "/bin/zsh", currentPath: "/usr/bin", timeout: .milliseconds(100))
        let started = ContinuousClock.now
        #expect(await probe.resolve(log: lines.append) == "/usr/bin:/opt/homebrew/bin:/usr/local/bin")
        #expect(ContinuousClock.now - started < .seconds(600))
        #expect(lines.all.first?.contains("timedOut") == true)
    }

    /// The real runner and a stand-in shell that runs the probe's script with /bin/sh. The test
    /// opens the real-process tripwire itself: without it the runner refuses, and the probe
    /// falls back, whenever no other real-process suite happens to run beside it. The stand-in
    /// reads no profile, so nothing of the real home is used.
    @Test(.realProcesses) func theScriptPrintsThePathThroughARealShell() async throws {
        let dir = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-shell-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shell = dir.appendingPathComponent("fake shell")
        // $1 -l, $2 -i, $3 -c, $4 the script. Profile noise first, like a chatty .zshrc.
        try "#!/bin/sh\necho 'profile noise'\nPATH=/opt/tools/bin:/usr/bin:/bin\nexport PATH\nexec /bin/sh -c \"$4\"\n"
            .write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        // Both deadlines only have to catch a hang; the probe's own is tested above. In a full
        // parallel run the shell can wait seconds before it starts: the runner's blocking body
        // queues for a Dispatch global-queue thread behind other suites' processes, while the
        // probe's 5 s deadline is already running. So the probe gets the long deadline too.
        let probe = LoginShellPath(
            runner: SystemProcessRunner(timeout: .seconds(120), outputLimit: LoginShellPath.outputLimit),
            shell: shell.path, currentPath: nil, timeout: .seconds(120)
        )
        let lines = Lines()
        #expect(await probe.resolve(log: lines.append) == "/opt/tools/bin:/usr/bin:/bin")
        #expect(lines.all.isEmpty, "\(lines.all)")
    }
}
