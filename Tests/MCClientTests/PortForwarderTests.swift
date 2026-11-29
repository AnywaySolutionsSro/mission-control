import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// Launches nothing: records each argv, and lets the test end a process.
final class FakeForwardLauncher: ForwardLaunching {
    final class Running: ForwardProcess {
        let arguments: [String]
        let onExit: @Sendable (String?) -> Void
        private let terminated = Mutex(0)

        init(arguments: [String], onExit: @escaping @Sendable (String?) -> Void) {
            self.arguments = arguments
            self.onExit = onExit
        }

        var terminations: Int { terminated.withLock { $0 } }

        func terminate() {
            terminated.withLock { $0 += 1 }
        }
    }

    struct Refused: Error {}

    private let state = Mutex<[Running]>([])
    private let failure: (any Error)?
    /// Runs inside `launch`, before it returns (to race a stop against a start).
    private let during: @Sendable () -> Void

    init(failure: (any Error)? = nil, during: @escaping @Sendable () -> Void = {}) {
        self.failure = failure
        self.during = during
    }

    var launched: [Running] { state.withLock { $0 } }

    func launch(executable: URL, arguments: [String], onExit: @escaping @Sendable (String?) -> Void) throws -> any ForwardProcess {
        #expect(executable.path == "/usr/bin/ssh")
        if let failure { throw failure }
        let running = Running(arguments: arguments, onExit: onExit)
        state.withLock { $0.append(running) }
        during()
        return running
    }
}

/// A loopback where the test decides which ports are taken and which accept connections.
final class FakeProbe: LocalPortProbing {
    private struct State {
        var taken: Set<Int> = []
        var accepting = true
        var accepts: [Int] = []
        var onAccept: @Sendable () -> Void = {}
    }

    private let state = Mutex(State())

    init(taken: Set<Int> = [], accepting: Bool = true) {
        state.withLock {
            $0.taken = taken
            $0.accepting = accepting
        }
    }

    var probed: [Int] { state.withLock { $0.accepts } }

    func setAccepting(_ value: Bool) { state.withLock { $0.accepting = value } }

    /// Runs `action` the next time a connection is tried.
    func onAccept(_ action: @escaping @Sendable () -> Void) { state.withLock { $0.onAccept = action } }

    func isFree(_ port: Int) -> Bool { state.withLock { !$0.taken.contains(port) } }

    func accepts(_ port: Int) -> Bool {
        let action = state.withLock { state in
            defer { state.onAccept = {} }
            return state.onAccept
        }
        action()
        return state.withLock { state in
            state.accepts.append(port)
            return state.accepting
        }
    }
}

private let studio = HostAddress("me@studio.local")!

private func port(_ number: Int, session: String = "s-1", address: ListenAddress = .loopbackV4) -> SessionPort {
    SessionPort(sessionId: session, port: number, processName: "node", address: address)
}

private func forwarder(
    _ launcher: FakeForwardLauncher = FakeForwardLauncher(),
    probe: FakeProbe = FakeProbe(),
    readyTimeout: Duration = .seconds(5),
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
) -> PortForwarder {
    PortForwarder(host: studio, launcher: launcher, probe: probe, readyTimeout: readyTimeout, sleep: sleep)
}

