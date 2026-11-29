import Foundation
import Testing
@testable import MCHost

@Suite struct BrokerWireTests {
    static let id = UUID(uuidString: "0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB") ?? UUID()
    static let now = Date(timeIntervalSince1970: 1_796_000_000.123)
    static let record = JournalRecord(seq: 7, direction: .hostToAgent, at: now, id: id, line: Data([0xFF, 0x0A, 0x00]))
    static let exit = AgentExit(status: 1, signal: nil, reason: .crashed, stderrTail: "panic")
    static let cap = BrokerLine.maxBytes(lineBytes: 8 << 20)

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try BrokerLine.decode(type, from: Data(json.utf8), maxBytes: Self.cap)
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try BrokerLine.decode(T.self, from: try BrokerLine.encode(value, maxBytes: Self.cap), maxBytes: Self.cap)
    }

    private func text<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try BrokerLine.encode(value, maxBytes: Self.cap), as: UTF8.self)
    }

    @Test func everyHostMessageRoundTrips() throws {
        let messages: [HostToBroker] = [
            .hello(protocols: [1, 2], build: "1.4.0-312", afterSeq: 41), .hello(protocols: [], build: "dev", afterSeq: nil),
            .write(id: Self.id, line: Data([0xFF, 0x00])), .checkpoint(seq: 9), .pin(seq: 4), .closeInput,
            .stop(graceMs: 5_000), .ping, .unknown,
        ]
        for message in messages { #expect(try roundTrip(message) == message) }
    }

    @Test func everyBrokerMessageRoundTrips() throws {
        let agent = ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: Date(timeIntervalSinceReferenceDate: 812_345_678.987654))
        let welcome = BrokerWelcome(protocol: 1, build: "dev", sessionId: JournalFixture.sessionId, agent: agent, firstSeq: 1, lastSeq: 50, agentRunning: true)
        let messages: [BrokerToHost] = [
            .welcome(welcome), .busy, .unsupported(protocols: [1]), .record(Self.record), .gap(from: 5, to: 40),
            .written(id: Self.id, seq: 51), .refused(id: Self.id, reason: "disk full"), .degraded(reason: .diskFull),
            .degraded(reason: .journalFull), .recovered, .exited(Self.exit, seq: 52), .pong, .unknown,
            .welcome(BrokerWelcome(protocol: 1, build: "dev", sessionId: JournalFixture.sessionId, agent: nil, firstSeq: 3, lastSeq: 2, agentRunning: false)),
        ]
        for message in messages { #expect(try roundTrip(message) == message) }
    }

    @Test func theWireShapeIsOneKeyPerMessage() throws {
        #expect(try text(HostToBroker.hello(protocols: [1], build: "dev", afterSeq: 3)) == #"{"hello":{"afterSeq":3,"build":"dev","protocols":[1]}}"# + "\n")
        #expect(try text(HostToBroker.hello(protocols: [1], build: "dev", afterSeq: nil)) == #"{"hello":{"build":"dev","protocols":[1]}}"# + "\n")
        #expect(try text(HostToBroker.ping) == #"{"ping":{}}"# + "\n")
        #expect(try text(HostToBroker.stop(graceMs: 10)) == #"{"stop":{"graceMs":10}}"# + "\n")
        #expect(try text(BrokerToHost.gap(from: 1, to: 2)) == #"{"gap":{"from":1,"to":2}}"# + "\n")
        #expect(try text(BrokerToHost.record(Self.record)) == #"{"record":{"at":1796000000123,"dir":"out","id":"0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB","line":"/woA","seq":7}}"# + "\n")
        #expect(try text(BrokerToHost.exited(Self.exit, seq: 8)) == #"{"exited":{"exit":{"reason":"crashed","status":1,"stderrTail":"panic"},"seq":8}}"# + "\n")
        #expect(try text(BrokerToHost.degraded(reason: .diskFull)) == #"{"degraded":{"reason":"diskFull"}}"# + "\n")
    }

    @Test func unknownWireMessagesDecodeAsUnknown() throws {
        #expect(try decode(BrokerToHost.self, #"{"hologram":{}}"#) == .unknown)
        #expect(try decode(HostToBroker.self, #"{"hologram":{"x":[1,2]}}"#) == .unknown)
        #expect(try decode(BrokerToHost.self, "{}") == .unknown)
        #expect(try decode(HostToBroker.self, #"{"unknown":{}}"#) == .unknown)
        #expect(try decode(BrokerToHost.self, #"{"degraded":{"reason":"onFire"}}"#) == .degraded(reason: .unknown))
        // A known message with a field from a later build still reads.
        #expect(try decode(HostToBroker.self, #"{"ping":{"sentAt":5},"hologram":1}"#) == .ping)
    }

    @Test func malformedMessagesAreRefused() {
        let host = [
            "[]", "7", #"{"ping":{},"pin":{"seq":1}}"#, #"{"hello":{"build":"dev"}}"#, #"{"hello":{"protocols":[1],"build":"../x"}}"#,
            #"{"hello":{"protocols":[1],"build":"dev","afterSeq":-1}}"#, #"{"write":{"id":"nope","line":""}}"#,
            #"{"write":{"id":"0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB","line":"***"}}"#, #"{"checkpoint":{"seq":-2}}"#,
            #"{"pin":{}}"#, #"{"pin":{"seq":-1}}"#, #"{"pin":{"seq":9223372036854775807}}"#, #"{"checkpoint":{"seq":9007199254740993}}"#,
            #"{"hello":{"protocols":[1],"build":"dev","afterSeq":9223372036854775807}}"#, #"{"hello":{"protocols":[1],"build":"dev","afterSeq":"3"}}"#, #"{"stop":{"graceMs":-1}}"#, #"{"stop":{"graceMs":600001}}"#, #"{"ping":7}"#,
            #"{"hello":{"protocols":[1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1],"build":"dev"}}"#,
        ]
        for json in host {
            #expect(throws: BrokerLineError.malformed, "\(json)") { try decode(HostToBroker.self, json) }
        }
        let broker = [
            #"{"busy":{},"pong":{}}"#, #"{"welcome":{"protocol":1}}"#, #"{"record":{"seq":1,"dir":"up","at":0,"line":""}}"#,
            #"{"gap":{"from":5,"to":4}}"#, #"{"gap":{"from":5,"to":9223372036854775807}}"#,
            #"{"written":{"id":"0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB","seq":9223372036854775807}}"#,
            #"{"record":{"seq":9223372036854775807,"dir":"in","at":0,"line":""}}"#,
            #"{"exited":{"exit":{"reason":"crashed","stderrTail":""},"seq":9223372036854775807}}"#, #"{"record":{"seq":0,"dir":"in","at":0,"line":""}}"#, #"{"gap":{"from":0,"to":4}}"#, #"{"written":{"id":"0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB","seq":0}}"#,
            #"{"exited":{"exit":{"reason":"vanished","stderrTail":""},"seq":3}}"#, #"{"exited":{"exit":{"reason":"crashed","stderrTail":""}}}"#,
            #"{"unsupported":{"protocols":"1"}}"#, #"{"refused":{"id":"0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB"}}"#, #"{"degraded":{}}"#,
            #"{"welcome":{"protocol":1,"build":"a b","sessionId":"0e8a2c1d-aaaa-bbbb-cccc-1234567890ab","firstSeq":1,"lastSeq":0,"agentRunning":true}}"#,
            #"{"welcome":{"protocol":1,"build":"dev","sessionId":"../x","firstSeq":1,"lastSeq":0,"agentRunning":true}}"#,
            #"{"welcome":{"protocol":1,"build":"dev","sessionId":"0e8a2c1d-aaaa-bbbb-cccc-1234567890ab","firstSeq":0,"lastSeq":0,"agentRunning":true}}"#,
        ]
        for json in broker {
            #expect(throws: BrokerLineError.malformed, "\(json)") { try decode(BrokerToHost.self, json) }
        }
    }

    @Test func theLargestSequenceNumberStillReads() throws {
        let top = JournalFileName.maxSeq
        #expect(try decode(HostToBroker.self, #"{"pin":{"seq":\#(top)}}"#) == .pin(seq: top))
        #expect(try decode(HostToBroker.self, #"{"checkpoint":{"seq":0}}"#) == .checkpoint(seq: 0))
        #expect(try decode(HostToBroker.self, #"{"hello":{"protocols":[1],"build":"dev","afterSeq":\#(top)}}"#) == .hello(protocols: [1], build: "dev", afterSeq: top))
        #expect(try decode(BrokerToHost.self, #"{"gap":{"from":\#(top),"to":\#(top)}}"#) == .gap(from: top, to: top))
    }

    @Test func longTextFromTheOtherSideIsCut() throws {
        let long = String(repeating: "r", count: 5_000)
        let refused = try decode(BrokerToHost.self, #"{"refused":{"id":"0E8A2C1D-AAAA-BBBB-CCCC-1234567890AB","reason":"\#(long)"}}"#)
        #expect(refused == .refused(id: Self.id, reason: String(repeating: "r", count: BrokerProtocol.maxReasonLength)))
        let tail = String(repeating: "e", count: AgentExit.maxStderrTail + 10)
        let exit = try roundTrip(AgentExit(status: nil, signal: 9, reason: .requested, stderrTail: tail))
        #expect(exit == AgentExit(status: nil, signal: 9, reason: .requested, stderrTail: String(repeating: "e", count: AgentExit.maxStderrTail)))
        #expect(try roundTrip(AgentExit(status: 0, signal: nil, reason: .endOfStream, stderrTail: "")).reason == .endOfStream)
    }

    @Test func aLineIsBoundedAndPlainUTF8() throws {
        #expect(BrokerLine.maxBytes(lineBytes: 0) == BrokerLine.envelopeBytes)
        #expect(BrokerLine.maxBytes(lineBytes: 4) == 8 + BrokerLine.envelopeBytes)
        #expect(BrokerLine.maxBytes(lineBytes: 8 << 20) == 11_184_812 + BrokerLine.envelopeBytes)
        let ping = try BrokerLine.encode(HostToBroker.ping, maxBytes: 12)
        #expect(ping == Data("{\"ping\":{}}\n".utf8))
        #expect(throws: BrokerLineError.tooLarge) { try BrokerLine.encode(HostToBroker.ping, maxBytes: 11) }
        #expect(throws: BrokerLineError.malformed) { try BrokerLine.encode(Double.nan, maxBytes: 100) }
        #expect(throws: BrokerLineError.tooLarge) { try BrokerLine.decode(HostToBroker.self, from: ping, maxBytes: 11) }
        #expect(try BrokerLine.decode(HostToBroker.self, from: ping, maxBytes: 12) == .ping)
        for bytes: [UInt8] in [[0xEF, 0xBB, 0xBF, 0x7B, 0x7D], [0x7B, 0x00, 0x7D], [0x7B, 0xFF, 0x7D]] {
            #expect(throws: BrokerLineError.invalidEncoding) { try BrokerLine.decode(HostToBroker.self, from: Data(bytes), maxBytes: 100) }
        }
        let deep = String(repeating: "[", count: 100_000)
        #expect(throws: BrokerLineError.malformed) { try decode(HostToBroker.self, deep) }
    }

    @Test func protocolVersionsAreNegotiated() {
        #expect(BrokerProtocol.supported == 1...1)
        #expect(BrokerProtocol.negotiate([3, 1, 2]) == 1)
        #expect(BrokerProtocol.negotiate([2, 3]) == nil)
        #expect(BrokerProtocol.negotiate([]) == nil)
        #expect(BrokerProtocol.isBuild("1.4.0-312+dev_x"))
        for bad in ["", "a b", "../x", "a/b", String(repeating: "b", count: 65), "é"] { #expect(!BrokerProtocol.isBuild(bad)) }
    }

    @Test func aRecordKeepsItsTimeToTheMillisecond() throws {
        let precise = JournalRecord(seq: 1, direction: .agentToHost, at: Date(timeIntervalSince1970: 1_796_000_000.123_456), id: nil, line: Data())
        #expect(precise.at == Date(timeIntervalSince1970: 1_796_000_000.123))
        #expect(try roundTrip(precise) == precise)
        #expect(try text(precise) == #"{"at":1796000000123,"dir":"in","line":"","seq":1}"# + "\n")
        #expect(JournalRecord.milliseconds(Date(timeIntervalSince1970: .nan)) == 0)
        #expect(JournalRecord(seq: 1, direction: .agentToHost, at: Date(timeIntervalSince1970: .infinity), id: nil, line: Data()).at == Date(timeIntervalSince1970: 0))
        #expect(TransportReplay(records: [precise], gaps: [2...3], exit: nil).records == [precise])
    }

    @Test func journalEntriesAreRecordsOrTheExit() throws {
        let exit = JournalEntry.exit(Self.exit, seq: 9, at: Self.now)
        #expect(try text(exit) == #"{"at":1796000000123,"exit":{"reason":"crashed","status":1,"stderrTail":"panic"},"seq":9}"# + "\n")
        #expect(try roundTrip(exit) == .exit(Self.exit, seq: 9, at: Date(timeIntervalSince1970: 1_796_000_000.123)))
        #expect(try roundTrip(JournalEntry.record(Self.record)) == .record(Self.record))
        #expect(exit.seq == 9)
        #expect(exit.lineBytes == 0)
        #expect(JournalEntry.record(Self.record).seq == 7)
        #expect(JournalEntry.record(Self.record).lineBytes == 3)
    }
}

/// A transport that says what it attached to, as `BrokerTransport` will.
private struct ReplayingStub: ReplayingTransport {
    let past: TransportReplay?
    func start() throws(TransportFailure) -> AsyncStream<TransportEvent> { AsyncStream { $0.finish() } }
    func write(_ line: Data) async throws(TransportFailure) { throw .notRunning }
    func closeInput() async {}
    func stop(grace: Duration) async -> AgentExit { BrokerWireTests.exit }
    func identity() async -> ProcessIdentity? { nil }
    func replay() async -> TransportReplay? { past }
}

@Suite struct ReplayingTransportTests {
    @Test func aReplayingTransportIsAnAgentTransport() async throws {
        let past = TransportReplay(records: [BrokerWireTests.record], gaps: [1...6], exit: BrokerWireTests.exit)
        let transport: any ReplayingTransport = ReplayingStub(past: past)
        #expect(await transport.replay() == past)
        let plain: any AgentTransport = ReplayingStub(past: nil)
        #expect(await (plain as? any ReplayingTransport)?.replay() == nil)
        var events: [TransportEvent] = []
        for await event in try transport.start() { events.append(event) }
        #expect(events.isEmpty)
        await #expect(throws: TransportFailure.notRunning) { try await transport.write(Data()) }
        await transport.closeInput()
        #expect(await transport.stop(grace: .zero) == BrokerWireTests.exit)
        #expect(await transport.identity() == nil)
    }
}
