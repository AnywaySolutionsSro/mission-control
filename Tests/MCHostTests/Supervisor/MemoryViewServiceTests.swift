import Foundation
import MCProtocol
import Testing
@testable import MCHost

extension ServerMessage {
    /// The notes of a `memoryNotes` line.
    var memoryNotesValue: (notes: [SupervisorNote], more: Int)? {
        if case .memoryNotes(let notes, let more) = self { return (notes, more) }
        return nil
    }
}

/// A7: the memory view's list (spec §9). A client that opens it gets every note, the global
/// ones first, then each listed project's, and the whole list again after any note changes.
@Suite struct MemoryViewServiceTests {
    @Test(.timeLimit(.minutes(1))) func openingListsEveryNoteGlobalFirst() async throws {
        try await withProposalRig { r in
            let own = try r.notes.add("We ship on Fridays", kind: .fact, reason: nil, scope: r.path, source: nil, id: UUID(), at: r.clock.now)
            let global = try r.notes.add("Tabs", kind: .preference, reason: nil, scope: "", source: nil, id: UUID(), at: r.clock.now)
            // A project the host does not list is left out.
            _ = try r.notes.add("Theirs", kind: .fact, reason: nil, scope: "/p/unlisted", source: nil, id: UUID(), at: r.clock.now)
            let view = OutboxRecorder()
            defer { view.stop() }
            #expect(await r.service.handle(.openMemory, client: view.outbox) == [])
            #expect(await view.waitFor { $0.first?.memoryNotesValue?.notes.map(\.id) == [global.id, own.id] })
            #expect(view.messages.first?.memoryNotesValue?.more == 0)
            #expect(await r.service.handle(.openMemory, client: nil) == [.error("no client channel")])
        }
    }

    @Test(.timeLimit(.minutes(1))) func everyChangeOfANoteIsSentAgainUntilTheViewCloses() async throws {
        try await withProposalRig { r in
            let note = try r.notes.add("We ship on Fridays", kind: .fact, reason: nil, scope: r.path, source: nil, id: UUID(), at: r.clock.now)
            let view = OutboxRecorder()
            defer { view.stop() }
            _ = await r.service.handle(.openMemory, client: view.outbox)
            #expect(await r.service.handle(.editNote(id: note.id, text: "We ship on Thursdays"), client: nil) == [])
            #expect(await view.waitFor { $0.last?.memoryNotesValue?.notes.map(\.text) == ["We ship on Thursdays"] })
            #expect(await r.service.handle(.addSupervisorNote(projectPath: r.path, text: "Use tabs"), client: nil) == [])
            #expect(await view.waitFor { $0.last?.memoryNotesValue?.notes.count == 2 })
            #expect(await r.service.handle(.deleteSupervisorNote(projectPath: r.path, id: note.id), client: nil) == [])
            #expect(await view.waitFor { $0.last?.memoryNotesValue?.notes.map(\.text) == ["Use tabs"] })
            let count = view.messages.count
            // A refused change sends nothing.
            #expect(await r.service.handle(.confirmNote(id: UUID()), client: nil) == [.error("unknown note")])
            // A card that is not about notes reads and sends nothing.
            let plan = try await r.propose(.savePlan(PlanDraft(
                goalId: nil, goalTitle: "A goal", projectPath: r.path, steps: [DraftStep(title: "One", workflow: .plan)], baseRevision: nil)))
            #expect(await r.act(plan.id) == [])
            try await Task.sleep(for: .milliseconds(100))
            #expect(view.messages.count == count)
            // A note saved from a card is listed too.
            let card = try await r.propose(.saveNote(projectPath: r.path, text: "Prefer small commits", kind: .preference))
            #expect(await r.act(card.id) == [])
            #expect(await view.waitFor { $0.count == count + 1 && $0.last?.memoryNotesValue?.notes.count == 2 })
            #expect(await r.service.handle(.closeMemory, client: view.outbox) == [])
            _ = await r.service.handle(.addSupervisorNote(projectPath: r.path, text: "One more"), client: nil)
            #expect(view.messages.count == count + 1)
            // Nothing is read for a view no one has open.
            #expect(await r.service.handle(.closeMemory, client: nil) == [])
        }
    }

    @Test(.timeLimit(.minutes(1))) func aStoreThatCannotBeReadIsRefusedAndPushesNothing() async throws {
        try await withProposalRig { r in
            let view = OutboxRecorder()
            defer { view.stop() }
            _ = await r.service.handle(.openMemory, client: view.outbox)
            #expect(await view.waitFor { $0.count == 1 })
            try r.store.rawDatabase.execute("DROP TABLE supervisor_notes")
            try r.store.rawDatabase.execute("CREATE VIEW supervisor_notes AS SELECT 1 AS broken")
            #expect(await r.service.handle(.openMemory, client: OutboxRecorder().outbox) == [.error(HostErrorText.storeFailure)])
            await r.service.pushMemory()
            #expect(view.messages.count == 1)
        }
    }

    @Test(.timeLimit(.minutes(1))) func aClientThatCannotTakeTheListIsDropped() async throws {
        try await withProposalRig { r in
            let full = ClientOutbox(buffer: 0)
            #expect(await r.service.handle(.openMemory, client: full) == [])
            #expect(await r.service.subscribers[SupervisorService.memoryKey]?[full.id] == nil)
        }
    }

    @Test func theListKeepsWithinItsLine() throws {
        let long = String(repeating: "x", count: SupervisorNoteLimits.maxBytes)
        let notes = (0..<1_200).map { n in
            SupervisorNote(id: UUID(), projectPath: "/p/\(n)", text: long, createdAt: Date(timeIntervalSince1970: 0), reason: long)
        }
        let message = MemoryWire.message(notes)
        let value = try #require(message.memoryNotesValue)
        #expect(value.notes.count + value.more == 1_200 && value.more > 0)
        #expect(try LineCodec.encode(message).count <= MemoryWire.maxBytes)
        #expect(MemoryWire.message([]) == .memoryNotes(notes: [], more: 0))
    }
}