struct PortForwardCommandTests {
    @Test func theArgvBindsLoopbackOnlyAndFailsOnForwardFailure() throws {
        let argv = try PortForwardCommand.arguments(host: studio, localPort: 4321, remotePort: 4321, remoteAddress: .loopbackV4)
        #expect(argv == [
            "-N", "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
            "-o", "ConnectTimeout=10",
            "-o", "ExitOnForwardFailure=yes", "-o", "GatewayPorts=no", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-L", "127.0.0.1:4321:127.0.0.1:4321",
            "--", "me@studio.local",
        ])
        // The connection options are the control channel's, one list for every ssh.
        #expect(argv.contains(SSHOptions.standalone.common))
    }

    /// The forward keeps its own connection even when the app shares a master: a forward
    /// asked through a master would outlive this process. The app's identity still leads.
    @Test func sharedOptionsGiveTheIdentityButNeverTheMaster() throws {
        let scratch = ScratchDirectory()
        defer { scratch.cleanUp() }
        let directory = try SSHControlDirectory.prepare(candidates: [scratch.path + "/cm"])
        let identity = try #require(SSHIdentity(keyPath: "/k/id", knownHostsPath: "/k/known_hosts"))
        let plain = try PortForwardCommand.arguments(host: studio, localPort: 4321, remotePort: 4321, remoteAddress: .loopbackV4)
        let shared = try PortForwardCommand.arguments(
            host: studio, localPort: 4321, remotePort: 4321, remoteAddress: .loopbackV4,
            options: SSHOptions(controlDirectory: directory))
        #expect(shared == plain)
        let keyed = try PortForwardCommand.arguments(
            host: studio, localPort: 4321, remotePort: 4321, remoteAddress: .loopbackV4,
            options: SSHOptions(controlDirectory: directory, identity: identity))
        #expect(keyed == ["-N", "-o", "ControlMaster=no", "-o", "ControlPath=none"] + identity.options + plain.dropFirst(5))
        #expect(!keyed.contains { $0.hasPrefix("ControlPath=/") || $0 == "ControlMaster=auto" })
        #expect(PortForwardCommand.executable.path == "/usr/bin/ssh")
    }

    @Test func theStudioEndFollowsTheListenersAddress() throws {
        let any = try PortForwardCommand.arguments(host: studio, localPort: 5000, remotePort: 3000, remoteAddress: .any)
        #expect(any.contains("127.0.0.1:5000:127.0.0.1:3000"))
        let v6 = try PortForwardCommand.arguments(host: studio, localPort: 5173, remotePort: 5173, remoteAddress: .loopbackV6)
        #expect(v6.contains("127.0.0.1:5173:[::1]:5173"))
        // Never a wildcard or empty local bind.
        for argv in [any, v6] {
            let spec = argv[argv.firstIndex(of: "-L")! + 1]
            #expect(spec.hasPrefix("127.0.0.1:"))
        }
    }

    @Test(arguments: [(80, 4321), (4321, 22), (0, 4321), (4321, 70000), (-1, 4321)])
    func privilegedOrInvalidPortsAreRefused(_ local: Int, _ remote: Int) {
        let bad = SessionPort.isValid(port: local) ? remote : local
        #expect(throws: PortForwardError.invalidPort(bad)) {
            try PortForwardCommand.arguments(host: studio, localPort: local, remotePort: remote, remoteAddress: .loopbackV4)
        }
    }
}

struct PortSelectorTests {
    @Test func theSamePortWhenFree() {
        #expect(PortSelector.choose(preferred: 4321, taken: [], isFree: { _ in true }) == 4321)
    }

    @Test func elseTheNextFreeOne() {
        #expect(PortSelector.choose(preferred: 4321, taken: [4322], isFree: { $0 != 4321 }) == 4323)
    }

    @Test func wrapsFromTheTopToTheFirstUnprivilegedPort() {
        #expect(PortSelector.choose(preferred: 65535, taken: [], isFree: { $0 != 65535 }) == 1024)
    }

    @Test func givesUpAfterMaxAttemptsOrOnAnInvalidPort() {
        let asked = Mutex(0)
        #expect(PortSelector.choose(preferred: 4321, taken: [], isFree: { _ in asked.withLock { $0 += 1 }; return false }) == nil)
        #expect(asked.withLock { $0 } == PortSelector.maxAttempts)
        #expect(PortSelector.choose(preferred: 80, taken: [], isFree: { _ in true }) == nil)
    }
}

struct LoopbackPortProbeTests {
    /// A throwaway listener on 127.0.0.1, on a port the system picks.
    private func listener() throws -> (fd: Int32, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        // Processes other tests launch must not inherit (and so keep) this listener.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(fd, pointer, length) == 0 && listen(fd, 1) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        try #require(bound)
        return (fd, Int(UInt16(bigEndian: address.sin_port)))
    }

    @Test func seesAListenerAndItsAbsence() throws {
        let probe = LoopbackPortProbe()
        let (fd, port) = try listener()
        #expect(probe.accepts(port))
        #expect(!probe.isFree(port))
        close(fd)
        // A process another test starts holds a copy of the listener for a moment.
        #expect(waitUntil { !probe.accepts(port) })
    }

    @Test func aPortNobodyHoldsIsFree() throws {
        let (fd, port) = try listener()
        close(fd)
        // Free once a process another test starts lets go of its copy, if it took one.
        #expect(waitUntil { LoopbackPortProbe().isFree(port) })
    }
}

