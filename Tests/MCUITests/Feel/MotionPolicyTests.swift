import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// What never moves (spec §8a.5), and input taken while something moves.
@MainActor
struct MotionPolicyTests {
    @Test func streamedTextCarriesNoAnimation() {
        for reduceMotion in [false, true] {
            #expect(MotionPolicy.animation(for: .streamedText, reduceMotion: reduceMotion) == nil)
            #expect(MotionPolicy.animation(for: .readingLine, reduceMotion: reduceMotion) == nil)
            #expect(MotionPolicy.animation(for: .caret, reduceMotion: reduceMotion) == nil)
            #expect(MotionPolicy.animation(for: .contentAboveViewport, reduceMotion: reduceMotion) == nil)
        }
        var transaction = Transaction(animation: Motion.animation(.bubbleArrive, reduceMotion: false))
        MarkdownBlocksView.still(&transaction)
        #expect(transaction.animation == nil)
    }

    @Test func tokensAnimateWithTheirOwnSpring() {
        for token in Motion.Token.allCases {
            #expect(MotionPolicy.animation(for: .token(token), reduceMotion: false) == Motion.animation(token, reduceMotion: false))
            #expect(MotionPolicy.animation(for: .token(token), reduceMotion: true) == Motion.animation(token, reduceMotion: true))
        }
    }

    func paletteModel() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.sessionCatalog(CommandPaletteTests.claude))
        model.selection.area = .sessions
        model.selection.sessionId = CommandPaletteTests.id
        return model
    }

    /// The palette is open from the intent itself: nothing waits for its spring, so keys
    /// typed before it ends land in its query.
    @Test func keysTypedWhileThePaletteOpensAreKept() {
        let model = paletteModel()
        #expect(model.perform(.openPalette))
        #expect(model.palette != nil)
        model.setPaletteQuery("c")
        model.setPaletteQuery("co")
        #expect(model.palette?.query == "co")
        #expect(model.palette?.sessionId == CommandPaletteTests.id)
        #expect(model.focus.current == .transient(.palette))
    }

    /// Two switches in quick succession: the second wins at once; only the new session's
    /// fade runs, as the session it replaces goes without one.
    @Test func aSecondSwitchRedirectsTheFirst() {
        let model = SwitchFixtures.model()
        model.switchToSession("s-a111")
        model.switchToSession("s-b222")
        model.switchToSession("s-21c9")
        #expect(model.selection.sessionId == "s-21c9")
        #expect(model.focus.current == .composer(sessionId: "s-21c9"))
        #expect(model.isComposerFocused)
        #expect(Motion.removalKind(.sessionSwitch, reduceMotion: false) == [.identity])
    }
}
