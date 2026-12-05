import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// ZF2: the Supervisor's history is kept within bounds (Z3 M7, M8), and the claims a stopped
/// host left are swept at the start (Z3 M1).
@Suite struct SupervisorRetentionTests {
    let store: Store
    let ledger: SupervisorStore
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let day: TimeInterval = 24 * 3_600

    init() throws {
        store = try Store(path: ":memory:")
        ledger = SupervisorStore(store: store)
    }

    func count(_ table: String, _ condition: String = "1") throws -> Int {
        try store.rawDatabase.query("SELECT count(*) FROM \(table) WHERE \(condition)") { Int($0.int(0)) }.first ?? -1
    }

    func message(_ path: String, at: Date, action: ThreadAction? = nil) throws -> UUID {
        let id = UUID()
        try ledger.insert(
            ThreadMessage(id: id, projectPath: path, role: .supervisor, body: "b", at: at, ideaId: nil, action: action), runId: nil)
        return id
    }

    @Test func oldMessagesBeyondAThreadsNewestGoWithTheirActions() throws {
        let old = now.addingTimeInterval(-SupervisorStore.maxHistoryAge - day)
        // One thread past its limit with old messages, one short thread of old messages only.
        for n in 0..<(SupervisorStore.threadLimit + 5) {
            _ = try message("/a", at: old.addingTimeInterval(Double(n)), action: .startSession(ideaId: nil, prompt: "p"))
        }
        let fresh = try message("/a", at: now, action: .startSession(ideaId: nil, prompt: "p"))
        let short = try message("/b", at: old)
        try ledger.pruneHistory(now: now)
        #expect(try count("supervisor_messages", "project_path = '/a'") == SupervisorStore.threadLimit)
        #expect(try count("supervisor_message_actions") == SupervisorStore.threadLimit)
        #expect(try ledger.thread(projectPath: "/a").last?.id == fresh)
        // A thread within its limit keeps every message, however old.
        #expect(try ledger.thread(projectPath: "/b").map(\.id) == [short])
    }

    @Test func summariesIdeasAndProposalsAreKeptWithinTheirBounds() throws {
        for n in 0..<(SupervisorStore.keptSummaries + 3) {
            try ledger.insert(
                ProjectSummary(projectPath: "/a", generatedAt: now.addingTimeInterval(Double(n)), headSha: nil, body: "s\(n)"), runId: UUID())
        }
        let old = now.addingTimeInterval(-SupervisorStore.maxHistoryAge - day)
        let dismissed = SupervisorIdea(
            id: UUID(), projectPath: "/a", kind: .idea, title: "t", rationale: "r", proposedPrompt: nil, businessLogic: false,
            status: .new, createdAt: old)
        try ledger.insert(dismissed, runId: UUID())
        try ledger.setStatus(.dismissed, of: dismissed.id, reason: nil, at: old)
        let kept = SupervisorIdea(
            id: UUID(), projectPath: "/a", kind: .idea, title: "u", rationale: "r", proposedPrompt: nil, businessLogic: false,
            status: .new, createdAt: old)
        try ledger.insert(kept, runId: UUID())
        // An open record a month old turns stale; a settled one half a year old goes.
        let proposals = ProposalStore(store: store)
        let open = SupervisorProposal(id: UUID(), messageId: UUID(), action: .retireNote(noteId: UUID(), reason: "r", replacement: nil), state: .open)
        try proposals.insert(open, thread: "/a", at: now.addingTimeInterval(-SupervisorStore.maxOpenAge - day))
        _ = try proposals.addRevision(open.id, brief: 0, SessionBrief(
            title: "t", prompt: "p", workflow: .implement, agent: .claude, model: nil, effort: nil, mode: .plan,
            isolation: .worktree, stepId: nil)!, at: now)
        let settled = SupervisorProposal(id: UUID(), messageId: UUID(), action: .retireNote(noteId: UUID(), reason: "r", replacement: nil), state: .open)
        try proposals.insert(settled, thread: "/a", at: old)
        _ = try proposals.settle(settled.id, to: .dismissed, doneBy: nil, at: old)
        let young = SupervisorProposal(id: UUID(), messageId: UUID(), action: .retireNote(noteId: UUID(), reason: "r", replacement: nil), state: .open)
        try proposals.insert(young, thread: "/a", at: now)
        try ledger.pruneHistory(now: now)
        #expect(try count("supervisor_summaries") == SupervisorStore.keptSummaries)
        #expect(try ledger.latestSummary(projectPath: "/a")?.body == "s\(SupervisorStore.keptSummaries + 2)")
        #expect(try ledger.allIdeas(projectPath: "/a").map(\.idea.id) == [kept.id])
        #expect(try proposals.record(open.id)?.proposal.state == .stale)
        #expect(try proposals.revision(open.id, brief: 0, 1) == nil)
        #expect(try proposals.record(settled.id) == nil)
        #expect(try proposals.record(young.id)?.proposal.state == .open)
    }

