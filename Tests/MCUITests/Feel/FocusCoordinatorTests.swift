import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Spec §8a.4: one owner of focus. Every rule is a pure step of `FocusCoordinator`.
struct FocusCoordinatorTests {
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000041")!
    let other = UUID(uuidString: "00000000-0000-0000-0000-000000000042")!
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    var typing: FocusCoordinator { FocusCoordinator(current: .composer(sessionId: "a")) }
    var onList: FocusCoordinator { FocusCoordinator(current: .conversation(sessionId: "a")) }

    /// The card took focus from an idle, empty composer.
    var onCard: FocusCoordinator {
        typing.approvalArrived(id, sessionId: "a", lastTyped: nil, draftIsEmpty: true, now: now).0
    }

    // MARK: Transients (rule 2)

    @Test func closingATransientReturnsFocusWhereItWas() {
        let f = onList.opening(.palette)
        #expect(f.current == .transient(.palette))
        #expect(f.underlying == .conversation(sessionId: "a"))
        #expect(f.closing(.palette, exists: { _ in true }).current == .conversation(sessionId: "a"))
    }

    @Test func aVanishedTargetFallsBackToTheComposer() {
        let f = FocusCoordinator(current: .approval(id), sessionId: "a").opening(.sheet("rename"))
        #expect(f.closing(.sheet("rename"), exists: { $0 != .approval(id) }).current == .composer(sessionId: "a"))
        // With no session on screen the lists are all that is left.
        let lists = FocusCoordinator(current: .approval(id)).opening(.shortcuts)
        #expect(lists.closing(.shortcuts, exists: { _ in false }).current == .sidebar)
    }

    @Test func nestedTransientsUnwindInOrder() {
        let f = typing.opening(.palette).opening(.sheet("command-argument"))
        #expect(f.openTransients == [.palette, .sheet("command-argument")])
        let back = f.closing(.sheet("command-argument"), exists: { _ in true })
        #expect(back.current == .transient(.palette))
        #expect(back.closing(.palette, exists: { _ in true }).current == .composer(sessionId: "a"))
    }

    /// A field under the palette goes while the palette is open: the palette keeps focus,
    /// and returns it where the field would have.
    @Test func closingALowerTransientLeavesTheOneOverItFocused() {
        let f = typing.opening(.sheet("field")).opening(.palette)
        let closed = f.closing(.sheet("field"), exists: { _ in true })
        #expect(closed.current == .transient(.palette))
        #expect(closed.openTransients == [.palette])
        #expect(closed.closing(.palette, exists: { _ in true }).current == .composer(sessionId: "a"))
        #expect(closed.underlying == .composer(sessionId: "a"))
    }

    @Test func aCardThatResolvesUnderItsNoteFieldIsReplacedThere() {
        let card = onList.moving(to: .approval(id)).opening(.sheet("field"))
        // Decided through the field: the field returns focus where the card took it from.
        let decided = card.approvalResolved(id, exists: { _ in true })
        #expect(decided.current == .transient(.sheet("field")))
        #expect(decided.closing(.sheet("field"), exists: { _ in true }).current == .conversation(sessionId: "a"))
        // With another card waiting, to that card.
        let queued = card.approvalResolved(id, next: other, exists: { _ in true })
        #expect(queued.closing(.sheet("field"), exists: { _ in true }).current == .approval(other))
        // The last one still returns to where the first took focus from.
        let last = queued.closing(.sheet("field"), exists: { _ in true }).approvalResolved(other, exists: { _ in true })
        #expect(last.current == .conversation(sessionId: "a"))
        // A focused card with one waiting behind it hands focus on directly.
        #expect(onCard.approvalResolved(id, next: other, exists: { _ in true }).current == .approval(other))
    }

    @Test func openingTwiceAndClosingWhatIsNotOpenChangeNothing() {
        let f = typing.opening(.palette)
        #expect(f.opening(.palette) == f)
        #expect(f.closing(.rewind, exists: { _ in true }) == f)
        #expect(typing.closing(.palette, exists: { _ in true }) == typing)
    }

