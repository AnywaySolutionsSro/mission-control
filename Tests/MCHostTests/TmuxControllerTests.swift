import Foundation
import Synchronization
import Testing
@testable import MCHost

final class FakeProcessRunner: ProcessRunning, @unchecked Sendable {
    struct Call: Equatable {
        let executable: URL
        let args: [String]
        let stdin: Data?
    }

    private let lock = NSLock()
    private var queue: [ProcessResult]
    private var recorded: [Call] = []

    init(results: [ProcessResult] = []) {
        queue = results
    }

    var calls: [Call] {
        lock.withLock { recorded }
    }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        record(Call(executable: executable, args: args, stdin: stdin))
    }

    private func record(_ call: Call) -> ProcessResult {
        lock.withLock {
            recorded.append(call)
            return queue.isEmpty ? ProcessResult(status: 0, stdout: Data(), stderr: Data()) : queue.removeFirst()
        }
    }

    static func ok(_ stdout: String = "") -> ProcessResult {
        ProcessResult(status: 0, stdout: Data(stdout.utf8), stderr: Data())
    }

    static func failure(_ status: Int32, _ stderr: String) -> ProcessResult {
        ProcessResult(status: status, stdout: Data(), stderr: Data(stderr.utf8))
    }
}

let tmuxURL = URL(fileURLWithPath: "/opt/homebrew/bin/tmux")

private func makeController(_ runner: FakeProcessRunner, server: String = "mission-control") -> TmuxController {
    TmuxController(runner: runner, tmux: tmuxURL, server: server, sleep: { _ in })
}

@Test func startBuildsExactArgv() async throws {
    let runner = FakeProcessRunner()
    try await makeController(runner).start(
        name: "proj-abc123",
        cwd: URL(fileURLWithPath: "/work/my proj"),
        env: ["TERM_PROGRAM": "Octopod", "LANG": "C"],
        command: ["claude", "--settings", "/s/set tings.json"]
    )
    #expect(runner.calls == [FakeProcessRunner.Call(
        executable: tmuxURL,
        args: [
            "-L", "mission-control", "new-session", "-d", "-s", "proj-abc123", "-c", "/work/my proj",
            "-e", "LANG=C", "-e", "TERM_PROGRAM=Octopod",
            "--", "claude", "--settings", "/s/set tings.json",
        ],
        stdin: nil
    )])
}

@Test func startWithoutEnvAndCustomServer() async throws {
    let runner = FakeProcessRunner()
    try await makeController(runner, server: "other").start(
        name: "a", cwd: URL(fileURLWithPath: "/w"), env: [:], command: ["cat"]
    )
    #expect(runner.calls.map(\.args) == [["-L", "other", "new-session", "-d", "-s", "a", "-c", "/w", "--", "cat"]])
}

@Test func startPassesHostileCommandWordsLiterally() async throws {
    let runner = FakeProcessRunner()
    try await makeController(runner).start(
        name: "a", cwd: URL(fileURLWithPath: "/w"), env: ["K": "v;$(x)"], command: ["-rf", "$(id)", ";"]
    )
    #expect(runner.calls[0].args.suffix(4) == ["--", "-rf", "$(id)", ";"])
    #expect(runner.calls[0].args.contains("K=v;$(x)"))
}

@Test(arguments: ["", "-x", "a b", "a.b", "a:b", "a;b", "é", "a\nb"])
func startRejectsBadNames(name: String) async {
    let runner = FakeProcessRunner()
    await #expect(throws: TmuxError.invalidSessionName(name)) {
        try await makeController(runner).start(name: name, cwd: URL(fileURLWithPath: "/w"), env: [:], command: ["cat"])
    }
    #expect(runner.calls.isEmpty)
}

@Test(arguments: ["", "1A", "A-B", "A B", "A=B"])
func startRejectsBadEnvKeys(key: String) async {
    let runner = FakeProcessRunner()
    await #expect(throws: TmuxError.invalidEnvironmentKey(key)) {
        try await makeController(runner).start(name: "a", cwd: URL(fileURLWithPath: "/w"), env: [key: "v"], command: ["cat"])
    }
    #expect(runner.calls.isEmpty)
}

@Test func startRejectsEmptyCommand() async {
    let runner = FakeProcessRunner()
    await #expect(throws: TmuxError.emptyCommand) {
        try await makeController(runner).start(name: "a", cwd: URL(fileURLWithPath: "/w"), env: [:], command: [])
    }
}

@Test func killKillsSession() async throws {
    let runner = FakeProcessRunner()
    try await makeController(runner).kill(name: "s1")
    #expect(runner.calls.map(\.args) == [["-L", "mission-control", "kill-session", "-t", "=s1"]])
}

