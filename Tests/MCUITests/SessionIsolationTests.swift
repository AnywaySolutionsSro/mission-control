import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// W4-FIX bug 2: after ending a session, the ended conversation's text showed up in another
/// live session of the same project. Every piece of per-session state (rows, follow-tail,
/// draft, queued bubbles, attachments, the views' own state) must stay with its session,
/// whatever the selection does in between.
@MainActor
@Suite(.testWindows)
struct SessionIsolationTests {
    typealias F = TimelineFixtures
    static let ended = Fixtures.session("s-a111", project: "atelier", status: .working, age: 30, task: "Ended one")
    static let live = Fixtures.session("s-b222", project: "atelier", status: .working, age: 10, task: "Still running")

    static let endedItems = [F.user("a-u1", 0, "ENDED-ONLY question"), F.assistant("a-a1", 2, "ENDED-ONLY answer")]
    static let liveItems = [F.user("b-u1", 0, "LIVE question"), F.assistant("b-a1", 2, "LIVE answer")]

    let sent = SentMessages()

    /// Both sessions of one project known; the live one was watched before, the ended one is open.
    func makeModel() -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [Self.ended, Self.live], pending: [])))
        model.openLiveView(sessionId: Self.live.id)
        model.apply(.timeline(sessionId: Self.live.id, items: Self.liveItems, reset: true))
        model.select(session: Self.ended.id)
        model.apply(.timeline(sessionId: Self.ended.id, items: Self.endedItems, reset: true))
        return model
    }

    func texts(_ store: TimelineStore?) -> [String] {
        (store?.visibleRows ?? []).compactMap { row in
            switch row {
            case .user(_, _, let text): text
            case .assistant(_, _, let text): text
            case .tools, .notice: nil
            }
        }
    }

    // MARK: Model

    @Test func endingASessionThenOpeningItsSiblingShowsOnlyTheSiblingsConversation() {
        let model = makeModel()
        model.retire(sessionId: Self.ended.id)
        model.apply(.event(seq: 2, .sessionRemoved(id: Self.ended.id)))
        #expect(model.shownSession?.id == Self.ended.id)
        model.select(session: Self.live.id)
        // A late answer for the ended session (sent before its unwatch arrived) is dropped.
        model.apply(.timeline(sessionId: Self.ended.id, items: [F.assistant("a-a2", 3, "ENDED-ONLY late")], reset: false))
        model.apply(.timeline(sessionId: Self.ended.id, items: Self.endedItems, reset: true))
        #expect(model.selectedTimeline?.sessionId == Self.live.id)
        #expect(texts(model.selectedTimeline).allSatisfy { !$0.contains("ENDED-ONLY") })
        #expect(model.timelines[Self.ended.id] == nil)
        #expect(sent.all.suffix(2) == [
            .unwatchTimeline(sessionId: Self.ended.id), .watchTimeline(sessionId: Self.live.id, after: "b-a1"),
        ])
    }

    @Test func aDraftWrittenForOneSessionNeverLandsInAnother() {
        let model = makeModel()
        model.setComposerDraft("typed in the first", for: Self.ended.id)
        model.select(session: Self.live.id)
        // The first session's editor reports its text late (an input method committing as
        // the view goes away): it is still that session's.
        model.setComposerDraft("typed in the first, late", for: Self.ended.id)
        #expect(model.composerDraft.isEmpty)
        #expect(model.composerDraft(for: Self.ended.id) == "typed in the first, late")
        model.setComposerDraft("", for: Self.ended.id)
        #expect(model.composerDrafts[Self.ended.id] == nil)
        // A session that is gone takes no draft.
        model.setComposerDraft("x", for: "s-gone")
        #expect(model.composerDrafts["s-gone"] == nil)
    }

    @Test func scrollReportsOfALeftConversationDoNotMoveTheShownOne() throws {
        let model = makeModel()
        model.select(session: Self.live.id)
        let live = try #require(model.timelines[Self.live.id])
        let ended = try #require(model.timelines[Self.ended.id])
        #expect(live.follower.isFollowing)
        model.conversationScrolled(nearBottom: false, in: Self.ended.id)
        #expect(live.follower.isFollowing)
        #expect(!ended.follower.isFollowing)
        model.conversationScrolled(nearBottom: false, in: Self.live.id)
        #expect(!live.follower.isFollowing)
        model.turnCursorId = "b-u1"
        model.conversationJumpedToLatest(in: Self.ended.id)
        #expect(!live.follower.isFollowing)
        #expect(model.turnCursorId == "b-u1")
        model.conversationJumpedToLatest(in: Self.live.id)
        #expect(live.follower.isFollowing)
        #expect(model.turnCursorId == nil)
        // A conversation not held is not an error.
        model.conversationScrolled(nearBottom: false, in: "s-gone")
        model.conversationJumpedToLatest(in: "s-gone")
    }

    @Test func attachmentsDroppedOnALeftComposerStayWithItsSession() async throws {
        let bench = AttachmentBench()
        let model = makeModel()
        bench.attach(to: model, sent: sent)
        let file = bench.file("notes.txt", Data("hi".utf8))
        // The drop loads in the background; the user opens the other session meanwhile.
        model.select(session: Self.live.id)
        model.addComposerAttachments([.file(file)], to: Self.ended.id)
        await model.attachments.intakeFinished(Self.ended.id)
        #expect(!model.attachments.attachments(for: Self.ended.id).isEmpty)
        #expect(model.composerAttachments.isEmpty)
        let attached = try #require(model.attachments.attachments(for: Self.ended.id).first)
        model.removeComposerAttachment(attached.id, from: Self.live.id)
        #expect(model.attachments.attachments(for: Self.ended.id).count == 1)
        model.removeComposerAttachment(attached.id, from: Self.ended.id)
        #expect(model.attachments.attachments(for: Self.ended.id).isEmpty)
        model.addComposerAttachments([], to: Self.ended.id)
        #expect(model.attachments.attachments(for: Self.ended.id).isEmpty)
    }

    @Test func aFinishedUploadJumpsOnlyItsOwnConversation() throws {
        let model = makeModel()
        model.select(session: Self.live.id)
        let live = try #require(model.timelines[Self.live.id])
        live.follower.scrolled(isNearBottom: false, userInteracting: true)
        model.turnCursorId = "b-u1"
        model.finishAttachmentSend(Self.ended.id, draft: "", paths: ["/studio/att/x.png"])
        model.finishAttachmentSend("s-gone", draft: "", paths: ["/studio/att/x.png"])
        #expect(!live.follower.isFollowing)
        #expect(model.turnCursorId == "b-u1")
    }

    @Test func pendingMessagesStayWithTheirSession() {
        let model = makeModel()
        model.setComposerDraft("for the first", for: Self.ended.id)
        model.sendComposer()
        model.select(session: Self.live.id)
        #expect(model.pendingInputs(for: Self.live.id).isEmpty)
        #expect(model.pendingInputs(for: Self.ended.id).map(\.text) == ["for the first"])
    }

    /// The session view's own actions name its session, whatever is selected by then.
    @Test func theSessionViewsActionsNameItsSession() async throws {
        let bench = AttachmentBench()
        let model = makeModel()
        bench.attach(to: model, sent: sent)
        let row = try #require(model.shownSession)
        let view = SessionView(model: model, session: row, host: nil)
        let body = ConversationBody(model: model, session: row, store: model.timelines[row.id])
        model.select(session: Self.live.id)
        view.addAttachments([.file(bench.file("a.txt", Data("x".utf8)))])
        // Files are read off the main actor: the chip appears once that is done.
        await model.attachments.intakeFinished(row.id)
        #expect(!model.attachments.attachments(for: row.id).isEmpty)
        let attached = try #require(model.attachments.attachments(for: row.id).first)
        view.removeAttachment(attached.id)
        #expect(model.attachments.attachments(for: row.id).isEmpty)
        view.draft.wrappedValue = "late"
        #expect(model.composerDraft(for: row.id) == "late" && model.composerDraft.isEmpty)
        let ended = try #require(model.timelines[row.id])
        body.scrolled(distanceFromBottom: 600, byUser: true)
        #expect(!ended.follower.isFollowing)
        body.jumpedToLatest()
        #expect(ended.follower.isFollowing)
    }

    // MARK: Window

    /// The session view is rebuilt for each session: none of the last session's view state
    /// (the conversation's rows mid-transition and scroll position, the composer's text view
    /// with its undo history, slash suggestions, open menus) is carried into the next one.
    ///
    /// The keyboard's handover is checked in the same main-actor turn as the switch: the
    /// layout that inserts the new composer gives it the keyboard there
    /// (`ComposerTextView.viewDidMoveToWindow`), and the focus coordinator already names it.
    /// Nothing is read after a later turn, when the composers' deferred focus reports
    /// (`ComposerEditorCoordinator.focusChanged`) and another test's view update can
    /// interleave on a loaded machine.
    @Test func switchingSessionsBuildsAFreshSessionView() async throws {
        let model = makeModel()
        model.setComposerDraft("draft of the first", for: Self.ended.id)
        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1_000, height: 760), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.contentView = NSHostingView(rootView: SessionsBoard(model: model, host: nil).frame(width: 1_000, height: 760))
        window.contentView?.layoutSubtreeIfNeeded()
        // Waits for the event, not for a time: the composer's text view is made.
        #expect(await eventually { find(ComposerTextView.self, in: window.contentView) != nil })
        let first = try #require(find(ComposerTextView.self, in: window.contentView))
        #expect(first.string == "draft of the first")
        model.select(session: Self.live.id)
        #expect(model.focus.current == .composer(sessionId: Self.live.id) && model.isComposerFocused)
        window.contentView?.layoutSubtreeIfNeeded()
        // The same turn: the new composer is in the window beside the fading one, and has the keyboard.
        let second = try #require(findAll(ComposerTextView.self, in: window.contentView).first { $0 !== first })
        #expect(window.firstResponder === second)
        #expect(second.string.isEmpty)
        // The two cross-fade (`SessionLeaving`): the old one never takes the keyboard back,
        // on any turn until it is gone and the new one is the only one.
        var tookItBack = false
        let replaced = await eventually {
            tookItBack = tookItBack || window.firstResponder === first
            let views = findAll(ComposerTextView.self, in: window.contentView)
            return views.count == 1 && views[0] === second
        }
        #expect(replaced && !tookItBack)
        #expect(model.composerDraft(for: Self.ended.id) == "draft of the first")
    }

    // MARK: Late focus reports

    /// The board in a window, its first composer holding the keyboard and the model told so.
    func focusedBoard(_ model: AppModel) async throws -> (NSWindow, ComposerTextView) {
        let window = TestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1_000, height: 760), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.contentView = NSHostingView(rootView: SessionsBoard(model: model, host: nil).frame(width: 1_000, height: 760))
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(await eventually { find(ComposerTextView.self, in: window.contentView) != nil })
        let first = try #require(find(ComposerTextView.self, in: window.contentView))
        #expect(await eventually { window.firstResponder === first && model.isComposerFocused })
        return (window, first)
    }

    func coordinator(_ textView: ComposerTextView) throws -> ComposerEditorCoordinator {
        try #require(textView.delegate as? ComposerEditorCoordinator)
    }

    /// Delivers each composer's late focus report in `order`, with a view update before and
    /// after each one: the worst place a nested runloop or an animation frame can land.
    func deliverWithUpdates(_ order: [ComposerTextView], in window: NSWindow) throws {
        for textView in order {
            window.contentView?.layoutSubtreeIfNeeded()
            try coordinator(textView).deliverFocus()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        // A report an update caused (a composer giving the keyboard away) is heard too.
        for textView in order {
            try coordinator(textView).deliverFocus()
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }

    /// The composer that is not `old`, while both are on screen.
    func composer(other old: ComposerTextView..., in window: NSWindow) throws -> ComposerTextView {
        try #require(findAll(ComposerTextView.self, in: window.contentView).first { new in !old.contains { $0 === new } })
    }

    /// FOC1: the leaving composer's late "false" lands, then a view update, then the new
    /// composer's late "true". The new composer keeps the keyboard and the model says so.
    @Test(.timeLimit(.minutes(15))) func aViewUpdateBetweenTheLateFocusReportsLeavesTheNewComposerTheKeyboard() async throws {
        let model = makeModel()
        let (window, first) = try await focusedBoard(model)
        model.select(session: Self.live.id)
        window.contentView?.layoutSubtreeIfNeeded()
        let second = try composer(other: first, in: window)
        #expect(window.firstResponder === second)
        try deliverWithUpdates([first, second], in: window)
        #expect(window.firstResponder === second)
        #expect(model.isComposerFocused && model.focus.current == .composer(sessionId: Self.live.id))
        // Whatever the main queue still holds changes nothing.
        #expect(await eventually { findAll(ComposerTextView.self, in: window.contentView).count == 1 })
        #expect(window.firstResponder === second && model.isComposerFocused)
    }

    /// FOC1: A, B and back to A before any late report lands; they then land in order with
    /// a view update between each. The composer shown last keeps the keyboard.
    @Test(.timeLimit(.minutes(15))) func rapidSwitchesBackAndForthLeaveTheLastComposerTheKeyboard() async throws {
        let model = makeModel()
        let (window, first) = try await focusedBoard(model)
        model.select(session: Self.live.id)
        window.contentView?.layoutSubtreeIfNeeded()
        let second = try composer(other: first, in: window)
        model.select(session: Self.ended.id)
        window.contentView?.layoutSubtreeIfNeeded()
        let back = try #require(window.firstResponder as? ComposerTextView)
        #expect(back !== second)
        try deliverWithUpdates([first, second, back], in: window)
        #expect(window.firstResponder === back)
        #expect(model.isComposerFocused && model.focus.current == .composer(sessionId: Self.ended.id))
        #expect(await eventually { findAll(ComposerTextView.self, in: window.contentView).count == 1 })
        #expect(window.firstResponder === back && model.isComposerFocused)
    }

    /// FOC1: a sheet is open over the window while the session switches (its own runloop
    /// spins updates between the late reports). When it closes, the new composer still has
    /// the keyboard.
    @Test(.timeLimit(.minutes(15))) func aSheetOpenDuringTheSwitchLeavesTheNewComposerTheKeyboard() async throws {
        let model = makeModel()
        let (window, first) = try await focusedBoard(model)
        let sheet = TestWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.beginSheet(sheet, completionHandler: nil)
        model.select(session: Self.live.id)
        window.contentView?.layoutSubtreeIfNeeded()
        let second = try composer(other: first, in: window)
        try deliverWithUpdates([first, second], in: window)
        window.endSheet(sheet)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(window.firstResponder === second)
        #expect(model.isComposerFocused && model.focus.current == .composer(sessionId: Self.live.id))
    }

    func findAll<View: NSView>(_ type: View.Type, in view: NSView?) -> [View] {
        guard let view else { return [] }
        if let match = view as? View { return [match] }
        return view.subviews.flatMap { findAll(type, in: $0) }
    }

    func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        return view as? View ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

}
