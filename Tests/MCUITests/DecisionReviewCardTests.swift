import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// S11: a pending request the supervisor puts in front of the user. The card is the Inbox's
/// own card for the client's own record; its buttons are the Inbox's intents.
enum DecisionReviewFixtures {
    static let session = "s-7f3a"

    static func record(_ n: Int, detail: String = "npm test", ruleReason: String? = "not covered by rules", truncated: Bool = false)
        -> DecisionRecord {
        DecisionRecord(
            id: Fixtures.id(n), sessionId: session, requestId: "r-\(n)", toolName: "Bash", headline: "atelier · Bash: " + detail,
            detail: detail, status: .pending, decidedBy: nil, reason: nil, createdAt: Fixtures.ago(60), decidedAt: nil,
            ruleReason: ruleReason, detailTruncated: truncated)
    }

    static let ordinary = record(1)
    static let escalated = record(2, detail: "rm -rf ~/Library/Caches/build", ruleReason: "deletes outside the project")
    static let truncated = record(3, detail: "make all", truncated: true)
    /// A request whose agent offered "for this session".
    static let scoped = DecisionRecord(
        id: Fixtures.id(6), sessionId: session, requestId: "r-6", toolName: "Bash", headline: "atelier · Bash: npm test",
        detail: "npm test", status: .pending, decidedBy: nil, reason: nil, createdAt: Fixtures.ago(60), decidedAt: nil,
        ruleReason: "not covered by rules", offersSessionScope: true, notes: ["for the session: Bash(npm test:*)"])

    @MainActor static func model(_ pending: [DecisionRecord], sent: SentMessages) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending)))
        return model
    }

    static func proposal(_ id: UUID, _ suggestion: Verdict? = nil, reason: String = "It only runs the tests.")
        -> DecisionReviewProposalModel {
        DecisionReviewProposalModel(.reviewDecision(decisionId: id, suggestion: suggestion, reason: reason))!
    }
}

@MainActor
struct DecisionReviewCardTests {
    typealias F = DecisionReviewFixtures
    let sent = SentMessages()
    let scratch = ScratchDefaults()
    let authenticator = FakeAuthenticator()

    func card(_ model: AppModel, _ record: DecisionRecord, _ suggestion: Verdict? = nil) -> DecisionReviewCard {
        DecisionReviewCard(model: model, proposal: F.proposal(record.id, suggestion))
    }

    func resolve(_ model: AppModel, _ record: DecisionRecord, _ status: DecisionStatus, by: DecidedBy? = .user) {
        let resolved = DecisionRecord(
            id: record.id, sessionId: record.sessionId, requestId: record.requestId, toolName: record.toolName,
            headline: record.headline, detail: record.detail, status: status, decidedBy: by, reason: nil,
            createdAt: record.createdAt, decidedAt: Fixtures.now, ruleReason: record.ruleReason)
        model.apply(.event(seq: 9, .decisionResolved(resolved)))
    }

    @Test func anApproveSuggestionIsCheckedAgainstTheClientsOwnRecord() {
        let model = F.model([F.ordinary, F.escalated, F.truncated], sent: sent)
        // A request the rules merely do not cover may show "approve".
        #expect(DecisionReviewCard.shownSuggestion(F.proposal(F.ordinary.id, .allow), in: model) == .allow)
        #expect(!DecisionReviewCard.droppedApproval(F.proposal(F.ordinary.id, .allow), in: model))
        // An escalated or truncated one never does, whatever the host sent; the card says why.
        for record in [F.escalated, F.truncated] {
            #expect(DecisionReviewCard.shownSuggestion(F.proposal(record.id, .allow), in: model) == nil)
            #expect(DecisionReviewCard.droppedApproval(F.proposal(record.id, .allow), in: model))
        }
        // Deny is always shown; a request no longer pending shows no approval, and says nothing.
        #expect(DecisionReviewCard.shownSuggestion(F.proposal(F.escalated.id, .deny), in: model) == .deny)
        #expect(DecisionReviewCard.shownSuggestion(F.proposal(UUID(), .allow), in: model) == nil)
        #expect(!DecisionReviewCard.droppedApproval(F.proposal(UUID(), .allow), in: model))
        #expect(!DecisionReviewCard.droppedApproval(F.proposal(F.escalated.id, nil), in: model))
        #expect(DecisionRecord.undecidedRuleReason == "not covered by rules")
    }

