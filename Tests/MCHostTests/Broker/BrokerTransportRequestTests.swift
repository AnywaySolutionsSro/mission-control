import Darwin
import Foundation
import Synchronization
import Testing
@testable import MCHost

/// What a host asks of its broker through a `BrokerTransport`: writes, the end of input, a
/// stop, checkpoints and the pin, and what the broker says about its own state.
@Suite struct BrokerTransportRequestTests {
    private typealias F = TransportFixture
    private static let crashed = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")

    /// Starts `work` and returns its task: for a request that waits for the broker.
    private func background<Value: Sendable>(_ work: @escaping @Sendable () async -> Value) -> Task<Value, Never> {
        Task { await work() }
    }

    private func failure(of transport: BrokerTransport, _ line: Data, id: UUID = UUID()) async -> TransportFailure? {
        do {
            try await transport.write(line, id: id)
            return nil
        } catch {
            return error
        }
    }

    // MARK: Writes

    @Test func aLineTheAgentWouldMisreadIsNeverSent() async throws {
        let f = try F()
        defer { f.cleanUp() }
        var limits = BrokerTransport.Limits.patient
        limits.maxLineBytes = 16
        let (transport, _) = try await f.attached(limits: limits)
        #expect(await failure(of: transport, Data("two\nlines".utf8)) == .writeFailed(errno: EINVAL))
        #expect(await failure(of: transport, Data(repeating: 0x61, count: 17)) == .lineTooLong(bytes: 17))
        #expect(await failure(of: transport, Data(repeating: 0x61, count: 16)) == nil)
        #expect(await failure(of: transport, Data()) == nil)
        #expect(f.fake.receivedWrites.map(\.line.count) == [16, 0])
        // Before the start nothing runs.
        #expect(await failure(of: f.transport(.attach(sessionId: F.id)), F.answer) == .notRunning)
    }

    @Test func everyRefusalIsAFailureTheDriverKnows() {
        let cases: [(String, TransportFailure)] = [
            (BrokerRefusal.diskFull, .writeFailed(errno: ENOSPC)), (BrokerRefusal.journalFull, .writeFailed(errno: EDQUOT)),
            (BrokerRefusal.lineTooLarge, .lineTooLong(bytes: 42)), (BrokerRefusal.invalidLine, .writeFailed(errno: EINVAL)),
            (BrokerRefusal.agentExited, .notRunning), (BrokerRefusal.inputClosed, .writeFailed(errno: EPIPE)),
            (BrokerRefusal.notDelivered, .writeFailed(errno: EPIPE)), (BrokerRefusal.agentNotReading, .writeFailed(errno: EAGAIN)),
            (BrokerRefusal.journalUnavailable, .writeFailed(errno: EIO)),
            // A reason from a later build, or a hostile one, is still a failure.
            ("", .writeFailed(errno: EIO)), ("written \u{1B}[2J\u{202E}", .writeFailed(errno: EIO)),
        ]
        for (reason, expected) in cases {
            #expect(BrokerAttachment.failure(refusal: reason, bytes: 42) == expected)
        }
    }

    @Test func aRepeatedIdIsAppliedOnceAndOneThatStillWaitsIsNotSentAgain() async throws {
        let f = try F()
        defer { f.cleanUp() }
        var limits = BrokerTransport.Limits.patient
        limits.maxPendingWrites = 1
        let (transport, _) = try await f.attached(limits: limits)
        let id = UUID()
        try await transport.write(F.answer, id: id)
        try await transport.write(F.answer, id: id)
        #expect(f.fake.receivedWrites.map(\.id) == [id, id])
        #expect(f.fake.appliedWrites == [F.answer])

        // While an answer is outstanding: the same id is refused here, and so is one write too many.
        f.fake.holdWrites()
        let waiting = UUID()
        let first = background { await failure(of: transport, F.answer, id: waiting) }
        #expect(await eventually { f.fake.receivedWrites.count == 3 })
        #expect(await failure(of: transport, F.answer, id: waiting) == .writeFailed(errno: EALREADY))
        #expect(await failure(of: transport, F.answer) == .writeFailed(errno: EAGAIN))
        #expect(f.fake.receivedWrites.count == 3)
        f.fake.tell(.written(id: waiting, seq: 2))
        #expect(await first.value == nil)
    }

