import Foundation
import MCProtocol
import Testing
@testable import MCUI

@MainActor
struct CodexTimelineRetryTests {
    /// A Codex conversation the host could not serve yet is asked for again when the
    /// session next changes (its first hook brings the rollout's path); Claude's is not.
    @Test func anUnavailableCodexConversationIsAskedForAgainWhenItsSessionChanges() throws {
        let sent = SentMessages()
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        let codex = try #require(Fixtures.sessions.first { $0.agent == .codex })
        let claude = try #require(Fixtures.sessions.first { $0.agent == .claude })

        model.select(session: codex.id)
        // Loading, not unavailable: nothing to retry.
        model.apply(.event(seq: 2, .sessionUpdated(codex)))
        #expect(sent.all == [.watchTimeline(sessionId: codex.id, after: nil)])
        model.apply(.error("timeline not available"))
        // Another session's update changes nothing.
        model.apply(.event(seq: 3, .sessionUpdated(claude)))
        #expect(sent.all.count == 1)
        model.apply(.event(seq: 4, .sessionUpdated(codex.with(needsTerminal: nil))))
        #expect(sent.all.suffix(1) == [.watchTimeline(sessionId: codex.id, after: nil)])
        #expect(sent.all.count == 2)
        #expect(model.selectedTimeline?.state == .loading)
        model.apply(.timeline(sessionId: codex.id, items: TimelineFixtures.short, reset: true))
        #expect(model.selectedTimeline?.state == .ready)

        model.select(session: claude.id)
        model.apply(.error("timeline not available"))
        let before = sent.all.count
        model.apply(.event(seq: 5, .sessionUpdated(claude)))
        #expect(sent.all.count == before)
    }
}

@MainActor
struct TimelineWatchTests {
    typealias F = TimelineFixtures
    let sent = SentMessages()

