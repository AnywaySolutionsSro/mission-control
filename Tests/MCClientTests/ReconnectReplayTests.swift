import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCClient

/// What the MacBook's catch-up after a drop relies on in the link itself (spec §7a row 3):
/// a new link says where the client was, never replays a line the old one did not write, and
/// a wake or a network change starts it at once.
@Suite(.timeLimit(.minutes(1))) struct ReconnectReplayTests {
    private func waitUntil(_ condition: () async -> Bool) async {
        while await !condition(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func aLineTheOldLinkDidNotWriteIsNeverWrittenOnTheNext() async throws {
        let first = PingChannel(pongs: .ignore)
        let second = PingChannel()
        let connection = HostConnection(
            makeChannel: { [script = LinkScript([first, second])] in try await script.make() }, sleep: { _ in })
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        // The pipe is full: a message is queued but never leaves.
        first.stallWrites()
        let lost = ClientMessage.sendText(sessionId: "s-1", text: "x", clientId: UUID())
        try await connection.send(lost)
        await waitUntil { first.stalledWrites == 1 }
        // The link dies; the next one starts over with only what the client sends anew.
        await connection.closeDeadChannel()
        #expect(await states.next(2) == [.reconnecting(attempt: 1), .connected])
        #expect(!first.sent.contains(lost))
        #expect(!second.sent.contains(lost))
        #expect(second.sent.first.map { if case .hello = $0 { true } else { false } } == true)
        await connection.stop()
    }

    @Test func wakeAndNetworkChangeReconnectAtOnce() async throws {
        let (wakes, wake) = AsyncStream<Void>.makeStream()
        let (paths, path) = AsyncStream<NetworkPath>.makeStream()
        let sources = ReconnectTriggerSources(
            wakes: { wakes }, paths: { paths }, activity: { AsyncStream { $0.finish() } })
        let triggers = ReconnectTriggers.events(from: sources)
        var events = triggers.makeAsyncIterator()
        // A backoff that would last an hour: only a trigger can end it.
        let (first, second) = (PingChannel(), PingChannel())
        let connection = HostConnection(
            makeChannel: { [script = LinkScript([nil, first, second])] in try await script.make() },
            sleep: { try await Task.sleep(for: $0 * 3_600) })
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .reconnecting(attempt: 1)])
        wake.yield()
        #expect(await events.next() == .wake)
        await connection.checkNow()
        #expect(await states.next() == .connected)

        // The Wi-Fi changes and the link ends: the network change cuts the next wait short.
        first.hangUp()
        #expect(await states.next() == .reconnecting(attempt: 1))
        path.yield(NetworkPath(isSatisfied: true, interfaces: ["en0"], gateways: ["192.0.2.1"]))
        path.yield(NetworkPath(isSatisfied: true, interfaces: ["en0"], gateways: ["198.51.100.1"]))
        #expect(await events.next() == .networkChanged)
        await connection.checkNow()
        #expect(await states.next() == .connected)
        #expect(second.sent.first.map { if case .hello = $0 { true } else { false } } == true)
        await connection.stop()
        wake.finish()
        path.finish()
    }
}