    @Test func theServiceSweepsOnceADay() async throws {
        let h = try ServiceHarness(store: store)
        defer { h.cleanup() }
        let first = try #require(await h.service.lastHistoryPrune)
        h.clock.advance(by: day / 2)
        await h.service.pruneHistoryIfDue()
        #expect(await h.service.lastHistoryPrune == first)
        h.clock.advance(by: day)
        await h.service.initiativeTick()
        #expect(await h.service.lastHistoryPrune == h.clock.now)
        // A store that cannot be swept is logged and tried again on the next tick.
        try store.rawDatabase.execute("DROP TABLE supervisor_summaries")
        h.clock.advance(by: day * 2)
        await h.service.pruneHistoryIfDue()
        #expect(await h.service.lastHistoryPrune != h.clock.now)
        #expect(h.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: cannot prune the history") })
        // At the start too: logged, and the service still starts.
        let again = try ServiceHarness(store: store)
        defer { again.cleanup() }
        #expect(await again.service.lastHistoryPrune == nil)
        #expect(again.logs.withLock { $0 }.contains { $0.hasPrefix("supervisor: cannot prune the history") })
    }

    @Test func readsAreBounded() throws {
        for n in 0..<(SupervisorStore.maxIdeasRead + 2) {
            try ledger.insert(SupervisorIdea(
                id: UUID(), projectPath: "/a", kind: .idea, title: "t\(n)", rationale: "r", proposedPrompt: nil,
                businessLogic: false, status: .new, createdAt: now.addingTimeInterval(Double(n))), runId: UUID())
        }
        #expect(try ledger.allIdeas(projectPath: "/a").count == SupervisorStore.maxIdeasRead)
        #expect(try ledger.openIdeas(projectPath: "/a").first?.title == "t\(SupervisorStore.maxIdeasRead + 1)")
        try store.rawDatabase.execute(
            """
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ?)
            INSERT INTO supervisor_proposal_starts SELECT lower(hex(randomblob(16))), 'message', '/a', 's', i FROM n
            """, [.int(Int64(SupervisorStore.maxStartsRead + 3))])
        let newest = UUID()
        try ledger.recordStart(newest, kind: .message, projectPath: "/a", sessionId: "s-new", at: now)
        let starts = try ledger.starts(projectPath: "/a")
        #expect(starts[newest]?.sessionId == "s-new")
        #expect(try count("supervisor_proposal_starts") > SupervisorStore.maxStartsRead)
    }

    /// Z3 M1: a claim with no session at the start was left by a stopped host. Its open record
    /// turns stale (its agent may have started), the claim is released, and a recorded start stays.
    @Test func claimsLeftByAStoppedHostAreSweptAtTheStart() async throws {
        let proposals = ProposalStore(store: store)
        let brief = SessionBrief(
            title: "t", prompt: "p", workflow: .implement, agent: .claude, model: nil, effort: nil, mode: .plan,
            isolation: .worktree, stepId: nil)!
        let left = SupervisorProposal(id: UUID(), messageId: UUID(), action: .startBrief(brief), state: .open)
        let started = SupervisorProposal(id: UUID(), messageId: UUID(), action: .startBrief(brief), state: .open)
        for record in [left, started] {
            try proposals.insert(record, thread: "/a", at: now)
            #expect(try proposals.claim(record.id, brief: 0, at: now))
        }
        #expect(try proposals.recordStart(started.id, brief: 0, sessionId: "s-1"))
        let h = try ServiceHarness(store: store)
        defer { h.cleanup() }
        #expect(try proposals.record(left.id)?.proposal.state == .stale)
        #expect(try proposals.starts(left.id).isEmpty)
        #expect(try proposals.record(started.id)?.proposal.state == .open)
        #expect(try proposals.started(started.id) == [0])
        #expect(h.logs.withLock { $0 }.contains { $0.contains("1 proposal start(s) left by a stopped host") })
        // Nothing left: the next start sweeps nothing and logs nothing.
        #expect(try proposals.sweepLeftClaims(at: now).isEmpty)
    }
}