    @Test func theCardShowsTheClientsOwnRecordInFull() throws {
        let model = F.model([F.ordinary, F.escalated], sent: sent)
        let review = card(model, F.escalated, .deny)
        let inbox = try #require(model.pendingCards.first { $0.id == F.escalated.id })
        // The Inbox's own model of the client's own record, never anything the action carried.
        #expect(review.state == .pending(inbox))
        let inner = review.inner(inbox)
        #expect(inner.card == inbox)
        #expect(inner.canDecide == model.canDecide)
        #expect(!inner.isReplying)
    }

    @Test func approveAndDenyGoThroughTheInboxIntent() {
        let model = F.model([F.ordinary, F.record(4)], sent: sent)
        card(model, F.ordinary, .allow).approve()
        #expect(sent.all == [.decide(id: F.ordinary.id, verdict: .allow, message: nil)])
        card(model, F.record(4)).deny()
        #expect(sent.all.last == .decide(id: F.record(4).id, verdict: .deny, message: nil))
        #expect(sent.all.count == 2)
        // Once sent, the card says so and sends nothing more.
        #expect(card(model, F.ordinary).state == .sending)
        card(model, F.ordinary).approve()
        #expect(sent.all.count == 2)
    }

    /// Spec §8.5: scope is always once. The inner card draws plain Approve, never the scope
    /// control, though the Inbox offers it for the same request.
    @Test func theSessionChoiceIsNeverOffered() throws {
        let model = F.model([F.scoped], sent: sent)
        let inbox = try #require(model.pendingCards.first)
        #expect(model.offersSessionScope(F.scoped.id))
        let inner = card(model, F.scoped).inner(inbox)
        #expect(!inner.allowsSessionScope && !inner.offersSessionScope)
        #expect(DecisionCard(model: model, card: inbox, isSelected: false, isReplying: false, canDecide: true).offersSessionScope)
        card(model, F.scoped, .allow).approve()
        #expect(sent.all == [.decide(id: F.scoped.id, verdict: .allow, message: nil)])
    }

