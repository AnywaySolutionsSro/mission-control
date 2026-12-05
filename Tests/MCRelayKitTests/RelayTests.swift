import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCRelayKit

/// A pipe whose ends close at most once.
final class TestPipe: Sendable {
    let read: Int32
    let write: Int32
    private let open = Mutex<Set<Int32>>([])

    init() {
        var fds: [Int32] = [-1, -1]
        pipe(&fds)
        read = fds[0]
        write = fds[1]
        open.withLock { $0 = [fds[0], fds[1]] }
    }

    func close(_ fd: Int32) {
        if open.withLock({ $0.remove(fd) }) != nil { Darwin.close(fd) }
    }

    func closeAll() {
        close(read)
        close(write)
    }

    /// Everything written so far, after the write end is closed.
    func drain() -> String {
        close(write)
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = Darwin.read(read, &buffer, buffer.count), count > 0 {
            bytes += buffer[..<count]
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// A Unix socket that stands in for the host: it accepts one connection, records what it
/// reads until a newline count is reached, answers, and closes.
final class FakeHost: Sendable {
    let path: String
    private let listener: Int32
    private let received = Mutex("")
    private let accepted = Mutex(false)

    init() throws {
        // A peer that hangs up must fail the write, not kill the test process.
        signal(SIGPIPE, SIG_IGN)
        path = NSTemporaryDirectory() + "mcr-" + UUID().uuidString.prefix(8) + ".sock"
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(listener, 1) == 0 else { throw POSIXError(.EADDRINUSE) }
    }

    var text: String { received.withLock { $0 } }

    /// The text once `lines` lines have arrived: the serving thread reads on its own time,
    /// so the relay can return before its hello was taken off the socket. Bounded at 5 s.
    func text(afterLines lines: Int) -> String {
        for _ in 0..<1_000 where text.filter({ $0 == "\n" }).count < lines {
            usleep(5_000)
        }
        return text
    }
    var didAccept: Bool { accepted.withLock { $0 } }

    /// Serves one connection on a background thread: reads `lines` lines, writes `reply`, closes.
    func serve(lines: Int, reply: String) {
        Thread.detachNewThread { [self] in
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            accepted.withLock { $0 = true }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while received.withLock({ $0.filter { $0 == "\n" }.count }) < lines {
                let count = read(fd, &buffer, buffer.count)
                guard count > 0 else { break }
                received.withLock { $0 += String(decoding: buffer[..<count], as: UTF8.self) }
            }
            _ = reply.withCString { write(fd, $0, strlen($0)) }
            close(fd)
        }
    }

    func stop() {
        // Never closed: a serving thread may still be about to accept on this descriptor, and
        // a number reused by another test's socket would hand it that test's connection.
        unlink(path)
    }
}

/// The relay's surroundings: stdin, stdout, stderr as pipes, and a recorded `exec`.
final class RelayRig {
    let input = TestPipe()
    let output = TestPipe()
    let errors = TestPipe()
    private(set) var executed: [(path: String, arguments: [String])] = []
    var installedTmux: Set<String> = ["/opt/homebrew/bin/tmux"]

    init() {
        signal(SIGPIPE, SIG_IGN)
    }

    var system: Relay.System {
        Relay.System(
            input: input.read, output: output.write, errorOutput: errors.write,
            isExecutable: { self.installedTmux.contains($0) },
            exec: { self.executed.append(($0, $1)) }
        )
    }

    func run(_ arguments: [String], command: String?, connection: String? = "100.101.102.103 50000 100.64.0.1 22") -> Int32 {
        var environment: [String: String] = [:]
        environment["SSH_ORIGINAL_COMMAND"] = command
        environment["SSH_CONNECTION"] = connection
        return Relay.run(arguments: arguments, environment: environment, system: system)
    }

    deinit {
        input.closeAll()
        output.closeAll()
        errors.closeAll()
    }
}

let fingerprint = "SHA256:" + String(repeating: "A", count: 43)

struct RelayConfigTests {
    @Test func readsTheSocketAndTheKey() {
        #expect(RelayConfig(arguments: ["--socket", "/s/control.sock"]) == RelayConfig(arguments: ["--socket", "/s/control.sock"]))
        let config = RelayConfig(arguments: ["--key", fingerprint, "--socket", "/a b/control.sock"])
        #expect(config?.socketPath == "/a b/control.sock")
        #expect(config?.keyFingerprint == fingerprint)
        #expect(RelayConfig(arguments: ["--socket", "/s"])?.keyFingerprint == nil)
    }

    @Test func refusesAnythingElse() {
        let bad: [[String]] = [
            [], ["--socket"], ["--socket", "relative.sock"], ["--key", fingerprint],
            ["--socket", "/a", "--socket", "/b"], ["--socket", "/a", "--key", "SHA256:short"],
            ["--socket", "/a", "--key", fingerprint, "--key", fingerprint], ["--socket", "/a", "--shell", "/bin/sh"],
            ["/a"], ["--socket", "/a", "extra"],
        ]
        for arguments in bad {
            #expect(RelayConfig(arguments: arguments) == nil, "\(arguments)")
        }
    }
}

/// A proof as a laptop sends it: its time and DER signature travel in the attach command.
let attachProof = PresenceProof(signedAt: Date(timeIntervalSince1970: 1_800_000_000), signature: Data((0..<71).map { UInt8($0) }))

func reply(_ message: ServerMessage) throws -> String {
    String(decoding: try LineCodec.encode(message), as: UTF8.self)
}

struct RelayRequestTests {
    @Test func noCommandOrTheAppsNetcatIsTheControlChannel() {
        #expect(RelayRequest.classify(originalCommand: nil) == .control)
        #expect(RelayRequest.classify(originalCommand: "") == .control)
        #expect(RelayRequest.classify(originalCommand: "nc -U '/Users/me/Library/Application Support/MissionControl/control.sock'") == .control)
        #expect(RelayRequest.classify(originalCommand: "nc -U /tmp/control.sock") == .control)
    }

    /// SEC1 I1: only the proven attach command reaches a terminal; the plain tmux one, which
    /// the key alone could send, is refused.
    @Test func theAppsProvenAttachCommandIsTheTerminal() {
        let proof = attachProof
        let command = proof.relayAttachCommand(window: "demo-a1b2c3")
        #expect(command.hasPrefix("attach demo-a1b2c3 1800000000 "))
        #expect(RelayRequest.classify(originalCommand: command) == .attach(session: "demo-a1b2c3", proof: proof))
        let longest = String(repeating: "a", count: 64)
        #expect(RelayRequest.classify(originalCommand: proof.relayAttachCommand(window: longest)) == .attach(session: longest, proof: proof))
        // A signature whose base64 needs one or two pad characters still reads back.
        for size in [70, 71, 72] {
            let other = PresenceProof(signedAt: proof.signedAt, signature: Data(repeating: 7, count: size))
            #expect(RelayRequest.classify(originalCommand: other.relayAttachCommand(window: "x")) == .attach(session: "x", proof: other))
        }
    }

    /// SEC4: an older laptop's tmux attach is told to update, never attached.
    @Test func anOlderLaptopsAttachIsToldToUpdate() {
        #expect(RelayRequest.classify(originalCommand:
            "PATH=/opt/homebrew/bin:/usr/local/bin:$PATH tmux -L mission-control attach -t '=demo-a1b2c3'") == .legacyAttach)
        #expect(RelayRequest.classify(originalCommand: "tmux -L mission-control attach -t '=x'") == .legacyAttach)
        #expect(RelayRequest.classify(originalCommand: "tmux -L mission-control attach -t '=Bad'") == .refused)
        let rig = RelayRig()
        rig.installedTmux = ["/usr/bin/tmux"]
        #expect(rig.run(["--socket", "/nowhere.sock"], command: "tmux -L mission-control attach -t '=x'") == Relay.refusedStatus)
        #expect(rig.errors.drain() == Relay.legacyAttachMessage + "\n")
        #expect(rig.executed.isEmpty)
    }

    @Test(arguments: [
        "attach demo 1800000000", "attach demo 1800000000 AAAA extra", "attach Demo 1800000000 AAAA",
        "attach demo 18000x0000 AAAA", "attach demo  AAAA", "attach demo 1234567890123 AAAA", "attach demo 1800000000 AA+A",
        "attach demo 1800000000 A", "attach demo 1800000000 \(String(repeating: "A", count: 129))", "attach  demo 1800000000 AAAA",
        "attach demo 1800000000 AAAA;id", "attach demo 99999999999999999999 AAAA",
    ])
    func everyOtherAttachIsRefused(command: String) {
        #expect(RelayRequest.classify(originalCommand: command) == .refused)
    }

    @Test(arguments: [
        "sh", "/bin/zsh -l", "id; cat /etc/passwd", "nc -U /tmp/a; id", "nc -U '/tmp/a' && id", "nc -U $(id)", "nc -U `id`",
        "nc -U /tmp/a | sh", "nc -U ''", "nc -U '", "nc -U", " nc -U /tmp/a", "nc -U /tmp/a\nid", "nc -l 4444", "NC -U /tmp/a",
        "scp -t /tmp", "internal-sftp", "git-upload-pack '/repo'", "rsync --server .",
        "tmux -L mission-control attach -t '=demo'; sh", "tmux -L mission-control attach -t '=demo' ; sh '",
        "tmux -L mission-control attach -t '=Demo'", "tmux -L mission-control attach -t '=a b'",
        "tmux -L mission-control attach -t '=a'\\''b'", "tmux -L mission-control attach -t '='",
        "tmux -L mission-control attach -t '=\(String(repeating: "a", count: 65))'",
        "tmux -L mission-control attach -t =demo", "tmux -L mission-control attach -t 'demo'",
        "tmux -L mission-control new-session 'sh'", "tmux -L mission-control run-shell 'id'",
        "tmux -L other attach -t '=demo'", "tmux -S /tmp/evil attach -t '=demo'",
        "tmux -L mission-control attach -t '=demo' -c /tmp'", "tmux -L mission-control kill-server",
        "PATH=/tmp/evil:$PATH tmux -L mission-control attach -t '=demo'",
        "LD_PRELOAD=x tmux -L mission-control attach -t '=demo'",
        "env tmux -L mission-control attach -t '=demo'", "tmux -L mission-control attach -t '=demo\u{0}'",
    ])
    func everythingElseIsRefused(command: String) {
        #expect(RelayRequest.classify(originalCommand: command) == .refused)
    }
}

struct RelayTests {
    @Test func bridgesTheControlSocketAfterSayingWhoConnects() throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.serve(lines: 2, reply: "{\"from\":\"host\"}\n")
        let rig = RelayRig()
        _ = "{\"hello\":{}}\n".withCString { write(rig.input.write, $0, strlen($0)) }

