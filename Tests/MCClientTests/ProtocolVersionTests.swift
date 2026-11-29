import Foundation
import MCProtocol
import Testing
@testable import MCClient

/// F7: a host speaking a newer protocol stops the client with an update message instead of
/// a reconnect loop.
@Suite(.timeLimit(.minutes(1))) struct ProtocolVersionTests {
    private let newer = ProtocolVersion.current + 1

    private func connection(_ script: ChannelScript, sleeper: SleepRecorder) -> HostConnection {
        HostConnection(makeChannel: { try await script.make() }, sleep: { try await sleeper.sleep($0) })
    }

    @Test func helloNamesTheClientsVersion() async throws {
        let channel = FakeChannel()
        let connection = connection(ChannelScript([.channel(channel)]), sleeper: SleepRecorder())
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        #expect(await states.next(2) == [.connecting, .connected])
        #expect(try channel.sent == [.hello(cursor: nil, protocolVersion: ProtocolVersion.current, features: ClientFeature.announced)])
        await connection.stop()
    }

    @Test func aNewerHostAsksForAnUpdateAndStopsRetrying() async throws {
        let channel = FakeChannel(afterHello: .silent)
        let script = ChannelScript([.channel(channel), .channel(FakeChannel())])
        let sleeper = SleepRecorder()
        let connection = connection(script, sleeper: sleeper)
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        try channel.serve(.event(seq: 1, .snapshot(sessions: [], pending: [], resolved: [], protocolVersion: newer)))
        #expect(await states.next(2) == [.connecting, .failed(HostConnection.updateMessage)])
        #expect(HostConnection.updateMessage == "Update Octopod on this Mac")
        await connection.stop()
        #expect(await states.next() == nil)
        #expect(await script.calls == 1)
        #expect(sleeper.recorded.isEmpty)
        #expect(channel.isClosed)
    }

    @Test func anUnreadableLineFromANewerHostAsksForAnUpdate() async throws {
        let channel = FakeChannel(afterHello: .silent)
        let script = ChannelScript([.channel(channel)])
        let sleeper = SleepRecorder()
        let connection = connection(script, sleeper: sleeper)
        var states = connection.states.makeAsyncIterator()
        await connection.start()
        // A snapshot this client cannot decode, but whose version it can still read.
        let line = #"{"event":{"seq":1,"_1":{"snapshot":{"protocolVersion":\#(newer),"sessions":"changed"}}}}"#
        channel.serveRaw(Data(line.utf8))
        #expect(await states.next(2) == [.connecting, .failed(HostConnection.updateMessage)])
        await connection.stop()
        #expect(sleeper.recorded.isEmpty)
    }

    @Test func theSameOrAnOlderVersionConnects() async throws {
        for version in [ProtocolVersion.current, ProtocolVersion.current - 1] {
            let channel = FakeChannel(afterHello: .silent)
            let connection = connection(ChannelScript([.channel(channel)]), sleeper: SleepRecorder())
            var states = connection.states.makeAsyncIterator()
            var messages = connection.messages.makeAsyncIterator()
            await connection.start()
            let snapshot = ServerMessage.event(seq: 1, .snapshot(sessions: [], pending: [], protocolVersion: version))
            try channel.serve(snapshot)
            #expect(await states.next(2) == [.connecting, .connected])
            #expect(await messages.next() == snapshot)
            await connection.stop()
        }
    }

    @Test func anUnreadableLineWithoutANewerVersionReconnects() async throws {
        for line in [#"{"event":{"seq":1,"_1":{"snapshot":{"protocolVersion":1}}}}"#, "not json", #"{"event":{"seq":1}}"#] {
            let channel = FakeChannel(afterHello: .silent)
            let sleeper = SleepRecorder()
            let connection = connection(ChannelScript([.channel(channel)]), sleeper: sleeper)
            var states = connection.states.makeAsyncIterator()
            await connection.start()
            channel.serveRaw(Data(line.utf8))
            #expect(await states.next(2) == [.connecting, .reconnecting(attempt: 1)])
            await connection.stop()
        }
    }

    @Test func probesReadOnlyASnapshotsVersion() {
        #expect(HostConnection.announcedVersion(in: Data(#"{"event":{"seq":2,"_1":{"snapshot":{"protocolVersion":7}}}}"#.utf8)) == 7)
        #expect(HostConnection.announcedVersion(in: Data(#"{"event":{"seq":2,"_1":{"sessionRemoved":{"id":"x"}}}}"#.utf8)) == nil)
        #expect(HostConnection.announcedVersion(in: Data(#"{"error":"x"}"#.utf8)) == nil)
        #expect(HostConnection.announcedVersion(in: Data("[]".utf8)) == nil)
    }
}