    @Test func writesThatWaitAreBoundedByTheirSizeToo() async throws {
        let f = try F()
        defer { f.cleanUp() }
        var limits = BrokerTransport.Limits.patient
        limits.maxPendingWriteBytes = 10
        let (transport, _) = try await f.attached(limits: limits)
        f.fake.holdWrites()
        // One line always goes out, however long. A second one waits its turn with the caller.
        let id = UUID()
        let first = background { await failure(of: transport, Data(repeating: 0x61, count: 12), id: id) }
        #expect(await eventually { f.fake.receivedWrites.count == 1 })
        #expect(await failure(of: transport, Data("b".utf8)) == .writeFailed(errno: EAGAIN))
        f.fake.tell(.written(id: id, seq: 1))
        #expect(await first.value == nil)
        // The answer made room again.
        let next = UUID()
        let second = background { await failure(of: transport, Data("12345678".utf8), id: next) }
        #expect(await eventually { f.fake.receivedWrites.count == 2 })
        #expect(await failure(of: transport, Data("123".utf8)) == .writeFailed(errno: EAGAIN))
        f.fake.tell(.written(id: next, seq: 2))
        #expect(await second.value == nil)
        #expect(f.fake.receivedWrites.count == 2)
    }

    @Test func aWriteThatGetsNoAnswerInTimeFailsAndCanBeRepeatedWithItsId() async throws {
        let f = try F()
        defer { f.cleanUp() }
        var limits = BrokerTransport.Limits.patient
        limits.writeTimeout = .seconds(60)
        let (transport, _) = try await f.attached(limits: limits)
        f.fake.holdWrites()
        let id = UUID()
        let write = background { await failure(of: transport, F.answer, id: id) }
        #expect(await f.clock.waitForSleepers())
        f.clock.advance(by: .seconds(59))
        #expect(f.clock.sleepers == 1)
        f.clock.advance(by: .seconds(1))
        #expect(await write.value == .writeFailed(errno: ETIMEDOUT))
        // The broker has the line. The same id again does not double it.
        let again = background { await failure(of: transport, F.answer, id: id) }
        #expect(await eventually { f.fake.receivedWrites.count == 2 })
        f.fake.tell(.written(id: id, seq: 1))
        #expect(await again.value == nil)
        #expect(f.fake.appliedWrites == [F.answer])
    }