        let status = rig.run(["--socket", host.path, "--key", fingerprint], command: "nc -U '/anything'")

        #expect(status == 0)
        let lines = host.text.split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        // The relay speaks first, then the client's bytes pass unchanged.
        let hello = try LineCodec.decode(ClientMessage.self, from: Data(lines[0].utf8))
        #expect(hello == .relayHello(address: "100.101.102.103", keyFingerprint: fingerprint))
        #expect(lines[1] == "{\"hello\":{}}")
        #expect(rig.output.drain() == "{\"from\":\"host\"}\n")
        #expect(rig.errors.drain().isEmpty)
        #expect(rig.executed.isEmpty)
    }

    @Test func endsWhenTheClientHangsUp() throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.serve(lines: 99, reply: "")
        let rig = RelayRig()
        rig.input.close(rig.input.write)
        #expect(rig.run(["--socket", host.path], command: nil, connection: nil) == 0)
        let hello = try LineCodec.decode(ClientMessage.self, from: Data(host.text(afterLines: 1).utf8))
        #expect(hello == .relayHello(address: "unknown", keyFingerprint: nil))
    }

    @Test func refusesEveryOtherCommandWithoutTouchingTheHost() throws {
        let host = try FakeHost()
        defer { host.stop() }
        let rig = RelayRig()
        #expect(rig.run(["--socket", host.path], command: "/bin/sh -c 'id'") == Relay.refusedStatus)
        #expect(rig.run(["--socket", host.path], command: "tmux -L mission-control kill-server") == Relay.refusedStatus)
        #expect(!host.didAccept)
        #expect(rig.executed.isEmpty)
        #expect(rig.output.drain().isEmpty)
        #expect(rig.errors.drain() == String(repeating: "mc-relay: this key only opens Octopod\n", count: 2))
    }

    @Test func badArgumentsRefuseEvenTheControlChannel() {
        let rig = RelayRig()
        #expect(rig.run(["--socket", "relative"], command: nil) == Relay.refusedStatus)
        #expect(rig.run([], command: nil) == Relay.refusedStatus)
        #expect(rig.errors.drain().contains("bad arguments"))
    }

    @Test func aStoppedHostIsReported() {
        let rig = RelayRig()
        let missing = NSTemporaryDirectory() + "mcr-missing-" + UUID().uuidString.prefix(8) + ".sock"
        #expect(rig.run(["--socket", missing], command: nil) == Relay.failedStatus)
        #expect(rig.errors.drain() == "mc-relay: Octopod is not running on the host\n")
    }

    @Test func attachAsksTheHostWithTheProofThenReplacesTheRelayWithTmux() throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.serve(lines: 2, reply: try reply(.attachAuthorized(window: "demo-1", allowed: true)))
        let rig = RelayRig()
        rig.installedTmux = ["/usr/local/bin/tmux", "/usr/bin/tmux"]
        let status = rig.run(["--socket", host.path], command: attachProof.relayAttachCommand(window: "demo-1"))
        let lines = host.text.split(separator: "\n").map(String.init)
        #expect(try LineCodec.decode(ClientMessage.self, from: Data(lines[1].utf8)) == .authorizeAttach(window: "demo-1", proof: attachProof))
        // The fake exec returns, as a failed execv would.
        #expect(status == Relay.failedStatus)
        #expect(rig.executed.count == 1)
        #expect(rig.executed.first?.path == "/usr/local/bin/tmux")
        #expect(rig.executed.first?.arguments == ["tmux", "-L", "mission-control", "attach", "-t", "=demo-1"])
        #expect(rig.errors.drain() == "mc-relay: could not start tmux\n")
    }

    @Test func attachWithoutTmuxFails() {
        let rig = RelayRig()
        rig.installedTmux = []
        #expect(rig.run(["--socket", "/nowhere.sock"], command: attachProof.relayAttachCommand(window: "demo")) == Relay.failedStatus)
        #expect(rig.executed.isEmpty)
        #expect(rig.errors.drain() == "mc-relay: tmux is not installed on the host\n")
    }

    /// Fail closed: no host, a refusal, an answer for another window, or "not allowed". The
    /// host's reason reaches the laptop, made safe to print (SEC4).
    @Test func attachIsRefusedUnlessTheHostAllowsThisWindow() throws {
        let noAnswer = RelayAttach.Refusal.noAnswer.message + "\n"
        let refused = "mc-relay: the Studio refused this terminal: "
        let rig = RelayRig()
        rig.installedTmux = ["/usr/bin/tmux"]
        let command = attachProof.relayAttachCommand(window: "demo")
        #expect(rig.run(["--socket", "/nowhere.sock"], command: command) == Relay.refusedStatus)
        #expect(rig.errors.drain() == noAnswer)
        let long = String(repeating: "x", count: RelayAttach.maxReasonCharacters + 5)
        let answers: [(String, String)] = [
            (try reply(.error("Not done: that confirmation was already used.")), refused + "Not done: that confirmation was already used.\n"),
            (try reply(.failure(HostError(.presenceRequired, message: "Not done:\u{1B}[2J confirm"))), refused + "Not done: [2J confirm\n"),
            (try reply(.error(long)), refused + String(repeating: "x", count: RelayAttach.maxReasonCharacters) + "\n"),
            (try reply(.attachAuthorized(window: "other", allowed: true)), noAnswer),
            (try reply(.attachAuthorized(window: "demo", allowed: false)), refused + "it is not a window Octopod opened\n"),
            (try reply(.pong(nonce: 1)), noAnswer),
            ("not json\n", noAnswer),
        ]
        for (line, refusal) in answers {
            let host = try FakeHost()
            defer { host.stop() }
            host.serve(lines: 2, reply: line)
            // A rig of its own: draining closes the error pipe.
            let asked = RelayRig()
            asked.installedTmux = ["/usr/bin/tmux"]
            #expect(asked.run(["--socket", host.path], command: command) == Relay.refusedStatus)
            #expect(asked.errors.drain() == refusal)
            #expect(asked.executed.isEmpty)
        }
        #expect(rig.executed.isEmpty)
    }

    @Test func aBrokenChannelEndsTheBridgeWithAnError() throws {
        let host = try FakeHost()
        defer { host.stop() }
        host.serve(lines: 1, reply: "reply\n")
        let rig = RelayRig()
        // stdout is a read-only descriptor: the host's reply cannot be written.
        let system = Relay.System(
            input: rig.input.read, output: rig.output.read, errorOutput: rig.errors.write,
            isExecutable: { _ in false }, exec: { _, _ in }
        )
        #expect(Relay.run(arguments: ["--socket", host.path], environment: [:], system: system) == Relay.failedStatus)
    }

    @Test func theHelloNamesOnlyAnAddressAndAFingerprint() throws {
        let config = try #require(RelayConfig(arguments: ["--socket", "/s", "--key", fingerprint]))
        let line = try #require(Relay.hello(config: config, connection: "fd7a:115c:a1e0::1 1 :: 22"))
        #expect(String(decoding: line, as: UTF8.self) == "{\"relayHello\":{\"address\":\"fd7a:115c:a1e0::1\",\"keyFingerprint\":\"\(fingerprint)\"}}\n")
        let hostile = try #require(Relay.hello(config: config, connection: "<script>\u{1B}[2J 1 2 3"))
        #expect(try LineCodec.decode(ClientMessage.self, from: hostile) == .relayHello(address: "unknown", keyFingerprint: fingerprint))
    }
}

struct RelayBridgeTests {
    @Test func aPathTooLongForASocketDoesNotConnect() {
        #expect(RelayBridge.connect(path: "/" + String(repeating: "a", count: 200)) == nil)
    }

    @Test func pumpStopsOnABadDescriptorOrAFailedWait() {
        let pipe = TestPipe()
        defer { pipe.closeAll() }
        // A closed descriptor polls as invalid and cannot be read.
        #expect(!RelayBridge.pump(input: -1 + 0, output: pipe.write, socket: 9_999))
        #expect(!RelayBridge.pump(input: pipe.read, output: pipe.write, socket: pipe.read) { _, _, _ in -1 })
    }

    @Test func writeAllReportsARefusedDescriptor() {
        let pipe = TestPipe()
        defer { pipe.closeAll() }
        #expect(!RelayBridge.writeAll(pipe.read, Data("x".utf8)))
        #expect(RelayBridge.writeAll(pipe.write, Data()))
        #expect(RelayBridge.writeAll(pipe.write, Data("ok".utf8)))
        #expect(pipe.drain() == "ok")
    }
}
