import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// A click and a grant racing for the same card: exactly one acts, the proposal is labelled by
/// the one that won the claim, and the loser is refused and sends nothing.
@Suite(.timeLimit(.minutes(1))) struct GrantRaceTests {
    static let sessions = SupervisorGrantServiceTests.sessions
    static let messages = SupervisorGrantServiceTests.messages

    /// A stored card for `action` that no grant has acted on, and its would-be record.
    func card(_ rig: GrantRig, _ action: ThreadAction) async throws -> (ThreadMessage, ProposalStore.Record) {
        let message = try await rig.propose(action)
        let proposal = try rig.record(of: message) ?? SupervisorProposal(id: UUID(), messageId: message.id, action: action, state: .open)
        return (message, ProposalStore.Record(proposal: proposal, thread: rig.path))
    }

    func sends(_ rig: GrantRig) -> [ClientMessage] {
        rig.sent.filter { if case .sendText = $0 { true } else { false } }
    }

    // MARK: A proposed message

    @Test func aClickThatClaimsFirstKeepsTheGrantFromSendingTheMessage() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await SupervisorGrantServiceTests().ownSession(rig)
            let (message, record) = try await card(rig, .replyToSession(sessionId: own, text: "Carry on"))
            #expect(await rig.service.claimReply(message.id, projectPath: rig.path, shownText: "Carry on").map(\.sessionId) == .success(own))
            try await rig.give(Self.messages)
            #expect(await GrantExecutor.perform(record, in: rig.service) == .card(SupervisorService.replyAlreadySent))
            #expect(sends(rig).isEmpty)
            #expect(try rig.record(of: message) == nil)
            // A second click is refused too.
            #expect(await rig.service.claimReply(message.id, projectPath: rig.path, shownText: "Carry on").failureReason
                == SupervisorService.replyAlreadySent)
        }
    }

    @Test func aGrantThatClaimsFirstKeepsAClickFromSendingTheMessage() async throws {
        try await withGrantRig { rig in
            let (own, _) = try await SupervisorGrantServiceTests().ownSession(rig)
            let grant = try await rig.give(Self.messages)
            // The user clicks while the grant's request is on its way: the click is refused.
            let clicks = SupervisorLogs.Box<[String?]>([])
            let (service, path) = (rig.service, rig.path)
            rig.during.withLock { $0 = { request in
                guard case .sendText = request, let message = try? SupervisorStore(store: rig.store).thread(projectPath: path).last else { return }
                let result = await service.claimReply(message.id, projectPath: path, shownText: "Carry on")
                clicks.withLock { $0.append(result.failureReason) }
            } }
            let message = try await rig.propose(.replyToSession(sessionId: own, text: "Carry on"))
            #expect(clicks.withLock { $0 } == [SupervisorService.replyAlreadySent])
            #expect(sends(rig) == [.sendText(sessionId: own, text: "Carry on")])
            #expect(try rig.record(of: message)?.doneBy == .grant(grant.id))
            #expect(HostErrorCode(hostText: SupervisorService.replyAlreadySent) == .refused)
        }
    }

    @Test func aClickSendsOnlyTheTextItShowedAndOnlyAProposedMessage() async throws {
        try await withGrantRig { rig in
            let message = try await rig.propose(.replyToSession(sessionId: "s-1", text: "Carry on"))
            #expect(await rig.service.claimReply(message.id, projectPath: rig.path, shownText: "Carry on!").failureReason
                == SupervisorService.replyChanged)
            let other = try await rig.propose(.startBrief(rig.brief()))
            #expect(await rig.service.claimReply(other.id, projectPath: rig.path, shownText: "x").failureReason == SupervisorService.unknownReply)
            #expect(await rig.service.claimReply(message.id, projectPath: ThreadMessage.globalThread, shownText: "Carry on").failureReason
                == SupervisorService.unknownReply)
            // Given back, it can be sent again.
            #expect(await rig.service.claimReply(message.id, projectPath: rig.path, shownText: "Carry on").map(\.text) == .success("Carry on"))
            await rig.service.releaseReply(message.id, projectPath: rig.path)
            #expect(await rig.service.claimReply(message.id, projectPath: rig.path, shownText: "Carry on").map(\.text) == .success("Carry on"))
            try rig.store.rawDatabase.execute("DROP TABLE supervisor_proposal_starts")
            await rig.service.releaseReply(message.id, projectPath: rig.path)
            #expect(rig.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: releasing a proposed message failed") })
            #expect(await rig.service.claimReply(message.id, projectPath: rig.path, shownText: "Carry on").failureReason
                == HostErrorText.storeFailure)
        }
    }

    // MARK: A brief's start

    @Test func aClickThatStartsABriefFirstIsTheStartAndTheLabel() async throws {
        try await withGrantRig { rig in
            let (message, record) = try await card(rig, .startBrief(rig.brief()))
            let origin = StartOrigin(proposal: record.proposal.id)
            #expect(await rig.service.startRefusal(origin, projectPath: rig.path) == nil)
            try await rig.give(Self.sessions)
            #expect(await GrantExecutor.perform(record, in: rig.service) == .card(SupervisorService.alreadyStarted))
            #expect(rig.sent.isEmpty)
            await rig.service.recordStart(origin, sessionId: "s-user", projectPath: rig.path)
            #expect(try rig.record(of: message)?.doneBy == .user)
            #expect(try rig.audit().allSatisfy { $0.kind != .used })
        }
    }

    @Test func aGrantThatStartsABriefFirstIsTheStartAndTheLabel() async throws {
        try await withGrantRig { rig in
            let grant = try await rig.give(Self.sessions)
            let clicks = SupervisorLogs.Box<[String?]>([])
            let (service, path) = (rig.service, rig.path)
            rig.during.withLock { $0 = { request in
                guard case .startSession(_, _, _, _, _, _, _, _, let origin?, _) = request else { return }
                // A click, and a start naming some other grant, while the grant's start is on its way.
                let click = await service.startRefusal(origin, projectPath: path)
                let stranger = await service.startRefusal(origin, projectPath: path, grant: UUID())
                clicks.withLock { $0 += [click, stranger] }
            } }
            let message = try await rig.propose(.startBrief(rig.brief()))
            #expect(clicks.withLock { $0 } == [SupervisorService.alreadyStarted, SupervisorService.alreadyStarted])
            #expect(try rig.record(of: message)?.doneBy == .grant(grant.id))
            #expect(await rig.service.grantsState().sessions == ["s-grant-1"])
            // The grant's claim was used once: it cannot start the brief again.
            let id = try #require(try rig.record(of: message)?.id)
            #expect(await rig.service.startRefusal(StartOrigin(proposal: id), projectPath: path, grant: grant.id) != nil)
        }
    }

    @Test func aGrantsStartTheEngineRefusesGivesItsClaimBack() async throws {
        try await withGrantRig { rig in
            try await rig.give(Self.sessions)
            rig.startAnswer.withLock { $0 = [.error(HostErrorText.unknownProject)] }
            let message = try await rig.propose(.startBrief(rig.brief()))
            let record = try #require(try rig.record(of: message))
            #expect(record.state == .open)
            // The card is the user's again.
            #expect(await rig.service.startRefusal(StartOrigin(proposal: record.id), projectPath: rig.path) == nil)
        }
    }

    @Test func aStartClaimThatCannotBeWrittenLeavesTheCard() async throws {
        try await withGrantRig { rig in
            let (_, record) = try await card(rig, .startBrief(rig.brief()))
            try await rig.give(Self.sessions)
            try rig.store.rawDatabase.execute(
                "CREATE TRIGGER no_claim BEFORE INSERT ON supervisor_brief_starts BEGIN SELECT RAISE(ABORT, 'full'); END")
            #expect(await GrantExecutor.perform(record, in: rig.service) == .card(HostErrorText.storeFailure))
            try rig.store.rawDatabase.execute("DROP TRIGGER no_claim")
            _ = await rig.service.handle(.dismissProposalRecord(id: record.proposal.id), client: nil)
            #expect(await GrantExecutor.perform(record, in: rig.service) == .card(SupervisorService.proposalDone))
            #expect(rig.sent.isEmpty)
        }
    }
}