    @Test func theStackOfTransientsIsBounded() {
        var f = typing
        for index in 0..<(FocusCoordinator.depthLimit + 20) {
            f = f.opening(.sheet("s\(index)"))
        }
        #expect(f.openTransients.count == FocusCoordinator.depthLimit)
        #expect(f.current == .transient(.sheet("s\(FocusCoordinator.depthLimit + 19)")))
        // Everything closed: focus is back where the first one took it from.
        for transient in f.openTransients.reversed() {
            f = f.closing(transient, exists: { _ in true })
        }
        #expect(f == typing)
    }

    // MARK: Approvals (rule 4)

    @Test func anApprovalNeverStealsFocusFromTyping() {
        let midWord = typing.approvalArrived(id, sessionId: "a", lastTyped: now - 0.4, draftIsEmpty: true, now: now)
        #expect(midWord.0 == typing)
        #expect(midWord.hint)
        let unsent = typing.approvalArrived(id, sessionId: "a", lastTyped: now - 10, draftIsEmpty: false, now: now)
        #expect(unsent.0 == typing)
        #expect(unsent.hint)
        let idle = typing.approvalArrived(id, sessionId: "a", lastTyped: now - 10, draftIsEmpty: true, now: now)
        #expect(idle.0.current == .approval(id))
        #expect(!idle.hint)
    }

    @Test func theTypingGraceEndsExactlyAtItsLimit() {
        let grace = FocusCoordinator.typingGrace
        let inside = typing.approvalArrived(id, sessionId: "a", lastTyped: now - (grace - 0.01), draftIsEmpty: true, now: now)
        let outside = typing.approvalArrived(id, sessionId: "a", lastTyped: now - grace, draftIsEmpty: true, now: now)
        #expect(inside.hint)
        #expect(outside.0.current == .approval(id))
    }

    @Test func anApprovalInAnotherSessionOnlyHints() {
        let arrival = typing.approvalArrived(id, sessionId: "b", lastTyped: nil, draftIsEmpty: true, now: now)
        #expect(arrival.0 == typing)
        #expect(arrival.hint)
    }

    @Test func anApprovalTakesFocusFromTheConversation() {
        let arrival = onList.approvalArrived(id, sessionId: "a", lastTyped: now, draftIsEmpty: false, now: now)
        #expect(arrival.0.current == .approval(id))
        #expect(!arrival.hint)
    }

    @Test func anApprovalNeverTakesFocusFromATransientATerminalOrAnotherCard() {
        let palette = typing.opening(.palette)
        let overPalette = palette.approvalArrived(id, sessionId: "a", lastTyped: nil, draftIsEmpty: true, now: now)
        #expect(overPalette.0 == palette)
        #expect(overPalette.hint)
        let terminal = FocusCoordinator(current: .terminal(sessionId: "a"))
        #expect(terminal.approvalArrived(id, sessionId: "a", lastTyped: nil, draftIsEmpty: true, now: now).0 == terminal)
        let second = onCard.approvalArrived(other, sessionId: "a", lastTyped: nil, draftIsEmpty: true, now: now)
        #expect(second.0 == onCard)
        #expect(!second.hint)
    }

    @Test func resolvingAFocusedCardReturnsToTheComposer() {
        #expect(onCard.approvalResolved(id, exists: { _ in true }).current == .composer(sessionId: "a"))
    }

    @Test func resolvingACardReturnsToWhereItTookFocusFrom() {
        let fromList = onList.approvalArrived(id, sessionId: "a", lastTyped: nil, draftIsEmpty: true, now: now).0
        #expect(fromList.approvalResolved(id, exists: { _ in true }).current == .conversation(sessionId: "a"))
        // That place is gone: the composer.
        #expect(fromList.approvalResolved(id, exists: { _ in false }).current == .composer(sessionId: "a"))
    }

    @Test func resolvingAnotherCardChangesNothing() {
        #expect(onCard.approvalResolved(other, exists: { _ in true }) == onCard)
        #expect(typing.approvalResolved(id, exists: { _ in true }) == typing)
    }

