import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// Starts nothing: records each connection's argv and keeps its own copy of the socket, so
/// a test can answer on it ("the Studio's side") or end the connection.
final class FakeConnectionLauncher: ConnectionLaunching {
    final class Running: ForwardProcess {
        let arguments: [String]
        let socket: Int32
        let onExit: @Sendable (String?) -> Void
        private let terminated = Mutex(0)

        init(arguments: [String], socket: Int32, onExit: @escaping @Sendable (String?) -> Void) {
            self.arguments = arguments
            self.socket = socket
            self.onExit = onExit
        }

        var terminations: Int { terminated.withLock { $0 } }

        func terminate() {
            terminated.withLock { $0 += 1 }
        }

        /// Writes `text` as the Studio's answer, then ends like ssh would.
        func answer(_ text: String, exit reason: String? = nil) {
            _ = text.withCString { write(socket, $0, strlen($0)) }
            close(socket)
            onExit(reason)
        }
    }

    struct Refused: Error {}

    enum Mode {
        case run, fail, exitAtOnce
    }

    private let state = Mutex<[Running]>([])
    private let mode: Mode
    private let during: @Sendable () -> Void

    init(mode: Mode = .run, during: @escaping @Sendable () -> Void = {}) {
        self.mode = mode
        self.during = during
    }

    var launched: [Running] { state.withLock { $0 } }

    func launch(executable: URL, arguments: [String], stdio: Int32, onExit: @escaping @Sendable (String?) -> Void) throws -> any ForwardProcess {
        #expect(executable.path == "/usr/bin/ssh")
        if mode == .fail { throw Refused() }
        let running = Running(arguments: arguments, socket: dup(stdio), onExit: onExit)
        state.withLock { $0.append(running) }
        during()
        if mode == .exitAtOnce { running.answer("", exit: nil) }
        return running
    }
}

private let studio = HostAddress("me@studio.local")!
private let appKey = SSHIdentity(keyPath: "/k/id_ed25519", knownHostsPath: "/k/known_hosts")!

/// A port nothing listens on right now, chosen below the kernel's ephemeral range (49152
/// and up) so tests that take ephemeral ports concurrently never get it handed back.
func freeLoopbackPort() -> Int {
    let probe = LoopbackPortProbe()
    while true {
        let port = Int.random(in: 20000..<40000)
        if probe.isFree(port) { return port }
    }
}

/// A listener bound to a fresh loopback port, and the port. Binds directly (retrying on a
/// new port), so no other test run can take the port between a check and the bind.
func boundLoopbackListener() -> (Int, LoopbackListener)? {
    for _ in 0..<50 {
        let port = Int.random(in: 20000..<40000)
        if let listener = LoopbackListener.bind(port: port) { return (port, listener) }
    }
    return nil
}

/// A connected client socket to 127.0.0.1:port, or -1.
func connectLoopback(_ port: Int) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(port)).bigEndian
    address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else {
        close(fd)
        return -1
    }
    return fd
}

/// Everything until end of file (or 2 s of silence).
func readAll(_ fd: Int32) -> String {
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var bytes: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 1024)
    while case let count = read(fd, &buffer, buffer.count), count > 0 { bytes += buffer[..<count] }
    return String(decoding: bytes, as: UTF8.self)
}

/// A forward opened on the port it prefers, a free one. Any process another test starts
/// holds a copy of every open socket for a moment, so the port can be taken between the
/// check and the bind: then the forward gets the next port, and this tries a fresh one.
/// `tries` counts the forwards opened (each tried one was also stopped).
func openOnItsOwnPort(_ forwarder: RelayPortForwarder) throws -> (port: Int, tries: Int) {
    for tries in 1...20 {
        let preferred = freeLoopbackPort()
        let local = try forwarder.open(sessionPort(preferred), identity: appKey)
        if local == preferred { return (local, tries) }
        forwarder.stop(ForwardKey(sessionPort(preferred)))
    }
    Issue.record("no free port was bound as preferred")
    return (0, 20)
}

