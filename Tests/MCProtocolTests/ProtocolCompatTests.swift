import Foundation
import Testing
@testable import MCProtocol

/// F7: the wire format tolerates a newer peer, and carries the protocol version.
struct ProtocolCompatTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try LineCodec.decode(type, from: Data(json.utf8))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(T.self, from: data.dropLast()) == value)
    }

    @Test func theCurrentVersionIsThree() {
        #expect(ProtocolVersion.current == 3)
    }

    /// Version 2: an older client cannot read `decidedBy: phone`, so it is told to update.
    @Test func aPhoneDecisionRoundTrips() throws {
        let record = DecisionRecord(
            id: UUID(), sessionId: "s-1", requestId: "r-1", toolName: "Bash", headline: "h", detail: "d",
            status: .allowed, decidedBy: .phone, reason: nil, createdAt: Date(timeIntervalSince1970: 1),
            decidedAt: Date(timeIntervalSince1970: 2))
        try roundTrip(HostEvent.decisionResolved(record))
        let json = String(decoding: try LineCodec.encode(HostEvent.decisionResolved(record)), as: UTF8.self)
        #expect(json.contains(#""decidedBy":{"phone":{}}"#))
    }

    // MARK: hello

    @Test func helloCarriesTheProtocolVersion() throws {
        let data = try LineCodec.encode(ClientMessage.hello(cursor: 7))
        #expect(String(decoding: data, as: UTF8.self).contains(#""protocolVersion":3"#))
        try roundTrip(ClientMessage.hello(cursor: nil, protocolVersion: 4))
    }

    @Test func aHelloWithoutAVersionStillDecodes() throws {
        let hello = try decode(ClientMessage.self, #"{"hello":{"cursor":4}}"#)
        #expect(hello == .hello(cursor: 4, protocolVersion: nil))
    }

    // MARK: snapshot

    @Test func snapshotsCarryResolvedDecisionsAndTheHostVersion() throws {
        let snapshot = HostEvent.snapshot(
            sessions: [Fixtures.session], pending: [Fixtures.pendingDecision], resolved: [Fixtures.decision],
            protocolVersion: 1
        )
        try roundTrip(snapshot)
        let json = String(decoding: try LineCodec.encode(snapshot), as: UTF8.self)
        #expect(json.contains(#""protocolVersion":1"#))
        #expect(json.contains(#""resolved":["#))
    }

    @Test func aSnapshotWithoutTheNewFieldsDecodesWithDefaults() throws {
        let event = try decode(HostEvent.self, #"{"snapshot":{"sessions":[],"pending":[]}}"#)
        #expect(event == .snapshot(sessions: [], pending: [], resolved: [], protocolVersion: 3))
    }

    @Test func everyKnownEventRoundTrips() throws {
        for event in [
            HostEvent.sessionUpdated(Fixtures.session), .sessionRemoved(id: "s-1"),
            .decisionCreated(Fixtures.pendingDecision), .decisionResolved(Fixtures.decision),
        ] {
            try roundTrip(event)
        }
    }

    @Test func theWireFormatIsUnchanged() throws {
        let removed = String(decoding: try LineCodec.encode(HostEvent.sessionRemoved(id: "x")), as: UTF8.self)
        #expect(removed == #"{"sessionRemoved":{"id":"x"}}"# + "\n")
        let updated = String(decoding: try LineCodec.encode(HostEvent.sessionUpdated(Fixtures.session)), as: UTF8.self)
        #expect(updated.hasPrefix(#"{"sessionUpdated":{"_0":{"#))
        let event = try decode(HostEvent.self, #"{"sessionRemoved":{"id":"y"}}"#)
        #expect(event == .sessionRemoved(id: "y"))
    }

    @Test func anUnknownEventDecodesAsUnknown() throws {
        let event = try decode(HostEvent.self, #"{"sessionRenamed":{"id":"s-1","name":"x"}}"#)
        #expect(event == .unknown)
        let message = try decode(ServerMessage.self, #"{"event":{"seq":9,"_1":{"teleported":{}}}}"#)
        #expect(message == .event(seq: 9, .unknown))
    }

    @Test func anEventNeedsExactlyOneCase() {
        #expect(throws: DecodingError.self) { try decode(HostEvent.self, "{}") }
        #expect(throws: DecodingError.self) {
            try decode(HostEvent.self, #"{"sessionRemoved":{"id":"a"},"decisionCreated":{}}"#)
        }
        #expect(throws: DecodingError.self) { try decode(HostEvent.self, #"{"sessionRemoved":{}}"#) }
    }

    @Test func unknownIsNeverSent() {
        #expect(throws: EncodingError.self) { try LineCodec.encode(HostEvent.unknown) }
    }

    // MARK: enums

    @Test func anUnknownStatusOrAgentDecodesAsUnknown() throws {
        let json = #"{"id":"s","name":"n","projectPath":"/p","status":"hibernating","lastActivity":"2027-01-15T08:00:00Z","agent":"gemini"}"#
        let session = try decode(SessionInfo.self, json)
        #expect(session.status == .unknown)
        #expect(session.agent == .unknown)
        #expect(try decode(SessionStatus.self, #""idle""#) == .idle)
        #expect(try decode(AgentKind.self, #""codex""#) == .codex)
        #expect(throws: DecodingError.self) { try decode(SessionStatus.self, "3") }
    }

    // MARK: decision records

    @Test func recordsCarryTheRuleReasonAndTruncation() throws {
        let record = Fixtures.pendingDecision.with(ruleReason: "git push", detailTruncated: true)
        try roundTrip(record)
        #expect(record.ruleReason == "git push")
        #expect(record.detailTruncated)
    }

    @Test func anOlderRecordDecodesWithDefaults() throws {
        let json = #"""
        {"id":"66666666-2222-3333-4444-555555555555","sessionId":"s-1","requestId":"r-2","toolName":"Edit",
        "headline":"h","detail":"d","status":"pending","createdAt":"2027-01-15T08:00:00Z"}
        """#.replacingOccurrences(of: "\n", with: "")
        let record = try decode(DecisionRecord.self, json)
        #expect(record.ruleReason == nil)
        #expect(!record.detailTruncated)
        #expect(record.decidedBy == nil)
    }
}

extension DecisionRecord {
    func with(ruleReason: String?, detailTruncated: Bool) -> DecisionRecord {
        DecisionRecord(
            id: id, sessionId: sessionId, requestId: requestId, toolName: toolName, headline: headline,
            detail: detail, status: status, decidedBy: decidedBy, reason: reason, createdAt: createdAt,
            decidedAt: decidedAt, ruleReason: ruleReason, detailTruncated: detailTruncated
        )
    }
}
