import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// Records what the `ssh -L` path is asked to do.
final class RecordingForwarder: PortForwarding {
    private let calls = Mutex<[String]>([])
    private let current = Mutex<[ForwardKey: Int]>([:])
    private let handler = Mutex<@Sendable () -> Void>({})

    var log: [String] { calls.withLock { $0 } }

    func setOnChange(_ handler: @escaping @Sendable () -> Void) {
        self.handler.withLock { $0 = handler }
        calls.withLock { $0.append("onChange") }
    }

    func fireChange() { handler.withLock { $0 }() }

    var forwards: [ForwardKey: Int] { current.withLock { $0 } }

    func open(_ port: SessionPort, exactLocalPort: Bool = false) async throws(PortForwardError) -> Int {
        calls.withLock { $0.append("open \(port.port)" + (exactLocalPort ? " exact" : "")) }
        let local = exactLocalPort ? port.port : port.port + 1
        current.withLock { $0[ForwardKey(port)] = local }
        return local
    }

    func stop(_ key: ForwardKey) { calls.withLock { $0.append("stop \(key.remotePort)") } }
    func retain(sessionId: String, ports: [SessionPort]) { calls.withLock { $0.append("retain \(sessionId) \(ports.count)") } }
    func retain(sessions sessionIds: Set<String>) { calls.withLock { $0.append("retain \(sessionIds.sorted())") } }
    func stopAll() { calls.withLock { $0.append("stopAll") } }
}

private let studio = HostAddress("me@studio.local")!
private let appKey = SSHIdentity(keyPath: "/k/id_ed25519", knownHostsPath: "/k/known_hosts")!

private struct KeyMissing: Error {}

/// Which way the identity says to go, switchable mid-test.
private final class KeyChoice: Sendable {
    enum Choice { case personal, app, broken }
    private let choice: Mutex<Choice>
    init(_ choice: Choice) { self.choice = Mutex(choice) }
    func set(_ value: Choice) { choice.withLock { $0 = value } }

    var identity: @Sendable () throws -> SSHIdentity? {
        { [self] in
            switch choice.withLock({ $0 }) {
            case .personal: return nil
            case .app: return appKey
            case .broken: throw KeyMissing()
            }
        }
    }
}

struct AutoPortForwarderTests {
    private func port(_ number: Int, session: String = "s-1") -> SessionPort {
        SessionPort(sessionId: session, port: number, processName: "node", address: .loopbackV4)
    }

    @Test func theUsersOwnSetupForwardsWithSshL() async throws {
        let direct = RecordingForwarder()
        let relay = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: LoopbackPortProbe())
        let auto = AutoPortForwarder(direct: direct, relay: relay, identity: KeyChoice(.personal).identity)
        #expect(try await auto.open(port(4321)) == 4322)
        #expect(direct.log == ["open 4321"])
        #expect(auto.forwards == [ForwardKey(port(4321)): 4322])
    }

    @Test func theAppKeyForwardsThroughTheRelayAndStopsTheOtherPath() async throws {
        let direct = RecordingForwarder()
        let relay = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: LoopbackPortProbe())
        let keys = KeyChoice(.personal)
        let auto = AutoPortForwarder(direct: direct, relay: relay, identity: keys.identity)
        let remote = freeLoopbackPort()
        _ = try await auto.open(port(remote))
        keys.set(.app)
        let local = try await auto.open(port(remote))
        #expect(direct.log == ["open \(remote)", "stop \(remote)"])
        #expect(relay.forwards == [ForwardKey(port(remote)): local])
        // Both paths hold the key (the recording one never forgets): the relay's wins.
        #expect(auto.forwards[ForwardKey(port(remote))] == local)
        // Back to the user's setup: the relay's forward stops first.
        keys.set(.personal)
        _ = try await auto.open(port(remote))
        #expect(relay.forwards.isEmpty)
    }

    @Test func aMissingAppKeyForwardsNothing() async {
        let direct = RecordingForwarder()
        let relay = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: LoopbackPortProbe())
        let auto = AutoPortForwarder(direct: direct, relay: relay, identity: KeyChoice(.broken).identity)
        await #expect(throws: PortForwardError.identityUnavailable) { try await auto.open(port(4321)) }
        #expect(direct.log.isEmpty)
        #expect(relay.forwards.isEmpty)
    }

    @Test func stopsAndRetainsReachBothPaths() throws {
        let direct = RecordingForwarder()
        let relay = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: LoopbackPortProbe())
        let auto = AutoPortForwarder(direct: direct, relay: relay, identity: KeyChoice(.app).identity)
        let changes = Mutex(0)
        auto.setOnChange { changes.withLock { $0 += 1 } }
        direct.fireChange()
        let (a, b) = (freeLoopbackPort(), freeLoopbackPort())
        _ = try relay.open(port(a), identity: appKey)
        _ = try relay.open(port(b, session: "s-2"), identity: appKey)
        #expect(changes.withLock { $0 } == 3)
        auto.retain(sessionId: "s-1", ports: [])
        auto.retain(sessions: ["s-2"])
        #expect(relay.forwards.keys.map(\.remotePort) == [b])
        auto.stop(ForwardKey(port(b, session: "s-2")))
        #expect(relay.forwards.isEmpty)
        auto.stopAll()
        #expect(direct.log == ["onChange", "retain s-1 0", "retain [\"s-2\"]", "stop \(b)", "stopAll"])
    }

    @Test func theLiveWiring() {
        let auto = AutoPortForwarder(host: studio, identity: { nil })
        #expect(auto.forwards.isEmpty)
        let plain: any PortForwarding = PortForwarder(host: studio)
        #expect(plain.forwards.isEmpty)
    }
}