    func makeModel(connected: Bool = true) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        if connected {
            model.apply(.connected)
        }
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        return model
    }

    func watch(_ id: String, after: String? = nil) -> ClientMessage {
        .watchTimeline(sessionId: id, after: after)
    }

    func unwatch(_ id: String) -> ClientMessage {
        .unwatchTimeline(sessionId: id)
    }

    // MARK: Lifecycle

    @Test func selectingASessionInTheSessionsAreaWatchesIt() {
        let model = makeModel()
        model.select(session: "s-7f3a")
        #expect(sent.all.isEmpty)   // still in the inbox
        model.show(.sessions)
        #expect(sent.all == [watch("s-7f3a")])
        #expect(model.selectedTimeline?.state == .loading)
        #expect(model.watchedSessionId == "s-7f3a")
        // Nothing changes: nothing is sent again.
        model.show(.sessions)
        model.select(session: "s-7f3a")
        #expect(sent.all.count == 1)
    }

    @Test func switchingSessionsUnwatchesTheOldOne() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.timeline(sessionId: "s-7f3a", items: F.short, reset: true))
        model.select(session: "s-21c9")
        model.select(session: "s-7f3a")
        #expect(sent.all == [
            watch("s-7f3a"), unwatch("s-7f3a"), watch("s-21c9"), unwatch("s-21c9"), watch("s-7f3a", after: "a-1"),
        ])
        // The store came back from the cache, with its rows; the other one was still loading.
        #expect(model.selectedTimeline?.rows.count == 2)
        #expect(model.selectedTimeline?.state == .ready)
        #expect(model.timelines["s-21c9"]?.state == .idle)
    }

    @Test func theTerminalPaneAndOtherAreasStopWatching() throws {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.handToTerminal()
        #expect(model.showsLiveTerminal)
        #expect(model.watchTarget == nil)
        model.handToTerminal(.structured)
        #expect(!model.showsLiveTerminal)
        model.show(.inbox)
        model.show(.sessions)
        model.moveSelection(by: 1)
        let next = try #require(model.selection.sessionId)
        #expect(next != "s-7f3a")
        #expect(sent.all == [
            watch("s-7f3a"), unwatch("s-7f3a"), watch("s-7f3a"), unwatch("s-7f3a"), watch("s-7f3a"),
            unwatch("s-7f3a"), watch(next),
        ])
    }

    @Test func disconnectingForgetsTheWatchAndReconnectingResumesAfterTheNewestItem() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.timeline(sessionId: "s-7f3a", items: F.toolHeavy, reset: true))
        model.apply(.reconnecting(attempt: 1))
        #expect(model.watchedSessionId == nil)
        model.apply(.connected)
        #expect(sent.all == [watch("s-7f3a"), watch("s-7f3a", after: "a-2")])
        // Rows already shown stay ready while the host catches up.
        #expect(model.selectedTimeline?.state == .ready)
        model.apply(.timeline(sessionId: "s-7f3a", items: [F.updatedToolCall], reset: false))
        guard case .tools(_, let calls) = model.selectedTimeline?.rows[2] else { Issue.record("no strip"); return }
        #expect(calls.last?.status == .succeeded)
    }

    @Test func nothingIsWatchedWhileOffline() {
        let model = makeModel(connected: false)
        model.openLiveView(sessionId: "s-7f3a")
        #expect(sent.all.isEmpty)
        #expect(model.selectedTimeline == nil)
        model.apply(.connected)
        #expect(sent.all == [watch("s-7f3a")])
    }

    @Test func keepsAtMostFourTimelines() {
        let model = makeModel()
        model.show(.sessions)
        for session in Fixtures.sessions {
            model.select(session: session.id)
        }
        #expect(model.timelines.count == AppModel.timelineCacheSize)
        #expect(model.timelines["s-7f3a"] == nil)
        // Watching an older one again makes it the most recent.
        model.select(session: "s-21c9")
        model.select(session: "s-7f3a")
        #expect(model.timelines["s-21c9"] != nil)
        #expect(model.timelines["s-c04e"] == nil)
    }

    // MARK: Answers

    @Test func appliesResetAndMergeOnlyForTheWatchedSession() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.timeline(sessionId: "s-21c9", items: F.short, reset: true))
        #expect(model.timelines["s-21c9"] == nil)
        model.apply(.timeline(sessionId: "s-7f3a", items: F.short, reset: true))
        model.apply(.timeline(sessionId: "s-7f3a", items: [F.user("u-2", 9, "more")], reset: false))
        #expect(model.selectedTimeline?.rows.map(\.id) == ["u-1", "a-1", "u-2"])
        model.apply(.timeline(sessionId: "s-7f3a", items: F.withPlan, reset: true))
        #expect(model.selectedTimeline?.rows.map(\.id) == ["u-1", "a-1", "a-2"])
        // A late answer for a session no longer watched is dropped.
        model.select(session: "s-21c9")
        model.apply(.timeline(sessionId: "s-7f3a", items: [F.user("u-9", 99, "late")], reset: false))
        #expect(model.timelines["s-7f3a"]?.rows.count == 3)
    }

    @Test func aTimelineErrorMakesTheWatchedTimelineUnavailableWithoutAToast() {
        let model = makeModel()
        #expect(!model.applyTimelineError("cannot scan projects"))
        model.apply(.error("timeline not available"))   // nothing watched: just swallowed
        #expect(model.toast == nil)
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.error("timeline not available"))
        #expect(model.selectedTimeline?.state == .unavailable("timeline not available"))
        #expect(model.toast == nil)
        // Only a watch still waiting for its first answer takes the error.
        model.select(session: "s-21c9")
        model.apply(.timeline(sessionId: "s-21c9", items: [], reset: true))
        model.apply(.error("timeline not available"))
        #expect(model.selectedTimeline?.state == .ready)
        // Other errors still toast.
        model.apply(.error("cannot scan projects"))
        #expect(model.toast?.message == "cannot scan projects")
    }

    @Test func anUnavailableTimelineIsAskedAgainOnTheNextWatch() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.error("timeline not available"))
        model.handToTerminal()
        model.handToTerminal(.structured)
        #expect(model.selectedTimeline?.state == .loading)
    }

    // MARK: Removed sessions

    @Test func aRemovedSessionEndsAndStaysShownUntilLeft() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.timeline(sessionId: "s-7f3a", items: F.short, reset: true))
        model.composerDraft = "half typed"
        model.apply(.event(seq: 2, .sessionRemoved(id: "s-7f3a")))
        #expect(model.selection.sessionId == "s-7f3a")
        #expect(model.selectedSession == nil)
        #expect(model.shownSession?.id == "s-7f3a")
        #expect(model.selectedTimeline?.state == .ended)
        #expect(model.selectedTimeline?.rows.count == 2)
        #expect(model.composerDrafts.isEmpty)
        #expect(!model.showsLiveTerminal)
        #expect(sent.all == [watch("s-7f3a"), unwatch("s-7f3a")])
        // Leaving drops it, and the selection with it once the sessions change.
        model.show(.inbox)
        #expect(model.timelines["s-7f3a"] == nil)
        #expect(model.shownSession == nil)
        model.apply(.event(seq: 3, .sessionUpdated(Fixtures.sessions[1])))
        #expect(model.selection.sessionId == nil)
    }

    @Test func aSessionThatComesBackIsLiveAgain() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.apply(.event(seq: 2, .sessionRemoved(id: "s-7f3a")))
        #expect(model.selectedTimeline?.state == .ended)
        model.apply(.event(seq: 3, .sessionUpdated(Fixtures.sessions[0])))
        #expect(model.endedSessions.isEmpty)
        #expect(model.selectedTimeline?.state == .loading)
        #expect(sent.all == [watch("s-7f3a"), unwatch("s-7f3a"), watch("s-7f3a")])
    }

    @Test func anEndedTimelineNotShownIsDroppedAtOnce() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-7f3a")
        model.select(session: "s-21c9")
        model.apply(.event(seq: 2, .sessionRemoved(id: "s-7f3a")))
        #expect(model.timelines["s-7f3a"] == nil)
        #expect(model.timelines["s-21c9"] != nil)
    }

    // MARK: Composer

    @Test func sendComposerSendsAndClearsTheSelectedDraft() {
        let model = makeModel()
        model.composerDraft = "ignored without a selection"
        #expect(model.composerDraft.isEmpty)
        model.select(session: "s-9b10")
        model.composerDraft = "  run the tests\n"
        model.select(session: "s-21c9")
        model.composerDraft = "other draft"
        model.select(session: "s-9b10")
        #expect(model.composerDraft == "  run the tests\n")
        model.sendComposer()
        #expect(sent.all.map(\.withoutClientId) == [.sendText(sessionId: "s-9b10", text: "run the tests")])
        #expect(model.composerDraft.isEmpty)
        #expect(model.composerDrafts == ["s-21c9": "other draft"])
        model.composerDraft = "x"
        model.composerDraft = ""
        #expect(model.composerDrafts["s-9b10"] == nil)
    }

    @Test func sendComposerRefusesBlankOfflineAndGoneSessions() {
        let model = makeModel()
        model.sendComposer()   // nothing selected
        model.select(session: "s-9b10")
        model.sendComposer()   // no draft
        model.composerDraft = " \n\t"
        model.sendComposer()
        #expect(model.composerDraft == " \n\t")
        // Unreachable for good: the draft stays. (While reconnecting it is queued instead.)
        model.composerDraft = "hello"
        model.apply(.failed("no route"))
        model.sendComposer()
        #expect(model.composerDraft == "hello")
        model.apply(.connected)
        model.selection.sessionId = "s-gone"
        model.composerDraft = "hello"
        model.sendComposer()
        #expect(sent.all.isEmpty)
    }
}

/// The model's ties to the stores it made.
@MainActor
struct TimelineOwnerTests {
    /// A conversation kept after its model went asks for nothing when it shows earlier rows.
    @Test func aTimelineThatOutlivesItsModelReloadsNothing() {
        var model: AppModel? = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        weak var gone = model
        let store = model?.timeline(for: "s-e5d2")
        model = nil
        #expect(gone == nil)
        #expect(store?.onReloadEarlier?() == false)
    }

    /// The session the mention picker belongs to ends: the picker closes with it.
    @Test func thePickerClosesWhenItsSessionEnds() {
        let model = MentionModelTests().makeModel(features: [.ping])
        _ = model.timeline(for: MentionModelTests.id)
        MentionModelTests().type("@pla", in: model)
        #expect(model.mentionPicker?.sessionId == MentionModelTests.id)
        model.apply(.event(seq: 2, .sessionRemoved(id: MentionModelTests.id)))
        #expect(model.mentionPicker == nil)
    }
}
