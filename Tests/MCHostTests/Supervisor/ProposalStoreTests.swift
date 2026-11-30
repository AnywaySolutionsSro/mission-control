import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A5: proposal records in the host's store. Only the host writes them; a state is settled once.
@Suite struct ProposalStoreTests {
    static let at = Date(timeIntervalSince1970: 1_800_000_000)
    static let draft = PlanDraft(
        goalId: nil, goalTitle: "Ship it", projectPath: "/p/demo", steps: [DraftStep(title: "Plan", workflow: .plan)],
        baseRevision: nil)

    static func proposal(_ action: ThreadAction = .savePlan(draft), id: UUID = UUID()) -> SupervisorProposal {
        SupervisorProposal(id: id, messageId: UUID(), action: action, state: .open)
    }

    func store() throws -> (ProposalStore, Store) {
        let raw = try Store(path: ":memory:")
        return (ProposalStore(store: raw), raw)
    }

    @Test func aRecordReadsBackAsStoredAndSettlesOnce() throws {
        let (proposals, _) = try store()
        let proposal = Self.proposal()
        try proposals.insert(proposal, thread: "/p/demo", at: Self.at)
        #expect(try proposals.record(proposal.id) == ProposalStore.Record(proposal: proposal, thread: "/p/demo"))
        #expect(try proposals.record(UUID()) == nil)

        let done = try proposals.settle(proposal.id, to: .done, doneBy: .user, at: Self.at)
        #expect(done?.proposal == proposal.with(state: .done, doneBy: .user))
        // Settled: no second change, whatever it asks for.
        #expect(try proposals.settle(proposal.id, to: .dismissed, doneBy: nil, at: Self.at) == nil)
        #expect(try proposals.settle(UUID(), to: .stale, doneBy: nil, at: Self.at) == nil)
        #expect(try proposals.record(proposal.id)?.proposal.state == .done)
        #expect(try proposals.open().isEmpty)

        let grant = Self.proposal()
        try proposals.insert(grant, thread: "/p/demo", at: Self.at)
        let byGrant = try proposals.settle(grant.id, to: .done, doneBy: .grant(Self.draftGrant), at: Self.at)
        #expect(byGrant?.proposal.doneBy == .grant(Self.draftGrant))
    }

    static let draftGrant = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!

