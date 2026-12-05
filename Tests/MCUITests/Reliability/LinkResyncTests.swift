import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// The MacBook's link drops mid-stream, mid-send and mid-decision (spec §7a row 3): on
/// return no row is missing or doubled, and nothing the user sent or decided is lost or
/// applied twice.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct LinkResyncTests {
    typealias F = TimelineFixtures
    var session: String { FlakyHost.session }

    private func texts(_ messages: [ClientMessage]) -> [String] {
        messages.compactMap { if case .sendText(_, let text, _, _, _, _) = $0 { text } else { nil } }
    }

    private func clientIds(_ messages: [ClientMessage]) -> [UUID] {
        messages.compactMap { if case .sendText(_, _, let id, _, _, _) = $0 { id } else { nil } }
    }

    // MARK: Rows

    @Test func rowsAfterADropAreIdenticalToAnUninterruptedRun() {
        let script = FlakyHost.longTurn()
        let control = FlakyHost.run(script: script, link: .steady)
        // Three drops mid-stream, each longer than the chip's delay.
        let dropped = FlakyHost.run(script: script, link: .drops(at: [0.3, 0.6, 0.9], for: 2.0))
        #expect(control.rows.count == 41)
        #expect(dropped.rows.map(\.id) == control.rows.map(\.id))
        #expect(dropped.rows == control.rows)
        // Each reconnect asked only for what came after the newest row held.
        let watches = dropped.sent.filter { if case .watchTimeline = $0 { true } else { false } }
        #expect(watches.count == 4)
        #expect(watches.dropFirst().allSatisfy { if case .watchTimeline(_, .some) = $0 { true } else { false } })
    }

    @Test func reconnectingAsksOnlyForWhatIsMissing() throws {
        let host = FlakyHost()
        F.long(count: 12).forEach(host.agentWrites)
        let lastSeen = try #require(host.model.selectedTimeline?.lastId)
        host.drop()
        F.long(count: 16).suffix(4).forEach(host.agentWrites)
        let before = host.sent.all.count
        host.restore()
        // The new link opens the grants again, exactly once; the timeline asks for the rest.
        #expect(host.sent.all.dropFirst(before).filter { $0 == .openGrants }.count == 1)
        #expect(host.sent.all.last { $0 != .openGrants } == .watchTimeline(sessionId: session, after: lastSeen))
        #expect(host.model.selectedTimeline?.rows.map(\.id) == F.long(count: 16).map(\.id).reduce(into: [String]()) { ids, id in
            // Consecutive tool calls share one strip, named by its first call.
            if id.hasPrefix("t-"), ids.last?.hasPrefix("t-") == true { return }
            ids.append(id)
        })
    }

    @Test func aResetKeepsTheScrollPositionAndTheUnconfirmedBubble() throws {
        let host = FlakyHost()
        let items = F.long(count: 600)
        items.forEach(host.agentWrites)
        let store = try #require(host.model.selectedTimeline)
        // A Studio that does not confirm messages: the bubble stays unconfirmed.
        host.model.apply(hostFeatures: [.ping])
        host.loseNextSend()
        host.type("and the docs")
        let echo = try #require(store.echoIds.last)
        // Then the reader scrolled up and opened earlier rows: row 20 is in view.
        store.showEarlier()
        store.showEarlier()
        host.model.conversationScrolled(distanceFromBottom: 4_000, byUser: true, in: session)
        #expect(!store.follower.isFollowing)
        let anchor = store.rows[20].id
        #expect(store.visibleRows.contains { $0.id == anchor })
        // The host restarted: it no longer holds the client's newest id, so it resets.
        host.restore(announcing: [.ping], resetTo: Array(items.dropLast()))
        #expect(store.state == .ready)
        #expect(store.visibleRows.contains { $0.id == anchor })
        #expect(!store.follower.isFollowing)
        #expect(store.visibleRows.last?.id == echo)
    }

    // MARK: Messages

    @Test func typingAndSendingWorkWhileDisconnected() {
        let host = FlakyHost()
        host.drop()
        host.type("one")
        host.type("two")
        #expect(host.model.held(for: session).map(\.text) == ["one", "two"])
        #expect(host.model.composerState(session) == .live)
        #expect(host.model.composerDraft(for: session).isEmpty)
        let ids = host.model.held(for: session).map(\.id)
        host.restore()
        // In order, with the ids they were held with, each taken once.
        #expect(texts(host.sent.all).suffix(2) == ["one", "two"])
        #expect(clientIds(host.sent.all).suffix(2) == ids)
        #expect(host.agentUserLines == ["one", "two"])
        #expect(host.model.held(for: session).isEmpty)
        #expect(host.model.selectedTimeline?.rows.suffix(2).map(\.id) == ids.map { $0.uuidString.lowercased() })
    }

    @Test func aMessageLostOnTheWayIsSentAgainOnce() throws {
        let host = FlakyHost()
        host.loseNextSend()
        host.type("x")
        #expect(host.agentUserLines.isEmpty)
        #expect(host.model.reconnectChip == nil)
        let id = try #require(host.model.pendingInputs(for: session).first?.id)
        host.restore()
        #expect(clientIds(host.sent.all).filter { $0 == id }.count == 2)
        #expect(host.agentUserLines == ["x"])
        #expect(host.model.pendingInputs(for: session).isEmpty)
    }

    @Test func anIdleStudiosFeaturesAloneTeachThatItConfirms() throws {
        // The features come after the snapshot and nothing follows them: no event, no
        // answer. That alone must tell the client a repeat is safe.
        let host = FlakyHost()
        host.drop()
        host.restore()
        host.loseNextSend()
        host.type("x")
        let id = try #require(host.model.pendingInputs(for: session).first?.id)
        host.restore()
        #expect(clientIds(host.sent.all).filter { $0 == id }.count == 2)
        #expect(host.agentUserLines == ["x"])
    }

    @Test func heldSendsToASessionNowInATerminalGoWithANote() {
        let host = FlakyHost(sessions: [Fixtures.sessions[0].with(drive: .terminal)] + Fixtures.sessions.dropFirst())
        host.drop()
        host.model.sendText(sessionId: session, text: "one")
        host.model.sendText(sessionId: session, text: "two")
        host.restore()
        #expect(texts(host.sent.all).isEmpty)
        #expect(host.model.heldSends.isEmpty)
        #expect(host.model.toast?.kind == .info)
        #expect(host.model.toast?.message == "2 waiting messages were not sent: their sessions are open in a terminal.")
        #expect(AppModel.inTerminalMessage([HeldSend(id: UUID(), sessionId: session, text: "x", heldAt: Fixtures.now)])
            == "Not sent: “x” (the session is open in a terminal).")
    }

    @Test func aSignedApprovalConfirmedAfterTheDropIsNotSentUnsigned() async throws {
        let host = FlakyHost(pending: Fixtures.decisions)
        let signer = DroppingSigner { host.drop() }
        host.model.presenceSigner = signer
        let record = try #require(Fixtures.decisions.first { AppLock.isDangerous($0) })
        host.model.decide(id: record.id, verdict: .allow)
        #expect(await until { host.model.toast != nil })
        #expect(host.model.toast?.message == AppModel.reconfirmMessage)
        #expect(host.model.queuedActions.isEmpty)
        #expect(!host.sent.all.contains { if case .decide = $0 { true } else { false } })
        #expect(host.model.pending.contains { $0.id == record.id })
    }

    @Test func aMessageWhoseAnswerWasLostIsNotTakenTwice() throws {
        let host = FlakyHost()
        host.loseNextAnswer()
        host.type("x")
        // The host took it; the client never heard so.
        #expect(host.agentUserLines == ["x"])
        let id = try #require(host.model.pendingInputs(for: session).first?.id)
        host.type("y")
        host.restore()
        // Sent again under its own id (the host acknowledges it), before what was held.
        #expect(Array(clientIds(host.sent.all).suffix(2).prefix(1)) == [id])
        #expect(host.agentUserLines == ["x", "y"])
        let rows = try #require(host.model.selectedTimeline?.rows)
        #expect(rows.filter { $0.id == id.uuidString.lowercased() }.count == 1)
    }

    @Test func aMessageSentAgainKeepsItsMentions() throws {
        let host = FlakyHost()
        let file = Mention(kind: .file, name: "README.md", path: "README.md")
        let id = UUID()
        host.loseNextAnswer()
        host.model.deliver("see @README.md", to: session, clientId: id, mentions: [file])
        host.pump()
        host.restore()
        let again = host.sent.all.filter { if case .sendText(_, _, id?, _, _, _) = $0 { true } else { false } }
        #expect(again.count == 2)
        #expect(again.last == .sendText(sessionId: session, text: "see @README.md", clientId: id, mentions: [file]))
    }

    /// A reader back at the bottom no longer needs the window kept wide after a reset.
    @Test func aReaderBackAtTheNewestRowLetsTheKeptWindowGo() throws {
        let host = FlakyHost()
        let items = F.long(count: 600)
        items.forEach(host.agentWrites)
        #expect(host.model.selectedTimeline?.visibleRows.count == TimelineStore.Limits.window)
        host.model.conversationScrolled(distanceFromBottom: 4_000, byUser: true, in: session)
        // The host restarted with only the start of the conversation: the window waits for the rest.
        host.drop()
        host.restore(resetTo: Array(items.prefix(100)))
        #expect(host.model.link.windowFloors[session] != nil)
        host.model.conversationScrolled(distanceFromBottom: 0, byUser: true, in: session)
        host.agentWrites(F.user("u-new", 99_999, "and now"))
        #expect(host.model.link.windowFloors[session] == nil)
    }

    @Test func aStudioThatDoesNotConfirmIsNeverSentARepeat() throws {
        let host = FlakyHost()
        host.model.apply(hostFeatures: [.ping])
        host.loseNextSend()
        host.type("x")
        let id = try #require(host.model.pendingInputs(for: session).first?.id)
        host.restore(announcing: [.ping])
        #expect(clientIds(host.sent.all).filter { $0 == id }.count == 1)
        // Its chip stays, and says so once it has waited.
        #expect(host.model.pendingInputs(for: session).map(\.id) == [id])
    }

    @Test func newMessagesWaitForTheCatchUp() {
        let host = FlakyHost()
        host.drop()
        host.type("held")
        // The link is back but the snapshot has not come: a new message waits behind the held one.
        host.model.apply(.connected)
        host.model.setComposerDraft("new", for: session)
        host.model.sendComposer()
        #expect(texts(host.sent.all).isEmpty)
        #expect(host.model.held(for: session).map(\.text) == ["held", "new"])
        host.restore()
        #expect(texts(host.sent.all) == ["held", "new"])
    }

    // MARK: Approvals

    @Test func pendingApprovalsAreTheSameCardsAfterAReconnect() throws {
        let host = FlakyHost(pending: Fixtures.decisions)
        let model = host.model
        model.show(.inbox)
        let focused = try #require(model.cards.dropFirst().first?.id)
        model.selection.decisionId = focused
        let before = model.pending
        let focusBefore = model.focus.current
        var arrivals: [AttentionItem] = []
        model.attention.onChange = { arrived, _ in arrivals += arrived }
        host.drop()
        host.advance(5)
        host.restore()
        #expect(model.pending == before)
        #expect(model.selection.decisionId == focused)
        #expect(model.focus.current == focusBefore)
        #expect(arrivals.isEmpty)
        #expect(model.toast == nil)
    }

    @Test func aDecisionLostOnTheWayIsSentAgainOnce() throws {
        let host = FlakyHost(pending: Fixtures.decisions)
        host.loseNextSend()
        host.model.decide(id: Fixtures.id(1), verdict: .allow)
        host.pump()
        host.restore()
        let decides = host.sent.all.filter { $0 == .decide(id: Fixtures.id(1), verdict: .allow, message: nil) }
        // Once lost, once again after the snapshot still listed it; never a third time.
        #expect(decides.count == 2)
        host.drop()
        host.restore()
        #expect(host.sent.all.filter { $0 == .decide(id: Fixtures.id(1), verdict: .allow, message: nil) }.count == 2)
        #expect(host.model.pending.contains { $0.id == Fixtures.id(1) })
    }
}

/// Signs, but the link drops while the person confirms with Touch ID.
final class DroppingSigner: PresenceSigning, @unchecked Sendable {
    let hasKey = true
    private let whileConfirming: @MainActor @Sendable () -> Void

    init(whileConfirming: @escaping @MainActor @Sendable () -> Void) {
        self.whileConfirming = whileConfirming
    }

    func sign(_ statement: PresenceStatement, reason: String) async -> PresenceProof? {
        await whileConfirming()
        return PresenceProof(signedAt: Fixtures.now, signature: Data([1, 2, 3]))
    }
}