    /// A tap on the review card selects the request once only: `a` gives nothing, Return
    /// gives nothing, `y` approves once. Picking it in the Inbox again offers the session.
    @Test func aSelectedReviewCardIsApprovedOnceByItsKeysToo() throws {
        let model = F.model([F.scoped], sent: sent)
        let inner = card(model, F.scoped).inner(try #require(model.pendingCards.first))
        inner.select()
        #expect(model.selection.decisionId == F.scoped.id && model.selection.onceOnlyDecisionId == F.scoped.id)
        #expect(model.decidableCard?.id == F.scoped.id)
        #expect(!model.offersSessionScope(F.scoped.id))
        #expect(model.performFocusIntent(.approvalAllowForSession) == false)
        model.approveForSession(id: F.scoped.id)
        #expect(model.performFocusIntent(.confirm) != true)
        #expect(sent.all.isEmpty)
        // The Inbox's own pick lifts it.
        model.select(decision: F.scoped.id)
        #expect(model.offersSessionScope(F.scoped.id) && model.selection.onceOnlyDecisionId == nil)
        inner.select()
        #expect(model.performFocusIntent(.approvalAllow) == true)
        #expect(sent.all == [.decide(id: F.scoped.id, verdict: .allow, message: nil)])
    }

    /// Review finding: a search hides request X, the user taps X's review card. The keys
    /// must not fall back to another card (Y): `y`, `a`, `n` and Return send nothing.
    @Test func aHiddenPickNeverMovesTheKeysToAnotherRequest() throws {
        let model = F.model([F.escalated, F.scoped], sent: sent)
        model.query = "rm -rf"
        #expect(model.cards.map(\.id) == [F.escalated.id])
        let inner = card(model, F.scoped).inner(try #require(model.pendingCards.first { $0.id == F.scoped.id }))
        inner.select()
        #expect(model.selectedCard == nil && model.decidableCard == nil)
        for intent in [KeyIntent.approvalAllow, .approvalAllowForSession, .approvalDeny, .confirm] {
            _ = model.performFocusIntent(intent)
        }
        #expect(!model.performApproval(.allow) && !model.performApproval(.allowForSession))
        #expect(!model.isReplying)
        #expect(sent.all.isEmpty)
        // Picking Y in the Inbox makes it the keys' card again.
        model.select(decision: F.escalated.id)
        #expect(model.decidableCard?.id == F.escalated.id)
    }

    /// Re-review finding: a host event rebuilds the lists. A hidden pick stays selected, so
    /// the keys still act on no card, and a reply begun on it still denies it.
    @Test func aHostUpdateNeverMovesAHiddenPickToAnotherRequest() throws {
        let model = F.model([F.escalated, F.scoped], sent: sent)
        model.query = "rm -rf"
        let inner = card(model, F.scoped).inner(try #require(model.pendingCards.first { $0.id == F.scoped.id }))
        inner.reply()
        model.replyDraft = "not now"
        model.apply(.event(seq: 2, .sessionUpdated(Fixtures.sessions[0])))
        model.apply(.event(seq: 3, .decisionCreated(F.record(8))))
        #expect(model.selection.decisionId == F.scoped.id)
        #expect(model.selectedCard == nil && model.decidableCard == nil)
        // Return denies the request the reply began on.
        model.submitReply()
        #expect(sent.all == [.decide(id: F.scoped.id, verdict: .deny, message: "not now")])
        #expect(!model.isReplying && model.replyDraft.isEmpty)
        // And a pick that is only hidden: y, a, n and Return still send nothing after an update.
        let other = card(model, F.record(8)).inner(try #require(model.pendingCards.first { $0.id == F.record(8).id }))
        other.select()
        model.apply(.event(seq: 4, .sessionUpdated(Fixtures.sessions[1])))
        #expect(model.selection.decisionId == F.record(8).id && model.decidableCard == nil)
        for intent in [KeyIntent.approvalAllow, .approvalAllowForSession, .approvalDeny, .confirm] {
            _ = model.performFocusIntent(intent)
        }
        #expect(sent.all.count == 1 && !model.isReplying)
    }

    /// When the hidden pick is decided elsewhere, the selection moves on as it always did.
    @Test func aHiddenPickDecidedElsewhereLetsTheSelectionMoveOn() throws {
        let model = F.model([F.escalated, F.scoped], sent: sent)
        model.query = "rm -rf"
        card(model, F.scoped).inner(try #require(model.pendingCards.first { $0.id == F.scoped.id })).select()
        #expect(model.decidableCard == nil)
        resolve(model, F.scoped, .allowed)
        #expect(model.selection.decisionId == nil)
        #expect(model.decidableCard?.id == F.escalated.id)
    }

    /// A reply whose request was answered elsewhere ends at once, with a notice; Return then
    /// sends nothing.
    @Test func aReviewReplyWhoseRequestWentEndsWithANotice() throws {
        let model = F.model([F.escalated, F.scoped], sent: sent)
        card(model, F.scoped).inner(try #require(model.pendingCards.first { $0.id == F.scoped.id })).reply()
        model.replyDraft = "not now"
        resolve(model, F.scoped, .denied)
        #expect(!model.isReplying && model.replyDraft.isEmpty)
        #expect(model.toast?.message == "That request was answered elsewhere")
        model.submitReply()
        #expect(sent.all.isEmpty)
    }

    /// Chosen rule: picking another request ends a review-card reply, and nothing is sent.
    /// The next reply (on the Inbox card Z) is Z's own, so a deny never lands elsewhere.
    @Test func pickingAnotherRequestEndsTheReviewReply() throws {
        let model = F.model([F.escalated, F.scoped], sent: sent)
        let inner = card(model, F.scoped).inner(try #require(model.pendingCards.first { $0.id == F.scoped.id }))
        inner.reply()
        model.replyDraft = "not now"
        // Picking the same request again keeps the reply.
        inner.select()
        #expect(model.isReplyingOnReview(of: F.scoped.id))
        model.select(decision: F.escalated.id)
        #expect(!model.isReplying && model.replyDraft.isEmpty && model.selection.reviewReplyId == nil)
        model.submitReply()
        #expect(sent.all.isEmpty)
        // A key that moves the selection ends it the same way.
        inner.reply()
        model.moveSelection(by: 1)
        #expect(!model.isReplying)
        model.submitReply()
        #expect(sent.all.isEmpty)
        model.select(decision: F.escalated.id)
        model.beginReply()
        model.replyDraft = "use the staging cache"
        model.submitReply()
        #expect(sent.all == [.decide(id: F.escalated.id, verdict: .deny, message: "use the staging cache")])
    }

    /// In the Sessions area the keys act on the shown session's front card, never on it
    /// while the last pick was another request on a review card.
    @Test func aPickOnAReviewCardKeepsTheKeysOffTheSessionsFrontCard() throws {
        let other = DecisionRecord(
            id: Fixtures.id(7), sessionId: "s-21c9", requestId: "r-7", toolName: "Bash", headline: "billing · Bash: ls",
            detail: "ls", status: .pending, decidedBy: nil, reason: nil, createdAt: Fixtures.ago(30), decidedAt: nil,
            ruleReason: "not covered by rules")
        let model = F.model([F.scoped, other], sent: sent)
        model.show(.sessions)
        model.select(session: "s-21c9")
        #expect(model.decidableCard?.id == other.id)
        card(model, F.scoped).inner(try #require(model.pendingCards.first { $0.id == F.scoped.id })).select()
        #expect(model.decidableCard == nil)
        #expect(model.performFocusIntent(.approvalAllow) != true)
        #expect(model.performFocusIntent(.approvalDeny) != true)
        #expect(!sent.all.contains { if case .decide = $0 { true } else { false } })
        #expect(!model.isReplying)
        model.select(decision: other.id)
        #expect(model.decidableCard?.id == other.id)
    }

    /// Reply on the review card replies on its own request, even when the keys have no card.
    @Test func aReplyOnTheReviewCardDeniesItsOwnRequest() throws {
        let model = F.model([F.escalated, F.scoped], sent: sent)
        model.query = "rm -rf"
        let review = card(model, F.scoped)
        let inbox = try #require(model.pendingCards.first { $0.id == F.scoped.id })
        review.inner(inbox).reply()
        #expect(model.isReplying && model.isReplyingOnReview(of: F.scoped.id))
        #expect(review.inner(inbox).isReplying)
        #expect(!model.isReplyingOnReview(of: F.escalated.id))
        model.replyDraft = " use make test instead "
        model.submitReply()
        #expect(sent.all == [.decide(id: F.scoped.id, verdict: .deny, message: "use make test instead")])
        // Nothing to reply on: a request already answered, or one not listed.
        model.beginReply(onReviewOf: F.scoped.id)
        model.beginReply(onReviewOf: Fixtures.id(999))
        #expect(!model.isReplying)
    }

    @Test func theOnceOnlyApproveIsNamedWhereTheSessionWasOffered() throws {
        let model = F.model([F.scoped, F.ordinary], sent: sent)
        let scoped = card(model, F.scoped).inner(try #require(model.pendingCards.first { $0.id == F.scoped.id }))
        let plain = card(model, F.ordinary).inner(try #require(model.pendingCards.first { $0.id == F.ordinary.id }))
        #expect(scoped.approveTitle == "Approve this time" && ScopeControl.onceTitle == "Approve this time")
        #expect(plain.approveTitle == "Approve")
        let inbox = DecisionCard(
            model: model, card: try #require(model.pendingCards.first { $0.id == F.scoped.id }), isSelected: false,
            isReplying: false, canDecide: true)
        #expect(inbox.approveTitle == "Approve")
    }

    /// Opening the full command or replying from the review card selects it once only too.
    @Test func everyPickOnTheReviewCardIsOnceOnly() throws {
        let model = F.model([F.scoped], sent: sent)
        let inner = card(model, F.scoped).inner(try #require(model.pendingCards.first))
        inner.openFullCommand()
        #expect(model.selection.onceOnlyDecisionId == F.scoped.id)
        model.select(decision: F.scoped.id)
        inner.reply()
        #expect(model.selection.onceOnlyDecisionId == F.scoped.id && model.isReplying)
        #expect(!model.offersSessionScope(F.scoped.id))
    }

    @Test func aQueuedAnswerIsOnItsWay() {
        let model = F.model([F.ordinary], sent: sent)
        model.apply(.reconnecting(attempt: 1))
        card(model, F.ordinary).deny()
        #expect(sent.all.isEmpty)
        #expect(card(model, F.ordinary).state == .sending)
        #expect(DecisionReviewCard.sendingText == "Your answer is on its way")
    }

    /// The gate and the authenticator are main-actor fakes, so each step needs one main-actor
    /// turn, however long other tests hold the main actor before it. The time limit is a hang guard.
    @Test(.timeLimit(.minutes(15))) func appLockStillAsksBeforeADangerousApproval() async {
        let model = F.model([F.escalated], sent: sent)
        let lock = AppLock(preferences: LockPreferences(defaults: scratch.defaults), authenticator: authenticator)
        lock.activate()
        await lock.unlock()
        #expect(lock.approvalAuth == .dangerous)
        model.approvalGate = lock
        authenticator.holds = true
        card(model, F.escalated, .allow).approve()
        #expect(await Self.afterTurns { authenticator.isPrompting })
        #expect(sent.all.isEmpty)
        #expect(authenticator.reasons.last == "approve this request")
        authenticator.release()
        #expect(await Self.afterTurns { !sent.all.isEmpty })
        #expect(sent.all == [.decide(id: F.escalated.id, verdict: .allow, message: nil)])
    }

    @Test(.timeLimit(.minutes(15))) func aRemoteClientsApprovalCarriesItsPresenceProof() async {
        let model = F.model([F.escalated], sent: sent)
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        card(model, F.escalated).approve()
        #expect(sent.all.isEmpty)
        #expect(await Self.afterTurns { !sent.all.isEmpty })
        #expect(signer.signed == [.approve(F.escalated)])
        guard case .decide(let id, .allow, nil, let proof?, nil, nil, nil) = sent.all.first else {
            Issue.record("not a signed allow: \(sent.all)")
            return
        }
        #expect(id == F.escalated.id && !proof.signature.isEmpty)
    }

    /// Gives the main actor away one turn at a time until `condition` holds. Each yield queues
    /// this test behind every main-actor job already waiting, the model's own approval task
    /// among them, so the steps above need a turn or two whatever the machine's load. Counts
    /// turns, never time: false only after `turns` of them.
    static func afterTurns(_ turns: Int = 1_000, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<turns {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    @Test func nothingIsPreselectedOrBoundToReturn() throws {
        let model = F.model([F.ordinary], sent: sent)
        let review = card(model, F.ordinary, .allow)
        let inbox = try #require(model.pendingCards.first)
        let inner = review.inner(inbox)
        #expect(!inner.isSelected)
        for intent in [KeyIntent.approvalAllow, .approvalDeny, .reply] {
            #expect(inner.key(intent) == nil)
        }
        _ = review.state
        #expect(model.selection.decisionId == nil)
        #expect(sent.all.isEmpty)
        // The card's own file binds no key and names no default action.
        let source = try String(contentsOf: Self.sourceURL, encoding: .utf8)
        for word in ["keyboardShortcut", "defaultAction", ".defaultFocus", "@FocusState", "onKeyPress"] {
            #expect(!source.contains(word), "the card uses \(word)")
        }
    }

    @Test func aDenyOnlyRequestHasNoApproveButton() throws {
        let model = F.model([F.truncated], sent: sent)
        let inbox = try #require(model.pendingCards.first)
        #expect(inbox.hostTruncated)
        #expect(!model.canApprove(inbox))
        let review = card(model, F.truncated)
        review.approve()
        #expect(sent.all.isEmpty)
        review.deny()
        #expect(sent.all == [.decide(id: F.truncated.id, verdict: .deny, message: nil)])
    }

    /// The card's state once the host resolved the request, and that a stale card's buttons
    /// send nothing. How it is drawn is in `theCardInEachState`.
    @Test func aDecidedRequestRendersAsAlreadyDecided() {
        let model = F.model([F.ordinary], sent: sent)
        let review = card(model, F.ordinary, .allow)
        resolve(model, F.ordinary, .denied)
        #expect(review.state == .decided("Denied by you"))
        review.approve()
        review.deny()
        #expect(sent.all.count == 0)
    }

    @Test func everyOutcomeIsNamed() {
        let record = F.ordinary
        func outcome(_ status: DecisionStatus, _ by: DecidedBy?) -> String {
            DecisionReviewCard.outcome(DecisionRecord(
                id: record.id, sessionId: record.sessionId, requestId: record.requestId, toolName: record.toolName,
                headline: record.headline, detail: record.detail, status: status, decidedBy: by, reason: nil,
                createdAt: record.createdAt, decidedAt: nil))
        }
        #expect(outcome(.allowed, .user) == "Approved by you")
        #expect(outcome(.denied, .phone) == "Denied on your phone")
        #expect(outcome(.allowed, .rule("read-only\u{202E} tools")) == "Approved by the rule “read-only tools”")
        #expect(outcome(.denied, nil) == "Denied")
        #expect(outcome(.expired, nil) == "Expired")
        #expect(outcome(.pending, nil) == "Still pending")
        let model = F.model([], sent: sent)
        #expect(card(model, F.ordinary).state == .gone)
        #expect(DecisionReviewCard.goneText == "This request is no longer listed")
    }

    @Test func theSuggestionIsAChipAndTheReasonIsLabelledAsTheSupervisors() {
        #expect(DecisionReviewCard.suggestion(.allow) == "Supervisor suggests: approve")
        #expect(DecisionReviewCard.suggestion(.deny) == "Supervisor suggests: deny")
        #expect(F.proposal(F.ordinary.id).suggestion == nil)
        // The reason is the supervisor's, cleaned, never the request's own words.
        let proposal = F.proposal(F.ordinary.id, .deny, reason: "Safe\u{202E} to run")
        #expect(proposal.reason == "Safe to run")
        // A suggestion is never an action: suggesting allow sends nothing.
        _ = card(F.model([F.ordinary], sent: sent), F.ordinary, .allow).state
        #expect(sent.all.isEmpty)
    }

    static var sourceURL: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MCUI/Views/Supervisor/Cards/DecisionReviewCard.swift")
    }
}

/// The card pending (with the Inbox's own card inside), deny-only, decided, on its way, gone, and once only where the agent offered the session.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct DecisionReviewCardSnapshotTests {
    typealias F = DecisionReviewFixtures

    @Test func theCardInEachState() {
        let model = F.model([F.escalated, F.truncated, F.ordinary, F.record(5), F.scoped], sent: SentMessages())
        model.decide(id: F.record(5).id, verdict: .deny)
        let decided = DecisionRecord(
            id: F.ordinary.id, sessionId: F.session, requestId: "r-1", toolName: "Bash", headline: F.ordinary.headline,
            detail: F.ordinary.detail, status: .denied, decidedBy: .user, reason: nil, createdAt: F.ordinary.createdAt,
            decidedAt: Fixtures.now)
        model.apply(.event(seq: 5, .decisionResolved(decided)))
        let view = Canvas(alignment: .top) {
            VStack(spacing: 12) {
                DecisionReviewCard(
                    model: model, proposal: F.proposal(F.escalated.id, .deny, reason: "It deletes the build cache outside the project."))
                DecisionReviewCard(model: model, proposal: F.proposal(F.truncated.id, reason: "Too long to read here."))
                DecisionReviewCard(model: model, proposal: F.proposal(F.ordinary.id, .allow))
                DecisionReviewCard(model: model, proposal: F.proposal(F.record(5).id, .deny, reason: "Not needed."))
                DecisionReviewCard(model: model, proposal: F.proposal(Fixtures.id(999), reason: ""))
                DecisionReviewCard(model: model, proposal: F.proposal(F.scoped.id, .allow))
                // A6: an "approve" the client's own record may not get is not shown, and the card says so.
                DecisionReviewCard(model: model, proposal: F.proposal(F.escalated.id, .allow, reason: "Looks fine."))
            }
            .frame(width: 560)
        }
        assertAppearances(of: view, size: CGSize(width: 620, height: 1_720), named: "decision-review")
    }
}
