import Foundation
import MCProtocol
import Testing
@testable import MCClient

/// R1-auth: a sign-in callback keeps its port number on this Mac, or is not forwarded.
struct ExactPortForwardTests {
    private let studio = HostAddress("me@studio.local")!
    private let appKey = SSHIdentity(keyPath: "/k/id_ed25519", knownHostsPath: "/k/known_hosts")!

    private func port(_ number: Int) -> SessionPort {
        SessionPort(sessionId: "s-1", port: number, processName: "node", address: .loopbackV4)
    }

    @Test func anExactChoiceTriesThatPortAlone() {
        #expect(PortSelector.choose(preferred: 4321, taken: [], exact: true, isFree: { _ in true }) == 4321)
        #expect(PortSelector.choose(preferred: 4321, taken: [], exact: true, isFree: { $0 != 4321 }) == nil)
        #expect(PortSelector.choose(preferred: 4321, taken: [4321], exact: true, isFree: { _ in true }) == nil)
    }

    /// Without a socket to test with, no port is free and nothing is said to listen.
    @Test func aProbeThatCannotOpenASocketCallsNoPortFree() {
        let probe = LoopbackPortProbe(makeSocket: { _ in -1 })
        #expect(!probe.isFree(0) && !probe.accepts(0))
    }

    @Test func sshLForwardsTheExactPortOrRefuses() async throws {
        let forwarder = PortForwarder(host: studio, launcher: FakeForwardLauncher(), probe: FakeProbe(taken: [54321]))
        await #expect(throws: PortForwardError.noFreePort) { try await forwarder.open(port(54321), exactLocalPort: true) }
        #expect(try await forwarder.open(port(54322), exactLocalPort: true) == 54322)
        forwarder.stopAll()
    }

    @Test func theRelayForwardsTheExactPortOrRefuses() throws {
        let relay = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: LoopbackPortProbe())
        // Other suites bind loopback ports in parallel: a port taken in between is tried again.
        var free = 0
        var opened: Int?
        for _ in 0..<5 where opened == nil {
            free = freeLoopbackPort()
            opened = try? relay.open(port(free), identity: appKey, exactLocalPort: true)
        }
        #expect(opened == free)
        relay.stopAll()
        let taken = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: FakeProbe(taken: [free]))
        #expect(throws: PortForwardError.noFreePort) { try taken.open(port(free), identity: appKey, exactLocalPort: true) }
    }

    @Test func theAutoForwarderPassesExactnessOn() async throws {
        let direct = RecordingForwarder()
        let relay = RelayPortForwarder(host: studio, launcher: FakeConnectionLauncher(), probe: LoopbackPortProbe())
        let auto = AutoPortForwarder(direct: direct, relay: relay, identity: { nil })
        #expect(try await auto.open(port(54321), exactLocalPort: true) == 54321)
        #expect(direct.log == ["open 54321 exact"])
    }
}
