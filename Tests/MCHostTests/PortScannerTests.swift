import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// `ps` and `lsof` output captured for one session tree, in `Tests/MCHostTests/Fixtures`.
enum PortFixtures {
    static func text(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/ports-\(name).txt")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// Pane 500 runs the session; 900 is the app itself (with its child 901); 600 and
    /// 700/701 belong to other sessions or the system.
    static let roots: [Int32] = [500]
    static let ownPID: Int32 = 900

    static let expected = [
        SessionPort(sessionId: "s-1", port: 4321, processName: "node", address: .loopbackV4),
        SessionPort(sessionId: "s-1", port: 5173, processName: "node", address: .loopbackV6),
        SessionPort(sessionId: "s-1", port: 8000, processName: "python3.12", address: .any),
    ]
}

/// Answers `ps` and `lsof` from fixed results and records their argument arrays.
final class PortCommandRunner: ProcessRunning, Sendable {
    struct Call: Equatable {
        let executable: String
        let args: [String]
    }

    private let calls = Mutex<[Call]>([])
    private let ps: ProcessResult
    private let lsof: ProcessResult

    init(ps: ProcessResult, lsof: ProcessResult) {
        self.ps = ps
        self.lsof = lsof
    }

    var recorded: [Call] { calls.withLock { $0 } }

    func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
        calls.withLock { $0.append(Call(executable: executable.path, args: args)) }
        return executable.lastPathComponent == "ps" ? ps : lsof
    }

    static func ok(_ text: String) -> ProcessResult {
        ProcessResult(status: 0, stdout: Data(text.utf8), stderr: Data())
    }

    static func status(_ code: Int32) -> ProcessResult {
        ProcessResult(status: code, stdout: Data(), stderr: Data("lsof: oops".utf8))
    }
}

struct ProcessTreeTests {
    @Test func parsesPidAndParentAndSkipsJunk() throws {
        let tree = ProcessTree(psOutput: try PortFixtures.text("ps"))
        #expect(tree.known.count == 11)
        #expect(tree.children[501]?.sorted() == [502, 503, 900])
        #expect(tree.children[1]?.sorted() == [100, 700])
    }

    @Test func descendantsFollowTheTreeAndSkipTheApp() throws {
        let tree = ProcessTree(psOutput: try PortFixtures.text("ps"))
        #expect(tree.descendants(of: [500], excluding: 900) == [500, 501, 502, 503])
        #expect(tree.descendants(of: [500], excluding: 0) == [500, 501, 502, 503, 900, 901])
        // A root that no longer exists, or is the app, gives nothing.
        #expect(tree.descendants(of: [4242], excluding: 900).isEmpty)
        #expect(tree.descendants(of: [900], excluding: 900).isEmpty)
    }

    @Test func descendantsAreBounded() throws {
        let tree = ProcessTree(psOutput: try PortFixtures.text("ps"))
        #expect(tree.descendants(of: [500], excluding: 0, limit: 3) == [500, 501, 502])
        #expect(tree.descendants(of: [500, 600, 700], excluding: 0, limit: 2) == [500, 600])
        // A cycle (a reused pid) never loops.
        let cycle = ProcessTree(psOutput: "10 11\n11 10\n")
        #expect(cycle.descendants(of: [10], excluding: 0) == [10, 11])
    }

    @Test func readsAtMostMaxLines() {
        let lines = (1...(ProcessTree.maxLines + 5)).map { "\($0) 1" }.joined(separator: "\n")
        #expect(ProcessTree(psOutput: lines).known.count == ProcessTree.maxLines)
    }
}

struct ListenerParserTests {
    @Test func parsesTheLsofFieldOutput() throws {
        let listeners = ListenerParser.parse(try PortFixtures.text("lsof"))
        #expect(listeners.count == 10)
        #expect(listeners[1] == Listener(pid: 502, command: "node", name: "127.0.0.1:4321"))
        #expect(listeners.last == Listener(pid: 901, command: "ssh", name: "127.0.0.1:8080"))
    }

