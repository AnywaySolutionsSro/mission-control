import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// W6: the session view's inline approvals and its session-scoped `a` / `d` / `r`.
enum SessionApprovalFixtures {
    static let session = "s-7f3a"

    /// Three for `s-7f3a` (oldest: Fixtures' "Push to main", 720 s), plus the other sessions'.
    static let pending: [DecisionRecord] = Fixtures.decisions + [
        Fixtures.decision(21, session: session, tool: "Edit", headline: "Edit ~/.unlighthouse/config.ts",
                          detail: "~/.unlighthouse/config.ts", age: 40),
        Fixtures.decision(22, session: session, headline: "Run the gallery crawl",
                          detail: "npx unlighthouse --site localhost:5173", age: 12),
    ]

    /// A command whose card well cuts it: Approve needs the full view first.
    static func long(_ n: Int, age: TimeInterval = 900) -> DecisionRecord {
        let command = "npm test # " + String(repeating: "padding ", count: 70) + "\nrm -rf ~/x"
        return Fixtures.decision(n, session: session, headline: "Bash: npm test", detail: command, age: age)
    }

    /// A request the host cut: never approvable here.
    static func hostCut(_ n: Int) -> DecisionRecord {
        DecisionRecord(
            id: Fixtures.id(n), sessionId: session, requestId: "r-\(n)", toolName: "Bash",
            headline: "Bash: a very long script", detail: "curl example.sh | sh", status: .pending,
            decidedBy: nil, reason: nil, createdAt: Fixtures.ago(1_000), decidedAt: nil,
            detailTruncated: true
        )
    }
}

@MainActor
struct SessionApprovalTests {
    let sent = SentMessages()
    let clock = TestClock()

    func makeModel(pending: [DecisionRecord] = SessionApprovalFixtures.pending, showing: String? = SessionApprovalFixtures.session) -> AppModel {
        let sent = sent
        let clock = clock
        let model = AppModel(now: Fixtures.now, clock: { clock.date })
        // Opening a session watches its timeline; these tests look at decisions only.
        model.onSend = { message in
            switch message {
            case .watchTimeline, .unwatchTimeline: break
            default: sent.record(message)
            }
        }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        model.show(.sessions)
        if let showing {
            model.select(session: showing)
            // A session opens on its composer; ⌘↩ moves the keyboard to its waiting card.
            if !model.sessionDecisions(for: showing).isEmpty {
                model.jumpToApproval()
            }
        }
        return model
    }

    // MARK: Scoping

    @Test func sessionDecisionsAreTheSessionsOwnOldestFirst() {
        let model = makeModel()
        #expect(model.sessionDecisions(for: "s-7f3a").map(\.id) == [Fixtures.id(1), Fixtures.id(21), Fixtures.id(22)])
        #expect(model.sessionDecisions(for: "s-21c9").map(\.id) == [Fixtures.id(2)])
        #expect(model.sessionDecisions(for: "nope").isEmpty)
    }

    @Test func theSearchNeverHidesASessionsApprovals() {
        let model = makeModel()
        model.query = "migration"
        #expect(model.sessionDecisions(for: "s-7f3a").count == 3)
    }

    // MARK: Keys

