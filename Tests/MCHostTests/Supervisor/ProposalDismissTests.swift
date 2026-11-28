import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// A thread's "Proposed session" card can be dismissed: the host records it like a start
/// (no session), so the proposal is never startable again on any client.
@Suite struct ProposalDismissTests {
    @Test func aDismissalIsRecordedPushedAndRefusesAStart() async throws {
        try await withService { h in
            let ledger = SupervisorStore(store: h.store)
            let (proposal, user, started) = (UUID(), UUID(), UUID())
            try ledger.insert(ProposalStartTests.proposal(proposal, path: h.path, idea: nil), runId: nil)
            try ledger.insert(ProposalStartTests.proposal(user, path: h.path, idea: nil, role: .user), runId: nil)
            try ledger.insert(ProposalStartTests.proposal(started, path: h.path, idea: nil), runId: nil)
            try ledger.recordStart(started, kind: .message, projectPath: h.path, sessionId: "s-1", at: ProposalStartTests.at)
            let (recorder, _) = await h.open()
            defer { recorder.stop() }

            #expect(await h.service.handle(.dismissProposal(messageId: proposal, projectPath: h.path), client: nil) == [])
            #expect(await recorder.waitFor { messages in
                messages.contains { $0.threadValue?.id == proposal && $0.threadValue?.started?.dismissed == true }
            })
            let stored = try #require(try ledger.message(id: proposal, projectPath: h.path)?.started)
            #expect(stored.dismissed == true && stored.sessionId.isEmpty)
            #expect(await h.service.startRefusal(StartOrigin(messageId: proposal, ideaId: nil), projectPath: h.path)
                == SupervisorService.alreadyStarted)
            // Once is enough; a started one, a user's message and an unknown id are refused.
            #expect(await h.service.dismissProposal(proposal, projectPath: h.path) == [.error(SupervisorService.alreadyStarted)])
            #expect(await h.service.dismissProposal(started, projectPath: h.path) == [.error(SupervisorService.alreadyStarted)])
            #expect(await h.service.dismissProposal(user, projectPath: h.path) == [.error("unknown proposal")])
            #expect(await h.service.dismissProposal(UUID(), projectPath: h.path) == [.error("unknown proposal")])
            #expect(await h.service.dismissProposal(proposal, projectPath: "/elsewhere") == [.error("unknown proposal")])
        }
    }

    @Test func aStoreFailureIsLogged() async throws {
        try await withService { h in
            try h.store.rawDatabase.execute("DROP TABLE supervisor_messages")
            #expect(await h.service.dismissProposal(UUID(), projectPath: h.path) == [.error("store failure")])
            #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: dismissing a proposal failed") })
        }
    }

    @Test func theEngineRoutesADismissalToTheSupervisor() async throws {
        try await withHarness { h in
            #expect(await h.engine.handle(.dismissProposal(messageId: UUID(), projectPath: h.projectPath))
                == [.error("supervisor not available")])
        }
    }

    @Test func aDismissalTravelsAndAnOlderPeerReadsIt() throws {
        let dismissal = ProposalStart.dismissal(at: ProposalStartTests.at)
        #expect(try LineCodec.decode(ProposalStart.self, from: LineCodec.encode(dismissal)) == dismissal)
        let message = ClientMessage.dismissProposal(messageId: UUID(), projectPath: "/p")
        #expect(try LineCodec.decode(ClientMessage.self, from: LineCodec.encode(message)) == message)
        let old = Data(#"{"sessionId":"s","at":0}"#.utf8)
        #expect(try JSONDecoder().decode(ProposalStart.self, from: old).dismissed == nil)
    }
}
