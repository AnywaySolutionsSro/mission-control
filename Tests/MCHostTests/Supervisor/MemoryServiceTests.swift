import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Memory wired into the service: the global notes reach every run's prompt and its tools.
@Suite struct MemoryServiceTests {
    static func addGlobal(_ h: ServiceHarness, _ text: String) throws -> SupervisorNote {
        try SupervisorNotesStore(store: h.store).add(
            text, kind: .preference, reason: nil, scope: SupervisorNotesStore.globalScope, source: nil, id: UUID(), at: h.clock.now)
    }

    @Test(.timeLimit(.minutes(1))) func aGlobalNoteReachesAGlobalRunAndCanBeRetired() async throws {
        try await withService { h in
            let note = try Self.addGlobal(h, "Prefer short commits")
            let retire = SupervisorProposalFlowTests.use(
                "propose_note_retire", .object(["noteId": .string(note.id.uuidString), "reason": .string("we squash now")]))
            h.http.enqueue(.reply(Responses.message([retire], stop: "tool_use")), .reply(Responses.text("Retire it?")))
            #expect(await h.sendGlobal("The commits note is wrong") == [])
            await h.service.waitForRuns()
            let request = try #require(h.http.requests.first)
            #expect(request.text.contains("Global notes:"))
            #expect(request.text.contains("- preference: Prefer short commits ("))
            #expect(try await h.service.globalState().last?.action
                == .retireNote(noteId: note.id, reason: "we squash now", replacement: nil))
        }
    }

    @Test(.timeLimit(.minutes(1))) func aProjectRunGetsTheGlobalNotesAndItsOwn() async throws {
        try await withService { h in
            _ = try Self.addGlobal(h, "Prefer short commits")
            _ = await h.service.addNote("Never touch Legacy/", projectPath: h.path)
            h.http.enqueue(.reply(Responses.text("# Summary")))
            #expect(await h.service.handle(.refreshProjectSummary(projectPath: h.path), client: nil) == [])
            await h.service.waitForRuns()
            let text = try #require(h.http.requests.first).text
            let global = try #require(text.range(of: "- preference: Prefer short commits"))
            let own = try #require(text.range(of: "- fact: Never touch Legacy"))
            #expect(global.lowerBound < own.lowerBound)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aGlobalRunWhoseNotesCannotBeReadFails() async throws {
        try await withService { h in
            try h.store.rawDatabase.execute("CREATE VIEW supervisor_notes AS SELECT 1 AS id")
            #expect(await h.sendGlobal("Hi") == [])
            await h.service.waitForRuns()
            #expect(h.http.requests.isEmpty)
            #expect(try h.globalRows().map(\.status) == ["error"])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aToolReadOfNotesThatFailsGivesNone() async throws {
        try await withService { h in
            try h.store.rawDatabase.execute("CREATE VIEW supervisor_notes AS SELECT 1 AS id")
            #expect(await h.service.memoryNotes(projectPath: SupervisorNotesStore.globalScope).isEmpty)
        }
    }
}
