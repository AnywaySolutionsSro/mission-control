import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// S8 adopts A4's `propose_note` (`MemoryTools`): it only proposes, and the user's click saves.
@Suite struct NoteToolTests {
    func propose(_ input: [String: JSONValue], store: Store) async -> Result<ThreadAction, ToolRefusal> {
        var context = ToolContext(kind: .chat, projectPath: "/p", allowsProposals: true, isProjectThread: true)
        context.reads.notes = { path in (try? SupervisorNotesStore(store: store).memory(projectPath: path ?? "")) ?? [] }
        return await MemoryTools.proposeNote(.object(input), context)
    }

    @Test(.timeLimit(.minutes(1))) func proposingANoteNormalizesItAndNeverStoresIt() async throws {
        let store = try Store(path: ":memory:")
        #expect(await propose(["text": " We release\non Fridays "], store: store)
            == .success(.saveNote(projectPath: "/p", text: "We release on Fridays", kind: .fact, scope: .project)))
        #expect(try SupervisorNotesStore(store: store).notes(projectPath: "/p").isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func anEmptyNoteIsRefused() async throws {
        let store = try Store(path: ":memory:")
        #expect(await propose(["text": " "], store: store) == .failure(ToolRefusal("give the note's text")))
    }

    @Test func proposeNoteIsTheMemoryGroupsAndThereIsNoNotesGroup() {
        #expect(!SupervisorTools.groups.map(\.name).contains("notes"))
        #expect(SupervisorTools.groups.flatMap(\.tools).filter { $0.name == MemoryTools.proposeNote }.count == 1)
        #expect(SupervisorToolGroup.memory.tools.map(\.name).contains(MemoryTools.proposeNote))
    }
}