struct FoundationForwardLauncherTests {
    @Test func reportsTheExitWithTheTailOfStderr() async throws {
        let exits = Mutex<[String?]>([])
        let process = try FoundationForwardLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/ls"), arguments: ["/nonexistent-mc-port-test"]
        ) { reason in exits.withLock { $0.append(reason) } }
        #expect(await eventually { exits.withLock { $0.count } == 1 })
        #expect(exits.withLock { $0.first??.contains("nonexistent-mc-port-test") } == true)
        process.terminate()
    }

    @Test func terminateEndsTheProcess() async throws {
        let exits = Mutex<[String?]>([])
        let process = try FoundationForwardLauncher().launch(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"]
        ) { reason in exits.withLock { $0.append(reason) } }
        process.terminate()
        process.terminate()
        #expect(await eventually { exits.withLock { $0 } == [nil] })
    }

    @Test func aMissingExecutableFailsToLaunch() {
        #expect(throws: PortForwardError.self) {
            try FoundationForwardLauncher().launch(
                executable: URL(fileURLWithPath: "/nonexistent/ssh"), arguments: []) { _ in }
        }
    }
}

struct PortForwarderTests {
    @Test func opensOneSshPerPortOnTheSamePortWhenFree() async throws {
        let launcher = FakeForwardLauncher()
        let changes = Mutex(0)
        let forwards = forwarder(launcher)
        forwards.setOnChange { changes.withLock { $0 += 1 } }
        #expect(try await forwards.open(port(4321)) == 4321)
        #expect(launcher.launched.map(\.arguments) == [
            try PortForwardCommand.arguments(host: studio, localPort: 4321, remotePort: 4321, remoteAddress: .loopbackV4),
        ])
        #expect(forwards.forwards == [ForwardKey(sessionId: "s-1", remotePort: 4321): 4321])
        #expect(changes.withLock { $0 } == 1)
        // Opening it again reuses the forward.
        #expect(try await forwards.open(port(4321)) == 4321)
        #expect(launcher.launched.count == 1)
    }

    @Test func aTakenLocalPortMovesToTheNextFreeOne() async throws {
        let launcher = FakeForwardLauncher()
        let forwards = forwarder(launcher, probe: FakeProbe(taken: [3000]))
        #expect(try await forwards.open(port(3000)) == 3001)
        // Another session's 3001 must not reuse the local 3001 this forward holds.
        #expect(try await forwards.open(port(3001, session: "s-2")) == 3002)
        #expect(launcher.launched.last?.arguments.contains("127.0.0.1:3002:127.0.0.1:3001") == true)
    }

    @Test func atMostMaxForwards() async throws {
        let forwards = forwarder()
        for index in 0..<PortForwarder.maxForwards {
            _ = try await forwards.open(port(5000 + index))
        }
        await #expect(throws: PortForwardError.tooManyForwards) { try await forwards.open(port(6000)) }
        forwards.stop(ForwardKey(sessionId: "s-1", remotePort: 5000))
        #expect(try await forwards.open(port(6000)) == 6000)
    }

    @Test func refusesInvalidPortsAndAFullLoopback() async {
        await #expect(throws: PortForwardError.invalidPort(443)) { try await forwarder().open(port(443)) }
        let full = forwarder(probe: FakeProbe(taken: Set(4000..<4400)))
        await #expect(throws: PortForwardError.noFreePort) { try await full.open(port(4000)) }
        #expect(full.forwards.isEmpty)
    }

    @Test func aLaunchFailureLeavesNothingBehind() async {
        let typed = forwarder(FakeForwardLauncher(failure: PortForwardError.launchFailed("no ssh")))
        await #expect(throws: PortForwardError.launchFailed("no ssh")) { try await typed.open(port(4321)) }
        let other = forwarder(FakeForwardLauncher(failure: FakeForwardLauncher.Refused()))
        await #expect(throws: PortForwardError.launchFailed("Refused()")) { try await other.open(port(4321)) }
        #expect(other.forwards.isEmpty)
        // The port can be tried again.
        await #expect(throws: PortForwardError.launchFailed("Refused()")) { try await other.open(port(4321)) }
    }

    @Test func sshEndingBeforeTheForwardWorksIsAnError() async throws {
        let probe = FakeProbe(accepting: false)
        let launcher = FakeForwardLauncher()
        let forwards = forwarder(launcher, probe: probe)
        let opening = Task { try await forwards.open(port(4321)) }
        #expect(await eventually { !launcher.launched.isEmpty })
        launcher.launched[0].onExit("bind: Address already in use")
        await #expect(throws: PortForwardError.exited("bind: Address already in use")) { try await opening.value }
        #expect(forwards.forwards.isEmpty)
        // A late or repeated exit report changes nothing.
        launcher.launched[0].onExit(nil)
        #expect(forwards.forwards.isEmpty)
    }

    @Test func sshEndingAsTheForwardAnswersStillFails() async {
        let probe = FakeProbe()
        let launcher = FakeForwardLauncher()
        probe.onAccept { launcher.launched[0].onExit("lost") }
        let forwards = forwarder(launcher, probe: probe)
        await #expect(throws: PortForwardError.exited("lost")) { try await forwards.open(port(4321)) }
        #expect(forwards.forwards.isEmpty)
    }

    @Test func aForwardThatNeverAcceptsTimesOutAndIsStopped() async {
        let launcher = FakeForwardLauncher()
        let forwards = forwarder(launcher, probe: FakeProbe(accepting: false), readyTimeout: .milliseconds(50))
        await #expect(throws: PortForwardError.notReady) { try await forwards.open(port(4321)) }
        #expect(launcher.launched[0].terminations == 1)
        let cancelled = forwarder(launcher, probe: FakeProbe(accepting: false), sleep: { _ in throw CancellationError() })
        await #expect(throws: PortForwardError.notReady) { try await cancelled.open(port(4321)) }
    }

    @Test func openingTwiceAtOnceIsBusy() async throws {
        let probe = FakeProbe(accepting: false)
        let launcher = FakeForwardLauncher()
        let forwards = forwarder(launcher, probe: probe)
        let first = Task { try await forwards.open(port(4321)) }
        #expect(await eventually { !launcher.launched.isEmpty })
        await #expect(throws: PortForwardError.busy) { try await forwards.open(port(4321)) }
        probe.setAccepting(true)
        #expect(try await first.value == 4321)
    }

    @Test func stoppingWhileStartingEndsTheStart() async throws {
        let probe = FakeProbe(accepting: false)
        let launcher = FakeForwardLauncher()
        let forwards = forwarder(launcher, probe: probe)
        let opening = Task { try await forwards.open(port(4321)) }
        #expect(await eventually { !launcher.launched.isEmpty })
        forwards.stop(ForwardKey(sessionId: "s-1", remotePort: 4321))
        await #expect(throws: PortForwardError.stopped) { try await opening.value }
        #expect(launcher.launched[0].terminations == 1)
    }

    @Test func stoppingDuringLaunchTerminatesTheNewProcess() async {
        let holder = Mutex<PortForwarder?>(nil)
        let launcher = FakeForwardLauncher(during: { holder.withLock { $0 }?.stopAll() })
        let forwards = forwarder(launcher)
        holder.withLock { $0 = forwards }
        await #expect(throws: PortForwardError.stopped) { try await forwards.open(port(4321)) }
        #expect(launcher.launched[0].terminations == 1)
        holder.withLock { $0 = nil }
    }

    @Test func aWorkingForwardEndsWhenSshExits() async throws {
        let launcher = FakeForwardLauncher()
        let forwards = forwarder(launcher)
        let changes = Mutex(0)
        forwards.setOnChange { changes.withLock { $0 += 1 } }
        _ = try await forwards.open(port(4321))
        launcher.launched[0].onExit("Connection closed")
        #expect(forwards.forwards.isEmpty)
        #expect(changes.withLock { $0 } == 2)
    }

    @Test func forwardsStopWhenTheirPortOrSessionGoesAwayAndOnQuit() async throws {
        let launcher = FakeForwardLauncher()
        let forwards = forwarder(launcher)
        _ = try await forwards.open(port(3000))
        _ = try await forwards.open(port(4000))
        _ = try await forwards.open(port(5000, session: "s-2"))
        _ = try await forwards.open(port(6000, session: "s-3"))
        // s-1 no longer listens on 3000.
        forwards.retain(sessionId: "s-1", ports: [port(4000)])
        #expect(Set(forwards.forwards.keys.map(\.remotePort)) == [4000, 5000, 6000])
        #expect(launcher.launched[0].terminations == 1)
        // s-2 ended.
        forwards.retain(sessions: ["s-1", "s-3"])
        #expect(Set(forwards.forwards.keys.map(\.remotePort)) == [4000, 6000])
        // Nothing to stop changes nothing.
        forwards.retain(sessions: ["s-1", "s-3"])
        forwards.stop(ForwardKey(sessionId: "s-9", remotePort: 1))
        // Quitting.
        forwards.stopAll()
        #expect(forwards.forwards.isEmpty)
        #expect(launcher.launched.map(\.terminations) == [1, 1, 1, 1])
    }

    @Test func theDefaultsAreTheRealOnes() {
        _ = PortForwarder(host: studio)
    }
}

/// Polls `condition` for up to about 5 s.
private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    // Bounded by polls (at least a minute of sleeping), so a busy machine gets longer.
    for _ in 0..<6_000 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}
