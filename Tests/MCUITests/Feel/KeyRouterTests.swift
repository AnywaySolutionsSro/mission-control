import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Spec §8a.3: one table of keys. What a key means depends on where focus is.
struct KeyRouterTests {
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000041")!
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let composer = FocusTarget.composer(sessionId: "a")
    let conversation = FocusTarget.conversation(sessionId: "a")

    func intent(
        _ input: KeyInput, focus: FocusTarget, turnRunning: Bool = false, draftIsEmpty: Bool = true,
        caretOnFirstLine: Bool = true, caretOnLastLine: Bool = true, caretAtEnd: Bool = true,
        completionOpen: Bool = false, pendingApproval: UUID? = nil, offersSessionScope: Bool = false,
        canCancel: Bool = false, confirmsCard: Bool = false, lastEscapeAt: Date? = nil
    ) -> KeyIntent? {
        let context = KeyContext(
            turnRunning: turnRunning, draftIsEmpty: draftIsEmpty, caretOnFirstLine: caretOnFirstLine,
            caretOnLastLine: caretOnLastLine, caretAtEnd: caretAtEnd, completionOpen: completionOpen,
            pendingApproval: pendingApproval, offersSessionScope: offersSessionScope, canCancel: canCancel,
            confirmsCard: confirmsCard)
        return KeyRouter.intent(for: input, focus: focus, context: context, lastEscapeAt: lastEscapeAt, now: now)
    }

    // MARK: Escape

    @Test func escapeClosesFirstInterruptsSecondAndOtherwiseDoesNothing() {
        #expect(intent(.escape, focus: .transient(.palette), turnRunning: true) == .cancel)
        #expect(intent(.escape, focus: composer, turnRunning: true, completionOpen: true) == .cancel)
        #expect(intent(.escape, focus: composer, turnRunning: true, canCancel: true) == .cancel)
        #expect(intent(.escape, focus: composer, turnRunning: true) == .interrupt)
        #expect(intent(.escape, focus: conversation, turnRunning: true) == .interrupt)
        #expect(intent(.escape, focus: composer, turnRunning: false) == nil)
    }

    @Test func escapeNeverInterruptsFromACardAListOrATerminal() {
        #expect(intent(.escape, focus: .approval(id), turnRunning: true, pendingApproval: id) == .cancel)
        #expect(intent(.escape, focus: .sidebar, turnRunning: true) == .cancel)
        #expect(intent(.escape, focus: .terminal(sessionId: "a"), turnRunning: true) == nil)
        #expect(intent(.escape, focus: .transient(.completion), turnRunning: true) == .cancel)
    }

    @Test func doubleEscapeOpensRewindOnlyWhenIdleAndEmpty() {
        #expect(intent(.escape, focus: composer, lastEscapeAt: now - 0.3) == .openRewind)
        #expect(intent(.escape, focus: conversation, lastEscapeAt: now - 0.3) == .openRewind)
        #expect(intent(.escape, focus: composer, lastEscapeAt: now - KeyRouter.doubleEscape) == .openRewind)
        #expect(intent(.escape, focus: composer, lastEscapeAt: now - 0.6) == nil)
        #expect(intent(.escape, focus: composer, draftIsEmpty: false, lastEscapeAt: now - 0.3) == nil)
        #expect(intent(.escape, focus: composer, turnRunning: true, lastEscapeAt: now - 0.3) == .interrupt)
        // A clock that went backwards is no double press.
        #expect(intent(.escape, focus: composer, lastEscapeAt: now + 5) == nil)
    }

    // MARK: Approval card