    @Test func aNameBeforeAnyPidIsDroppedAndAPidResetsTheCommand() {
        let listeners = ListenerParser.parse("n127.0.0.1:1\npx\nn127.0.0.1:2\np7\nn127.0.0.1:3\nzjunk\n")
        #expect(listeners == [Listener(pid: 7, command: "", name: "127.0.0.1:3")])
    }

    @Test func readsAtMostMaxListeners() {
        let many = "p1\ncx\n" + String(repeating: "n127.0.0.1:5000\n", count: ListenerParser.maxListeners + 3)
        #expect(ListenerParser.parse(many).count == ListenerParser.maxListeners)
    }

    @Test(arguments: [
        ("127.0.0.1:4321", ListenAddress.loopbackV4, 4321),
        ("[::1]:5173", .loopbackV6, 5173),
        ("*:8000", .any, 8000),
    ])
    func endpoints(_ name: String, _ address: ListenAddress, _ port: Int) {
        let endpoint = ListenerParser.endpoint(name)
        #expect(endpoint?.address == address)
        #expect(endpoint?.port == port)
    }

    @Test(arguments: [
        "192.168.1.20:9000", "[fe80::1]:80", "[::ffff:127.0.0.1]:80", "127.0.0.1:3000->127.0.0.1:61000",
        "127.0.0.1", "127.0.0.1:0", "127.0.0.1:70000", "127.0.0.1:http", "localhost:3000",
    ])
    func refusedEndpoints(_ name: String) {
        #expect(ListenerParser.endpoint(name) == nil)
    }
}

struct PortFilterTests {
    @Test func reportsOnlyTheSessionsLoopbackListenersAbovePrivilegedPorts() throws {
        let listeners = ListenerParser.parse(try PortFixtures.text("lsof"))
        let pids = Set(ProcessTree(psOutput: try PortFixtures.text("ps")).descendants(of: [500], excluding: 900))
        #expect(PortFilter.ports(sessionId: "s-1", listeners: listeners, pids: pids) == PortFixtures.expected)
    }

    @Test func prefersIPv4ThenWildcardThenIPv6() {
        let listeners = [
            Listener(pid: 1, command: "a", name: "[::1]:3000"),
            Listener(pid: 1, command: "b", name: "*:3000"),
            Listener(pid: 1, command: "c", name: "127.0.0.1:3000"),
            Listener(pid: 1, command: "d", name: "[::1]:3000"),
            Listener(pid: 1, command: "e", name: "[::1]:4000"),
            Listener(pid: 1, command: "f", name: "*:4000"),
        ]
        #expect(PortFilter.ports(sessionId: "s", listeners: listeners, pids: [1]) == [
            SessionPort(sessionId: "s", port: 3000, processName: "c", address: .loopbackV4),
            SessionPort(sessionId: "s", port: 4000, processName: "f", address: .any),
        ])
    }

    @Test func namesAreSanitizedAndNeverEmpty() {
        let listeners = [
            Listener(pid: 1, command: "\u{1B}[31mevil\u{7}" + String(repeating: "x", count: 80), name: "127.0.0.1:3000"),
            Listener(pid: 1, command: "\u{200B}", name: "127.0.0.1:3001"),
        ]
        let ports = PortFilter.ports(sessionId: "s", listeners: listeners, pids: [1])
        #expect(ports[0].processName.hasPrefix("evilx"))
        #expect(ports[0].processName.count == SessionPort.maxNameLength)
        #expect(ports[1].processName == PortFilter.unknownName)
    }

    @Test func atMostMaxPorts() {
        let listeners = (0..<(PortFilter.maxPorts + 4)).map { Listener(pid: 1, command: "n", name: "127.0.0.1:\(2000 + $0)") }
        let ports = PortFilter.ports(sessionId: "s", listeners: listeners, pids: [1])
        #expect(ports.count == PortFilter.maxPorts)
        #expect(ports.first?.port == 2000)
    }
}

