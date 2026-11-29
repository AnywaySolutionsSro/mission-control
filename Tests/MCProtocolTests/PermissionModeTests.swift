import Foundation
import Testing
@testable import MCProtocol

/// A session's permission mode travels with `startSession` and `SessionInfo`, and a peer
/// that predates it, or sends a mode this version does not know, means the rules engine.
struct PermissionModeTests {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try LineCodec.decode(type, from: Data(json.utf8))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        let data = try LineCodec.encode(value)
        #expect(try LineCodec.decode(T.self, from: data.dropLast()) == value)
    }

    @Test(arguments: PermissionMode.allCases)
    func everyModeRoundTrips(_ mode: PermissionMode) throws {
        try roundTrip(ClientMessage.startSession(projectPath: "/p", prompt: "go on", permissionMode: mode))
        try roundTrip(sessionInfo(mode))
        try roundTrip(HostEvent.sessionUpdated(sessionInfo(mode)))
        try roundTrip(HostEvent.snapshot(sessions: [sessionInfo(mode)], pending: []))
    }

    @Test func theWireValuesAreStable() throws {
        #expect(PermissionMode.allCases.map(\.rawValue) == ["rules", "acceptEdits", "plan", "bypass"])
        let json = String(
            decoding: try LineCodec.encode(ClientMessage.startSession(projectPath: "/p", prompt: nil, permissionMode: .bypass)),
            as: UTF8.self)
        #expect(json == #"{"startSession":{"permissionMode":"bypass","projectPath":"/p"}}"# + "\n")
    }

    @Test func anOlderClientSendsNoMode() throws {
        let message = try decode(ClientMessage.self, #"{"startSession":{"projectPath":"/p","prompt":"go on"}}"#)
        #expect(message == .startSession(projectPath: "/p", prompt: "go on", permissionMode: nil))
        let json = String(decoding: try LineCodec.encode(ClientMessage.startSession(projectPath: "/p", prompt: nil)), as: UTF8.self)
        #expect(!json.contains("permissionMode"))
    }

    @Test func anUnknownModeDecodesAsRules() throws {
        let message = try decode(ClientMessage.self, #"{"startSession":{"projectPath":"/p","permissionMode":"yolo"}}"#)
        #expect(message == .startSession(projectPath: "/p", prompt: nil, permissionMode: .rules))
        let json = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":"2027-01-15T08:00:00Z","permissionMode":"warp"}"#
        #expect(try decode(SessionInfo.self, json).permissionMode == .rules)
        #expect(try decode(PermissionMode.self, #""acceptEdits""#) == .acceptEdits)
        #expect(throws: DecodingError.self) { try decode(PermissionMode.self, "1") }
    }

    @Test func aSessionFromAnOlderHostUsesTheRules() throws {
        let json = #"{"id":"s","name":"n","projectPath":"/p","status":"idle","lastActivity":"2027-01-15T08:00:00Z"}"#
        #expect(try decode(SessionInfo.self, json).permissionMode == .rules)
    }

    @Test func aStatusChangeKeepsTheMode() {
        let later = Date(timeIntervalSince1970: 1_900_000_000)
        let moved = sessionInfo(.bypass).with(status: .waitingOnMe, lastActivity: later)
        #expect(moved == SessionInfo(
            id: "s", name: "n", projectPath: "/p", status: .waitingOnMe, lastActivity: later,
            task: "t", agent: .codex, permissionMode: .bypass))
    }

    private func sessionInfo(_ mode: PermissionMode) -> SessionInfo {
        SessionInfo(
            id: "s", name: "n", projectPath: "/p", status: .idle,
            lastActivity: Date(timeIntervalSince1970: 1_800_000_000), task: "t", agent: .codex, permissionMode: mode)
    }
}

/// `SessionInfo.needsTerminal`: optional, omitted when absent, tolerant of odd values.
struct NeedsTerminalTests {
    private func session(_ flag: Bool?) -> SessionInfo {
        SessionInfo(
            id: "s", name: "n", projectPath: "/p", status: .working,
            lastActivity: Date(timeIntervalSince1970: 1_800_000_000), task: nil, needsTerminal: flag)
    }

    @Test(arguments: [true, false, nil] as [Bool?])
    func theFlagRoundTrips(_ flag: Bool?) throws {
        let data = try LineCodec.encode(session(flag))
        #expect(try LineCodec.decode(SessionInfo.self, from: data.dropLast()) == session(flag))
        let event = HostEvent.sessionUpdated(session(flag))
        #expect(try LineCodec.decode(HostEvent.self, from: try LineCodec.encode(event).dropLast()) == event)
    }

    @Test func anAbsentFlagIsOmitted() throws {
        let json = String(decoding: try LineCodec.encode(session(nil)), as: UTF8.self)
        #expect(!json.contains("needsTerminal"))
        #expect(String(decoding: try LineCodec.encode(session(true)), as: UTF8.self).contains(#""needsTerminal":true"#))
    }

    @Test(arguments: [#""yes""#, "1", "null", "{}"])
    func anOddValueReadsAsAbsent(_ value: String) throws {
        let json = #"{"id":"s","name":"n","projectPath":"/p","status":"working","lastActivity":"2027-01-15T08:00:00Z","needsTerminal":"#
            + value + "}"
        #expect(try LineCodec.decode(SessionInfo.self, from: Data(json.utf8)).needsTerminal == nil)
    }

    @Test func statusChangesKeepTheFlagAndItCanBeCleared() {
        let later = Date(timeIntervalSince1970: 1_900_000_000)
        let moved = session(true).with(status: .idle, lastActivity: later)
        #expect(moved.needsTerminal == true)
        #expect(moved.status == .idle)
        #expect(moved.with(needsTerminal: nil) == SessionInfo(
            id: "s", name: "n", projectPath: "/p", status: .idle, lastActivity: later, task: nil))
    }
}