    // MARK: Moves (rules 3, 5, 6)

    @Test func switchingFocusesTheComposerOrTheTerminal() {
        let f = onCard.opening(.palette)
        #expect(f.switching(to: "b", drive: .structured).current == .composer(sessionId: "b"))
        #expect(f.switching(to: "b", drive: .terminal).current == .terminal(sessionId: "b"))
        #expect(f.switching(to: "b", drive: .structured).openTransients.isEmpty)
        #expect(f.switching(to: "b", drive: .structured).sessionId == "b")
    }

    @Test func leavingTheSessionFocusesTheLists() {
        let left = onCard.leavingSession()
        #expect(left.current == .sidebar)
        #expect(left.sessionId == nil)
        #expect(left.fallback == .sidebar)
    }

    @Test func aPrintableKeyInTheListGoesToTheComposer() {
        #expect(onList.typed(printable: true).current == .composer(sessionId: "a"))
        #expect(onList.typed(printable: false) == onList)
        #expect(onCard.typed(printable: true) == onCard)
        #expect(FocusCoordinator(current: .sidebar).typed(printable: true).current == .sidebar)
    }

    @Test func movingForgetsOpenTransients() {
        let f = typing.opening(.palette).moving(to: .conversation(sessionId: "a"))
        #expect(f.current == .conversation(sessionId: "a"))
        #expect(f.openTransients.isEmpty)
        #expect(typing.moving(to: .composer(sessionId: "a")) == typing)
        #expect(typing.moving(to: .transient(.palette)) == typing.opening(.palette))
    }

    @Test func aCardMovedToReturnsWhereFocusWas() {
        let jumped = onList.moving(to: .approval(id))
        #expect(jumped.approvalResolved(id, exists: { _ in true }).current == .conversation(sessionId: "a"))
        // Jumped to from under a transient: back to what was under it.
        let underPalette = typing.opening(.palette).moving(to: .approval(id))
        #expect(underPalette.approvalResolved(id, exists: { _ in true }).current == .composer(sessionId: "a"))
    }

    /// A coordinator that starts on a card has nothing the card took focus from: resolving it
    /// gives the keyboard to the session's composer, or to the lists with no session shown.
    @Test func aCardWithNoOriginResolvesToTheFallback() {
        let inSession = FocusCoordinator(current: .approval(id), sessionId: "a")
        #expect(inSession.approvalResolved(id, exists: { _ in true }).current == .composer(sessionId: "a"))
        #expect(FocusCoordinator(current: .approval(id)).approvalResolved(id, exists: { _ in true }).current == .sidebar)
    }

    /// A card that resolves under two transients re-points only the one opened from it: the
    /// upper one still returns focus to the lower, which then returns it to the composer.
    @Test func aCardResolvingUnderTwoTransientsKeepsTheUpperOnesOrigin() {
        let resolved = onCard.opening(.sheet("field")).opening(.palette).approvalResolved(id, exists: { _ in true })
        #expect(resolved.current == .transient(.palette))
        let lower = resolved.closing(.palette, exists: { _ in true })
        #expect(lower.current == .transient(.sheet("field")))
        #expect(lower.closing(.sheet("field"), exists: { _ in true }).current == .composer(sessionId: "a"))
    }

    @Test func targetsNameTheirSession() {
        #expect(FocusTarget.composer(sessionId: "a").sessionId == "a")
        #expect(FocusTarget.conversation(sessionId: "a").sessionId == "a")
        #expect(FocusTarget.terminal(sessionId: "a").sessionId == "a")
        #expect(FocusTarget.approval(id).sessionId == nil)
        #expect(FocusTarget.sidebar.sessionId == nil)
        #expect(FocusTarget.transient(.palette).sessionId == nil)
        #expect(FocusTarget.transient(.palette).isTransient)
        #expect(!FocusTarget.sidebar.isTransient)
        #expect(FocusTarget.approval(id).isApprovalCard)
        #expect(!FocusTarget.composer(sessionId: "a").isApprovalCard)
    }
}
