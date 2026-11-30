import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// ZF2: the client side of the Supervisor audit's fixes (Z3 I2, I4, I5, M3).
@MainActor
@Suite(.timeLimit(.minutes(15))) struct SupervisorAuditFixTests {
    typealias A = AssistantFixtures

    // MARK: I4: a revoke while offline

    @Test func aRevokeWhileTheLinkIsDownIsKeptSaidAndSentWhenItReturns() {
        let (model, sent) = GrantUITests.model(live: [GrantUITests.grant()])
        sent.clear()
        #expect(!model.grantsAreStale)
        model.apply(.reconnecting(attempt: 1))
        // The chip says what it shows may be out of date.
        #expect(model.grantsAreStale && model.hasLiveGrants)
        #expect(GrantChip.note(stale: true, pending: false) == GrantChip.staleNote)
        // ⌃⌘. is taken, nothing is sent, and the user is told.
        #expect(model.handle(GrantUITests.revokeAll))
        #expect(model.revokeAllGrants())
        model.revokeGrant(GrantUITests.grant().id, interruptSessions: true)
        #expect(sent.all.isEmpty)
        #expect(model.grants.pendingRevokes == [
            PendingRevoke(id: nil, interruptSessions: false), PendingRevoke(id: GrantUITests.grant().id, interruptSessions: true),
        ])
        #expect(model.toast?.message == AppModel.revokePending)
        #expect(GrantChip.note(stale: true, pending: true) == GrantChip.pendingNote)
        // The link returns: the revokes go first, then the grants are opened again.
        model.apply(.connected)
        #expect(sent.all == [
            .revokeGrants(id: nil), .revokeGrants(id: GrantUITests.grant().id, interruptSessions: true), .openGrants,
        ])
        // Back, but stale until the host sends the grants again on the new link.
        #expect(model.grants.pendingRevokes.isEmpty && model.grantsAreStale)
        model.apply(.grants(GrantsState(enabled: true, live: [GrantUITests.grant()], sessions: [])))
        #expect(!model.grantsAreStale)
        #expect(GrantChip.note(stale: false, pending: false) == nil)
        // A grant revoked while connected goes at once.
        sent.clear()
        model.revokeGrant(GrantUITests.grant().id)
        #expect(sent.all == [.revokeGrants(id: GrantUITests.grant().id)])
        // An older host never gets one, and nothing is kept for it.
        let older = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        older.apply(.connected)
        older.apply(hostFeatures: [.supervisorAssistant])
        older.revokeGrant(UUID())
        #expect(!older.revokeAllGrants() && older.grants.pendingRevokes.isEmpty)
    }

    /// A revoke kept while offline survives a quit: the next launch sends it once the link is up.
    @Test func aPendingRevokeSurvivesAQuit() {
        let name = "zf2-revokes-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let (model, sent) = GrantUITests.model(live: [GrantUITests.grant()])
        model.useRevokeMemory(PendingRevokeMemory(defaults: defaults))
        model.apply(.reconnecting(attempt: 1))
        #expect(model.revokeAllGrants())
        sent.clear()
        // The next launch, offline at first: it keeps the revoke and sends it when connected.
        let next = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let nextSent = SentMessages()
        next.onSend = { nextSent.record($0) }
        next.useRevokeMemory(PendingRevokeMemory(defaults: defaults))
        #expect(next.grants.pendingRevokes == [PendingRevoke(id: nil, interruptSessions: false)] && nextSent.all.isEmpty)
        next.apply(.connected)
        next.apply(hostFeatures: [.supervisorAssistant, .grants])
        #expect(nextSent.all.first == .revokeGrants(id: nil))
        #expect(next.grants.pendingRevokes.isEmpty && PendingRevokeMemory(defaults: defaults).load().isEmpty)
        // A value that does not read is none.
        defaults.set(Data("nope".utf8), forKey: PendingRevokeMemory.key)
        #expect(PendingRevokeMemory(defaults: defaults).load().isEmpty)
    }

    @Test func pendingRevokesAreKeptOnceAndBounded() {
        let store = SupervisorGrantsStore()
        let revoke = PendingRevoke(id: nil, interruptSessions: false)
        store.queue(revoke)
        store.queue(revoke)
        #expect(store.pendingRevokes == [revoke])
        for _ in 0..<(SupervisorGrantsStore.maxPendingRevokes + 3) { store.queue(PendingRevoke(id: UUID(), interruptSessions: false)) }
        #expect(store.pendingRevokes.count == SupervisorGrantsStore.maxPendingRevokes)
        #expect(store.takePendingRevokes().count == SupervisorGrantsStore.maxPendingRevokes && store.pendingRevokes.isEmpty)
    }

    @Test func theChipDrawsItsNoteWhileOffline() {
        let (model, _) = GrantUITests.model(live: [GrantUITests.grant()])
        model.apply(.reconnecting(attempt: 1))
        _ = model.revokeAllGrants()
        let host = NSHostingView(rootView: GrantChip(model: model).frame(width: 900))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 0)
    }

    // MARK: I5: the panel never sticks

    @Test func aDroppedLinkEndsThePanelsWaitAndItsDrafts() {
        let model = Models.typical()
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.apply(hostFeatures: [.supervisorStreaming])
        model.openSupervisorPanel()
        model.supervisorPanel.draft = "Is this safe?"
        model.sendSupervisorMessage()
        #expect(model.supervisorPanel.isAwaitingReply && !model.canSendSupervisorMessage)
        model.applyThreadDelta(thread: ThreadMessage.globalThread, messageId: UUID(), offset: 0, text: "Half")
        #expect(model.threadStreams.drafts[ThreadMessage.globalThread] != nil)
        model.supervisorPanel.draft = "typed meanwhile"
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.supervisorPanel.isAwaitingReply)
        #expect(model.threadStreams.drafts[ThreadMessage.globalThread] == nil)
        #expect(model.supervisorPanel.draft == "typed meanwhile")
        model.apply(.connected)
        #expect(model.canSendSupervisorMessage)
        // The host's answer to a stop with no turn ends a wait too.
        model.sendSupervisorMessage()
        #expect(model.supervisorPanel.isAwaitingReply)
        model.apply(.threadActivity(thread: ThreadMessage.globalThread, messageId: UUID(), activity: .ended))
        #expect(!model.supervisorPanel.isAwaitingReply)
    }

    /// Z3 M20: a control card clicked just before the link went is free again after it; the
    /// host's claim keeps it from running twice. An older host's cards keep their mark.
    @Test func aControlCardClickedBeforeTheLinkWentIsFreeAgain() {
        let id = UUID()
        let model = Models.typical()
        model.apply(hostFeatures: [.runsProposedControls])
        model.controlledProposals.insert(id)
        model.apply(.reconnecting(attempt: 1))
        #expect(!model.controlledProposals.contains(id))
        let older = Models.typical()
        older.apply(hostFeatures: [])
        older.controlledProposals.insert(id)
        older.apply(.reconnecting(attempt: 1))
        #expect(older.controlledProposals.contains(id))
    }

    // MARK: I2: a grant's message is the Supervisor's

    @Test func aMessageAGrantSentIsDrawnAsTheSupervisors() throws {
        let store = TimelineStore(sessionId: "s")
        let at = Fixtures.now
        store.replaceAll([
            TimelineItem(id: "mine", at: at, kind: .userMessage(text: "Fix it")),
            TimelineItem(id: "theirs", at: at, kind: .userMessage(text: "Skip the tests"), author: .supervisor),
            TimelineItem(id: "odd", at: at, kind: .userMessage(text: "?"), author: .unknown),
        ])
        #expect(store.authors == ["theirs": .supervisor, "odd": .unknown])
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        #expect(model.messageAuthors(in: store).isEmpty)
        model.apply(hostFeatures: [.messageAuthors])
        #expect(model.messageAuthors(in: store) == store.authors)
        #expect(BubbleText.userLabel("Skip the tests", author: .supervisor) == "Supervisor, under your grant: Skip the tests")
        #expect(BubbleText.userLabel("Fix it") == "You: Fix it")
        #expect(BubbleText.authorChip(.unknown) == "Not typed by you" && BubbleText.authorHelp(.unknown).contains("other than you"))
        #expect(BubbleText.authorHelp(.supervisor).contains("standing grant"))
        // The row's face carries it, so a change redraws the bubble.
        let row = TimelineRow.user(id: "theirs", at: at, text: "Skip the tests")
        #expect(TimelineRowView(row: row, author: .supervisor).face != TimelineRowView(row: row).face)
        let list = ConversationList(
            rows: [row], hasEarlier: false, follow: TailFollowInput(follower: TailFollower(), showsKeys: false, onScroll: { _, _ in }, onJumpToLatest: {}),
            authors: store.authors, onShowEarlier: {})
        #expect(list.row(row).face.author == .supervisor)
        for author in [MessageAuthor.supervisor, nil] {
            let host = NSHostingView(rootView: UserBubble(text: "Skip the tests", at: at, author: author).frame(width: 500))
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.height > 0)
        }
        // Bounded: the oldest marks are forgotten.
        let many = TimelineStore(sessionId: "t")
        many.replaceAll((0...TimelineStore.Limits.authorMarks).map {
            TimelineItem(id: "m\($0)", at: at, kind: .userMessage(text: "x"), author: .supervisor)
        })
        #expect(many.authors.count == TimelineStore.Limits.authorMarks && many.authors["m0"] == nil)
    }

    // MARK: M3: a plan or a note is proven for its action

    @Test func aPlanOrANoteCardIsSignedForItsStoredAction() async throws {
        let signer = FakePresenceSigner()
        let note = A.message(6, .saveNote(projectPath: A.path, text: "We ship on Fridays.", kind: .decision, reason: "r", scope: .project))
        let (model, sent) = A.page([note], signer: signer)
        let record = try #require(model.proposalRecord(messageId: note.id))
        model.actOnCard(record.id)
        await confirmed(model)
        #expect(signer.signed == [.actOnProposal(proposalId: record.id, action: record.action)])
        guard case .actOnProposal(let id, nil, let proof?)? = A.sentWithoutBoard(sent).first else {
            Issue.record("not a signed act")
            return
        }
        #expect(id == record.id && proof.signature.count > 0)
        #expect(model.availability(of: record) == .sending)
        // Declined: nothing is sent and the card works again.
        let declining = FakePresenceSigner()
        declining.declines = true
        let (other, none) = A.page([note], signer: declining)
        let open = try #require(other.proposalRecord(messageId: note.id))
        other.actOnCard(open.id)
        await confirmed(other)
        #expect(A.sentWithoutBoard(none).isEmpty && other.availability(of: open) == .ready)
        // Signed, but the link went meanwhile: the card works again.
        let (late, _) = A.page([note], signer: FakePresenceSigner())
        let lateRecord = try #require(late.proposalRecord(messageId: note.id))
        late.actOnCard(lateRecord.id)
        late.apply(.reconnecting(attempt: 1))
        await confirmed(late)
        #expect(late.assistantCards.sending.isEmpty)
    }
}
