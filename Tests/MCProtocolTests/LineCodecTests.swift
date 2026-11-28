import Foundation
import Testing
@testable import MCProtocol

@Suite struct LineCodecTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(data.last == UInt8(ascii: "\n"))
        #expect(!data.dropLast().contains(UInt8(ascii: "\n")))
        let decoded = try LineCodec.decode(T.self, from: data)
        #expect(decoded == value)
    }

    @Test(arguments: [
        ClientMessage.hello(cursor: nil),
        .hello(cursor: 42),
        .decide(id: Fixtures.decision.id, verdict: .allow, message: nil),
        .decide(id: Fixtures.decision.id, verdict: .deny, message: "no"),
        .startSession(projectPath: "/p", prompt: nil),
        .startSession(projectPath: "/p", prompt: "go"),
        .sendText(sessionId: "s-1", text: "hi\n"),
        .sendNow(sessionId: "s-1", text: "now"),
        .sendNow(sessionId: "s-1", text: ""),
        .interrupt(sessionId: "s-1"),
        .retire(sessionId: "s-1"),
        .listProjects,
    ])
    func clientMessageRoundTrips(_ message: ClientMessage) throws {
        try roundTrip(message)
    }

    @Test(arguments: [
        HostEvent.snapshot(sessions: [Fixtures.session], pending: [Fixtures.pendingDecision]),
        .sessionUpdated(Fixtures.session),
        .sessionRemoved(id: "s-1"),
        .decisionCreated(Fixtures.pendingDecision),
        .decisionResolved(Fixtures.decision),
    ])
    func hostEventRoundTrips(_ event: HostEvent) throws {
        try roundTrip(event)
    }

    @Test(arguments: [
        ServerMessage.event(seq: 7, .sessionRemoved(id: "s-1")),
        .event(seq: 8, .decisionResolved(Fixtures.decision)),
        .projects([ProjectInfo(name: "alpha", path: "/p/alpha")]),
        .error("bad"),
    ])
    func serverMessageRoundTrips(_ message: ServerMessage) throws {
        try roundTrip(message)
    }

    @Test func decidedByUserRoundTrips() throws {
        try roundTrip(DecidedBy.user)
        try roundTrip(DecidedBy.rule("x"))
    }

    @Test func hookTypesRoundTrip() throws {
        let envelope = HookEnvelope(
            kind: .permissionRequest,
            sessionId: "s-1",
            requestId: UUID(uuidString: "AAAAAAAA-2222-3333-4444-555555555555")!,
            payload: .object(["tool_name": .string("Bash")])
        )
        let decoded = try LineCodec.decode(HookEnvelope.self, from: LineCodec.encode(envelope))
        #expect(decoded.kind == .permissionRequest)
        #expect(decoded.sessionId == "s-1")
        #expect(decoded.requestId == envelope.requestId)
        #expect(decoded.payload == envelope.payload)

        for kind in [HookKind.notification, .stop, .stopFailure] {
            #expect(try LineCodec.decode(HookKind.self, from: LineCodec.encode(kind)) == kind)
        }

        let reply = HookReply(verdict: .deny, message: "nope")
        let decodedReply = try LineCodec.decode(HookReply.self, from: LineCodec.encode(reply))
        #expect(decodedReply.verdict == .deny)
        #expect(decodedReply.message == "nope")

        let noDecision = try LineCodec.decode(HookReply.self, from: Data("{}\n".utf8))
        #expect(noDecision.verdict == nil)
        #expect(noDecision.message == nil)
        #expect(noDecision.requestId == nil)
    }

    @Test func hookReplyCarriesTheRequestId() throws {
        let id = UUID(uuidString: "BBBBBBBB-2222-3333-4444-555555555555")!
        let reply = HookReply(verdict: .allow, message: nil, requestId: id)
        let line = try LineCodec.encode(reply)
        #expect(String(decoding: line, as: UTF8.self)
            == #"{"requestId":"BBBBBBBB-2222-3333-4444-555555555555","verdict":"allow"}"# + "\n")
        let decoded = try LineCodec.decode(HookReply.self, from: line)
        #expect(decoded.requestId == id)
        #expect(decoded.verdict == .allow)
        #expect(HookReply(verdict: .deny, message: "m").requestId == nil)
    }

    @Test func statusesRoundTrip() throws {
        for status in [SessionStatus.working, .waitingOnMe, .idle, .done, .errored] {
            #expect(try LineCodec.decode(SessionStatus.self, from: LineCodec.encode(status)) == status)
        }
        for status in [DecisionStatus.pending, .allowed, .denied, .expired] {
            #expect(try LineCodec.decode(DecisionStatus.self, from: LineCodec.encode(status)) == status)
        }
    }

    @Test func datesAreISO8601() throws {
        let data = try LineCodec.encode(Fixtures.session)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(text.contains("\"2027-01-15T08:00:00Z\""))
    }

    @Test func decodeRejectsLineAboveCap() {
        let line = Data(repeating: UInt8(ascii: " "), count: LineCodec.maxLineBytes + 1)
        #expect(throws: LineCodecError.tooLarge) {
            try LineCodec.decode(JSONValue.self, from: line)
        }
    }

    @Test func decodeAcceptsLineAtCap() throws {
        var line = Data("1".utf8)
        line.append(Data(repeating: UInt8(ascii: " "), count: LineCodec.maxLineBytes - 1))
        #expect(try LineCodec.decode(JSONValue.self, from: line) == .number(1))
    }

    @Test func encodeRejectsValueAboveCap() {
        let big = String(repeating: "a", count: LineCodec.maxLineBytes)
        #expect(throws: LineCodecError.tooLarge) {
            try LineCodec.encode(big)
        }
    }

    @Test func maxLineBytesIsOneMebibyte() {
        #expect(LineCodec.maxLineBytes == 1_048_576)
    }

    @Test(arguments: [
        #"{"bogus":{}}"#,
        #"{"interrupt":{"sessionId":1}}"#,
        #"not json"#,
    ])
    func decodeRejectsUnknownOrMalformedClientMessages(_ line: String) {
        #expect(throws: (any Error).self) {
            try LineCodec.decode(ClientMessage.self, from: Data(line.utf8))
        }
    }

    /// F7: events, statuses and agents from a newer host are tolerated (`.unknown`);
    /// verdicts and every client message are not.
    @Test func decodeRejectsUnknownEnumTags() throws {
        #expect(try LineCodec.decode(HostEvent.self, from: Data(#"{"explode":{}}"#.utf8)) == .unknown)
        #expect(try LineCodec.decode(SessionStatus.self, from: Data(#""sleeping""#.utf8)) == .unknown)
        #expect(throws: (any Error).self) {
            try LineCodec.decode(Verdict.self, from: Data(#""maybe""#.utf8))
        }
        #expect(throws: (any Error).self) {
            try LineCodec.decode(HookKind.self, from: Data(#""explode""#.utf8))
        }
    }

    // F4 regression: only UTF-8 without a BOM is accepted.
    @Test(arguments: [
        Data([0xEF, 0xBB, 0xBF]) + Data("{}".utf8),
        Data([0xFF, 0xFE, 0x7B, 0x00, 0x7D, 0x00]),
        Data([0x7B, 0x00, 0x7D, 0x00]),
        Data([0x00, 0x00, 0x00, 0x7B]),
        Data([0x22, 0xFF, 0x22]),
        Data([0x22, 0xC3, 0x22]),
    ])
    func decodeRejectsNonUTF8(_ line: Data) {
        #expect(throws: LineCodecError.invalidEncoding) {
            try LineCodec.decode(JSONValue.self, from: line)
        }
    }

    @Test func decodeAcceptsMultibyteUTF8() throws {
        #expect(try LineCodec.decode(JSONValue.self, from: Data(#""zażółć""#.utf8)) == .string("zażółć"))
    }
}