struct PortScannerTests {
    @Test func scansTheSessionsProcessTreeWithArgumentArrays() async throws {
        let runner = PortCommandRunner(
            ps: PortCommandRunner.ok(try PortFixtures.text("ps")), lsof: PortCommandRunner.ok(try PortFixtures.text("lsof")))
        let asked = Mutex<[String]>([])
        let scanner = PortScanner(
            runner: runner,
            rootPIDs: { id in asked.withLock { $0.append(id) }; return PortFixtures.roots },
            ownPID: PortFixtures.ownPID)
        #expect(try await scanner.scan(sessionId: "s-1", tmuxName: "mc-demo-1") == PortFixtures.expected)
        // The session's processes are found by its id, not by a tmux name.
        #expect(asked.withLock { $0 } == ["s-1"])
        #expect(runner.recorded == [
            .init(executable: "/bin/ps", args: ["-A", "-o", "pid=,ppid="]),
            .init(executable: "/usr/sbin/lsof", args: [
                "-n", "-P", "-w", "+c", "0", "-iTCP", "-sTCP:LISTEN", "-a", "-p", "500,501,502,503", "-F", "pcn",
            ]),
        ])
    }

    @Test func noRootsOrNoTreeRunsNothingFurther() async throws {
        let runner = PortCommandRunner(ps: PortCommandRunner.ok("1 0\n"), lsof: PortCommandRunner.ok(""))
        let noRoots = PortScanner(runner: runner, rootPIDs: { _ in [] }, ownPID: 9)
        #expect(try await noRoots.scan(sessionId: "s", tmuxName: "t").isEmpty)
        #expect(runner.recorded.isEmpty)
        let gone = PortScanner(runner: runner, rootPIDs: { _ in [77] }, ownPID: 9)
        #expect(try await gone.scan(sessionId: "s", tmuxName: "t").isEmpty)
        #expect(runner.recorded.map(\.executable) == ["/bin/ps"])
    }

    @Test func lsofFindingNothingIsNoPorts() async throws {
        let runner = PortCommandRunner(ps: PortCommandRunner.ok("5 1\n"), lsof: PortCommandRunner.status(1))
        let scanner = PortScanner(runner: runner, rootPIDs: { _ in [5] }, ownPID: 9)
        #expect(try await scanner.scan(sessionId: "s", tmuxName: "t").isEmpty)
    }

    @Test func failuresThrow() async throws {
        let lsofFails = PortScanner(
            runner: PortCommandRunner(ps: PortCommandRunner.ok("5 1\n"), lsof: PortCommandRunner.status(2)), rootPIDs: { _ in [5] }, ownPID: 9)
        await #expect(throws: PortScanError.commandFailed("lsof exited with 2")) {
            try await lsofFails.scan(sessionId: "s", tmuxName: "t")
        }
        let psFails = PortScanner(
            runner: PortCommandRunner(ps: PortCommandRunner.status(1), lsof: PortCommandRunner.ok("")), rootPIDs: { _ in [5] }, ownPID: 9)
        await #expect(throws: PortScanError.commandFailed("ps exited with 1")) {
            try await psFails.scan(sessionId: "s", tmuxName: "t")
        }
    }

    @Test func panePIDsListsTheSessionsPanes() async throws {
        let runner = FakeProcessRunner(results: [FakeProcessRunner.ok("4242\n\nnope\n-3\n4243\n")])
        let tmux = TmuxController(runner: runner, tmux: URL(fileURLWithPath: "/opt/tmux"), server: "mc")
        #expect(try await tmux.panePIDs(name: "mc-demo-1") == [4242, 4243])
        #expect(runner.calls.map(\.args) == [["-L", "mc", "list-panes", "-s", "-t", "=mc-demo-1", "-F", "#{pane_pid}"]])
        await #expect(throws: TmuxError.invalidSessionName("-x")) { try await tmux.panePIDs(name: "-x") }
    }
}
