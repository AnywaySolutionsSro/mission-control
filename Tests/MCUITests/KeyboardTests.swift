import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

struct FakeKeyPress: KeyEventRepresentable {
    let key: KeyEquivalent
    let modifiers: EventModifiers
}

/// `KeyMap` answers for a list with nothing open (the router's sidebar focus).
struct KeyMapTests {
    static let plainKeys: [(Character, KeyIntent)] = [
        ("j", .moveNext),
        (KeyEquivalent.downArrow.character, .moveNext),
        ("k", .movePrevious),
        (KeyEquivalent.upArrow.character, .movePrevious),
        ("r", .reply),
        ("o", .openLiveView),
        (KeyEquivalent.return.character, .openLiveView),
        ("/", .focusSearch),
        ("?", .showShortcuts),
        (KeyEquivalent.escape.character, .cancel),
    ]

    @Test(arguments: plainKeys)
    func plainKeyMapsToIntent(key: Character, intent: KeyIntent) {
        #expect(KeyMap.intent(for: KeyInput(key: key, modifiers: [])) == intent)
    }

    @Test func capsLockIsIgnored() {
        #expect(KeyMap.intent(for: KeyInput(key: "j", modifiers: .capsLock)) == .moveNext)
    }

    @Test func commandShortcuts() {
        #expect(KeyMap.intent(for: KeyInput(key: "n", modifiers: .command)) == .newSession)
        #expect(KeyMap.intent(for: KeyInput(key: "0", modifiers: .command)) == .showArea(.home))
        #expect(KeyMap.intent(for: KeyInput(key: "1", modifiers: .command)) == .showArea(.inbox))
        #expect(KeyMap.intent(for: KeyInput(key: "2", modifiers: .command)) == .showArea(.sessions))
        #expect(KeyMap.intent(for: KeyInput(key: "3", modifiers: .command)) == .showArea(.decided))
        #expect(KeyMap.intent(for: KeyInput(key: "4", modifiers: .command)) == .showArea(.supervisor))
        #expect(KeyMap.intent(for: KeyInput(key: "5", modifiers: .command)) == .showArea(.dashboard))
        #expect(KeyMap.intent(for: KeyInput(key: "6", modifiers: .command)) == nil)
        #expect(KeyMap.intent(for: KeyInput(key: "f", modifiers: .command)) == .focusSearch)
        #expect(KeyMap.intent(for: KeyInput(key: "/", modifiers: .command)) == .showShortcuts)
    }

    /// The old approve and deny keys are gone; with no card focused `y` and `n` are nothing.
    @Test func unmappedKeysAndModifiersAreIgnored() {
        #expect(KeyMap.intent(for: KeyInput(key: "x", modifiers: [])) == nil)
        for key in "adyn" {
            #expect(KeyMap.intent(for: KeyInput(key: key, modifiers: [])) == nil)
        }
        #expect(KeyMap.intent(for: KeyInput(key: "j", modifiers: .option)) == nil)
        #expect(KeyMap.intent(for: KeyInput(key: "j", modifiers: .shift)) == nil)
        #expect(KeyMap.intent(for: KeyInput(key: "y", modifiers: [.command, .shift])) == nil)
    }

    @Test func keyInputFromAKeyEvent() {
        let input = KeyInput(FakeKeyPress(key: "j", modifiers: .command))
        #expect(input == KeyInput(key: "j", modifiers: .command))
    }
}

@MainActor
struct KeyboardTests {
    let sent = SentMessages()
    let clock = TestClock()