    @Test func approvalKeysWorkOnlyOnAFocusedCard() {
        #expect(intent(.character("y"), focus: .approval(id), pendingApproval: id) == .approvalAllow)
        #expect(intent(.character("n"), focus: .approval(id), pendingApproval: id) == .approvalDeny)
        #expect(
            intent(.character("a"), focus: .approval(id), pendingApproval: id, offersSessionScope: true)
                == .approvalAllowForSession)
        // Never a plain allow.
        #expect(intent(.character("a"), focus: .approval(id), pendingApproval: id, offersSessionScope: false) == nil)
        // It is text.
        #expect(intent(.character("y"), focus: composer, pendingApproval: id) == nil)
        // The old approve and deny keys are gone.
        #expect(intent(.character("a"), focus: conversation, pendingApproval: id) == nil)
        #expect(intent(.character("d"), focus: conversation, pendingApproval: id) == nil)
        #expect(intent(.character("d"), focus: .approval(id), pendingApproval: id) == nil)
        #expect(intent(.character("y"), focus: .sidebar, pendingApproval: id) == nil)
    }

    @Test func approvalKeysNeedTheCardTheKeysActOn() {
        let stale = UUID(uuidString: "00000000-0000-0000-0000-000000000099")!
        #expect(intent(.character("y"), focus: .approval(stale), pendingApproval: id) == nil)
        #expect(intent(.character("y"), focus: .approval(id), pendingApproval: nil) == nil)
        // A capital is not the key.
        #expect(intent(KeyInput(key: "Y", modifiers: .shift), focus: .approval(id), pendingApproval: id) == nil)
    }

    @Test func aFocusedCardKeepsTheListKeys() {
        #expect(intent(.character("j"), focus: .approval(id), pendingApproval: id) == .moveNext)
        #expect(intent(.character("r"), focus: .approval(id), pendingApproval: id) == .reply)
        #expect(intent(.character("?"), focus: .approval(id)) == .showShortcuts)
    }

    // MARK: Composer

    @Test func historyKeysNeedTheCaretAtAnEdge() {
        #expect(intent(.up, focus: composer, caretOnFirstLine: true) == .historyPrevious)
        #expect(intent(.up, focus: composer, caretOnFirstLine: false) == nil)
        #expect(intent(.down, focus: composer, caretOnLastLine: true) == .historyNext)
        #expect(intent(.down, focus: composer, caretOnLastLine: false) == nil)
        // The list takes it.
        #expect(intent(.up, focus: composer, caretOnFirstLine: true, completionOpen: true) == nil)
        #expect(intent(.down, focus: .transient(.completion)) == nil)
    }

    @Test func tabAndRightAcceptACompletion() {
        #expect(intent(.tab, focus: composer, completionOpen: true) == .acceptCompletion)
        #expect(intent(.tab, focus: .transient(.completion)) == .acceptCompletion)
        #expect(intent(.tab, focus: composer, completionOpen: false) == nil)
        #expect(intent(.right, focus: composer, caretAtEnd: true, completionOpen: true) == .acceptCompletion)
        #expect(intent(.right, focus: composer, caretAtEnd: false, completionOpen: true) == nil)
        #expect(intent(.right, focus: composer, caretAtEnd: true, completionOpen: false) == nil)
    }

    @Test func shiftTabCyclesTheModeInEitherSpelling() {
        #expect(intent(.backtab, focus: composer) == .cycleMode)
        #expect(intent(KeyInput(key: KeyInput.backtabCharacter, modifiers: []), focus: composer) == .cycleMode)
        #expect(intent(KeyInput(key: KeyInput.backtabCharacter, modifiers: .shift), focus: composer) == .cycleMode)
        #expect(intent(.backtab, focus: conversation) == nil)
    }

    @Test func textInTheComposerIsText() {
        for key in "abcdjkoprynY/?1 " {
            #expect(intent(.character(key), focus: composer) == nil)
        }
        #expect(intent(.return, focus: composer) == nil)
    }

    // MARK: Lists, transients, the terminal

    @Test func listKeysWorkOnTheListsOnly() {
        for focus in [conversation, FocusTarget.sidebar] {
            #expect(intent(.character("j"), focus: focus) == .moveNext)
            #expect(intent(.down, focus: focus) == .moveNext)
            #expect(intent(.character("k"), focus: focus) == .movePrevious)
            #expect(intent(.up, focus: focus) == .movePrevious)
            #expect(intent(.character("o"), focus: focus) == .openLiveView)
            #expect(intent(.return, focus: focus) == .openLiveView)
            #expect(intent(.character("r"), focus: focus) == .reply)
            #expect(intent(.character("p"), focus: focus) == .openProject)
            #expect(intent(.character("/"), focus: focus) == .focusSearch)
            #expect(intent(.character("?"), focus: focus) == .showShortcuts)
            #expect(intent(KeyInput(key: "?", modifiers: .shift), focus: focus) == .showShortcuts)
        }
        #expect(intent(.character("z"), focus: conversation) == nil)
    }

    /// Return confirms on a card only once `y` put the keyboard on its Approve button.
    @Test func returnConfirmsOnlyAnArmedCard() {
        #expect(intent(.return, focus: .approval(id), pendingApproval: id, confirmsCard: true) == .confirm)
        #expect(intent(.return, focus: .approval(id), pendingApproval: id, confirmsCard: false) == .openLiveView)
        let stale = UUID(uuidString: "00000000-0000-0000-0000-000000000099")!
        #expect(intent(.return, focus: .approval(stale), pendingApproval: id, confirmsCard: true) == .openLiveView)
        #expect(intent(.return, focus: composer, pendingApproval: id, confirmsCard: true) == nil)
    }

    @Test func theShortcutOverlayScrollsAndTheBypassBarConfirms() {
        let overlay = FocusTarget.transient(.shortcuts)
        #expect(intent(.up, focus: overlay) == .movePrevious)
        #expect(intent(.down, focus: overlay) == .moveNext)
        #expect(intent(.pageUp, focus: overlay) == .pagePrevious)
        #expect(intent(.pageDown, focus: overlay) == .pageNext)
        #expect(intent(.return, focus: overlay) == nil)
        let bar = FocusTarget.transient(.sheet(FocusSheet.bypass))
        #expect(intent(.return, focus: bar) == .confirm)
        #expect(intent(.escape, focus: bar) == .cancel)
        #expect(intent(.tab, focus: bar) == .focusComposer)
        #expect(intent(.backtab, focus: bar) == .cycleMode)
        #expect(intent(.up, focus: bar) == nil)
        #expect(intent(.pageDown, focus: .transient(.rewind)) == nil)
        // A field keeps every key but Escape.
        #expect(intent(.return, focus: .transient(.sheet(FocusSheet.field))) == nil)
        #expect(intent(.escape, focus: .transient(.sheet(FocusSheet.field))) == .cancel)
        #expect(KeyInput.pageUp.display == "⇞" && KeyInput.pageDown.display == "⇟")
        #expect(!KeyInput.pageUp.isPrintable)
    }

    @Test func aTransientTakesOnlyEscapeAndRewindItsOwnKeys() {
        #expect(intent(.character("j"), focus: .transient(.palette)) == nil)
        #expect(intent(.return, focus: .transient(.panel(.mcp))) == nil)
        #expect(intent(.up, focus: .transient(.palette)) == nil)
        #expect(intent(.up, focus: .transient(.rewind)) == .movePrevious)
        #expect(intent(.down, focus: .transient(.rewind)) == .moveNext)
        #expect(intent(.return, focus: .transient(.rewind)) == .confirm)
        #expect(intent(.escape, focus: .transient(.rewind)) == .cancel)
        #expect(intent(.character("y"), focus: .transient(.rewind)) == nil)
    }

    @Test func theTerminalKeepsEveryPlainKey() {
        for key in "jkoyna?/" {
            #expect(intent(.character(key), focus: .terminal(sessionId: "a")) == nil)
        }
        #expect(intent(KeyInput(key: "t", modifiers: .command), focus: .terminal(sessionId: "a")) == .toggleTerminal)
    }

    // MARK: Chords

    @Test func sessionKeysDoNotCollideWithAreas() {
        #expect(intent(KeyInput(key: "1", modifiers: .command), focus: composer) == .showArea(.inbox))
        #expect(intent(KeyInput(key: "1", modifiers: [.command, .option]), focus: composer) == .session(0))
        #expect(intent(KeyInput(key: "9", modifiers: [.command, .option]), focus: composer) == .session(8))
        #expect(intent(KeyInput(key: "0", modifiers: [.command, .option]), focus: composer) == nil)
        #expect(intent(KeyInput(key: KeyInput.tab.key, modifiers: .control), focus: composer) == .nextSession)
        #expect(intent(KeyInput(key: KeyInput.tab.key, modifiers: [.control, .shift]), focus: composer) == .previousSession)
        #expect(intent(KeyInput(key: KeyInput.backtabCharacter, modifiers: [.control, .shift]), focus: composer) == .previousSession)
    }

    @Test func chordsMeanTheSameWhereverFocusIs() {
        let everywhere: [FocusTarget] = [
            composer, conversation, .approval(id), .sidebar, .terminal(sessionId: "a"), .transient(.palette),
            .transient(.completion), .transient(.rewind),
        ]
        for focus in everywhere {
            #expect(intent(KeyInput(key: "k", modifiers: .command), focus: focus) == .openPalette)
            #expect(intent(KeyInput(key: "l", modifiers: .command), focus: focus) == .focusComposer)
            #expect(intent(KeyInput(key: "L", modifiers: [.command, .shift]), focus: focus) == .focusConversation)
            #expect(intent(KeyInput(key: ".", modifiers: .command), focus: focus) == .interrupt)
            #expect(intent(KeyInput(key: "/", modifiers: .command), focus: focus) == .showShortcuts)
            #expect(intent(KeyInput(key: KeyInput.return.key, modifiers: .command), focus: focus) == .jumpToApproval)
            #expect(intent(KeyInput(key: "R", modifiers: [.command, .shift]), focus: focus) == .renameSession)
            #expect(intent(KeyInput(key: "r", modifiers: [.command, .shift]), focus: focus) == .renameSession)
        }
    }

    /// No ⌘ or ⌘⇧ key is a decision, wherever focus is.
    @Test func noChordIsADecision() {
        let decisions: [KeyIntent] = [.approvalAllow, .approvalDeny, .approvalAllowForSession, .reply]
        for code in UInt8(32)...UInt8(126) {
            let key = Character(UnicodeScalar(code))
            for modifiers in [EventModifiers.command, [.command, .shift], .control, .option, [.command, .option]] {
                let routed = intent(
                    KeyInput(key: key, modifiers: modifiers), focus: .approval(id), pendingApproval: id,
                    offersSessionScope: true)
                #expect(routed.map { !decisions.contains($0) } ?? true)
            }
        }
    }

    // MARK: Keys

    @Test func lockAndKeypadStateAreNotPartOfAKey() {
        #expect(KeyInput(key: "y", modifiers: .capsLock) == .character("y"))
        #expect(KeyInput(key: "1", modifiers: [.command, .numericPad]) == KeyInput(key: "1", modifiers: .command))
        #expect(Set([KeyInput.character("y"), KeyInput(key: "y", modifiers: .capsLock)]).count == 1)
    }

    @Test func printableKeysAreTheOnesThatTypeACharacter() {
        #expect(KeyInput.character("h").isPrintable)
        #expect(KeyInput(key: "H", modifiers: .shift).isPrintable)
        #expect(KeyInput.character("é").isPrintable)
        #expect(KeyInput.character("🙂").isPrintable)
        #expect(!KeyInput(key: "h", modifiers: .command).isPrintable)
        #expect(!KeyInput(key: "h", modifiers: .control).isPrintable)
        #expect(!KeyInput(key: "h", modifiers: .option).isPrintable)
        #expect(!KeyInput.escape.isPrintable)
        #expect(!KeyInput.tab.isPrintable)
        #expect(!KeyInput.return.isPrintable)
        #expect(!KeyInput.up.isPrintable)
        #expect(!KeyInput.character("\u{7F}").isPrintable)
        #expect(KeyInput(key: "h", modifiers: .shift).typedText == "H")
        #expect(KeyInput.character("h").typedText == "h")
    }

    @Test func hintsDrawKeysAsTheMenusDo() {
        #expect(KeyInput(key: "k", modifiers: .command).display == "⌘K")
        #expect(KeyInput(key: KeyInput.tab.key, modifiers: [.control, .shift]).display == "⌃⇧⇥")
        #expect(KeyInput(key: "1", modifiers: [.option, .command]).display == "⌥⌘1")
        #expect(KeyInput.escape.display == "esc")
        #expect(KeyInput.return.display == "↩")
        #expect(KeyInput.up.display == "↑")
        #expect(KeyInput.down.display == "↓")
        #expect(KeyInput.right.display == "→")
        #expect(KeyInput.character("y").display == "Y")
    }

    @Test func editorCommandsBecomeTheirKeys() {
        #expect(KeyInput(EditorCommand.cancel) == .escape)
        #expect(KeyInput(EditorCommand.next) == .tab)
        #expect(KeyInput(EditorCommand.previous) == .backtab)
        #expect(KeyInput(EditorCommand.up) == .up)
        #expect(KeyInput(EditorCommand.down) == .down)
        #expect(KeyInput(EditorCommand.submit) == .return)
        #expect(KeyInput(EditorCommand.right) == .right)
        #expect(KeyInput(EditorCommand.newline) == nil)
    }
}
