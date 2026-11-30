import Foundation
import MCProtocol
import Testing
@testable import MCHost

private struct OtherFailure: Error {}

/// The engine's answers when what a request needs is missing or fails in a way no agent
/// says: a store that cannot be read, no supervisor, no live agent, an error of another kind.
@Suite(.timeLimit(.minutes(1)))
struct EngineRefusalTests {
    @Test func aSessionRequestSaysWhyItsBodyFailed() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let session = try h.addSession(status: .idle)
        #expect(await h.engine.withSession(session.id) { _ in throw OtherFailure() } == [.error("tmux failed")])
        #expect(await h.engine.withSession(session.id) { _ in throw HostEngine.StoreFailure() } == [.error(HostErrorText.storeFailure)])
        #expect(await h.engine.withSettledSession(session.id) { _ in throw OtherFailure() } == [.error(HostErrorText.storeFailure)])
        try h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        #expect(await h.engine.withSession(session.id) { _ in Issue.record("no body without a session") } == [.error(HostErrorText.storeFailure)])
    }

    @Test func anInterruptOfASessionWithoutAnAgentDoesNothing() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let session = try h.addSession(status: .working)
        try h.store.insert(DecisionRecord(
            id: UUID(), sessionId: session.id, requestId: "r-1", toolName: "Bash", headline: "h", detail: "ls", status: .pending,
            decidedBy: nil, reason: nil, createdAt: h.clock.now, decidedAt: nil))
        try await h.engine.interruptTurn(of: session)
        // Nothing to interrupt, and nothing it had pending is let go of here.
        #expect(await h.pendingDecisions().count == 1)
        #expect(h.recorder.transports.isEmpty)
    }

    @Test func aBriefsStoredContentNeedsAProposalAndASupervisor() async throws {
        let h = try EngineHarness()
        defer { h.cleanup() }
        let unnamed = StartOrigin(messageId: UUID(), ideaId: nil)
        #expect(await h.engine.storedBriefStart(unnamed).refusedReason == SupervisorService.unknownProposal)
        #expect(await h.engine.storedBriefStart(StartOrigin(proposal: UUID(), brief: 0)).refusedReason == HostEngine.noSupervisor)
    }

    @Test func aBriefStartWithoutAnIndexIsProvedForItsFirstBrief() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor, origin) = try await SupervisorProposalServiceTests.engineWithBrief(harness)
        let id = try #require(origin.proposalId)
        let brief = try #require(try supervisor.storedBrief(id, index: 0))
        let statement = try await engine.presenceStatement(for: .startSession(
            projectPath: harness.projectPath, prompt: brief.prompt, origin: StartOrigin(proposal: id)))
        #expect(statement?.0 == .startBrief(proposalId: id, brief: 0, content: brief))
    }

    @Test func aBatchStartWithoutABriefIndexIsSpentAsRowZero() {
        let origin = StartOrigin(proposal: UUID(), batch: [0, 1])
        #expect(HostEngine.proofUse(.startSession(projectPath: "/p", prompt: "x", origin: origin)) == "brief 0")
    }

    @Test func onlyAnErrorOrAFailureGivesAProposedControlBack() async throws {
        #expect(HostEngine.isRefusal(.error("no")))
        #expect(!HostEngine.isRefusal(.lingeringSessions([])))
        let h = try EngineHarness()
        defer { h.cleanup() }
        #expect(await h.engine.runProposedReply(UUID(), projectPath: h.projectPath, shownText: "hi", client: nil)
            == [.error("supervisor not available")])
    }
}

extension Result where Failure == ToolRefusal {
    /// The reason of a refusal; nil for a success.
    var refusedReason: String? {
        guard case .failure(let refusal) = self else { return nil }
        return refusal.reason
    }
}