    func makeModel() -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: Fixtures.now, clock: { clock.date })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        return model
    }

    func press(_ model: AppModel, _ key: Character, _ modifiers: EventModifiers = []) -> Bool {
        model.handle(KeyInput(key: key, modifiers: modifiers))
    }

    /// In the inbox the selected card is the focused one: `y` allows it.
    @Test func jkMoveAndYAllows() {
        let model = makeModel()
        #expect(model.focus.current == .approval(Fixtures.id(1)))
        #expect(press(model, "j"))
        #expect(press(model, "j"))
        #expect(press(model, "k"))
        #expect(model.focus.current == .approval(Fixtures.id(2)))
        #expect(press(model, "y"))
        #expect(sent.all == [.decide(id: Fixtures.id(2), verdict: .allow, message: nil)])
    }

    /// A key decision moves the selection to the next card, whose keys then settle: the same
    /// key pressed twice (or held) never decides two cards. On Home too.
    @Test func afterAKeyDecisionTheNextInboxCardsKeysSettle() {
        for area in [AppArea.inbox, .home] {
            let sent = SentMessages()
            let model = makeModel()
            model.show(area)
            model.onSend = { if case .decide = $0 { sent.record($0) } }
            #expect(press(model, "y"))
            #expect(model.focus.current == .sidebar || model.focus.current.isApprovalCard)
            #expect(model.isSettling)
            for key in "yan" {
                #expect(!press(model, key))
            }
            #expect(sent.all.count == 1)
            #expect(!model.isReplying)
            clock.advance(AppModel.settleDuration + 0.1)
            #expect(!model.isSettling)
            #expect(press(model, "y"))
            #expect(sent.all.count == 2)
        }
    }

    /// Moving the selection yourself, or deciding by a click, settles nothing.
    @Test func movingTheSelectionOrAClickDoesNotSettle() {
        let clicked = makeModel()
        clicked.onSend = { _ in }
        clicked.decide(id: Fixtures.id(1), verdict: .allow)
        #expect(clicked.focus.current == .approval(Fixtures.id(2)))
        #expect(!clicked.isSettling)
        let model = makeModel()
        #expect(press(model, "j"))
        #expect(!model.isSettling)
        #expect(press(model, "y"))
        #expect(sent.all == [.decide(id: Fixtures.id(2), verdict: .allow, message: nil)])
    }

    /// `n` opens the note field and Return denies: two keys, with or without a note.
    @Test func nThenReturnDeniesAndRReplies() {
        let model = makeModel()
        #expect(press(model, "n"))
        #expect(model.isReplying)
        #expect(sent.all.isEmpty)
        model.submitReply()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: nil)])
        #expect(!model.isReplying)
        clock.advance(AppModel.settleDuration + 0.1)
        #expect(press(model, "r"))
        #expect(model.isReplying)
        model.replyDraft = "  use a branch  "
        model.submitReply()
        #expect(sent.all.last == .decide(id: Fixtures.id(2), verdict: .deny, message: "use a branch"))
        // With no reply open Return in a stale field sends nothing.
        model.submitReply()
        #expect(sent.all.count == 2)
    }

    @Test func theOldApproveAndDenyKeysDoNothing() {
        let model = makeModel()
        #expect(!press(model, "a"))
        #expect(!press(model, "d"))
        #expect(sent.all.isEmpty)
        #expect(!model.isReplying)
    }

    @Test func letterKeysAreIgnoredWhileReplying() {
        let model = makeModel()
        model.beginReply()
        model.setEditing(.reply, true)
        #expect(!press(model, "y"))
        #expect(!press(model, "?", .shift))
        #expect(press(model, KeyEquivalent.escape.character))
        #expect(!model.isReplying)
        #expect(sent.all.isEmpty)
    }

    @Test func decisionKeysNeedACardOnScreen() {
        let model = makeModel()
        #expect(press(model, "2", .command))
        #expect(model.selection.area == .sessions)
        #expect(model.focus.current == .sidebar)
        #expect(!press(model, "y"))
        #expect(!press(model, "n"))
        #expect(!press(model, "r"))
        #expect(sent.all.isEmpty)
    }

    @Test func openLiveViewFromInboxAndSessions() {
        let model = makeModel()
        #expect(press(model, "o"))
        #expect(model.selection == InboxSelection(area: .sessions, decisionId: Fixtures.id(1), sessionId: "s-7f3a"))
        // The session opens on its composer, where `o` is text; on the conversation it is the
        // app's key.
        #expect(!press(model, "o"))
        #expect(model.perform(.focusConversation))
        #expect(press(model, "o"))
        // With the live terminal showing, plain keys belong to the session.
        model.handToTerminal()
        #expect(!press(model, "o"))
        #expect(model.selection.area == .sessions)
        model.show(.inbox)
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(!press(model, "o"))
    }

    @Test func newSessionAndSheetCapturesKeys() {
        let model = makeModel()
        #expect(press(model, "n", .command))
        #expect(model.isComposingSession)
        // The panel's keys are its own; the window's shortcuts wait.
        #expect(!press(model, "n", .command))
        #expect(!press(model, "2", .command))
        #expect(model.selection.area == .inbox)
        #expect(press(model, KeyEquivalent.escape.character))
        #expect(!model.isComposingSession)
    }

    /// ⌘ shortcuts are the window's, whatever text field has focus: typing in the composer,
    /// the search field or a reply never swallows ⌘N, ⌘F or ⌘0…4.
    @Test func commandShortcutsWorkWhileATextFieldHasFocus() {
        let model = makeModel()
        model.setEditing(.search, true)
        model.setEditing(.threadMessage, true)
        #expect(press(model, "2", .command))
        #expect(model.selection.area == .sessions)
        #expect(press(model, "f", .command))
        #expect(press(model, "n", .command))
        #expect(model.isComposingSession)
        // Plain keys still belong to the field.
        model.cancelNewSession()
        model.setEditing(.search, true)
        #expect(!press(model, "j"))
        let focusRequests = model.searchFocusToken
        #expect(!model.perform(.focusSearch))
        #expect(model.searchFocusToken == focusRequests)
        // The menu's New Session is a ⌘ chord too.
        #expect(model.perform(.newSession, isCommandChord: true))
        #expect(model.isComposingSession)
    }

    /// A ⌘ chord widens only the window's shortcuts: no caller can approve, deny or reply
    /// while a field or a reply is open by claiming a command chord.
    @Test(arguments: [KeyIntent.approvalAllow, .approvalDeny, .approvalAllowForSession, .reply])
    func aCommandChordNeverDecidesWhileTyping(intent: KeyIntent) {
        let sent = SentMessages()
        let model = makeModel()
        model.onSend = { sent.record($0) }
        model.setEditing(.search, true)
        #expect(!model.perform(intent, isCommandChord: true))
        model.setEditing(.search, false)
        model.beginReply()
        #expect(!model.perform(intent, isCommandChord: true))
        #expect(!sent.all.contains { if case .decide = $0 { true } else { false } })
    }

    @Test func slashFocusesSearchAndEscapeClearsIt() {
        let model = makeModel()
        #expect(press(model, "/"))
        #expect(model.searchFocusToken == 1)
        model.query = "atelier"
        #expect(press(model, KeyEquivalent.escape.character))
        #expect(model.query.isEmpty)
        #expect(!press(model, KeyEquivalent.escape.character))
    }

    @Test func areaShortcuts() {
        let model = makeModel()
        #expect(press(model, "3", .command))
        #expect(model.selection.area == .decided)
        #expect(press(model, "1", .command))
        #expect(model.selection.area == .inbox)
    }

    @Test func unmappedKeyIsNotHandled() {
        let model = makeModel()
        #expect(!press(model, "z"))
    }
}