@Test func killRejectsBadName() async {
    await #expect(throws: TmuxError.invalidSessionName("x.y")) {
        try await makeController(FakeProcessRunner()).kill(name: "x.y")
    }
}

@Test func listParsesNames() async throws {
    let runner = FakeProcessRunner(results: [FakeProcessRunner.ok("a-1\nb-2\n")])
    let names = try await makeController(runner).list()
    #expect(names == ["a-1", "b-2"])
    #expect(runner.calls.map(\.args) == [["-L", "mission-control", "list-sessions", "-F", "#{session_name}"]])
}

@Test(arguments: [
    "no server running on /private/tmp/tmux-501/mission-control",
    "error connecting to /private/tmp/tmux-501/mission-control (No such file or directory)",
])
func listWithoutServerIsEmpty(stderr: String) async throws {
    let runner = FakeProcessRunner(results: [FakeProcessRunner.failure(1, stderr)])
    #expect(try await makeController(runner).list().isEmpty)
}

/// Z0 M-5: a socket that is there and cannot be reached says nothing about the sessions.
@Test(arguments: [
    "error connecting to /private/tmp/tmux-501/mc-fake (Permission denied)",
    "error connecting to /private/tmp/tmux-501/mc-fake (Connection refused)",
    "error connecting to /private/tmp/tmux-501/mc-fake (Socket operation on non-socket)",
])
func listThatCannotConnectThrows(stderr: String) async {
    let runner = FakeProcessRunner(results: [FakeProcessRunner.failure(1, stderr)])
    await #expect(throws: TmuxError.commandFailed(status: 1, stderr: stderr)) {
        try await makeController(runner).list()
    }
}

@Test func listOtherFailureThrows() async {
    let runner = FakeProcessRunner(results: [FakeProcessRunner.failure(2, "boom")])
    await #expect(throws: TmuxError.commandFailed(status: 2, stderr: "boom")) {
        try await makeController(runner).list()
    }
}

@Test func listUndecodableOutputThrows() async {
    let runner = FakeProcessRunner(results: [ProcessResult(status: 0, stdout: Data([0xFF, 0xFE]), stderr: Data())])
    await #expect(throws: TmuxError.undecodableOutput) {
        try await makeController(runner).list()
    }
}

/// tmux gives a new pane the PATH of the process that asked for it, whatever `-e PATH=`
/// says, so a session's PATH is set again in front of its command.
@Test func aSessionsPathIsSetInFrontOfItsCommand() async {
    let controller = makeController(FakeProcessRunner())
    #expect(await controller.scrubPrefix(env: ["PATH": "/login/bin:/usr/bin"]) == ["/usr/bin/env", "PATH=/login/bin:/usr/bin"])
    #expect(await controller.scrubPrefix(env: [:]).isEmpty)
}

@Test func panesListsEveryPaneOfTheServer() async throws {
    let runner = FakeProcessRunner(results: [FakeProcessRunner.ok("demo-1\t$3\t5001\t0\t/tmp\tclaude --resume x\nbad line\n")])
    let panes = try await makeController(runner).panes()
    #expect(panes == [TmuxPane(session: "demo-1", sessionId: "$3", pid: 5_001, dead: false, path: "/tmp", command: "claude --resume x")])
    #expect(runner.calls.map(\.args) == [["-L", "mission-control", "list-panes", "-a", "-F", TmuxPane.format]])
}

@Test func panesWithoutServerAreNoneAndAFailureThrows() async throws {
    let none = FakeProcessRunner(results: [FakeProcessRunner.failure(1, "no server running on /private/tmp/tmux-501/x")])
    #expect(try await makeController(none).panes().isEmpty)
    let failing = FakeProcessRunner(results: [FakeProcessRunner.failure(2, "boom")])
    await #expect(throws: TmuxError.commandFailed(status: 2, stderr: "boom")) { try await makeController(failing).panes() }
}

@Test func aSessionIsKilledByItsIdAndOnlyAnIdIsTaken() async throws {
    let runner = FakeProcessRunner(results: [FakeProcessRunner.ok(""), FakeProcessRunner.ok("$1\n$12\n")])
    let controller = makeController(runner)
    try await controller.kill(sessionId: "$12")
    #expect(try await controller.sessionIds() == ["$1", "$12"])
    #expect(runner.calls.map(\.args) == [
        ["-L", "mission-control", "kill-session", "-t", "$12"],
        ["-L", "mission-control", "list-sessions", "-F", "#{session_id}"],
    ])
    for bad in ["12", "$", "$1a", "=x", "$1234567890123", "-t"] {
        await #expect(throws: TmuxError.invalidSessionName(bad)) { try await controller.kill(sessionId: bad) }
    }
    #expect(runner.calls.count == 2)
}