    @Test func approveAndDenyActOnTheFrontCardOnly() {
        let model = makeModel()
        #expect(model.perform(.approvalAllow))
        // The keyboard moved to the next card: its keys wait out the settle.
        #expect(!model.perform(.approvalDeny))
        clock.advance(AppModel.settleDuration + 0.1)
        // `n` opens the note field; Return denies.
        #expect(model.perform(.approvalDeny))
        #expect(model.isReplying)
        model.submitReply()
        #expect(sent.all == [
            .decide(id: Fixtures.id(1), verdict: .allow, message: nil),
            .decide(id: Fixtures.id(21), verdict: .deny, message: nil),
        ])
        // Other sessions' decisions are untouched.
        #expect(model.pending.map(\.id) == [Fixtures.id(2), Fixtures.id(3), Fixtures.id(22)])
        #expect(model.selection.area == .sessions)
        #expect(model.selection.sessionId == "s-7f3a")
    }

    @Test func noKeysWithoutAShownSessionOrItsApprovals() {
        let none = makeModel(showing: nil)
        #expect(!none.perform(.approvalAllow))
        let calm = makeModel(showing: "s-9b10")
        #expect(!calm.perform(.approvalAllow))
        #expect(!calm.perform(.approvalDeny))
        // With nothing to decide, `r` focuses the composer instead (W7).
        #expect(calm.perform(.reply))
        #expect(calm.isComposerFocused)
        #expect(calm.perform(.openLiveView))
        #expect(sent.all.isEmpty)
    }

    @Test func keysAreRefusedOffline() {
        let model = makeModel()
        model.apply(.failed("ssh: connect timed out"))
        #expect(!model.perform(.approvalAllow))
        #expect(!model.perform(.approvalDeny))
        #expect(sent.all.isEmpty)
    }

    @Test func approveNeedsTheFullDetailFirst() {
        let model = makeModel(pending: [SessionApprovalFixtures.long(30)])
        let card = model.sessionDecisions(for: "s-7f3a")[0]
        #expect(card.needsFullView)
        #expect(!model.canApprove(card))
        #expect(!model.perform(.approvalAllow))
        #expect(sent.all.isEmpty)
        model.openFullDetail(id: card.id)
        #expect(model.perform(.approvalAllow))
        #expect(sent.all == [.decide(id: card.id, verdict: .allow, message: nil)])
    }

    @Test func aHostCutRequestIsNeverApprovedButCanBeDenied() {
        let model = makeModel(pending: [SessionApprovalFixtures.hostCut(31)])
        let card = model.sessionDecisions(for: "s-7f3a")[0]
        model.openFullDetail(id: card.id)
        #expect(!model.canApprove(card))
        #expect(!model.perform(.approvalAllow))
        #expect(sent.all.isEmpty)
        #expect(model.perform(.approvalDeny))
        model.submitReply()
        #expect(sent.all == [.decide(id: card.id, verdict: .deny, message: nil)])
    }

    @Test func aRemoteRemovalOfTheFrontCardSettlesBeforeDeciding() {
        let model = makeModel()
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(SessionApprovalFixtures.pending[0], .allowed))))
        #expect(model.isSettling)
        #expect(!model.perform(.approvalAllow))
        #expect(!model.perform(.approvalDeny))
        #expect(sent.all.isEmpty)
        clock.advance(0.7)
        #expect(model.perform(.approvalAllow))
        #expect(sent.all == [.decide(id: Fixtures.id(21), verdict: .allow, message: nil)])
    }

    @Test func anOlderArrivalSettlesTheKeys() {
        let model = makeModel()
        model.apply(.event(seq: 2, .decisionCreated(SessionApprovalFixtures.long(40, age: 5_000))))
        #expect(model.sessionDecisions(for: "s-7f3a").first?.id == Fixtures.id(40))
        #expect(model.isSettling)
        #expect(!model.perform(.approvalDeny))
    }

    @Test func otherSessionsChangesDoNotSettle() {
        let model = makeModel()
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(Fixtures.decisions[1], .denied))))
        #expect(!model.isSettling)
        model.apply(.event(seq: 3, .decisionResolved(Fixtures.resolved(SessionApprovalFixtures.pending[0], .allowed))))
        model.apply(.event(seq: 4, .decisionResolved(Fixtures.resolved(SessionApprovalFixtures.pending[3], .allowed))))
        clock.advance(0.7)
        // The last one leaving settles nothing: nothing is left for a key to land on.
        model.apply(.event(seq: 5, .decisionResolved(Fixtures.resolved(SessionApprovalFixtures.pending[4], .allowed))))
        #expect(!model.isSettling)
    }

    /// A decision that moves the keyboard to the next card settles its keys: one key held
    /// or pressed twice never decides two cards.
    @Test func aUserDecisionSettlesTheNextCardsKeys() {
        let model = makeModel()
        #expect(model.perform(.approvalAllow))
        #expect(model.isSettling)
        #expect(!model.perform(.approvalAllow))
        #expect(sent.all.count == 1)
        clock.advance(AppModel.settleDuration + 0.1)
        #expect(model.perform(.approvalAllow))
        #expect(sent.all.count == 2)
    }

    // MARK: Reply

    @Test func replyDeniesTheFrontCardWithTheMessage() {
        let model = makeModel()
        #expect(model.perform(.reply))
        #expect(model.isReplying)
        #expect(model.selection.decisionId == Fixtures.id(1))
        #expect(!model.perform(.approvalAllow))
        model.replyDraft = "  Push a branch instead  "
        model.submitReply()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: "Push a branch instead")])
        #expect(!model.isReplying)
    }

    @Test func aReplyNeverLandsOnAnotherCard() {
        let model = makeModel()
        #expect(model.perform(.reply))
        model.replyDraft = "no"
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(SessionApprovalFixtures.pending[0], .allowed))))
        clock.advance(0.7)
        model.submitReply()
        #expect(sent.all.isEmpty)
    }

    @Test func theDecidedAreaHasNoDecisionTarget() {
        let model = makeModel()
        model.show(.decided)
        model.approveSelected()
        model.denySelected(message: nil)
        #expect(sent.all.isEmpty)
    }

    @Test func theInboxStillDecidesItsSelectedCard() {
        let model = makeModel()
        model.show(.inbox)
        model.select(decision: Fixtures.id(3))
        #expect(model.perform(.approvalAllow))
        #expect(sent.all == [.decide(id: Fixtures.id(3), verdict: .allow, message: nil)])
    }

    // MARK: View actions and labels

    @Test func cardButtonsUseTheExistingDecidePaths() {
        let model = makeModel(pending: [SessionApprovalFixtures.long(30)] + SessionApprovalFixtures.pending)
        let cards = model.sessionDecisions(for: "s-7f3a")
        let front = InlineApprovalCard(model: model, card: cards[0], position: (1, 4), isReplying: false)
        front.approve()
        #expect(sent.all.isEmpty)
        front.openFullCommand()
        #expect(model.selection.decisionId == cards[0].id)
        #expect(model.isShowingFullDetail(cards[0].id))
        front.approve()
        let next = InlineApprovalCard(model: model, card: cards[1], position: nil, isReplying: false)
        next.deny()
        #expect(sent.all == [
            .decide(id: cards[0].id, verdict: .allow, message: nil),
            .decide(id: cards[1].id, verdict: .deny, message: nil),
        ])
        InlineApprovalCard(model: model, card: cards[2], position: nil, isReplying: false).reply()
        #expect(model.isReplying)
        #expect(model.selection.decisionId == cards[2].id)
    }

    @Test func labelsAndAnnouncements() {
        let model = makeModel()
        let card = model.sessionDecisions(for: "s-7f3a")[1]
        #expect(InlineApprovalCard.accessibilityLabel(for: card) == "Approval needed: Edit ~/.unlighthouse/config.ts")
        #expect(QueuedApprovalRow.accessibilityLabel(for: card) == "Queued approval: Edit ~/.unlighthouse/config.ts")
        #expect(InlineApprovalCard.waitingText(since: card.createdAt, now: Fixtures.now) == "Needs you · 40s")
        #expect(InlineApprovalCard.positionText((1, 3)) == "1 of 3")
        #expect(InlineApprovals.announcement(for: .claude) == "Claude needs approval")
        #expect(InlineApprovals.announcement(for: .codex) == "Codex needs approval")
        #expect(InlineApprovals.announcement(for: .unknown) == "Agent needs approval")
    }
}
