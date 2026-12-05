import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// F1, F4, F7 and F10 on the client: no Approve for what the user cannot see, why the rules
/// asked, unknown events skipped, and rule decisions that survive a reconnect.
@MainActor
struct FinalWaveModelTests {
    let sent = SentMessages()

    func makeModel(pending: [DecisionRecord], resolved: [DecisionRecord] = []) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending, resolved: resolved)))
        return model
    }

    private func record(
        _ n: Int, detail: String, tool: String = "Bash", truncated: Bool = false, ruleReason: String? = nil, notes: [String] = []
    ) -> DecisionRecord {
        let base = Fixtures.decision(n, session: "s-7f3a", tool: tool, headline: "h\(n)", detail: detail, age: Double(100 - n))
        return DecisionRecord(
            id: base.id, sessionId: base.sessionId, requestId: base.requestId, toolName: base.toolName,
            headline: base.headline, detail: base.detail, status: base.status, decidedBy: nil, reason: nil,
            createdAt: base.createdAt, decidedAt: nil, ruleReason: ruleReason, detailTruncated: truncated, notes: notes
        )
    }

    private var sentVerdicts: [Verdict] {
        sent.all.compactMap { if case .decide(_, let verdict, _, _, _, _, _) = $0 { verdict } else { nil } }
    }

    // MARK: F1

    /// The case from the review: a harmless start, padding past what the card shows, then a newline.
    @Test func aLongCommandHidingASecondLineIsNeverApprovedUnseen() throws {
        let command = "npm test # " + String(repeating: "x", count: 600) + "\nrm -rf ~/x"
        let model = makeModel(pending: [record(1, detail: command)])
        let card = try #require(model.cards.first)
        #expect(card.detail.truncated)
        #expect(card.needsFullView)
        #expect(!model.canApprove(card))
        #expect(!card.canApproveInline)

        model.approveSelected()
        #expect(!model.handle(KeyInput(key: "y", modifiers: [])))
        model.decide(id: card.id, verdict: .allow)
        #expect(sentVerdicts.isEmpty)
        #expect(model.pending.count == 1)

        // Opening the full command shows every line, then Approve works.
        model.openFullDetail(id: card.id)
        #expect(model.isShowingFullDetail(card.id))
        #expect(card.fullDetail.text.hasSuffix("x␤\nrm -rf ~/x"))
        #expect(model.canApprove(card))
        model.approveSelected()
        #expect(sentVerdicts == [.allow])
    }

    @Test func hiddenCharactersAlsoNeedTheFullView() throws {
        let model = makeModel(pending: [record(1, detail: "ls\u{202E}txt.exe")])
        let card = try #require(model.cards.first)
        #expect(!card.detail.truncated)
        #expect(card.needsFullView)
        model.decide(id: card.id, verdict: .allow)
        #expect(sentVerdicts.isEmpty)
        #expect(card.fullDetail.text == "ls\\u{202E}txt.exe")
        model.openFullDetail(id: card.id)
        model.decide(id: card.id, verdict: .allow)
        #expect(sentVerdicts == [.allow])
    }

    /// A detail the host cut (or shrank to fit a line) is never approvable here, even opened.
    @Test func aHostTruncatedDetailIsNeverApprovable() throws {
        let model = makeModel(pending: [record(1, detail: "ls", truncated: true)])
        let card = try #require(model.cards.first)
        #expect(card.hostTruncated)
        #expect(!card.canApproveInline)
        model.openFullDetail(id: card.id)
        #expect(!model.canApprove(card))
        model.decide(id: card.id, verdict: .allow)
        #expect(sentVerdicts.isEmpty)
        // Deny is always possible.
        model.decide(id: card.id, verdict: .deny)
        #expect(sentVerdicts == [.deny])
    }

    @Test func notesAreShownApartAndNeverApprovedUnseen() throws {
        let model = makeModel(pending: [
            record(1, detail: "make", notes: ["in background", "timeout 600 s"]),
            record(2, detail: "make", notes: ["sand\u{202E}box", "in background"]),
            record(3, detail: "make", notes: Array(repeating: "in background", count: 9)),
            record(4, detail: "make", notes: [""]),
        ])
        let cards = Dictionary(uniqueKeysWithValues: model.cards.map { ($0.headline, $0) })
        let shown = try #require(cards["h1"])
        #expect(shown.notes == ["in background", "timeout 600 s"])
        #expect(shown.detail.text == "make")
        // On the card, where the notes are drawn, it can be approved; in the menu bar, where
        // they are not, it cannot.
        #expect(model.canApprove(shown))
        #expect(!shown.canApproveInline)
        // Notes that cannot be shown exactly as sent: none are shown, and nothing is approved.
        for headline in ["h2", "h3", "h4"] {
            let card = try #require(cards[headline])
            #expect(card.notes.isEmpty, "\(headline)")
            #expect(!model.canApprove(card) && !card.canApproveInline, "\(headline)")
        }
    }

    @Test func aShortVisibleCommandIsApprovableAtOnce() throws {
        let model = makeModel(pending: [record(1, detail: "git push origin main")])
        let card = try #require(model.cards.first)
        #expect(!card.needsFullView)
        #expect(model.canApprove(card))
        #expect(card.canApproveInline)
        model.approveSelected()
        #expect(sentVerdicts == [.allow])
    }

    @Test func theFullViewShowsEveryLineWithHiddenCharactersRevealed() throws {
        let detail = "Path: /Users/you/.ssh/authorized_keys\nnew_string:\n\u{1B}[8mkey\tvalue"
        let model = makeModel(pending: [record(1, detail: detail, tool: "Edit")])
        let card = try #require(model.cards.first)
        #expect(card.fullDetail.text == "Path: /Users/you/.ssh/authorized_keys␤\nnew_string:␤\n␛[8mkey␉value")
        #expect(!card.fullDetail.truncated)
        #expect(card.needsFullView)
    }

    @Test func theFullViewIsBoundedAndSaysWhenCut() {
        #expect(CardText.revealLines("aaa\nbbb", maxLength: 100) == RevealedText(text: "aaa␤\nbbb", hadHiddenCharacters: false, truncated: false))
        #expect(CardText.revealLines("aaa\nbbb", maxLength: 5) == RevealedText(text: "aaa", hadHiddenCharacters: false, truncated: true))
        #expect(CardText.revealLines("a\u{7}\nbcdef", maxLength: 15) == RevealedText(text: "a\\u{0007}␤\nbcd…", hadHiddenCharacters: true, truncated: true))
    }

    /// Even opened, a detail too long for the full view is never approvable.
    @Test func aDetailTooLongForTheFullViewIsNeverApprovable() throws {
        let model = makeModel(pending: [record(1, detail: String(repeating: "\u{7}", count: AppModel.Limits.fullDetail))])
        let card = try #require(model.cards.first)
        #expect(card.fullDetail.truncated)
        #expect(card.hostTruncated)
        model.openFullDetail(id: card.id)
        #expect(!model.canApprove(card))
    }

    @Test func openingAnUnknownOrDecidedCardDoesNothing() {
        let model = makeModel(pending: [record(1, detail: "ls")])
        model.openFullDetail(id: Fixtures.id(99))
        #expect(!model.isShowingFullDetail(Fixtures.id(99)))
        #expect(!model.canApprove(id: Fixtures.id(99)))
    }

    @Test func theOpenedStateIsForgottenWithTheCard() throws {
        let long = "echo " + String(repeating: "y", count: 700)
        let model = makeModel(pending: [record(1, detail: long)])
        let card = try #require(model.cards.first)
        model.openFullDetail(id: card.id)
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(model.pending[0], .denied))))
        #expect(!model.isShowingFullDetail(card.id))
    }

    @Test func aChangedRecordMustBeOpenedAgain() throws {
        let long = record(1, detail: "echo " + String(repeating: "y", count: 700))
        let model = makeModel(pending: [long])
        model.openFullDetail(id: long.id)
        // An unrelated change keeps it open.
        model.apply(.event(seq: 2, .sessionRemoved(id: "s-e5d2")))
        #expect(model.isShowingFullDetail(long.id))
        let changed = DecisionRecord(
            id: long.id, sessionId: long.sessionId, requestId: long.requestId, toolName: long.toolName,
            headline: long.headline, detail: long.detail + "; rm -rf ~", status: .pending, decidedBy: nil, reason: nil,
            createdAt: long.createdAt, decidedAt: nil
        )
        model.apply(.event(seq: 3, .snapshot(sessions: Fixtures.sessions, pending: [changed])))
        #expect(!model.isShowingFullDetail(long.id))
        #expect(!model.canApprove(id: long.id))
    }

    // MARK: F4

    @Test func cardsSayWhyTheRulesAsked() throws {
        let model = makeModel(pending: [
            record(1, detail: "git push", ruleReason: "git push"),
            record(2, detail: "curl x", ruleReason: "not covered by rules"),
            record(3, detail: "ls"),
        ])
        #expect(model.cards.map(\.summary) == ["Bash · Why: git push", "Bash · Why: not covered by rules", "Bash"])
    }

    // MARK: F7

    @Test func unknownEventsAreSkipped() {
        let model = makeModel(pending: [record(1, detail: "ls")])
        let before = model.cards
        model.apply(.event(seq: 2, .unknown))
        #expect(model.cards == before)
    }

    // MARK: F10

    @Test func aSnapshotRestoresDecidedForYou() {
        let model = makeModel(pending: [], resolved: Fixtures.decided)
        #expect(model.decided.map(\.id) == Fixtures.decided.map(\.id))
        #expect(model.decidedRows.count == 3)
    }

    @Test func aReconnectMergesWithWhatWasSeen() {
        let model = makeModel(pending: [], resolved: [Fixtures.decided[1]])
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.decided[0])))
        // The host's newer snapshot lists another; the one seen live stays.
        model.apply(.event(seq: 3, .snapshot(sessions: Fixtures.sessions, pending: [], resolved: [Fixtures.decided[2]])))
        #expect(Set(model.decided.map(\.id)) == Set(Fixtures.decided.map(\.id)))
        #expect(model.decided.count == 3)
    }

    @Test func mergedDecisionsAreNewestFirst() {
        func at(_ record: DecisionRecord, _ decidedAt: Date?) -> DecisionRecord {
            DecisionRecord(
                id: record.id, sessionId: record.sessionId, requestId: record.requestId, toolName: record.toolName,
                headline: record.headline, detail: record.detail, status: .expired, decidedBy: nil, reason: nil,
                createdAt: record.createdAt, decidedAt: decidedAt
            )
        }
        let old = at(Fixtures.decided[0], Fixtures.ago(500))
        let new = at(Fixtures.decided[1], Fixtures.ago(10))
        // No decidedAt: ordered by when it was created (decision 13 is 400 s old).
        let undated = at(Fixtures.decided[2], nil)
        let model = makeModel(pending: [], resolved: [old, undated, new])
        #expect(model.decided.map(\.id) == [new.id, undated.id, old.id])
    }

    @Test func decidedForYouStaysBounded() {
        let many = (0..<(AppModel.decidedLimit + 10)).map { index in
            Fixtures.resolved(Fixtures.decision(100 + index, session: "s-7f3a", headline: "h", detail: "ls", age: Double(index)), .allowed)
        }
        let model = makeModel(pending: [], resolved: many)
        #expect(model.decided.count == AppModel.decidedLimit)
    }
}
