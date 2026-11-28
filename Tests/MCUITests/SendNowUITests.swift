import AppKit
import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// "Send now" (Control-Return): routed per agent and status.
@MainActor
struct SendNowModelTests {
    let sent = SentMessages()
    static let claude = "s-c04e"
    static let codex = "s-9b10"

    func makeModel(
        claudeStatus: SessionStatus = .working, connection: ConnectionState = .connected
    ) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        let sessions = Fixtures.sessions.map { $0.id == Self.claude ? $0.with(status: claudeStatus, lastActivity: $0.lastActivity) : $0 }
        model.apply(.event(seq: 1, .snapshot(sessions: sessions, pending: [])))
        model.apply(connection)
        return model
    }

    func draft(_ text: String, in sessionId: String, of model: AppModel) {
        model.select(session: sessionId)
        model.composerDraft = text
    }

    @Test func aWorkingClaudeSessionGetsItNow() {
        let model = makeModel()
        draft("  stop and fix the test \n", in: Self.claude, of: model)
        model.sendComposerNow()
        #expect(sent.all.last == .sendNow(sessionId: Self.claude, text: "stop and fix the test"))
        #expect(model.composerDraft.isEmpty)
        #expect(model.queuedBubbles(for: Self.claude).map(\.text) == ["stop and fix the test"])
    }

    @Test(arguments: [SessionStatus.idle, .waitingOnMe, .errored])
    func otherwiseClaudeGetsAnOrdinarySend(_ status: SessionStatus) {
        let model = makeModel(claudeStatus: status)
        draft("go on", in: Self.claude, of: model)
        model.sendComposerNow()
        #expect(sent.all.last == .sendText(sessionId: Self.claude, text: "go on"))
        #expect(model.composerDraft.isEmpty)
    }

    @Test func codexAlwaysGetsAnOrdinarySend() {
        let model = makeModel()
        #expect(model.sessions.first { $0.id == Self.codex }?.status == .working)
        #expect(!model.canSendNow(Self.codex))
        draft("go on", in: Self.codex, of: model)
        model.sendComposerNow()
        #expect(sent.all.last == .sendText(sessionId: Self.codex, text: "go on"))
    }

    @Test func anEmptyDraftSendsWhatClaudeHasQueued() {
        let model = makeModel()
        draft(" ", in: Self.claude, of: model)
        model.sendComposerNow()
        #expect(sent.all.last == .sendNow(sessionId: Self.claude, text: ""))
        #expect(model.queuedBubbles(for: Self.claude).isEmpty)
    }

    @Test func anEmptyDraftToAnIdleSessionSendsNothing() {
        let model = makeModel(claudeStatus: .idle)
        draft("", in: Self.claude, of: model)
        let before = sent.all.count
        model.sendComposerNow()
        #expect(sent.all.count == before)
    }

    @Test func withoutASelectionNothingIsSent() {
        let model = makeModel()
        let before = sent.all.count
        model.sendComposerNow()
        #expect(sent.all.count == before)
    }

    /// Mid-reconnect the message waits as an ordinary one: "now" would be stale by then.
    @Test func whileReconnectingTheDraftWaitsAsAnOrdinaryMessage() {
        let model = makeModel(connection: .reconnecting(attempt: 1))
        draft("stop", in: Self.claude, of: model)
        let before = sent.all.count
        model.sendComposerNow()
        #expect(sent.all.count == before)
        #expect(model.queuedActions.count == 1)
        #expect(!model.canSendNow(Self.claude))
    }

    @Test func theBubbleButtonSendsTheQueueOnlyWhileItCanAct() {
        let model = makeModel()
        model.sendQueuedNow(sessionId: Self.claude)
        #expect(sent.all.last == .sendNow(sessionId: Self.claude, text: ""))
        let before = sent.all.count
        model.sendQueuedNow(sessionId: Self.codex)
        model.sendQueuedNow(sessionId: "gone")
        #expect(sent.all.count == before)
        #expect(!makeModel(claudeStatus: .idle).canSendNow(Self.claude))
        #expect(!makeModel(connection: .failed("no route")).canSendNow(Self.claude))
    }
}

