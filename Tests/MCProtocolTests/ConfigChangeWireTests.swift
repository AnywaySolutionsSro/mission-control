import Foundation
import Testing
@testable import MCProtocol

/// S18: the doctor's config change on the wire: one to four files, the click carries only
/// the message id, and the presence statement is bound to the message and to apply or undo.
@Suite struct ConfigChangeWireTests {
    static let id = UUID(uuidString: "00000000-0000-0000-0000-000000000018")!

    static func file(_ n: Int) -> ConfigFileChange {
        ConfigFileChange(
            target: "claude-md", displayPath: "~/p/CLAUDE.md", isNew: n == 0, executable: false,
            diff: "--- a\n+++ a\n@@ -0,0 +1 @@\n+x\n", baseSHA256: n == 0 ? nil : "aa", newSHA256: "bb")
    }

    func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test func aChangeRoundTripsWithOrWithoutItsProject() throws {
        let action = ThreadAction.configChange(files: [Self.file(0), Self.file(1)], backupFolder: "f", projectPath: "/p")
        #expect(try roundTrip(action) == action)
        let user = ThreadAction.configChange(files: [Self.file(1)], backupFolder: "f")
        #expect(try roundTrip(user) == user)
        #expect(!String(decoding: try JSONEncoder().encode(user), as: UTF8.self).contains("projectPath"))
    }

    @Test func aChangeHoldsOneToFourFiles() throws {
        for count in [0, 5] {
            let json = try JSONEncoder().encode(["configChange": ["files": Array(repeating: Self.file(1), count: count)]])
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(ThreadAction.self, from: json) }
        }
    }

    @Test func theClickCarriesOnlyTheMessageIdAndAnOptionalProof() throws {
        for message in [ClientMessage.applyConfigChange(messageId: Self.id), .undoConfigChange(messageId: Self.id)] {
            #expect(try roundTrip(message) == message)
        }
        let state = ServerMessage.configChangeState(messageId: Self.id, state: .applied)
        #expect(try roundTrip(state) == state)
    }

    @Test func aProofForOneMessageOneContentOrForApplyNeverFitsAnother() {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let statement = { (id: UUID, undo: Bool, hashes: [String]) in
            PresenceStatement.configChange(messageId: id, undo: undo, newHashes: hashes).message(signedAt: at)
        }
        let apply = statement(Self.id, false, ["aa", "bb"])
        let filesHash = PresenceStatement.hash("aa\nbb")
        #expect(String(decoding: apply, as: UTF8.self)
            == "mc-presence-1|config-change|apply|00000000-0000-0000-0000-000000000018|\(filesHash)|1800000000")
        #expect(apply != statement(Self.id, true, ["aa", "bb"]))
        #expect(apply != statement(UUID(), false, ["aa", "bb"]))
        #expect(apply != statement(Self.id, false, ["aa", "bc"]))
        #expect(try! JSONDecoder().decode(ConfigChangeState.self, from: Data("\"expired\"".utf8)) == .expired)
    }
}
