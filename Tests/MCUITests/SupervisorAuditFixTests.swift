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

    static let host = "ssh:studio.example"

    static func grant(_ n: Int, scope: SupervisorGrant.Scope = .controlOwnSessions) -> SupervisorGrant {
        GrantUITests.grant(scope, id: n)
    }

    /// A connected client of a grants host, its identity known, with these grants live.
    static func model(_ live: [SupervisorGrant]) -> (AppModel, SentMessages) {
        let (model, sent) = GrantUITests.model(live: live)
        model.useHostIdentity(host)
        sent.clear()
        return (model, sent)
    }

    @Test func aRevokeWhileTheLinkIsDownIsKeptSaidAndSentWhenItReturns() {
        let first = Self.grant(1)
        let (model, sent) = Self.model([first])
        #expect(!model.grantsAreStale)
        model.apply(.reconnecting(attempt: 1))
        // The chip says what it shows may be out of date.
        #expect(model.grantsAreStale && model.hasLiveGrants)
        #expect(GrantChip.note(stale: true, pending: false) == GrantChip.staleNote)
        // ⌃⌘. is taken, nothing is sent, and the user is told; it keeps the grants shown now.
        #expect(model.handle(GrantUITests.revokeAll))
        #expect(model.revokeAllGrants())
        model.revokeGrant(first.id, interruptSessions: true)
        #expect(sent.all.isEmpty)
        #expect(model.grants.pendingRevokes.map(\.id) == [first.id, first.id])
        #expect(model.grants.pendingRevokes.map(\.interruptSessions) == [false, true])
        #expect(model.grants.pendingRevokes.allSatisfy { $0.host == Self.host && $0.at == Fixtures.now })
        #expect(model.toast?.message == AppModel.revokePending)
        #expect(GrantChip.note(stale: true, pending: true) == GrantChip.pendingNote)
        // The link returns: the revokes go first, each for its grant, then the grants are opened again.
        model.apply(.connected)
        #expect(sent.all == [
            .revokeGrants(id: first.id), .revokeGrants(id: first.id, interruptSessions: true), .openGrants,
        ])
        // Back, but stale until the host sends the grants again on the new link.
        #expect(model.grants.pendingRevokes.isEmpty && model.grantsAreStale)
        model.apply(.grants(GrantsState(enabled: true, live: [first], sessions: [])))
        #expect(!model.grantsAreStale)
        #expect(GrantChip.note(stale: false, pending: false) == nil)
        // Connected, both go at once: Revoke all as every grant, one grant by its id.
        sent.clear()
        #expect(model.revokeAllGrants())
        model.revokeGrant(first.id)
        #expect(sent.all == [.revokeGrants(id: nil), .revokeGrants(id: first.id)])
        // An older host never gets one, and nothing is kept for it.
        let older = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        older.apply(.connected)
        older.apply(hostFeatures: [.supervisorAssistant])
        older.revokeGrant(UUID())
        #expect(!older.revokeAllGrants() && older.grants.pendingRevokes.isEmpty)
    }

    /// Round 2: Revoke all pressed offline never ends a grant given after the press.
    @Test func aRevokeAllPressedOfflineNeverTouchesALaterGrant() {
        let shown = Self.grant(1)
        let (model, sent) = Self.model([shown])
        model.apply(.reconnecting(attempt: 1))
        #expect(model.revokeAllGrants())
        model.apply(.connected)
        let later = Self.grant(2, scope: .messageOwnSessions(maxPerHour: 4))
        model.apply(.grants(GrantsState(enabled: true, live: [shown, later], sessions: [])))
        #expect(sent.all.contains(.revokeGrants(id: shown.id)))
        #expect(!sent.all.contains(.revokeGrants(id: nil)) && !sent.all.contains(.revokeGrants(id: later.id)))
    }

    /// A revoke kept for one Studio is dropped, unsent, by another; so is one past its age, or
    /// one whose time is ahead of the clock.
    @Test func aRevokeForAnotherStudioOrTooOldIsDropped() {
        let grant = Self.grant(1)
        let (model, sent) = Self.model([grant])
        model.apply(.reconnecting(attempt: 1))
        model.revokeGrant(grant.id)
        model.useHostIdentity("ssh:another.example")
        model.apply(.connected)
        #expect(!sent.all.contains { if case .revokeGrants = $0 { true } else { false } })
        #expect(model.grants.pendingRevokes.isEmpty)
        let now = Fixtures.now
        let kept = PendingRevoke(id: grant.id, interruptSessions: false, at: now, host: Self.host)
        #expect(kept.isFor(host: Self.host, at: now.addingTimeInterval(PendingRevoke.maxAge)))
        #expect(!kept.isFor(host: Self.host, at: now.addingTimeInterval(PendingRevoke.maxAge + 1)))
        #expect(!kept.isFor(host: Self.host, at: now.addingTimeInterval(-1)))
        #expect(!kept.isFor(host: nil, at: now))
    }

    /// A revoke kept before this client knew its Studio names none (`""`), so it is dropped
    /// unsent: no Studio it could later name is known to be the one it was meant for.
    @Test func aRevokeKeptBeforeTheStudioIsKnownGoesNowhere() {
        let grant = Self.grant(1)
        let (model, sent) = GrantUITests.model(live: [grant])
        sent.clear()
        model.apply(.reconnecting(attempt: 1))
        model.revokeGrant(grant.id)
        #expect(model.grants.pendingRevokes.map(\.host) == [""])
        #expect(model.toast?.message == AppModel.revokePending)
        model.useHostIdentity(Self.host)
        model.apply(.connected)
        #expect(!sent.all.contains { if case .revokeGrants = $0 { true } else { false } })
        #expect(model.grants.pendingRevokes.isEmpty)
    }

    /// A revoke whose send fails stays kept for the next time; one that went is cleared.
    @Test func aFailedSendKeepsTheRevoke() {
        let (first, second) = (Self.grant(1), Self.grant(2, scope: .messageOwnSessions(maxPerHour: 4)))
        let (model, _) = Self.model([first, second])
        model.apply(.reconnecting(attempt: 1))
        model.revokeGrant(first.id)
        model.revokeGrant(second.id)
        // Offline, nothing is tried.
        var tried: [ClientMessage] = []
        model.flushPendingRevokes { tried.append($0); return true }
        #expect(tried.isEmpty && model.grants.pendingRevokes.count == 2)
        // Back, with a host that serves grants (set directly, so nothing flushes on its own):
        // the first send fails and stays; the second goes and is cleared.
        model.apply(hostFeatures: [.supervisorAssistant])
        model.apply(.connected)
        model.hostFeatures.insert(.grants)
        model.flushPendingRevokes { message in
            tried.append(message)
            return message != .revokeGrants(id: first.id)
        }
        #expect(tried == [.revokeGrants(id: first.id), .revokeGrants(id: second.id)])
        #expect(model.grants.pendingRevokes.map(\.id) == [first.id])
    }

    /// Each role names its Studio: a laptop by its SSH target, the Studio as itself.
    @Test func eachRoleNamesItsStudio() throws {
        let config = try #require(ClientConfig(host: "someone@studio.example", socketPath: "/tmp/x.sock"))
        #expect(AppShell.hostIdentity(role: .client, client: config) == "ssh:someone@studio.example")
        #expect(AppShell.hostIdentity(role: .client, client: nil) == "ssh:")
        #expect(AppShell.hostIdentity(role: .host, client: config) == "this-mac")
    }

    @Test func pendingRevokesAreKeptOnceAndBounded() {
        let store = SupervisorGrantsStore()
        let revoke = PendingRevoke(id: UUID(), interruptSessions: false, at: Fixtures.now, host: Self.host)
        store.queue(revoke)
        store.queue(PendingRevoke(id: revoke.id, interruptSessions: false, at: Fixtures.now.addingTimeInterval(1), host: Self.host))
        #expect(store.pendingRevokes == [revoke])
        for _ in 0..<(SupervisorGrantsStore.maxPendingRevokes + 3) {
            store.queue(PendingRevoke(id: UUID(), interruptSessions: false, at: Fixtures.now, host: Self.host))
        }
        #expect(store.pendingRevokes.count == SupervisorGrantsStore.maxPendingRevokes)
        store.keepPendingRevokes { _ in false }
        #expect(store.pendingRevokes.isEmpty)
    }

    /// A revoke kept while offline survives a quit: the next launch sends it once the link is up.
    @Test func aPendingRevokeSurvivesAQuit() {
        let name = "zf2-revokes-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let grant = Self.grant(1)
        let (model, _) = Self.model([grant])
        model.useRevokeMemory(PendingRevokeMemory(defaults: defaults))
        model.apply(.reconnecting(attempt: 1))
        #expect(model.revokeAllGrants())
        // The next launch, offline at first: it keeps the revoke and sends it when connected.
        let next = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let nextSent = SentMessages()
        next.onSend = { nextSent.record($0) }
        next.useHostIdentity(Self.host)
        next.useRevokeMemory(PendingRevokeMemory(defaults: defaults))
        #expect(next.grants.pendingRevokes.map(\.id) == [grant.id] && nextSent.all.isEmpty)
        next.apply(.connected)
        next.apply(hostFeatures: [.supervisorAssistant, .grants])
        #expect(nextSent.all.first == .revokeGrants(id: grant.id))
        #expect(next.grants.pendingRevokes.isEmpty && PendingRevokeMemory(defaults: defaults).load().isEmpty)
        // A value that does not read is none.
        defaults.set(Data("nope".utf8), forKey: PendingRevokeMemory.key)
        #expect(PendingRevokeMemory(defaults: defaults).load().isEmpty)
    }

    @Test func theChipDrawsItsNoteWhileOffline() {
        let (model, _) = Self.model([Self.grant(1)])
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