func waitUntil(_ condition: () -> Bool) -> Bool {
    // At least a minute of sleeping, more on a busy machine: the suite shares it, and a
    // starved accept thread is not a failure.
    // Stops at the first yes: the condition may have side effects, such as a bind.
    for _ in 0..<6_000 {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

func sessionPort(_ number: Int, session: String = "s-1") -> SessionPort {
    SessionPort(sessionId: session, port: number, processName: "node", address: .loopbackV4)
}

struct RelayForwardCommandTests {
    @Test func theArgvUsesTheAppKeyAndAsksTheRelayForOnePort() throws {
        let argv = try RelayForwardCommand.arguments(host: studio, identity: appKey, remotePort: 5173)
        #expect(argv == appKey.options + [
            "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
            "-o", "ConnectTimeout=10", "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-o", "ClearAllForwardings=yes", "-o", "LogLevel=ERROR",
            "--", "me@studio.local", "forward", "5173",
        ])
        #expect(!argv.contains("-L") && !argv.contains("-R") && !argv.contains("-D"))
        #expect(RelayForwardCommand.executable.path == "/usr/bin/ssh")
    }

    @Test(arguments: [80, 1023, 0, 65536])
    func refusesPortsOutsideTheRange(port: Int) {
        #expect(throws: PortForwardError.invalidPort(port)) {
            try RelayForwardCommand.arguments(host: studio, identity: appKey, remotePort: port)
        }
    }
}

struct LoopbackListenerTests {
    @Test func aTakenPortCannotBeBound() throws {
        let (port, first) = try #require(boundLoopbackListener())
        #expect(LoopbackListener.bind(port: port) == nil)
        first.stop()
        first.stop()
        // A stopped listener never starts, and its port is free again (once a process
        // another test starts lets go of its copy).
        first.start { _ in Issue.record("accepted after stop") }
        var again: LoopbackListener?
        #expect(waitUntil {
            again = LoopbackListener.bind(port: port)
            return again != nil
        })
        again?.stop()
    }

    @Test func acceptsUntilStoppedAndStartsOnce() throws {
        let (port, listener) = try #require(boundLoopbackListener())
        let accepted = Mutex(0)
        listener.start { fd in
            _ = "hi".withCString { write(fd, $0, 2) }
            accepted.withLock { $0 += 1 }
        }
        listener.start { _ in Issue.record("a second start ran") }
        let client = connectLoopback(port)
        #expect(readAll(client) == "hi")
        close(client)
        #expect(accepted.withLock { $0 } == 1)
        listener.stop()
        #expect(waitUntil { connectLoopback(port) < 0 })
    }
}

struct RelayPortForwarderTests {
    @Test func eachConnectionRunsItsOwnSshCarryingTheSocket() async throws {
        let launcher = FakeConnectionLauncher()
        let forwarder = RelayPortForwarder(host: studio, launcher: launcher, probe: LoopbackPortProbe())
        let changes = Mutex(0)
        forwarder.setOnChange { changes.withLock { $0 += 1 } }
        let (local, tries) = try openOnItsOwnPort(forwarder)
        let preferred = local
        // Opening reports a change (as does stopping each port tried before it).
        let opened = 2 * tries - 1
        #expect(changes.withLock { $0 } == opened)
        #expect(forwarder.forwards == [ForwardKey(sessionId: "s-1", remotePort: preferred): preferred])
        // Opening it again reuses the forward, and changes nothing.
        #expect(try forwarder.open(sessionPort(preferred), identity: appKey) == preferred)
        #expect(changes.withLock { $0 } == opened)
        #expect(launcher.launched.isEmpty)

        let first = connectLoopback(local)
        let second = connectLoopback(local)
        #expect(waitUntil { launcher.launched.count == 2 })
        let key = ForwardKey(sessionId: "s-1", remotePort: preferred)
        #expect(waitUntil { forwarder.connectionCount(key) == 2 })
        let expected = try RelayForwardCommand.arguments(host: studio, identity: appKey, remotePort: preferred)
        #expect(launcher.launched.allSatisfy { $0.arguments == expected })
        // The Studio's answer reaches the browser through the socket ssh was given.
        launcher.launched[0].answer("HTTP/1.0 200 OK\r\n\r\nhello", exit: "connection closed by the relay")
        #expect(readAll(first) == "HTTP/1.0 200 OK\r\n\r\nhello")
        #expect(waitUntil { forwarder.connectionCount(key) == 1 })
        #expect(forwarder.lastProblem == "connection closed by the relay")
        launcher.launched[1].answer("bye")
        #expect(readAll(second) == "bye")
        #expect(forwarder.lastProblem == "connection closed by the relay")
        [first, second].forEach { close($0) }

        forwarder.stop(key)
        #expect(changes.withLock { $0 } == opened + 1)
        #expect(forwarder.forwards.isEmpty)
        #expect(forwarder.connectionCount(key) == 0)
        #expect(waitUntil { connectLoopback(local) < 0 })
    }