    @Test func writesThatWaitAreSentAgainInOrderAfterAReconnect() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, _) = try await f.attached()
        f.fake.holdWrites()
        let (one, two) = (UUID(), UUID())
        let first = background { await failure(of: transport, Data("1".utf8), id: one) }
        #expect(await eventually { f.fake.receivedWrites.count == 1 })
        let second = background { await failure(of: transport, Data("2".utf8), id: two) }
        #expect(await eventually { f.fake.receivedWrites.count == 2 })
        f.fake.dropConnection()
        #expect(await eventually { f.fake.receivedWrites.count == 4 })
        #expect(f.fake.receivedWrites.map(\.id) == [one, two, one, two])
        #expect(f.fake.appliedWrites == [Data("1".utf8), Data("2".utf8)])
        f.fake.tell(.written(id: one, seq: 1))
        f.fake.tell(.refused(id: two, reason: BrokerRefusal.notDelivered))
        #expect(await first.value == nil)
        #expect(await second.value == .writeFailed(errno: EPIPE))
    }

    @Test func aWriteMadeWhileTheConnectionIsDownGoesOutWithTheReconnect() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, _) = try await f.attached()
        f.fake.failConnects([.failed(errno: EMFILE)])
        f.fake.dropConnection()
        #expect(await f.clock.waitForSleepers())
        let write = background { await failure(of: transport, F.answer) }
        #expect(await f.clock.waitForSleepers(2))
        #expect(f.fake.receivedWrites.isEmpty)
        f.clock.advance(by: .milliseconds(50))
        #expect(await write.value == nil)
        #expect(f.fake.appliedWrites == [F.answer])
    }

    @Test func aWriteThatWaitsWhenTheAgentEndsFailsVisibly() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        f.fake.holdWrites()
        let write = background { await failure(of: transport, F.answer) }
        #expect(await eventually { f.fake.receivedWrites.count == 1 })
        let exit = AgentExit(status: 1, signal: nil, reason: .endOfStream, stderrTail: "")
        f.fake.exit(exit)
        #expect(await write.value == .notRunning)
        #expect(await events.rest() == [.exited(exit)])
        #expect(await failure(of: transport, F.answer) == .notRunning)
    }

    // MARK: The end of input and the stop

    @Test func closingTheInputIsSaidOnceAndAgainAfterAReconnect() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let idle = f.transport(.attach(sessionId: F.id))
        await idle.closeInput()
        #expect(f.fake.connects == 0)
        let (transport, _) = try await f.attached()
        await transport.closeInput()
        await transport.closeInput()
        #expect(f.fake.received.filter { $0 == .closeInput }.count == 1)
        f.fake.dropConnection()
        #expect(await eventually { f.fake.received.filter { $0 == .closeInput }.count == 2 })
    }

    @Test func aStopIsRepeatedOnlyWithAShorterGraceAndAgainAfterAReconnect() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, events) = try await f.attached()
        f.fake.ignoreStops()
        let first = background { await transport.stop(grace: .seconds(5)) }
        #expect(await eventually { f.fake.receivedStops == 1 })
        let longer = background { await transport.stop(grace: .seconds(10)) }
        let shorter = background { await transport.stop(grace: .seconds(1)) }
        #expect(await eventually { f.fake.receivedStops == 2 })
        #expect(f.fake.received.suffix(2) == [.stop(graceMs: 5_000), .stop(graceMs: 1_000)])
        // The connection breaks: the broker may not have got the stop.
        f.fake.dropConnection()
        #expect(await eventually { f.fake.receivedStops == 3 })
        #expect(f.fake.received.last == .stop(graceMs: 1_000))
        f.fake.exit(FakeBroker.requestedExit)
        #expect(await first.value == FakeBroker.requestedExit)
        #expect(await longer.value == FakeBroker.requestedExit)
        #expect(await shorter.value == FakeBroker.requestedExit)
        #expect(await events.rest() == [.exited(FakeBroker.requestedExit)])
        // Afterwards a stop says how it ended, and asks nobody.
        #expect(await transport.stop(grace: .zero) == FakeBroker.requestedExit)
        #expect(f.fake.receivedStops == 3)
    }

    @Test func aStopTheBrokerNeverAnswersEndsAfterItsGraceAndMargin() async throws {
        let f = try F()
        defer { f.cleanUp() }
        var limits = BrokerTransport.Limits.patient
        limits.stopMargin = .seconds(10)
        let (transport, events) = try await f.attached(limits: limits)
        f.fake.ignoreStops()
        let stop = background { await transport.stop(grace: .seconds(5)) }
        #expect(await eventually { f.fake.receivedStops == 1 })
        #expect(await f.clock.waitForSleepers())
        f.clock.advance(by: .seconds(14))
        #expect(f.clock.sleepers == 1)
        f.clock.advance(by: .seconds(1))
        // A stop must return an exit, but none was seen: the stream says none, and the failure says why.
        #expect(await stop.value == Self.crashed)
        #expect(await events.rest() == [])
        #expect(await transport.failure() == .stopTimedOut)
        #expect(!f.fake.hasHost)
        // Nothing was started or detached: there is nothing to stop.
        #expect(await f.transport(.attach(sessionId: F.id)).stop(grace: .seconds(1)) == Self.crashed)
    }

    @Test func aStopIsReadPastLinesNobodyHasTaken() async throws {
        let f = try F()
        defer { f.cleanUp() }
        var limits = BrokerTransport.Limits.patient
        limits.maxQueuedLines = 1
        let (transport, events) = try await f.attached(limits: limits)
        for index in 1...4 { f.fake.emit("line \(index)") }
        #expect(await eventually { f.fake.unread == 2 })
        // The reader is behind. The exit is still seen, and no line is lost.
        #expect(await transport.stop(grace: .seconds(5)) == FakeBroker.requestedExit)
        #expect(await events.rest() == (1...4).map { .line(Data("line \($0)".utf8)) } + [.exited(FakeBroker.requestedExit)])
    }

    @Test func aGraceIsWholeMillisecondsWithinWhatTheWireAllows() {
        #expect(BrokerAttachment.milliseconds(.seconds(5)) == 5_000)
        #expect(BrokerAttachment.milliseconds(.milliseconds(1_500)) == 1_500)
        #expect(BrokerAttachment.milliseconds(.microseconds(1_999)) == 1)
        #expect(BrokerAttachment.milliseconds(.zero) == 0)
        #expect(BrokerAttachment.milliseconds(.seconds(-3)) == 0)
        #expect(BrokerAttachment.milliseconds(.milliseconds(-1)) == 0)
        #expect(BrokerAttachment.milliseconds(.seconds(600)) == 600_000)
        #expect(BrokerAttachment.milliseconds(.seconds(601)) == 600_000)
        #expect(BrokerAttachment.milliseconds(.seconds(Int64.max)) == 600_000)
        #expect(BrokerAttachment.milliseconds(.seconds(Int64.min)) == 0)
    }

    // MARK: Compaction

    @Test func aCheckpointNeverPassesWhatTheReaderHasTaken() async throws {
        let f = try F(records: (1...3).map { FakeBroker.rec(Int64($0), .agentToHost, "line \($0)") })
        defer { f.cleanUp() }
        let idle = f.transport(.attach(sessionId: F.id))
        await idle.checkpoint(through: 3)
        await idle.pinHandshake()
        let (transport, events) = try await f.attached()
        #expect(await transport.position() == 3)
        f.fake.emit("not taken yet")
        await transport.checkpoint(through: 2)
        #expect(f.fake.received.last == .checkpoint(seq: 2))
        for beyond in [4, 99, Int64.max] {
            await transport.checkpoint(through: beyond)
            #expect(f.fake.received.last == .checkpoint(seq: 3))
        }
        let before = f.fake.received.count
        await transport.checkpoint(through: 0)
        await transport.checkpoint(through: -5)
        await transport.checkpoint(through: Int64.min)
        // A checkpoint only moves forwards.
        await transport.checkpoint(through: 1)
        #expect(f.fake.received.count == before)
        // The driver says where its handshake ends, after an attach too. A pin only grows.
        await transport.pin(through: 2)
        #expect(f.fake.received.last == .pin(seq: 2))
        await transport.pin(through: 1)
        await transport.pin(through: -1)
        #expect(f.fake.received.count == before + 1)
        await transport.pin(through: 99)
        #expect(f.fake.received.last == .pin(seq: 3))
        await transport.pinHandshake()
        #expect(f.fake.received.count == before + 2)
        #expect(await events.next() == .line(Data("not taken yet".utf8)))
        await transport.checkpoint(through: 99)
        #expect(f.fake.received.last == .checkpoint(seq: 4))
    }

    @Test func theHandshakeIsPinnedThroughWhatALaunchHasRead() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let transport = f.transport(.launch(f.args))
        let events = EventReader(try transport.start())
        _ = await transport.replay()
        await transport.pinHandshake()
        #expect(f.fake.received.count == 1)
        // The host's own handshake line has number 1; the agent's answer has number 2.
        try await transport.write(Data("initialize".utf8))
        f.fake.emit("ready")
        #expect(await events.next() == .line(Data("ready".utf8)))
        await transport.pinHandshake()
        #expect(f.fake.received.last == .pin(seq: 2))
    }

    @Test func thePinAndTheCheckpointAreSaidAgainAfterAReconnect() async throws {
        let f = try F(records: (1...3).map { FakeBroker.rec(Int64($0), .agentToHost, "line \($0)") })
        defer { f.cleanUp() }
        let (transport, _) = try await f.attached()
        await transport.pin(through: 1)
        await transport.checkpoint(through: 2)
        // The broker may have missed both: the highest of each goes out again, the pin first.
        f.fake.dropConnection()
        #expect(await eventually { f.fake.received.suffix(2) == [.pin(seq: 1), .checkpoint(seq: 2)] && f.fake.hellos.count == 2 })
        // One that is asked for while the connection is down goes out with the next one.
        f.fake.failConnects([.failed(errno: EMFILE)])
        f.fake.dropConnection()
        #expect(await f.clock.waitForSleepers())
        await transport.checkpoint(through: 3)
        #expect(f.fake.received.last == .checkpoint(seq: 2))
        let fake = f.fake
        #expect(await f.clock.driving(by: .milliseconds(100)) {
            await eventually { fake.received.suffix(2) == [.pin(seq: 1), .checkpoint(seq: 3)] && fake.hellos.count == 3 }
        })
    }

    // MARK: The broker's state

    @Test func theBrokersTroubleAndItsEndAreSaidOnTheirOwnStream() async throws {
        let f = try F()
        defer { f.cleanUp() }
        let (transport, _) = try await f.attached()
        var states = transport.degradation.makeAsyncIterator()
        // A welcome means "not degraded" until the broker says otherwise.
        #expect(await states.next() == .some(nil))
        f.fake.tell(.degraded(reason: .diskFull))
        #expect(await states.next() == .some(.diskFull))
        f.fake.tell(.recovered)
        #expect(await states.next() == .some(nil))
        f.fake.tell(.degraded(reason: .journalFull))
        #expect(await states.next() == .some(.journalFull))
        // The connection breaks while the broker is degraded. It has recovered meanwhile and
        // says nothing after the reconnect: the old state must not stand.
        f.fake.dropConnection()
        #expect(await states.next() == .some(nil))
        #expect(f.fake.hellos.count == 2)
        await transport.detach()
        #expect(await states.next() == nil)
    }
}