    @Test func onlyAnOpenKnownProposalWithinItsSizeIsStored() throws {
        let (proposals, _) = try store()
        #expect(throws: StoreError.self) { try proposals.insert(Self.proposal(.unknown), thread: "/p", at: Self.at) }
        #expect(throws: StoreError.self) {
            try proposals.insert(Self.proposal().with(state: .done), thread: "/p", at: Self.at)
        }
        let prompt = String(repeating: "\u{1}", count: BoardLimits.promptBytes)
        let briefs = (0..<4).map { index in
            SessionBrief(
                title: "B\(index)", prompt: prompt, workflow: .free, agent: nil, model: nil, effort: nil, mode: .plan,
                isolation: .sameCheckout, stepId: nil)!
        }
        // Six bytes of escaping a byte: over the cap, refused before anything is written.
        #expect(throws: StoreError.self) { try proposals.insert(Self.proposal(.startBriefs(briefs)), thread: "/p", at: Self.at) }
        #expect(try proposals.open().isEmpty)
    }

    @Test func aThreadsLatestRecordsComeOldestFirstAndOpenOnesAcrossThreads() throws {
        let (proposals, _) = try store()
        let first = Self.proposal(), second = Self.proposal(), other = Self.proposal()
        try proposals.insert(first, thread: "/p/a", at: Self.at)
        try proposals.insert(second, thread: "/p/a", at: Self.at.addingTimeInterval(1))
        try proposals.insert(other, thread: "/p/b", at: Self.at.addingTimeInterval(2))
        #expect(try proposals.latest(thread: "/p/a", limit: 10).map(\.proposal.id) == [first.id, second.id])
        #expect(try proposals.latest(thread: "/p/a", limit: 1).map(\.proposal.id) == [second.id])
        #expect(try proposals.latest(thread: "/p/a", limit: -3).isEmpty)
        #expect(try proposals.open().map(\.proposal.id) == [other.id, second.id, first.id])
    }

    @Test func aBriefStartsOnce() throws {
        let (proposals, _) = try store()
        let id = UUID()
        #expect(try proposals.starts(id).isEmpty)
        // A start is claimed once; a claim without a session records nothing yet.
        #expect(try proposals.claim(id, brief: 0, at: Self.at))
        #expect(try !proposals.claim(id, brief: 0, at: Self.at))
        #expect(try !proposals.recordStart(id, brief: 1, sessionId: "s-0"))
        #expect(try proposals.recordStart(id, brief: 0, sessionId: "s-1"))
        #expect(try !proposals.recordStart(id, brief: 0, sessionId: "s-2"))
        #expect(try proposals.claim(id, brief: 2, at: Self.at))
        #expect(try proposals.starts(id) == [0, 2])
        #expect(try proposals.started(id) == [0])
        // A released claim can be claimed again; a recorded start cannot be released.
        try proposals.release(id, brief: 2)
        try proposals.release(id, brief: 0)
        #expect(try proposals.starts(id) == [0])
        #expect(try proposals.claim(id, brief: 2, at: Self.at))
    }

    @Test func rowsThatDoNotReadAreLeftOut() throws {
        let (proposals, raw) = try store()
        let good = Self.proposal()
        try proposals.insert(good, thread: "/p", at: Self.at)
        let action = String(decoding: try JSONEncoder().encode(ThreadAction.savePlan(Self.draft)), as: UTF8.self)
        let rows: [[SQLValue]] = [
            [.text("not-a-uuid"), .text(UUID().uuidString), .text("/p"), .text(action), .text("open"), .null],
            [.text(UUID().uuidString), .text("nope"), .text("/p"), .text(action), .text("open"), .null],
            [.text(UUID().uuidString), .text(UUID().uuidString), .text(String(repeating: "p", count: 5_000)), .text(action),
             .text("open"), .null],
            [.text(UUID().uuidString), .text(UUID().uuidString), .text("/p"), .text("{broken"), .text("open"), .null],
            [.text(UUID().uuidString), .text(UUID().uuidString), .text("/p"), .text(action), .text("done"), .text(#"{"robot":{}}"#)],
            [.text(UUID().uuidString), .text(UUID().uuidString), .text("/p"),
             .text(String(repeating: " ", count: ProposalStore.maxActionBytes) + action), .text("open"), .null],
        ]
        for row in rows {
            try raw.rawDatabase.execute(
                "INSERT INTO supervisor_proposals VALUES (?, ?, ?, ?, ?, ?, 1, 1)", row)
        }
        #expect(try proposals.latest(thread: "/p", limit: 50).map(\.proposal) == [good])

        // A state or an action this version does not know reads as stale.
        let newer = UUID(), unknown = UUID()
        try raw.rawDatabase.execute(
            "INSERT INTO supervisor_proposals VALUES (?, ?, '/q', ?, 'archived', NULL, 2, 2)",
            [.text(newer.uuidString), .text(UUID().uuidString), .text(action)])
        try raw.rawDatabase.execute(
            "INSERT INTO supervisor_proposals VALUES (?, ?, '/q', ?, 'open', NULL, 3, 3)",
            [.text(unknown.uuidString), .text(UUID().uuidString), .text(#"{"launchRocket":{}}"#)])
        #expect(try proposals.record(newer)?.proposal.state == .stale)
        #expect(try proposals.record(unknown)?.proposal.action == .unknown)
        #expect(try proposals.record(unknown)?.proposal.state == .stale)
    }

    @Test func noIdsReadNoRecordsAndAStartWhoseRowDoesNotReadIsLeftOut() throws {
        let (proposals, raw) = try store()
        #expect(try proposals.records(ids: []).isEmpty)
        #expect(try proposals.records(messages: []).isEmpty)
        let brief = SessionBrief(
            title: "B", prompt: "Do it", workflow: .free, agent: nil, model: nil, effort: nil, mode: .plan, isolation: .worktree,
            stepId: nil)!
        let (good, long, broken) = (Self.proposal(.startBrief(brief)), Self.proposal(.startBrief(brief)), Self.proposal(.startBrief(brief)))
        for (proposal, session) in [(good, "s-good"), (long, "s-long"), (broken, "s-broken")] {
            try proposals.insert(proposal, thread: "/p/demo", at: Self.at)
            #expect(try proposals.claim(proposal.id, brief: 0, at: Self.at))
            #expect(try proposals.recordStart(proposal.id, brief: 0, sessionId: session))
        }
        // A session id longer than any the host makes, and a record whose actor does not read.
        try raw.rawDatabase.execute(
            "UPDATE supervisor_brief_starts SET session_id = ? WHERE proposal_id = ?",
            [.text(String(repeating: "x", count: ProposalStore.maxSessionIdBytes + 1)), .text(long.id.uuidString)])
        try raw.rawDatabase.execute("UPDATE supervisor_proposals SET done_by = 'nonsense' WHERE id = ?", [.text(broken.id.uuidString)])
        #expect(try proposals.startedBriefs(thread: nil).map(\.sessionId) == ["s-good"])
    }

    /// The sessions a grant acted on: its replies and controls, never a user's, never another
    /// action, and never a session id longer than any the host makes.
    @Test func aGrantActedOnlyOnTheSessionsItMessagedOrControlledWithinTheIdBound() throws {
        let (proposals, _) = try store()
        let grant = UUID()
        let long = String(repeating: "x", count: ProposalStore.maxSessionIdBytes + 1)
        let records: [(ThreadAction, SupervisorProposal.Actor)] = [
            (.replyToSession(sessionId: "s-reply", text: "Carry on"), .grant(grant)),
            (.sessionControl(sessionId: "s-control", control: .interrupt, reason: "Stuck"), .grant(grant)),
            (.replyToSession(sessionId: long, text: "Carry on"), .grant(grant)),
            (.replyToSession(sessionId: "s-user", text: "Carry on"), .user),
            (.savePlan(Self.draft), .grant(grant)),
        ]
        for (n, (action, actor)) in records.enumerated() {
            let proposal = Self.proposal(action)
            try proposals.insert(proposal, thread: "/p/demo", at: Self.at.addingTimeInterval(Double(n)))
            #expect(try proposals.settle(proposal.id, to: .done, doneBy: actor, at: Self.at) != nil)
        }
        #expect(try proposals.grantActedSessions() == ["s-control", "s-reply"])
        #expect(ProposalStore.session(of: .savePlan(Self.draft)) == nil)
    }


    @Test func aRevisionOverItsSizeIsRefusedBeforeAnythingIsWritten() throws {
        let (proposals, _) = try store()
        let prompt = String(repeating: "\u{1}", count: BoardLimits.promptBytes)
        let brief = try #require(SessionBrief(
            title: "B", prompt: prompt, workflow: .free, agent: nil, model: nil, effort: nil, mode: .plan, isolation: .worktree,
            stepId: nil))
        let proposal = Self.proposal(.startBrief(brief))
        #expect(throws: StoreError.self) { try proposals.addRevision(proposal.id, brief: 0, brief, at: Self.at) }
    }

}