    /// The bind decides, not the probe: a port taken after the probe found it free is
    /// passed over, and a forward that must keep it is refused.
    @Test func aPortTakenAfterTheProbeIsPassedOver() throws {
        let (held, holder) = try #require(boundLoopbackListener())
        defer { holder.stop() }
        let forwarder = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: FakeProbe())
        #expect(throws: PortForwardError.noFreePort) {
            try forwarder.open(sessionPort(held), identity: appKey, exactLocalPort: true)
        }
        let local = try forwarder.open(sessionPort(held), identity: appKey)
        #expect(local != held)
        #expect(forwarder.forwards == [ForwardKey(sessionPort(held)): local])
        forwarder.stopAll()
    }

    @Test func stoppingEndsEveryConnectionsSsh() async throws {
        let launcher = FakeConnectionLauncher()
        let forwarder = RelayPortForwarder(host: studio, launcher: launcher, probe: LoopbackPortProbe())
        // Keyed by the Studio's port: the local one can be another, if that one was taken.
        let remote = freeLoopbackPort()
        let local = try forwarder.open(sessionPort(remote), identity: appKey)
        let client = connectLoopback(local)
        defer { close(client) }
        #expect(waitUntil { launcher.launched.count == 1 })
        #expect(waitUntil { forwarder.connectionCount(ForwardKey(sessionPort(remote))) == 1 })
        forwarder.stopAll()
        #expect(launcher.launched[0].terminations == 1)
        // A late exit report from a stopped forward changes nothing.
        launcher.launched[0].answer("")
        #expect(forwarder.forwards.isEmpty)
    }

    @Test func atMostMaxConnectionsPerForward() async throws {
        // Each launch takes 20 ms, as on a busy machine where the accept thread waits for a
        // processor. Connections must not outrun the listener's backlog meanwhile.
        let launcher = FakeConnectionLauncher(during: { Thread.sleep(forTimeInterval: 0.02) })
        let forwarder = RelayPortForwarder(host: studio, launcher: launcher, probe: LoopbackPortProbe())
        let local = try forwarder.open(sessionPort(freeLoopbackPort()), identity: appKey)
        // One connection at a time, each taken before the next: a burst would overflow the
        // listener's backlog (16), and loopback resets a connect it has no room for.
        var clients: [Int32] = []
        for count in 1...RelayPortForwarder.maxConnections {
            let client = connectLoopback(local)
            try #require(client >= 0)
            clients.append(client)
            try #require(waitUntil { launcher.launched.count == count })
        }
        // One more is accepted and closed at once, with no ssh.
        let extra = connectLoopback(local)
        #expect(readAll(extra) == "")
        #expect(launcher.launched.count == RelayPortForwarder.maxConnections)
        (clients + [extra]).forEach { close($0) }
        forwarder.stopAll()
    }

    @Test func aFailedOrInstantSshKeepsNoConnection() async throws {
        for mode in [FakeConnectionLauncher.Mode.fail, .exitAtOnce] {
            let launcher = FakeConnectionLauncher(mode: mode)
            let forwarder = RelayPortForwarder(host: studio, launcher: launcher, probe: LoopbackPortProbe())
            let remote = freeLoopbackPort()
            let local = try forwarder.open(sessionPort(remote), identity: appKey)
            let client = connectLoopback(local)
            #expect(readAll(client) == "")
            close(client)
            #expect(waitUntil { forwarder.connectionCount(ForwardKey(sessionPort(remote))) == 0 })
            #expect(launcher.launched.count == (mode == .fail ? 0 : 1))
            forwarder.stopAll()
        }
    }

    @Test func stoppingWhileSshStartsTerminatesIt() async throws {
        let holder = Mutex<RelayPortForwarder?>(nil)
        let launcher = FakeConnectionLauncher(during: { holder.withLock { $0 }?.stopAll() })
        let forwarder = RelayPortForwarder(host: studio, launcher: launcher, probe: LoopbackPortProbe())
        holder.withLock { $0 = forwarder }
        let local = try forwarder.open(sessionPort(freeLoopbackPort()), identity: appKey)
        let client = connectLoopback(local)
        defer { close(client) }
        #expect(waitUntil { launcher.launched.first?.terminations == 1 })
        #expect(forwarder.forwards.isEmpty)
    }

    @Test func refusesBadPortsTooManyForwardsAndAFullLoopback() throws {
        let forwarder = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: LoopbackPortProbe())
        #expect(throws: PortForwardError.invalidPort(80)) { try forwarder.open(sessionPort(80), identity: appKey) }
        let full = RelayPortForwarder(
            host: studio, launcher: FakeConnectionLauncher(), probe: FakeProbe(taken: Set(SessionPort.range)))
        #expect(throws: PortForwardError.noFreePort) { try full.open(sessionPort(4321), identity: appKey) }
        // Free by the probe, but held on 127.0.0.1 after all.
        let (_, held) = try #require(boundLoopbackListener())
        defer { held.stop() }
        let lying = RelayPortForwarder(
            host: studio, launcher: FakeConnectionLauncher(),
            probe: FakeProbe(taken: Set(SessionPort.range).subtracting([held.port])))
        #expect(throws: PortForwardError.noFreePort) { try lying.open(sessionPort(held.port), identity: appKey) }
        for index in 0..<RelayPortForwarder.maxForwards {
            _ = try forwarder.open(sessionPort(freeLoopbackPort(), session: "s-\(index)"), identity: appKey)
        }
        #expect(throws: PortForwardError.tooManyForwards) {
            try forwarder.open(sessionPort(freeLoopbackPort(), session: "s-extra"), identity: appKey)
        }
        forwarder.stopAll()
    }

    @Test func forwardsStopWhenTheirPortOrSessionGoesAwayAndWithTheForwarder() throws {
        var forwarder: RelayPortForwarder? = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: LoopbackPortProbe())
        let (a, b, c) = (freeLoopbackPort(), freeLoopbackPort(), freeLoopbackPort())
        _ = try forwarder?.open(sessionPort(a), identity: appKey)
        _ = try forwarder?.open(sessionPort(b), identity: appKey)
        let cLocal = try forwarder?.open(sessionPort(c, session: "s-2"), identity: appKey)
        forwarder?.retain(sessionId: "s-1", ports: [sessionPort(a)])
        #expect(forwarder?.forwards.keys.map(\.remotePort).sorted() == [a, c].sorted())
        forwarder?.retain(sessions: ["s-2"])
        #expect(forwarder?.forwards.keys.map(\.remotePort) == [c])
        // Unchanged: nothing to stop, no change reported.
        forwarder?.retain(sessions: ["s-2"])
        forwarder = nil
        #expect(waitUntil { connectLoopback(cLocal!) < 0 })
    }

    @Test func theDefaultsAreTheRealOnes() {
        let forwarder = RelayPortForwarder(host: studio)
        #expect(forwarder.forwards.isEmpty)
        #expect(forwarder.lastProblem == nil)
        #expect(RelayPortForwarder.maxConnections == 32)
    }
}

struct ConnectionLaunchTests {
    @Test func theProcessReadsAndWritesTheConnection() async throws {
        var pair: [Int32] = [-1, -1]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let exited = Mutex(false)
        // cat echoes the laptop's bytes back: the socket is both its stdin and stdout.
        let process = try FoundationForwardLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], stdio: pair[1],
            onExit: { _ in exited.withLock { $0 = true } })
        close(pair[1])
        _ = "ping".withCString { write(pair[0], $0, 4) }
        shutdown(pair[0], SHUT_WR)
        #expect(readAll(pair[0]) == "ping")
        close(pair[0])
        #expect(waitUntil { exited.withLock { $0 } })
        process.terminate()
    }
}
