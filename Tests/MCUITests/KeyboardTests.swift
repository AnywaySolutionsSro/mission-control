import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

struct FakeKeyPress: KeyEventRepresentable {
    let key: KeyEquivalent
    let modifiers: EventModifiers
}

struct KeyMapTests {
    static let plainKeys: [(Character, KeyIntent)] = [
        ("j", .moveNext),
        (KeyEquivalent.downArrow.character, .moveNext),
        ("k", .movePrevious),
        (KeyEquivalent.upArrow.character, .movePrevious),
        ("a", .approve),
        ("d", .deny),
        ("r", .reply),
        ("o", .openLiveView),
        (KeyEquivalent.return.character, .openLiveView),
        ("/", .focusSearch),
        (KeyEquivalent.escape.character, .cancel),
    ]

    @Test(arguments: plainKeys)
    func plainKeyMapsToIntent(key: Character, intent: KeyIntent) {
        #expect(KeyMap.intent(for: KeyInput(key: key, modifiers: [])) == intent)
    }

    @Test func capsLockIsIgnored() {
        #expect(KeyMap.intent(for: KeyInput(key: "a", modifiers: .capsLock)) == .approve)
    }

    @Test func commandShortcuts() {
        #expect(KeyMap.intent(for: KeyInput(key: "n", modifiers: .command)) == .newSession)
        #expect(KeyMap.intent(for: KeyInput(key: "0", modifiers: .command)) == .showArea(.home))
        #expect(KeyMap.intent(for: KeyInput(key: "1", modifiers: .command)) == .showArea(.inbox))
        #expect(KeyMap.intent(for: KeyInput(key: "2", modifiers: .command)) == .showArea(.sessions))
        #expect(KeyMap.intent(for: KeyInput(key: "3", modifiers: .command)) == .showArea(.decided))
        #expect(KeyMap.intent(for: KeyInput(key: "4", modifiers: .command)) == .showArea(.dashboard))
        #expect(KeyMap.intent(for: KeyInput(key: "5", modifiers: .command)) == nil)
        #expect(KeyMap.intent(for: KeyInput(key: "f", modifiers: .command)) == .focusSearch)
    }

    @Test func unmappedKeysAndModifiersAreIgnored() {
        #expect(KeyMap.intent(for: KeyInput(key: "x", modifiers: [])) == nil)
        #expect(KeyMap.intent(for: KeyInput(key: "a", modifiers: .option)) == nil)
        #expect(KeyMap.intent(for: KeyInput(key: "a", modifiers: .shift)) == nil)
        #expect(KeyMap.intent(for: KeyInput(key: "a", modifiers: [.command, .shift])) == nil)
    }

    @Test func keyInputFromAKeyEvent() {
        let input = KeyInput(FakeKeyPress(key: "j", modifiers: .command))
        #expect(input == KeyInput(key: "j", modifiers: .command))
    }
}

@MainActor
struct KeyboardTests {
    let sent = SentMessages()

    func makeModel() -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        return model
    }

    func press(_ model: AppModel, _ key: Character, _ modifiers: EventModifiers = []) -> Bool {
        model.handle(KeyInput(key: key, modifiers: modifiers))
    }

    @Test func jkMoveAndAApproves() {
        let model = makeModel()
        #expect(press(model, "j"))
        #expect(press(model, "j"))
        #expect(press(model, "k"))
        #expect(press(model, "a"))
        #expect(sent.all == [.decide(id: Fixtures.id(2), verdict: .allow, message: nil)])
    }

    @Test func dDeniesAndRReplies() {
        let model = makeModel()
        #expect(press(model, "d"))
        #expect(press(model, "r"))
        #expect(model.isReplying)
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: nil)])
    }

    @Test func letterKeysAreIgnoredWhileReplying() {
        let model = makeModel()
        model.beginReply()
        #expect(!press(model, "a"))
        #expect(press(model, KeyEquivalent.escape.character))
        #expect(!model.isReplying)
        #expect(sent.all.isEmpty)
    }

    @Test func decisionKeysOnlyWorkInTheInbox() {
        let model = makeModel()
        #expect(press(model, "2", .command))
        #expect(model.selection.area == .sessions)
        #expect(!press(model, "a"))
        #expect(!press(model, "d"))
        #expect(!press(model, "r"))
        #expect(sent.all.isEmpty)
    }

    @Test func openLiveViewFromInboxAndSessions() {
        let model = makeModel()
        #expect(press(model, "o"))
        #expect(model.selection == InboxSelection(area: .sessions, decisionId: Fixtures.id(1), sessionId: "s-7f3a"))
        // In the conversation pane the keys stay the app's.
        #expect(press(model, "o"))
        // With the live terminal showing, plain keys belong to the session.
        model.sessionPane = .terminal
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
    @Test(arguments: [KeyIntent.approve, .deny, .reply])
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

    /// No ⌘ or ⌘⇧ key maps to a decision at all.
    @Test func noCommandKeyIsADecision() {
        let decisions: [KeyIntent] = [.approve, .deny, .reply]
        for code in UInt8(32)...UInt8(126) {
            let key = Character(UnicodeScalar(code))
            for modifiers in [EventModifiers.command, [.command, .shift]] {
                if let intent = KeyMap.intent(for: KeyInput(key: key, modifiers: modifiers)) {
                    #expect(!decisions.contains(intent))
                }
            }
        }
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
