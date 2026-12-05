import Foundation
import Testing
@testable import MCProtocol

/// OLD3: host errors with a subject and a stable code, and the features both sides announce.
struct HostErrorWireTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try LineCodec.decode(type, from: Data(json.utf8))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(T.self, from: data.dropLast()) == value)
    }

    // MARK: Encoding

    @Test func aFailureRoundTripsWithItsSubjectAndCode() throws {
        let subject = HostErrorSubject(request: "setSessionMode", sessionId: "s-1", path: "/p", itemId: "x")
        try roundTrip(ServerMessage.failure(HostError(.unknownSession, message: "unknown session", subject: subject)))
        try roundTrip(ServerMessage.failure(HostError(.refused, message: "no")))
        for code in HostErrorCode.allCases {
            try roundTrip(HostError(code, message: "m"))
        }
    }

    @Test func theWireShapeIsStable() throws {
        let error = HostError(.busy, message: "too many requests", subject: HostErrorSubject(request: "listAgents"))
        let json = String(decoding: try LineCodec.encode(ServerMessage.failure(error)), as: UTF8.self)
        #expect(json.contains(#""failure":{"_0":{"#))
        #expect(json.contains(#""code":"busy""#))
        #expect(json.contains(#""request":"listAgents""#))
    }

    @Test func anOlderErrorStillDecodes() throws {
        #expect(try decode(ServerMessage.self, #"{"error":{"_0":"unknown session"}}"#) == .error("unknown session"))
    }

    @Test func anUnknownCodeFromANewerHostIsUnknown() throws {
        let error = try decode(HostError.self, #"{"code":"quantum","message":"m"}"#)
        #expect(error.code == .unknown)
        #expect(error.subject == nil)
    }

    @Test func aMalformedSubjectIsNoSubject() throws {
        let error = try decode(HostError.self, #"{"code":"refused","message":"m","subject":7}"#)
        #expect(error.subject == nil)
        #expect(error.message == "m")
    }

    @Test func aFieldOfTheWrongTypeIsDroppedAlone() throws {
        let subject = try decode(HostErrorSubject.self, #"{"request":5,"sessionId":"s-1"}"#)
        #expect(subject == HostErrorSubject(sessionId: "s-1"))
    }

    // MARK: Bounds

    @Test func outOfBoundsFieldsTargetNothing() throws {
        let long = String(repeating: "a", count: HostErrorSubject.maxIdBytes + 1)
        let subject = HostErrorSubject(
            request: "set Mode", sessionId: long, path: String(repeating: "p", count: HostErrorSubject.maxPathBytes + 1),
            itemId: "")
        #expect(subject == HostErrorSubject())
        #expect(HostErrorSubject(sessionId: "").sessionId == nil)
        #expect(HostErrorSubject(request: String(repeating: "a", count: 65)).request == nil)
        #expect(HostErrorSubject(request: "../x").request == nil)
        #expect(HostErrorSubject(request: "é").request == nil)
        #expect(HostErrorSubject(request: "\u{1B}[31m").request == nil)
        #expect(HostErrorSubject(request: "a1").request == "a1")
        let decoded = try decode(HostErrorSubject.self, #"{"sessionId":"\#(long)","itemId":"i"}"#)
        #expect(decoded == HostErrorSubject(itemId: "i"))
    }

    @Test func theMessageIsCutOnACharacterBoundary() throws {
        let emoji = String(repeating: "👩‍👩‍👧", count: HostError.maxMessageBytes)
        let error = HostError(.refused, message: emoji)
        #expect(error.message.utf8.count <= HostError.maxMessageBytes)
        #expect(error.message.allSatisfy { $0 == "👩‍👩‍👧" })
        let json = #"{"code":"refused","message":"\#(String(repeating: "x", count: HostError.maxMessageBytes + 9))"}"#
        #expect(try decode(HostError.self, json).message.utf8.count == HostError.maxMessageBytes)
    }

    @Test func answersMatchesOnlyItsRequests() {
        let subject = HostErrorSubject(request: RequestName.runCommand)
        #expect(subject.answers(RequestName.runCommand))
        #expect(subject.answers(RequestName.openInTerminal, RequestName.runCommand))
        #expect(!subject.answers(RequestName.setSessionMode))
        #expect(!HostErrorSubject().answers(RequestName.runCommand))
    }

    // MARK: Features

    @Test func aHostAnnouncesStructuredErrors() throws {
        #expect(HostFeature.current.contains(.structuredErrors))
        let line = try LineCodec.encode(ServerMessage.event(seq: 1, .snapshot(sessions: [], pending: [])))
        #expect(HostFeature.announced(in: line)?.contains(.structuredErrors) == true)
    }

    @Test func aClientAnnouncesItsFeaturesInItsHello() throws {
        #expect(ClientFeature.announced == ["adaptiveAck", "agentUsage", "boundPresence", "lineParts", "notesCards", "structuredErrors", "threadDeltas", "timelineAppend"])
        let hello = ClientMessage.hello(cursor: 2, features: ClientFeature.announced)
        try roundTrip(hello)
        guard case .hello(_, _, let features) = try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(hello).dropLast())
        else { Issue.record("not a hello"); return }
        #expect(ClientFeature.named(in: features) == [.structuredErrors, .notesCards, .timelineAppend, .lineParts, .adaptiveAck, .threadDeltas, .agentUsage, .boundPresence])
    }

    /// Review round 1: a host that predates `features` still reads a new client's hello.
    private enum OlderClientMessage: Codable, Equatable {
        case hello(cursor: Int64?, protocolVersion: Int?)
    }

    @Test func anOlderHostReadsAHelloWithFeatures() throws {
        let line = try LineCodec.encode(ClientMessage.hello(cursor: 5, features: ClientFeature.announced))
        #expect(String(decoding: line, as: UTF8.self).contains(#""features":["adaptiveAck","agentUsage","boundPresence","lineParts","notesCards","structuredErrors","threadDeltas","timelineAppend"]"#))
        #expect(try LineCodec.decode(OlderClientMessage.self, from: line.dropLast()) == .hello(cursor: 5, protocolVersion: 3))
    }

    @Test func anOlderHelloAnnouncesNothing() throws {
        let hello = try decode(ClientMessage.self, #"{"hello":{"cursor":4,"protocolVersion":3}}"#)
        #expect(hello == .hello(cursor: 4, protocolVersion: 3, features: nil))
        #expect(ClientFeature.named(in: nil).isEmpty)
        #expect(ClientFeature.named(in: ["warp", "", "structuredErrors"]) == [.structuredErrors])
    }
}
