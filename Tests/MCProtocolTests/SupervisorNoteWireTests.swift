import Foundation
import Testing
@testable import MCProtocol

/// S8: the two notes messages on the wire.
@Suite struct SupervisorNoteWireTests {
    static let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000B8")!

    @Test func theTwoMessagesRoundTripAndAnOlderHostAnswersAnError() throws {
        let messages: [ClientMessage] = [
            .addSupervisorNote(projectPath: "/p", text: "We release on Fridays"),
            .deleteSupervisorNote(projectPath: "/p", id: Self.id),
        ]
        for message in messages {
            #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        }
        let line = String(decoding: try LineCodec.encode(messages[0]), as: UTF8.self)
        #expect(line.hasPrefix(#"{"addSupervisorNote":{"#))
        // An older host does not know the case: it skips the line (and answers
        // "unsupported message", `ControlServer`) rather than ending the connection.
        let newer = Data(#"{"addSupervisorNoteV2":{"projectPath":"/p","text":"x"}}"#.utf8)
        #expect(try LineCodec.decodeKnown(ClientMessage.self, from: newer) == nil)
    }

    @Test func aDeleteWithoutAUUIDDoesNotDecode() {
        let line = Data(#"{"deleteSupervisorNote":{"projectPath":"/p","id":"not-a-uuid"}}"#.utf8)
        #expect(throws: (any Error).self) { try LineCodec.decode(ClientMessage.self, from: line) }
    }
}