/// The composer's side: Control-Return reaches `onSendNow` through AppKit's key bindings.
@MainActor
struct SendNowComposerTests {
    @Test func controlReturnIsSendNow() {
        #expect(EditorCommand(#selector(NSResponder.insertLineBreak(_:)), shift: false, option: false) == .sendNow)
        #expect(SlashSuggestions().handle(.sendNow, text: "/c", items: SlashCommands.claude) == nil)
    }

    @Test func sendNowNeedsAComposerThatSends() {
        var calls = 0
        let composer = { (reason: String?, canSend: Bool, sending: Bool) in
            Composer(
                text: .constant(""), isFocused: .constant(true), agent: .claude, permissionMode: .rules,
                canSend: canSend, isSending: sending, disabledReason: reason, onSendNow: { calls += 1 }, onSend: {})
        }
        composer(nil, true, false).sendNow()
        #expect(calls == 1)
        composer(Composer.disconnected, true, false).sendNow()
        composer(nil, false, false).sendNow()
        composer(nil, true, true).sendNow()
        #expect(calls == 1)
        // Without a handler it does nothing.
        Composer(text: .constant(""), isFocused: .constant(true), agent: .codex, permissionMode: .rules, onSend: {})
            .sendNow()
    }

    @Test func theSendPillsTooltipNamesTheKeys() {
        #expect(Composer.sendHelp(.claude).contains("Control-Return sends now"))
        #expect(!Composer.sendHelp(.codex).contains("Control-Return"))
        #expect(Composer.sendHelp(.unknown) == Composer.sendHelp(.codex))
    }

    @Test func controlReturnInTheEditorCallsSendNowAndTypesNothing() async throws {
        let box = ComposerBox()
        var nows = 0
        let tests = ComposerWindowTests()
        let (window, _) = try await tests.host(ComposerHarness(box: box, onSendNow: { nows += 1 }))
        try await tests.type("stop", in: window)
        try await tests.press(ComposerWindowTests.enter, code: 36, .control, in: window)
        #expect(nows == 1)
        #expect(box.text == "stop")
        #expect(box.sent.isEmpty)
    }

    /// Editors without "send now" (the supervisor's) keep AppKit's line break.
    @Test func withoutSendNowControlReturnBreaksTheLine() async throws {
        let box = ComposerBox()
        let tests = ComposerWindowTests()
        let (window, _) = try await tests.host(ComposerHarness(box: box))
        try await tests.type("a", in: window)
        try await tests.press(ComposerWindowTests.enter, code: 36, .control, in: window)
        try await tests.type("b", in: window)
        #expect(box.text.count == 3)
        #expect(box.sent.isEmpty)
    }
}

/// The queued bubble's "Send now" pill, offered while Claude works.
@MainActor
@Suite(.snapshots(record: .missing))
struct SendNowBubbleTests {
    @Test func freshBubblesOfferSendNowStaleOnesDoNot() {
        let list = ConversationList(
            rows: TimelineFixtures.rows(TimelineFixtures.short),
            hasEarlier: false,
            follow: .following,
            queued: [QueuedBubbleSnapshotTests.stale, QueuedBubbleSnapshotTests.fresh],
            onSendNow: {},
            onShowEarlier: {}
        )
        assertAppearances(
            of: list.background(ConversationSnapshotTests.backdrop), size: CGSize(width: 960, height: 560),
            named: "conversation-queued-send-now")
    }

    @Test func thePillSendsNow() {
        var sends = 0
        let bubble = QueuedBubble(
            message: QueuedBubbleSnapshotTests.fresh, agentName: "Claude", onSendNow: { sends += 1 },
            onOpenTerminal: {})
        bubble.onSendNow?()
        #expect(sends == 1)
        #expect(QueuedText.sendNowKey == "⌃↩")
    }

    /// The session view offers it only while it can act.
    @Test func theSessionViewOffersItOnlyForAWorkingClaudeSession() throws {
        let tests = SendNowModelTests()
        let model = tests.makeModel()
        let body = { (id: String) throws in
            ConversationBody(
                model: model, session: SessionRowModel(try #require(model.sessions.first { $0.id == id })), store: nil)
        }
        #expect(try body(SendNowModelTests.codex).sendNow == nil)
        let sendNow = try #require(try body(SendNowModelTests.claude).sendNow)
        sendNow()
        #expect(tests.sent.all.last == .sendNow(sessionId: SendNowModelTests.claude, text: ""))
    }
}
