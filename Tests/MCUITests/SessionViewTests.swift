import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// W7: the session view's keys, focus, turn cursor, follow-tail and layout state.
@MainActor
struct SessionViewTests {
    let sent = SentMessages()

    /// Sessions area, `id` open, its timeline answered with `items` (nil: no answer yet).
    func makeModel(open id: String? = "s-9b10", items: [TimelineItem]? = TimelineFixtures.withPlan) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        model.show(.sessions)
        if let id {
            model.select(session: id)
            if let items {
                model.apply(.timeline(sessionId: id, items: items, reset: true))
            }
        }
        // The session opens with its composer focused; these tests drive the conversation.
        model.isComposerFocused = false
        return model
    }

    func press(_ model: AppModel, _ key: Character, _ modifiers: EventModifiers = []) -> Bool {
        model.handle(KeyInput(key: key, modifiers: modifiers))
    }

    // MARK: Key map

    @Test func sessionShortcutsMapToIntents() {
        #expect(KeyMap.intent(for: KeyInput(key: "l", modifiers: .command)) == .focusComposer)
        #expect(KeyMap.intent(for: KeyInput(key: "t", modifiers: .command)) == .toggleTerminal)
        #expect(KeyMap.intent(for: KeyInput(key: ".", modifiers: .command)) == .interrupt)
        #expect(KeyMap.intent(for: KeyInput(key: "t", modifiers: [])) == nil)
    }

    // MARK: Turn cursor

    @Test func kAndJMoveThroughTurnsAndPastTheNewestFollowAgain() throws {
        let model = makeModel()
        let store = try #require(model.selectedTimeline)
        #expect(model.turnIds == ["u-1", "a-1", "a-2"])
        #expect(press(model, "j"))
        #expect(model.turnCursorId == nil)
        #expect(press(model, "k"))
        #expect(model.activeTurnCursor == "a-2")
        #expect(store.follower.isFollowing == false)
        #expect(press(model, "k"))
        #expect(press(model, "k"))
        #expect(press(model, "k"))
        #expect(model.turnCursorId == "u-1")
        #expect(press(model, "j"))
        #expect(model.turnCursorId == "a-1")
        #expect(press(model, "j"))
        #expect(press(model, "j"))
        #expect(model.turnCursorId == nil)
        #expect(store.follower.isFollowing == true)
        #expect(model.selection.sessionId == "s-9b10")
    }

    @Test func aCursorWhoseRowIsGoneIsInactive() {
        let model = makeModel()
        #expect(press(model, "k"))
        let withoutNewest = TimelineFixtures.withPlan.filter { $0.id != "a-2" }
        model.apply(.timeline(sessionId: "s-9b10", items: withoutNewest, reset: true))
        #expect(model.turnCursorId == "a-2")
        #expect(model.activeTurnCursor == nil)
    }

    @Test func noTurnsMeansNoCursor() {
        let unanswered = makeModel(items: nil)
        unanswered.moveTurnCursor(by: -1)
        #expect(unanswered.turnCursorId == nil)
        let empty = makeModel(items: [])
        empty.moveTurnCursor(by: -1)
        #expect(empty.turnCursorId == nil)
        let none = makeModel(open: nil)
        none.moveTurnCursor(by: -1)
        #expect(none.turnCursorId == nil)
        #expect(none.turnIds.isEmpty)
    }

    @Test func toolStripsAreStopsToo() {
        let model = makeModel(items: TimelineFixtures.toolHeavy)
        #expect(model.turnIds == ["u-1", "a-1", "t-1", "a-2"])
    }

    @Test func noSessionCommandsWhileStartingASession() {
        let model = makeModel()
        model.beginNewSession()
        #expect(!model.perform(.toggleTerminal))
        #expect(!model.showsLiveTerminal)
        #expect(model.pendingTerminalOpen == nil)
    }

    @Test func jkMoveSessionsWhenTheTerminalShows() {
        // The list beside the conversation does not take j/k from it (⌘] / ⌘[ switch).
        let listed = makeModel()
        #expect(listed.isSessionListShown)
        #expect(listed.drivesConversation)

        let terminal = makeModel()
        terminal.handToTerminal()
        #expect(!terminal.drivesConversation)
        #expect(terminal.perform(.moveNext))
        #expect(terminal.selection.sessionId != "s-9b10")
    }

    /// Escape closes first: the cursor goes, and nothing is interrupted. With nothing left to
    /// close, the next one interrupts the running turn (spec §8a.3).
    @Test func escapeClearsTheCursorBeforeItInterrupts() {
        let model = makeModel()
        #expect(press(model, "k"))
        #expect(press(model, KeyEquivalent.escape.character))
        #expect(model.turnCursorId == nil)
        #expect(!sent.all.contains(.interrupt(sessionId: "s-9b10")))
        #expect(press(model, KeyEquivalent.escape.character))
        #expect(sent.all.contains(.interrupt(sessionId: "s-9b10")))
    }

    // MARK: Follow-tail

    @Test func batchesCountWhileReadingHistoryAndAResetKeepsTheReader() throws {
        let model = makeModel()
        let store = try #require(model.selectedTimeline)
        model.conversationScrolled(nearBottom: false)
        #expect(!store.follower.isFollowing)
        model.apply(.timeline(sessionId: "s-9b10", items: [TimelineFixtures.user("u-9", 90, "More")], reset: false))
        #expect(store.follower.unseenCount == 1)
        model.conversationScrolled(nearBottom: true)
        #expect(store.follower.isFollowing && store.follower.unseenCount == 0)
        // A reset (a resync after a reconnect) never pulls a reader down.
        model.conversationScrolled(nearBottom: false)
        model.apply(.timeline(sessionId: "s-9b10", items: [TimelineFixtures.user("u-10", 95, "Again")], reset: false))
        let reader = store.follower
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.short, reset: true))
        #expect(store.follower == reader)
        #expect(!store.follower.isFollowing && store.follower.unseenCount == 1)
        // A list that follows starts again at the bottom.
        model.conversationScrolled(distanceFromBottom: 0, byUser: true, in: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.short, reset: true))
        #expect(store.follower == TailFollower())
        // A report for a session without a conversation changes nothing.
        model.conversationScrolled(distanceFromBottom: 600, byUser: true, in: "nope")
    }

    @Test func sendingReArmsFollowAndDropsTheCursor() throws {
        let model = makeModel()
        let store = try #require(model.selectedTimeline)
        #expect(press(model, "k"))
        model.composerDraft = "Go on"
        model.sendComposer()
        #expect(model.turnCursorId == nil)
        #expect(store.follower.isFollowing)
        #expect(sent.all.map(\.withoutClientId).contains(.sendText(sessionId: "s-9b10", text: "Go on")))
    }

    @Test func followCallbacksWithoutATimelineDoNothing() {
        let model = makeModel(open: nil)
        model.conversationScrolled(nearBottom: false)
        model.conversationJumpedToLatest()
        #expect(model.selectedTimeline == nil)
    }

    // MARK: Composer focus

    @Test func rFocusesTheComposerWhenNothingWaits() {
        let model = makeModel()
        #expect(model.rootTakesKeyboard)
        #expect(press(model, "r"))
        #expect(model.isComposerFocused)
        #expect(!model.rootTakesKeyboard)
    }

    /// In a terminal there is no composer: the terminal keeps the keys and ⌘T is the way out.
    @Test func commandLLeavesTheTerminalTheKeyboard() {
        let model = makeModel()
        #expect(model.focusComposer())
        model.handToTerminal()
        #expect(!model.isComposerFocused)
        _ = press(model, "l", .command)
        #expect(!model.isComposerFocused)
        #expect(model.showsLiveTerminal)
    }

    @Test func theComposerTakesNoFocusOfflineOrWithoutALiveSession() {
        // Unreachable for good; while the link is coming back the composer writes to the queue.
        let offline = makeModel()
        offline.apply(.failed("no route"))
        #expect(!offline.focusComposer())
        let none = makeModel(open: nil)
        #expect(!none.focusComposer())
        let inbox = makeModel()
        inbox.show(.inbox)
        #expect(!inbox.focusComposer())
    }

    @Test func aSessionThatEndsUnderTheComposerGivesTheKeysBack() {
        let model = makeModel()
        // Watched once: its conversation is kept, and ends with it.
        model.select(session: "s-7f3a")
        model.select(session: "s-9b10")
        model.focusComposer()
        #expect(!model.rootTakesKeyboard)
        // Another session ending changes nothing.
        model.apply(.event(seq: 2, .sessionRemoved(id: "s-7f3a")))
        #expect(model.isComposerFocused)
        model.apply(.event(seq: 3, .sessionRemoved(id: "s-9b10")))
        #expect(!model.isComposerFocused)
        #expect(model.rootTakesKeyboard)
    }

    @Test func leavingTheSessionDropsFocusAndCursor() {
        let model = makeModel()
        #expect(press(model, "k"))
        model.focusComposer()
        model.selection.decisionId = Fixtures.id(1)
        #expect(model.isComposerFocused && model.turnCursorId != nil)
        model.select(session: "s-7f3a")
        // The cursor goes; the new session opens on its own composer.
        #expect(model.turnCursorId == nil)
        #expect(model.focus.current == .composer(sessionId: "s-7f3a"))
        model.focusComposer()
        model.show(.inbox)
        #expect(!model.isComposerFocused)
    }

    // MARK: Pane and interrupt

    @Test func commandTOpensAndReturnsEvenWhileReplying() {
        let model = makeModel(open: "s-e5d2")
        #expect(press(model, "t", .command))
        #expect(sent.all.last == .openInTerminal(sessionId: "s-e5d2", interrupt: false, proof: nil))
        model.handToTerminal()
        #expect(model.showsLiveTerminal)
        model.isReplying = true
        #expect(model.perform(.toggleTerminal))
        #expect(sent.all.last == .returnFromTerminal(sessionId: "s-e5d2"))
        let inbox = makeModel()
        inbox.show(.inbox)
        #expect(!inbox.perform(.toggleTerminal))
        let none = makeModel(open: nil)
        #expect(!none.perform(.toggleTerminal))
    }

    @Test func commandPeriodInterruptsOnlyAnAgentAtWork() {
        let working = makeModel()
        #expect(press(working, ".", .command))
        #expect(sent.all.contains(.interrupt(sessionId: "s-9b10")))
        let errored = makeModel(open: "s-e5d2")
        #expect(!errored.perform(.interrupt))
        let inbox = makeModel()
        inbox.show(.inbox)
        #expect(!inbox.perform(.interrupt))
        let none = makeModel(open: nil)
        #expect(!none.perform(.interrupt))
    }

    // MARK: List and rail

    @Test func theListShowsByDefaultAndAPickKeepsIt() {
        let model = makeModel()
        #expect(model.isSessionListShown)
        model.select(session: "s-7f3a")
        #expect(model.isSessionListShown)
        model.toggleSessionList()
        model.showSessionList()
        #expect(model.isSessionListShown)
    }

    // MARK: View logic

    @Test func phaseFollowsTheStore() {
        #expect(ConversationPhase.of(nil) == .loading)
        let store = TimelineStore(sessionId: "s")
        #expect(ConversationPhase.of(store) == .loading)
        store.state = .loading
        #expect(ConversationPhase.of(store) == .loading)
        store.merge([])
        #expect(ConversationPhase.of(store) == .empty)
        store.merge(TimelineFixtures.short)
        #expect(ConversationPhase.of(store) == .rows)
        store.markEnded()
        #expect(ConversationPhase.of(store) == .rows)
        store.markUnavailable("timeline not available")
        #expect(ConversationPhase.of(store) == .unavailable("timeline not available"))
        let ended = TimelineStore(sessionId: "e")
        ended.markEnded()
        #expect(ConversationPhase.of(ended) == .empty)
    }

    @Test func emptyTextAndComposerState() {
        #expect(ConversationPhase.emptyText(isEnded: false).title == "No messages yet")
        #expect(ConversationPhase.emptyText(isEnded: true).title == "No messages")
        #expect(ConversationPhase.composerState(isEnded: true, isConnected: true) == .ended)
        #expect(ConversationPhase.composerState(isEnded: false, isConnected: true) == .live)
        #expect(ConversationPhase.composerState(isEnded: false, isConnected: false) == .disconnected)
    }

    @Test func headerSubtitle() {
        let tasked = makeModel().sessionRows.first { $0.id == "s-9b10" }
        #expect(tasked.map(SessionHeader.subtitle(for:)) == "docs-site · Rewrite the pairing guide")
        let bare = SessionRowModel(SessionInfo(id: "s-b", name: "notes-1", projectPath: "/p/notes", status: .idle, lastActivity: Fixtures.now, task: nil))
        #expect(SessionHeader.subtitle(for: bare) == "notes")
    }

    // MARK: Needs the terminal

    @Test func theRowSaysWhenTheSessionNeedsItsTerminal() {
        let base = Fixtures.session("s-1", project: "atelier", status: .working, age: 5, task: nil)
        #expect(!SessionRowModel(base).needsTerminal)
        #expect(SessionRowModel(base.with(needsTerminal: true)).needsTerminal)
    }

    // MARK: Status line values

    @Test func theRowCarriesTheModelAndContextTheStatusLineReported() {
        let base = Fixtures.session("s-1", project: "atelier", status: .working, age: 5, task: nil)
        let bare = SessionRowModel(base)
        #expect(bare.modelName == nil)
        #expect(bare.contextUsed == nil)
        let reported = SessionRowModel(base.with(model: "Opus 5.5", contextUsedPercent: 42.5, costUSD: 1))
        #expect(reported.modelName == "Opus 5.5")
        #expect(reported.contextUsed == 0.425)
    }

    @Test func aModelNameIsSanitizedAndBoundedAndAnEmptyOneIsNoName() {
        #expect(SessionRowModel.modelName(nil) == nil)
        #expect(SessionRowModel.modelName("") == nil)
        let hostile = SessionRowModel.modelName("\u{1B}[31mOpus\u{202E}") ?? ""
        #expect(hostile.contains("Opus"))
        #expect(!hostile.unicodeScalars.contains { $0 == "\u{1B}" || $0 == "\u{202E}" })
        #expect(SessionRowModel.modelName("\u{202E}") == nil)
        let long = SessionRowModel.modelName(String(repeating: "m", count: 400))
        #expect((long?.count ?? 0) <= AppModel.Limits.modelName)
    }

    @Test func contextUseIsAFractionClampedAndNeverNotANumber() {
        #expect(SessionRowModel.contextUsed(percent: nil) == nil)
        #expect(SessionRowModel.contextUsed(percent: .nan) == nil)
        #expect(SessionRowModel.contextUsed(percent: .infinity) == nil)
        #expect(SessionRowModel.contextUsed(percent: 250) == 1)
        #expect(SessionRowModel.contextUsed(percent: -3) == 0)
        #expect(SessionRowModel.contextUsed(percent: 50) == 0.5)
    }

    @Test func theListScrollsToTheCursorOrBackToTheTail() {
        let rows = TimelineFixtures.rows(TimelineFixtures.short)
        var list = ConversationList(rows: rows, hasEarlier: false, follow: .following, onShowEarlier: {})
        list.cursorMoved()
        list.cursorId = rows[0].id
        list.cursorMoved()
        _ = list.markedRow(rows[0])
        #expect(list.cursorId == rows[0].id)
    }
}

/// Typing in the composer: the window's single-letter shortcuts stay out of the way.
@MainActor
@Suite struct ComposerTypingKeysTests {
    @Test func plainKeysBelongToTheComposerWhileItIsFocused() {
        let tests = SessionViewTests()
        let model = tests.makeModel()
        #expect(model.focusComposer())
        for key: Character in ["o", "j", "k", "a", "d", "r", "/"] {
            #expect(!tests.press(model, key), "\(key) was taken by a shortcut")
        }
        // Leaving the composer gives the shortcuts back.
        model.isComposerFocused = false
        #expect(tests.press(model, "j"))
    }
}
