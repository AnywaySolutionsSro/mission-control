import Testing
@testable import MCProtocol

@Suite struct ConnectionStateTests {
    @Test func equality() {
        #expect(ConnectionState.reconnecting(attempt: 2) == .reconnecting(attempt: 2))
        #expect(ConnectionState.reconnecting(attempt: 2) != .reconnecting(attempt: 3))
        #expect(ConnectionState.failed("x") != .connected)
        #expect(ConnectionState.connecting != .connected)
    }
}
