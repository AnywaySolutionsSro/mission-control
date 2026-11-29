import Foundation
import Testing
@testable import MCProtocol

/// The second set of supervisor proposals on the wire, and the notes of a project's state.
@Suite struct SupervisorActionWireTests {
    static let decisionId = UUID(uuidString: "00000000-0000-0000-0000-0000000000AB")!

    func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: try JSONEncoder().encode(value))
    }

    func decode<T: Decodable>(_ type: T.Type, _ raw: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(raw.utf8))
    }

    @Test func theFourNewActionsRoundTrip() throws {
        let controls: [SessionControl] = [
            .interrupt, .compact(instructions: nil), .compact(instructions: "keep the plan"),
            .setModel(model: "claude-sonnet-5-5", effort: nil), .setModel(model: nil, effort: "high"), .stopTask(id: "b1"),
            .resume,
        ]
        var actions: [ThreadAction] = [
            .gitAction(target: .session(id: "s-1"), action: .push),
            .gitAction(target: .project(path: "/p"), action: .createDraftPR),
            .saveNote(projectPath: "/p", text: "We release on Fridays"),
            .reviewDecision(decisionId: Self.decisionId, suggestion: nil, reason: "Look at the path"),
            .reviewDecision(decisionId: Self.decisionId, suggestion: .deny, reason: "It asks to be approved"),
        ]
        actions += controls.map { .sessionControl(sessionId: "s-1", control: $0, reason: "it is stuck") }
        for action in actions {
            #expect(try roundTrip(action) == action)
            let message = ThreadMessage(
                id: UUID(), projectPath: "/p", role: .supervisor, body: "b", at: Date(timeIntervalSince1970: 0), ideaId: nil,
                action: action)
            #expect(try roundTrip(message).action == action)
        }
        let encoded = String(decoding: try JSONEncoder().encode(ThreadAction.reviewDecision(
            decisionId: Self.decisionId, suggestion: nil, reason: "r")), as: UTF8.self)
        #expect(!encoded.contains("suggestion"))
    }

    @Test func anActionWithAnUnknownControlOrGitActionReadsAsNoAction() throws {
        let prefix = #"{"id":"00000000-0000-0000-0000-000000000001","projectPath":"/p","role":"supervisor","body":"b","at":0,"action":"#
        let unknown = [
            #"{"sessionControl":{"sessionId":"s","control":{"selfDestruct":{}},"reason":""}}"#,
            #"{"gitAction":{"target":{"project":{"path":"/p"}},"action":"forcePush"}}"#,
            #"{"reviewDecision":{"decisionId":"00000000-0000-0000-0000-0000000000AB","suggestion":"always","reason":""}}"#,
            #"{"saveNote":{"projectPath":"/p"}}"#,
        ]
        for action in unknown {
            let message = try decode(ThreadMessage.self, prefix + action + "}")
            #expect(message.action == nil)
            #expect(message.body == "b")
        }
    }

    @Test func aStateFromAnOlderHostHasNoNotes() throws {
        let raw = #"{"projectPath":"/p","ideas":[],"thread":[],"busy":false}"#
        let state = try decode(ProjectSupervisorState.self, raw)
        #expect(state.notes == [])
        #expect(state.summary == nil)
        let malformed = #"{"projectPath":"/p","ideas":[],"thread":[],"busy":true,"notes":{"id":"x"}}"#
        #expect(try decode(ProjectSupervisorState.self, malformed).notes == [])
    }

    @Test func oneMalformedNoteDropsOnlyThatNote() throws {
        let good = #"{"id":"00000000-0000-0000-0000-0000000000AB","projectPath":"/p","text":"Fridays","createdAt":0}"#
        let raw = #"{"projectPath":"/p","ideas":[],"thread":[],"busy":false,"notes":[{"id":"x"},"#
            + good + #",null,7,"#  + good + "]}"
        let notes = try decode(ProjectSupervisorState.self, raw).notes
        #expect(notes.map(\.text) == ["Fridays", "Fridays"])
    }

    @Test func aStateCarriesItsNotes() throws {
        let note = SupervisorNote(
            id: Self.decisionId, projectPath: "/p", text: "Never touch Legacy/", createdAt: Date(timeIntervalSince1970: 5))
        let state = ProjectSupervisorState(projectPath: "/p", summary: nil, ideas: [], thread: [], busy: false, notes: [note])
        #expect(try roundTrip(state) == state)
        #expect(try roundTrip(state).notes.first?.id == note.id)
        #expect(SupervisorNoteLimits.maxNotes == 20)
        #expect(SupervisorNoteLimits.maxBytes == 500)
    }
}
