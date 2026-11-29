import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// A session control sent from its card is recorded by the host like a proposal start, so the
/// card reads "Sent" on every client and after a relaunch.
@Suite(.timeLimit(.minutes(1))) struct SessionControlRecordTests {
    static func control(_ id: UUID, path: String, role: ThreadMessage.Role = .supervisor) -> ThreadMessage {
        ThreadMessage(
            id: id, projectPath: path, role: role, body: "Here.", at: ProposalStartTests.at, ideaId: nil,
            action: .sessionControl(sessionId: "s-1", control: .interrupt, reason: "stuck"))
    }

    @Test func aProjectThreadsControlIsRecordedOncePushedAndKept() async throws {
        try await withService { h in
            let ledger = SupervisorStore(store: h.store)
            let (sent, user, proposal) = (UUID(), UUID(), UUID())
            try ledger.insert(Self.control(sent, path: h.path), runId: nil)
            try ledger.insert(Self.control(user, path: h.path, role: .user), runId: nil)
            try ledger.insert(ProposalStartTests.proposal(proposal, path: h.path, idea: nil), runId: nil)
            let (recorder, _) = await h.open()
            defer { recorder.stop() }

            #expect(await h.service.handle(.recordProposalControl(messageId: sent, projectPath: h.path), client: nil) == [])
            #expect(await recorder.waitFor { messages in
                messages.contains { $0.threadValue?.id == sent && $0.threadValue?.started?.sessionId == "s-1" }
            })
            // What a relaunched or other client reads.
            let stored = try #require(try ledger.message(id: sent, projectPath: h.path)?.started)
            #expect(stored.sessionId == "s-1" && stored.dismissed == nil)
            // Once; a user's message, a session proposal, an unknown id and another thread are refused.
            #expect(await h.service.recordControl(sent, projectPath: h.path) == [.error(SupervisorService.alreadyControlled)])
            for id in [user, proposal, UUID()] {
                #expect(await h.service.recordControl(id, projectPath: h.path) == [.error(SupervisorService.unknownControl)])
            }
            #expect(await h.service.recordControl(sent, projectPath: "/elsewhere") == [.error(SupervisorService.unknownControl)])
            #expect(await h.service.recordControl(sent, projectPath: ThreadMessage.globalThread)
                == [.error(SupervisorService.unknownControl)])
        }
    }

    @Test func thePanelsControlIsRecordedAndReadBack() async throws {
        try await withService { h in
            let ledger = SupervisorStore(store: h.store)
            let id = UUID()
            try ledger.insertGlobal(Self.control(id, path: ThreadMessage.globalThread), context: nil, runId: nil)
            let (recorder, _) = await h.openGlobal()
            defer { recorder.stop() }
            #expect(await h.service.recordControl(id, projectPath: ThreadMessage.globalThread) == [])
            #expect(await recorder.waitFor { messages in messages.contains { $0.threadValue?.id == id && $0.threadValue?.started != nil } })
            #expect(try await h.service.globalState().first { $0.id == id }?.started?.sessionId == "s-1")
            #expect(await h.service.recordControl(id, projectPath: ThreadMessage.globalThread)
                == [.error(SupervisorService.alreadyControlled)])
        }
    }

    @Test func aStoreFailureIsLogged() async throws {
        try await withService { h in
            try h.store.rawDatabase.execute("DROP TABLE supervisor_messages")
            #expect(await h.service.recordControl(UUID(), projectPath: h.path) == [.error("store failure")])
            #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: recording a session control failed") })
        }
    }

    @Test func theEngineRoutesItAndItTravels() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.recordProposalControl(messageId: UUID(), projectPath: h.projectPath))
                == [.error("supervisor not available")])
        }
        let id = UUID()
        let message = ClientMessage.recordProposalControl(messageId: id, projectPath: "/p")
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        let subject = message.errorSubject
        #expect(subject.request == "recordProposalControl" && subject.path == "/p" && subject.itemId == id.uuidString)
    }
}
