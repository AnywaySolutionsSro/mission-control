import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// What never moves (spec §8a.5), what moves only as an arrival, and input taken while
/// something moves.
@MainActor
struct MotionPolicyTests {
    @Test func streamedTextCarriesNoAnimation() {
        let still: [MotionPolicy.Change] = [
            .streamedText, .readingLine, .caret, .contentAboveViewport, .rowsLoadedAbove, .rowsReplaced,
        ]
        for reduceMotion in [false, true] {
            for change in still {
                #expect(MotionPolicy.animation(for: change, reduceMotion: reduceMotion) == nil)
            }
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

    // MARK: Rows

    static func rows(_ ids: [String]) -> [TimelineRow] {
        ids.map { .user(id: $0, at: Fixtures.now, text: "Message \($0)") }
    }

    func change(_ old: [String]?, _ new: [String]) -> MotionPolicy.Change? {
        TailFollowLogic.rowChange(from: old.map { TailFollowLogic.Ends(Self.rows($0)) }, to: Self.rows(new))
    }

    @Test func onlyRowsArrivingAtTheTailMove() {
        #expect(change(["a", "b"], ["a", "b", "c"]) == .token(.bubbleArrive))
        // The window slides at its cap: still arrivals.
        #expect(change(["a", "b"], ["b", "c"]) == .token(.bubbleArrive))
        #expect(change(["c", "d"], ["a", "b", "c", "d"]) == .rowsLoadedAbove)
        #expect(change(["a", "b"], ["x", "y"]) == .rowsReplaced)
        #expect(change(["a", "b"], ["b"]) == .rowsReplaced)
        #expect(change(["c", "d"], ["d"]) == .rowsReplaced)
        #expect(change(nil, ["a"]) == .rowsReplaced)
        #expect(change(["a"], []) == .rowsReplaced)
        #expect(change([], ["a"]) == .rowsReplaced)
        // An echo taken over in place, or a row that grew: nothing moves.
        #expect(change(["a", "b"], ["a", "b"]) == nil)
        // An old tail further back than one frame's rows is a reset, not arrivals.
        let many = (0..<100).map { "r\($0)" }
        #expect(change(["r0"], many) == .rowsReplaced)
    }

    @Test func theListAnimatesArrivalsOnly() {
        let old = TailFollowLogic.Ends(Self.rows(["a", "b"]))
        #expect(TailFollowLogic.rowAnimation(from: old, to: Self.rows(["a", "b", "c"]), reduceMotion: false)
            == Motion.animation(.bubbleArrive, reduceMotion: false))
        #expect(TailFollowLogic.rowAnimation(from: old, to: Self.rows(["a", "b", "c"]), reduceMotion: true) == nil)
        #expect(TailFollowLogic.rowAnimation(from: old, to: Self.rows(["z", "a", "b"]), reduceMotion: false) == nil)
        #expect(TailFollowLogic.rowAnimation(from: old, to: Self.rows(["x"]), reduceMotion: false) == nil)
        #expect(TailFollowLogic.rowAnimation(from: old, to: Self.rows(["a", "b"]), reduceMotion: false) == nil)
        // The rows' transition leaves its timing to the list.
        #expect(!Motion.carriesAnimation(.bubbleArrive))
    }

    // MARK: The list's follow-tail path

    static let reading = TailFollower().scrolled(distanceFromBottom: 600, byUser: true)

    func metrics(_ height: CGFloat, _ distance: CGFloat) -> ListMetrics {
        ListMetrics(contentHeight: height, distanceFromBottom: distance)
    }

    @Test func growthBelowAReaderLeavesThemWhereTheyAre() {
        let reaction = TailFollowLogic.react(old: metrics(2_000, 600), new: metrics(2_300, 900), follower: Self.reading, userScrolling: false)
        #expect(reaction == ListReaction(report: nil, scroll: .none))
    }

    @Test func rowsLoadedAboveKeepTheReadLineStill() {
        let reaction = TailFollowLogic.react(old: metrics(2_000, 600), new: metrics(2_900, 600), follower: Self.reading, userScrolling: false)
        #expect(reaction.scroll == .offsetWithoutAnimation(900))
    }

    @Test func aFollowingListOffItsBottomGoesBackDown() {
        let off = TailFollowLogic.react(old: metrics(2_000, 0), new: metrics(2_200, 200), follower: TailFollower(), userScrolling: false)
        #expect(off.scroll == .followToBottom)
        #expect(off.report == 200)
        // Held at its bottom by its anchor already: nothing to do.
        let held = TailFollowLogic.react(old: metrics(2_000, 0), new: metrics(2_200, 0), follower: TailFollower(), userScrolling: false)
        #expect(held == ListReaction(report: nil, scroll: .offsetWithoutAnimation(200)))
    }

    /// A slow scroll up while a reply streams: the list moves off its bottom by less than
    /// the follow line, the reply grows, and the user's hand is never overruled.
    @Test func aUsersScrollIsNeverSnappedBack() {
        let scrolling = TailFollowLogic.react(
            old: metrics(2_000, 10), new: metrics(2_100, 30), follower: TailFollower(), userScrolling: true)
        #expect(scrolling == ListReaction(report: nil, scroll: .none))
        let resting = TailFollowLogic.react(
            old: metrics(2_000, 10), new: metrics(2_100, 30), follower: TailFollower(), userScrolling: false)
        #expect(resting.scroll == .followToBottom)
    }

    @Test func crossingTheFollowLineIsReported() {
        let up = TailFollowLogic.react(old: metrics(2_000, 30), new: metrics(2_000, 41), follower: TailFollower(), userScrolling: false)
        #expect(up == ListReaction(report: 41, scroll: .none))
        let down = TailFollowLogic.react(old: metrics(2_000, 300), new: metrics(2_000, 40), follower: Self.reading, userScrolling: false)
        #expect(down.report == 40)
        #expect(TailFollowLogic.react(old: metrics(2_000, 300), new: metrics(2_000, 200), follower: Self.reading, userScrolling: false).report == nil)
    }

    // MARK: Session switches

    /// ⌃⇥ held down: the first switch fades; switches during its fade happen at once, so at
    /// most one fade is in flight. A switch after it has ended fades again.
    @Test func aSecondSwitchDuringTheFadeIsInstant() {
        let start = Fixtures.now
        let fade = SessionSwitchFade()
        #expect(fade.animation(at: start, reduceMotion: false) == Motion.animation(.sessionSwitch, reduceMotion: false))
        let first = fade.switched(at: start)
        #expect(first.animation(at: start.addingTimeInterval(0.05), reduceMotion: false) == nil)
        #expect(first.animation(at: start.addingTimeInterval(0.159), reduceMotion: false) == nil)
        #expect(first.animation(at: start.addingTimeInterval(-1), reduceMotion: false) == nil)
        #expect(first.animation(at: start.addingTimeInterval(0.17), reduceMotion: false) != nil)
        #expect(first.animation(at: start.addingTimeInterval(1), reduceMotion: true) == .easeOut(duration: 0.1))
        // Each switch restarts the window: a held key never fades again until it is let go.
        let held = first.switched(at: start.addingTimeInterval(0.1))
        #expect(held.animation(at: start.addingTimeInterval(0.2), reduceMotion: false) == nil)
        #expect(held.lastSwitch == start.addingTimeInterval(0.1))
    }

    /// Two switches in quick succession: the second wins at once; focus is on its composer.
    @Test func aSecondSwitchRedirectsTheFirst() {
        let model = SwitchFixtures.model()
        model.switchToSession("s-a111")
        model.switchToSession("s-b222")
        model.switchToSession("s-21c9")
        #expect(model.selection.sessionId == "s-21c9")
        #expect(model.focus.current == .composer(sessionId: "s-21c9"))
        #expect(model.isComposerFocused)
    }

    // MARK: Input during motion

    func paletteModel() -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.sessionCatalog(CommandPaletteTests.claude))
        model.selection.area = .sessions
        model.selection.sessionId = CommandPaletteTests.id
        return model
    }

    /// The palette is open from the intent itself: nothing waits for its spring.
    @Test func thePaletteIsOpenFromTheIntent() {
        let model = paletteModel()
        #expect(model.perform(.openPalette))
        model.setPaletteQuery("c")
        model.setPaletteQuery("co")
        #expect(model.palette?.query == "co")
        #expect(model.focus.current == .transient(.palette))
    }
}