@Test func theServersSocketIsWhereTmuxPutsIt() {
    let tail = "/tmux-\(getuid())/mc-fake"
    let plain = TmuxController(runner: FakeProcessRunner(), tmux: URL(fileURLWithPath: "/opt/t/tmux"), server: "mc-fake")
    #expect(plain.socketPaths == ["/tmp" + tail])
    let moved = TmuxController(
        runner: FakeProcessRunner(), tmux: URL(fileURLWithPath: "/opt/t/tmux"), server: "mc-fake", appEnvironment: ["TMUX_TMPDIR": "/var/x"])
    #expect(moved.socketPaths == ["/var/x" + tail, "/tmp" + tail])
    for folder in ["", "/tmp"] {
        let same = TmuxController(
            runner: FakeProcessRunner(), tmux: URL(fileURLWithPath: "/opt/t/tmux"), server: "mc-fake", appEnvironment: ["TMUX_TMPDIR": folder])
        #expect(same.socketPaths == plain.socketPaths)
    }
    // Nothing is looked at by default: a server counts as running.
    #expect(!plain.serverIsAbsent())
}

@Test func aServerIsAbsentOnlyWhenNoSocketTakesAConnection() {
    let asked = Mutex<[String]>([])
    func controller(_ states: [String: TmuxSocketState]) -> TmuxController {
        TmuxController(
            runner: FakeProcessRunner(), tmux: URL(fileURLWithPath: "/opt/t/tmux"), server: "mc-fake",
            appEnvironment: ["TMUX_TMPDIR": "/var/x"],
            socket: TmuxSocketProbe { path in
                asked.withLock { $0.append(path) }
                return states[path.hasPrefix("/var/x") ? "moved" : "tmp"] ?? .absent
            })
    }
    #expect(controller([:]).serverIsAbsent())
    #expect(asked.withLock { $0.count } == 2)
    #expect(!controller(["moved": .live]).serverIsAbsent())
    #expect(!controller(["tmp": .unknown]).serverIsAbsent())
}

@Test func aConnectionsAnswerIsReadAsAState() throws {
    #expect(TmuxSocketProbe.classify((0, 0)) == .live)
    #expect(TmuxSocketProbe.classify((-1, ENOENT)) == .absent)
    #expect(TmuxSocketProbe.classify((-1, ECONNREFUSED)) == .absent)
    #expect(TmuxSocketProbe.classify((-1, EACCES)) == .unknown)
    // A path nothing is at, in a test's own temporary folder: no server is reached.
    let nowhere = NSTemporaryDirectory() + "mc-sock-" + UUID().uuidString
    #expect(TmuxSocketProbe.connectResult(to: nowhere) == (-1, ENOENT))
    #expect(TmuxSocketProbe.system.state(nowhere) == .absent)
    let long = "/" + String(repeating: "a", count: 200)
    #expect(TmuxSocketProbe.connectResult(to: long) == (-1, ENAMETOOLONG))
    #expect(TmuxSocketProbe.assumeLive.state(nowhere) == .live)
    // A socket something listens on, in the test's own folder: live.
    let listening = realTemporaryDirectory() + "/mc-sock-" + UUID().uuidString.prefix(8)
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    defer {
        close(listener)
        unlink(listening)
    }
    #expect(try BrokerSocket.withAddress(listening) { bind(listener, $0, $1) } == 0)
    #expect(listen(listener, 8) == 0)
    #expect(TmuxSocketProbe.connectResult(to: listening) == (0, 0))
    #expect(TmuxSocketProbe.system.state(listening) == .live)
    // A socket that cannot be made says why, and nothing is connected.
    #expect(TmuxSocketProbe.connectResult(to: nowhere, makeSocket: {
        errno = EMFILE
        return -1
    }) == (-1, EMFILE))
}

@Test(.timeLimit(.minutes(1))) func theDefaultWaitIsARealOneThatACancelEnds() async {
    let tmux = TmuxController(runner: FakeProcessRunner(), tmux: URL(fileURLWithPath: "/opt/t/tmux"), server: "mc-fake")
    let start = ContinuousClock.now
    await #expect(throws: Never.self) { try await tmux.sleep(.milliseconds(20)) }
    #expect(ContinuousClock.now - start >= .milliseconds(20))
    let waiting = Task { try await tmux.sleep(.seconds(3_600)) }
    waiting.cancel()
    await #expect(throws: CancellationError.self) { try await waiting.value }
}
