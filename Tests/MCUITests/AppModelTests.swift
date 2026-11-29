import Foundation
import MCProtocol
import Testing
@testable import MCUI

@MainActor
struct AppModelTests {
    let sent = SentMessages()

    func makeModel(pending: [DecisionRecord] = Fixtures.decisions) -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: pending.reversed())))
        return model
    }

    // MARK: Events

    @Test func snapshotSortsPendingOldestFirstAndSessionsWaitingFirst() {
        let model = makeModel()
        #expect(model.pending.map(\.id) == [Fixtures.id(1), Fixtures.id(2), Fixtures.id(3)])
        #expect(model.cards.map(\.id) == model.pending.map(\.id))
        #expect(model.sessions.map(\.id) == ["s-7f3a", "s-21c9", "s-c04e", "s-9b10", "s-e5d2"])
        #expect(model.waitingCount == 3)
        #expect(model.oldestPendingDate == Fixtures.ago(720))
    }

    @Test func incrementalEventsReachExpectedState() {
        let model = makeModel()
        let fresh = Fixtures.decision(9, session: "s-9b10", headline: "New", detail: "ls", age: 1)
        model.apply(.event(seq: 2, .decisionCreated(fresh)))
        #expect(model.pending.last?.id == fresh.id)

        model.apply(.event(seq: 3, .decisionCreated(fresh)))
        #expect(model.pending.filter { $0.id == fresh.id }.count == 1)

        let renamed = Fixtures.session("s-9b10", project: "docs-site", status: .idle, age: 0, task: "Done")
        model.apply(.event(seq: 4, .sessionUpdated(renamed)))
        #expect(model.sessions.first { $0.id == "s-9b10" }?.status == .idle)

        let added = Fixtures.session("s-0001", project: "ingest-worker", status: .working, age: 0, task: nil)
        model.apply(.event(seq: 5, .sessionUpdated(added)))
        #expect(model.sessions.count == 6)

        model.apply(.event(seq: 6, .sessionRemoved(id: "s-0001")))
        #expect(model.sessions.count == 5)

        let resolved = Fixtures.resolved(Fixtures.decisions[0], .allowed, by: .rule("git"))
        model.apply(.event(seq: 7, .decisionResolved(resolved)))
        #expect(!model.pending.contains { $0.id == resolved.id })
        #expect(model.decided.first?.id == resolved.id)
        #expect(model.decidedRows.first?.decidedBy == "rule · git")
        #expect(model.toast == nil)
    }

    @Test func decidedFeedIsCappedAndNewestFirst() {
        let model = makeModel(pending: [])
        for n in 0..<(AppModel.decidedLimit + 5) {
            let record = Fixtures.decision(100 + n, session: "s-7f3a", headline: "h\(n)", detail: "d", age: 0)
            model.apply(.event(seq: Int64(n), .decisionResolved(Fixtures.resolved(record, .allowed))))
        }
        #expect(model.decided.count == AppModel.decidedLimit)
        #expect(model.decided.first?.headline == "h\(AppModel.decidedLimit + 4)")
        // The user decided every one: the feed lists none of them.
        #expect(model.decidedRows.isEmpty)
    }

    @Test func decidedForYouListsOnlyRuleAndHostDecisions() {
        let model = makeModel(pending: [])
        let byRule = Fixtures.resolved(Fixtures.decision(201, session: "s-7f3a", headline: "rule", detail: "d", age: 4), .allowed, by: .rule("git"))
        let byUser = Fixtures.resolved(Fixtures.decision(202, session: "s-7f3a", headline: "user", detail: "d", age: 3), .denied, by: .user)
        let byPhone = Fixtures.resolved(Fixtures.decision(203, session: "s-7f3a", headline: "phone", detail: "d", age: 2), .allowed, by: .phone)
        let base = Fixtures.decision(204, session: "s-7f3a", headline: "expired", detail: "d", age: 1)
        let expired = DecisionRecord(
            id: base.id, sessionId: base.sessionId, requestId: base.requestId, toolName: "Bash",
            headline: "expired", detail: "d", status: .expired, decidedBy: nil, reason: nil,
            createdAt: base.createdAt, decidedAt: nil)
        for (n, record) in [byRule, byUser, byPhone, expired].enumerated() {
            model.apply(.event(seq: Int64(n + 2), .decisionResolved(record)))
        }
        #expect(model.decided.count == 4)
        #expect(model.decidedRows.map(\.headline) == ["expired", "rule"])
        #expect(DecidedRowModel(byUser).decidedBy == "you")
        #expect(DecidedRowModel(byPhone).decidedBy == "you · phone")
    }

    @Test func pendingResolutionRestoresTheCard() {
        let model = makeModel()
        let record = Fixtures.decisions[0]
        model.selection.decisionId = record.id
        model.approveSelected()
        model.apply(.event(seq: 2, .decisionResolved(record)))
        #expect(model.pending.first?.id == record.id)
    }

    @Test func projectsMessageUpdatesProjectsSortedByName() {
        let model = makeModel()
        model.apply(.projects(Fixtures.projects))
        #expect(model.projects.first?.name == "atelier")
        #expect(model.projects.count == 6)
        #expect(model.sidebarProjects.first { $0.name == "atelier" }?.isWaiting == true)
        #expect(model.sidebarProjects.first { $0.name == "ingest-worker" }?.isWaiting == false)
    }

    @Test func sidebarProjectsFallBackToSessionProjects() {
        let model = makeModel()
        #expect(model.sidebarProjects.map(\.name) == ["atelier", "billing-api", "docs-site", "mission-control", "search-svc"])
    }

    @Test func serverErrorShowsASanitizedToast() {
        let model = makeModel()
        model.apply(.error("boom\u{1B}[31m\nred"))
        #expect(model.toast?.message == "boom red")
        #expect(model.toast?.kind == .error)
    }

    @Test func connectionStateIsApplied() {
        let model = makeModel()
        #expect(model.connection == .connected)
        model.apply(.reconnecting(attempt: 2))
        #expect(model.connection == .reconnecting(attempt: 2))
    }

    // MARK: Selection

    @Test func selectionWrapsAndClamps() {
        let model = makeModel()
        #expect(model.selectedCard?.id == Fixtures.id(1))
        model.moveSelection(by: 1)
        #expect(model.selection.decisionId == Fixtures.id(2))
        model.moveSelection(by: 1)
        model.moveSelection(by: 1)
        #expect(model.selection.decisionId == Fixtures.id(1))
        model.moveSelection(by: -1)
        #expect(model.selection.decisionId == Fixtures.id(3))

        // Removing the last selected card clamps to the new last card.
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(Fixtures.decisions[2], .allowed))))
        #expect(model.selection.decisionId == Fixtures.id(2))

        // Removing a middle card keeps the same index.
        model.selection.decisionId = Fixtures.id(1)
        model.apply(.event(seq: 3, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .allowed))))
        #expect(model.selection.decisionId == Fixtures.id(2))

        model.apply(.event(seq: 4, .decisionResolved(Fixtures.resolved(Fixtures.decisions[1], .allowed))))
        #expect(model.selection.decisionId == nil)
        model.moveSelection(by: 1)
        #expect(model.selection.decisionId == nil)
    }

    @Test func movingWithoutASelectionPicksAnEnd() {
        let model = makeModel()
        model.selection.decisionId = UUID()
        model.selection.decisionId = nil
        model.moveSelection(by: -1)
        #expect(model.selection.decisionId == Fixtures.id(3))
    }

    /// A selected id that no listed card has is never swapped for another card: the keys act
    /// on nothing until a card is picked (S11 review). `j` / `k` pick from the ends again.
    @Test func staleSelectionActsOnNoCardUntilOneIsPicked() {
        let model = makeModel()
        model.select(decision: UUID())
        #expect(model.selectedCard == nil && model.decidableCard == nil)
        model.moveSelection(by: 1)
        #expect(model.selectedCard?.id == Fixtures.id(1))
        model.selection.decisionId = nil
        #expect(model.selectedCard?.id == Fixtures.id(1))
    }

    @Test func sessionSelectionWraps() {
        let model = makeModel()
        model.show(.sessions)
        model.moveSelection(by: 1)
        #expect(model.selection.sessionId == "s-7f3a")
        model.moveSelection(by: -1)
        #expect(model.selection.sessionId == "s-e5d2")
        #expect(model.selectedSession?.id == "s-e5d2")
        model.show(.decided)
        model.moveSelection(by: 1)
        #expect(model.selection.sessionId == "s-e5d2")
    }

    @Test func movingBackWithoutASessionPicksTheLast() {
        let model = makeModel()
        model.show(.sessions)
        model.moveSelection(by: -1)
        #expect(model.selection.sessionId == "s-e5d2")
    }

    @Test func updatedDecisionIsResanitized() {
        let model = makeModel()
        let original = Fixtures.decisions[0]
        let changed = DecisionRecord(
            id: original.id, sessionId: original.sessionId, requestId: original.requestId,
            toolName: original.toolName, headline: "Force push to main", detail: original.detail,
            status: .pending, decidedBy: nil, reason: original.reason,
            createdAt: original.createdAt, decidedAt: nil
        )
        model.apply(.event(seq: 2, .decisionCreated(changed)))
        #expect(model.cards.first?.headline == "Force push to main")
    }

    @Test func duplicateSessionIdsInASnapshotKeepTheFirst() {
        let model = makeModel()
        let twin = Fixtures.session("s-7f3a", project: "other", status: .idle, age: 1, task: nil)
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions + [twin], pending: Fixtures.decisions)))
        #expect(model.cards.first?.projectName == "atelier")
    }

    @Test func sessionRemovedClearsTheSelection() {
        let model = makeModel()
        model.select(session: "s-9b10")
        model.apply(.event(seq: 2, .sessionRemoved(id: "s-7f3a")))
        #expect(model.selection.sessionId == "s-9b10")
        model.apply(.event(seq: 3, .sessionRemoved(id: "s-9b10")))
        #expect(model.selection.sessionId == nil)
        #expect(model.selectedSession == nil)
    }

    @Test func snapshotDropsSelectionOfVanishedSession() {
        let model = makeModel()
        model.select(session: "s-9b10")
        model.apply(.event(seq: 9, .snapshot(sessions: [], pending: [])))
        #expect(model.selection.sessionId == nil)
        #expect(model.cards.isEmpty)
    }

    // MARK: Deciding

    @Test func approveEmitsDecideAndRemovesTheCardOptimistically() {
        let model = makeModel()
        model.approveSelected()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .allow, message: nil)])
        #expect(model.pending.map(\.id) == [Fixtures.id(2), Fixtures.id(3)])
        #expect(model.selection.decisionId == Fixtures.id(2))
    }

    @Test func denyTrimsTheMessage() {
        let model = makeModel()
        model.denySelected(message: "  not now  ")
        model.denySelected(message: "   ")
        #expect(sent.all == [
            .decide(id: Fixtures.id(1), verdict: .deny, message: "not now"),
            .decide(id: Fixtures.id(2), verdict: .deny, message: nil),
        ])
    }

    @Test func decidingWithNothingSelectedDoesNothing() {
        let model = makeModel(pending: [])
        model.approveSelected()
        model.denySelected(message: nil)
        model.decide(id: UUID(), verdict: .allow)
        #expect(sent.all.isEmpty)
    }

    @Test func conflictingResolutionRestoresAuthoritativeStateAndToasts() {
        let model = makeModel()
        model.approveSelected()
        let winner = Fixtures.resolved(Fixtures.decisions[0], .denied)
        model.apply(.event(seq: 2, .decisionResolved(winner)))
        #expect(model.decided.first == winner)
        #expect(model.decidedRows.isEmpty)
        #expect(model.toast?.kind == .conflict)
        #expect(model.toast?.message == "“Push to main” was already denied elsewhere.")
    }

    @Test func expiredResolutionOfAnOptimisticDenyToasts() {
        let model = makeModel()
        model.denySelected(message: nil)
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .expired))))
        #expect(model.toast?.message == "“Push to main” had already expired.")
    }

    @Test func matchingResolutionIsQuiet() {
        let model = makeModel()
        model.approveSelected()
        model.denySelected(message: nil)
        model.apply(.event(seq: 2, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .allowed))))
        model.apply(.event(seq: 3, .decisionResolved(Fixtures.resolved(Fixtures.decisions[1], .denied))))
        #expect(model.toast == nil)
    }

    @Test func toastCanBeDismissed() async {
        let model = makeModel()
        model.apply(.error("x"))
        model.dismissToast()
        #expect(model.toast == nil)
        model.apply(.error("y"))
        let first = model.toast?.id ?? UUID()
        await model.autoDismissToast(id: first, after: .milliseconds(1))
        #expect(model.toast == nil)
    }

    @Test func autoDismissNeverClearsANewerOrAnUndoToast() async {
        let model = makeModel()
        model.apply(.error("old"))
        let old = model.toast?.id ?? UUID()
        model.apply(.error("new"))
        await model.autoDismissToast(id: old, after: .milliseconds(1))
        #expect(model.toast?.message == "new")
        model.showUndoToast("held", commit: {}, undo: {})
        await model.autoDismissToast(id: model.toast?.id ?? UUID(), after: .milliseconds(1))
        #expect(model.toast?.canUndo == true)
    }

    @Test func autoDismissStopsWhenCancelled() async {
        let model = makeModel()
        model.apply(.error("y"))
        let id = model.toast?.id ?? UUID()
        let task = Task { await model.autoDismissToast(id: id, after: .seconds(60)) }
        task.cancel()
        await task.value
        #expect(model.toast != nil)
    }

    // MARK: Reply

    @Test func replySendsADenyWithTheMessage() {
        let model = makeModel()
        model.beginReply()
        #expect(model.isReplying)
        model.replyDraft = "use a feature branch"
        model.submitReply()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: "use a feature branch")])
        #expect(!model.isReplying)
        #expect(model.replyDraft.isEmpty)
    }

    /// Return in an empty note field denies without a note (`n`, Return); with no reply
    /// open it sends nothing.
    @Test func anEmptyReplyDeniesWithoutANote() {
        let model = makeModel()
        model.submitReply()
        #expect(sent.all.isEmpty)
        model.beginReply()
        model.replyDraft = "  \n "
        model.submitReply()
        #expect(sent.all == [.decide(id: Fixtures.id(1), verdict: .deny, message: nil)])
        #expect(!model.isReplying)
        model.cancelReply()
        #expect(!model.isReplying)
    }

    @Test func replyNeedsACard() {
        let model = makeModel(pending: [])
        model.beginReply()
        #expect(!model.isReplying)
    }

    // MARK: Sessions

    @Test func startSessionValidatesAndTrims() {
        let model = makeModel()
        model.startSession(projectPath: " ", prompt: "x")
        model.startSession(projectPath: "/p", prompt: "  go  ")
        model.startSession(projectPath: "/p", prompt: "  ")
        model.startSession(projectPath: "/p", prompt: nil)
        #expect(sent.all == [
            .startSession(projectPath: "/p", prompt: "go", permissionMode: .rules),
            .startSession(projectPath: "/p", prompt: nil, permissionMode: .rules),
            .startSession(projectPath: "/p", prompt: nil, permissionMode: .rules),
        ])
    }

    @Test func sendTextAndInterrupt() {
        let model = makeModel()
        model.sendText(sessionId: "s-9b10", text: "  ")
        model.sendText(sessionId: "s-9b10", text: "run the tests")
        model.sendText(sessionId: "nope", text: "x")
        model.interrupt(sessionId: "s-9b10")
        model.interrupt(sessionId: "nope")
        #expect(sent.all.map(\.withoutClientId) == [
            .sendText(sessionId: "s-9b10", text: "run the tests"),
            .interrupt(sessionId: "s-9b10"),
        ])
    }

    @Test func interruptSelectedSendsToTheSelectedSession() {
        let model = makeModel()
        model.select(session: "s-9b10")
        model.interruptSelected()
        #expect(sent.all == [.interrupt(sessionId: "s-9b10")])
    }

    @Test func aLiveTerminalTakesThePlainKeys() {
        let model = makeModel()
        #expect(!model.showsLiveTerminal)
        model.show(.sessions)
        #expect(!model.showsLiveTerminal)
        // No session picked yet: there is no live view to open.
        #expect(!model.handle(KeyInput(key: "o", modifiers: [])))
        model.select(session: "s-9b10")
        // The conversation pane is the app's: plain keys work, no terminal is live.
        #expect(!model.showsLiveTerminal)
        model.isComposerFocused = false
        #expect(model.handle(KeyInput(key: "o", modifiers: [])))
        model.handToTerminal()
        #expect(model.showsLiveTerminal)
        // Plain keys are left for the terminal and the input; ⌘-shortcuts still work.
        #expect(!model.handle(KeyInput(key: "j", modifiers: [])))
        #expect(model.handle(KeyInput(key: "1", modifiers: .command)))
        #expect(model.selection.area == .inbox)
        #expect(!model.showsLiveTerminal)
    }

    @Test func endingASessionAsksFirstThenRetiresIt() {
        let model = makeModel()
        model.requestEndSelected()
        #expect(model.endingSessionId == nil)
        model.select(session: "s-9b10")
        model.requestEndSelected()
        #expect(model.endingSessionId == "s-9b10")
        #expect(sent.all.isEmpty)
        model.cancelEnd()
        #expect(model.endingSessionId == nil)
        model.requestEndSelected()
        model.confirmEnd()
        #expect(sent.all == [.retire(sessionId: "s-9b10")])
        #expect(model.endingSessionId == nil)
        // Nothing asked: confirming does nothing. Unknown ids are never sent.
        model.confirmEnd()
        model.retire(sessionId: "nope")
        #expect(sent.all.count == 1)
    }

    @Test func confirmingEndsOnlyTheSessionStillShown() {
        let model = makeModel()
        model.select(session: "s-9b10")
        model.requestEndSelected()
        model.select(session: "s-7f3a")
        model.confirmEnd()
        #expect(sent.all.isEmpty)
        #expect(model.endingSessionId == nil)
    }

    @Test func aSessionYouStartOpensWhenItAppears() {
        let model = makeModel()
        model.startSession(projectPath: "/p/atelier", prompt: "go")
        // Someone else's new session in another project: not opened, still waiting.
        let other = SessionInfo(id: "s-new-1", name: "docs-0001", projectPath: "/p/docs", status: .working, lastActivity: Fixtures.now, task: nil)
        model.apply(.event(seq: 10, .sessionUpdated(other)))
        #expect(model.selection.sessionId != "s-new-1")
        let mine = SessionInfo(id: "s-new-2", name: "atelier-0002", projectPath: "/p/atelier", status: .working, lastActivity: Fixtures.now, task: "go")
        model.apply(.event(seq: 11, .sessionUpdated(mine)))
        #expect(model.selection.area == .sessions)
        #expect(model.selection.sessionId == "s-new-2")
        // Only once: a later update or another new session doesn't move you.
        model.show(.inbox)
        model.apply(.event(seq: 12, .sessionUpdated(mine)))
        let again = SessionInfo(id: "s-new-3", name: "atelier-0003", projectPath: "/p/atelier", status: .working, lastActivity: Fixtures.now, task: nil)
        model.apply(.event(seq: 13, .sessionUpdated(again)))
        #expect(model.selection.area == .inbox)
    }

    @Test func aSessionThatAppearsTooLateIsNotOpened() {
        let clock = TestClock()
        let model = AppModel(now: Fixtures.now, clock: { clock.date })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [], pending: [])))
        model.startSession(projectPath: "/p/atelier", prompt: nil)
        clock.advance(AppModel.startOpenWindow + 1)
        let late = SessionInfo(id: "s-late", name: "atelier-0009", projectPath: "/p/atelier", status: .working, lastActivity: clock.date, task: nil)
        model.apply(.event(seq: 2, .sessionUpdated(late)))
        #expect(model.selection.area == .inbox)
    }

    @Test func supervisorMessagesAreIgnoredForNow() {
        let model = makeModel()
        let before = model.sessionRows
        model.apply(.newSessionDraft(projectPath: "/p", prompt: "x"))
        #expect(model.sessionRows == before)
    }

    @Test func interruptSelectedNeedsASession() {
        let model = makeModel()
        model.interruptSelected()
        #expect(sent.all.isEmpty)
    }

    @Test func interruptConfirmsWithAToast() {
        let model = makeModel()
        model.interrupt(sessionId: "nope")
        #expect(model.toast == nil)
        model.interrupt(sessionId: "s-9b10")
        let name = try? #require(model.sessions.first { $0.id == "s-9b10" }?.name)
        #expect(model.toast?.kind == .info)
        #expect(model.toast?.message == "Interrupt sent to " + (name ?? "?"))
    }

    @Test(arguments: [
        (SessionStatus.working, true), (.waitingOnMe, true), (.idle, false), (.done, false),
        (.errored, false), (.unknown, false),
    ])
    func onlyAWorkingOrWaitingSessionCanBeInterrupted(status: SessionStatus, expected: Bool) {
        let info = SessionInfo(id: "s", name: "n", projectPath: "/p", status: status, lastActivity: Date(), task: nil)
        #expect(SessionRowModel(info).canInterrupt == expected)
    }

    @Test func newSessionFlow() {
        let model = makeModel()
        model.beginNewSession()
        #expect(model.isComposingSession)
        #expect(sent.all == [.listProjects])
        model.submitNewSession()
        #expect(model.isComposingSession)

        model.apply(.projects(Fixtures.projects))
        model.cancelNewSession()
        model.beginNewSession()
        // Asked again every time: a source added meanwhile adds projects (W4-ROOTS).
        #expect(sent.all == [.listProjects, .listProjects])
        #expect(model.newSessionProjectPath == "/Users/me/code/atelier")
        model.newSessionPrompt = "Polish the grid"
        model.submitNewSession()
        #expect(sent.all.last == .startSession(projectPath: "/Users/me/code/atelier", prompt: "Polish the grid", permissionMode: .rules))
        #expect(!model.isComposingSession)
        #expect(model.newSessionPrompt.isEmpty)
    }

    @Test func openLiveViewJumpsToTheSession() {
        let model = makeModel()
        model.openLiveView(sessionId: "s-21c9")
        #expect(model.selection.area == .sessions)
        #expect(model.selection.sessionId == "s-21c9")
    }

    // MARK: Search

    @Test func queryFiltersCardsAndSessions() {
        let model = makeModel()
        model.query = "BILLING"
        #expect(model.cards.map(\.id) == [Fixtures.id(2)])
        #expect(model.sessionRows.map(\.id) == ["s-21c9"])
        #expect(model.sessionGroups.map(\.name) == ["billing-api"])
        model.query = ""
        #expect(model.cards.count == 3)
        #expect(model.sessionGroups.count == 5)
    }

    @Test func searchFocusRequestsIncrementAToken() {
        let model = makeModel()
        model.requestSearchFocus()
        #expect(model.searchFocusToken == 1)
    }

    // MARK: Hostile content

    @Test func hostileContentIsSanitizedOnce() throws {
        let model = makeModel(pending: [Fixtures.hostile])
        let card = try #require(model.cards.first)
        #expect(card.detail.hadHiddenCharacters)
        #expect(card.detail.truncated)
        #expect(card.detail.text.count <= AppModel.Limits.detail)
        #expect(!card.detail.text.contains("\u{1B}"))
        #expect(!card.detail.text.contains("\u{202E}"))
        #expect(!card.headline.contains("\u{1B}"))
        #expect(!card.summary.contains("\u{07}"))
    }

    @Test func revealCapsHugeInputBeforeScanning() {
        let huge = String(repeating: "a", count: 2_000_000)
        let revealed = CardText.reveal(huge, maxLength: 10)
        #expect(revealed.truncated)
        #expect(revealed.text.count == 10)
        // Spacing marks past three per base are shown as tokens, so they no longer extend
        // one grapheme: the text is cut at 10 Characters, after the first token.
        let combining = "\u{0915}" + String(repeating: "\u{0903}", count: 100)
        let marks = CardText.reveal(combining, maxLength: 10)
        #expect(marks.truncated)
        #expect(marks.hadHiddenCharacters)
        #expect(marks.text == "\u{0915}" + String(repeating: "\u{0903}", count: 3) + "\\u{0903}" + "…")
        #expect(marks.text.count == 10)
        #expect(CardText.plain(huge, maxLength: 5).count == 5)
    }

    @Test func cardsShowToolPromptForBashOnly() {
        let model = makeModel()
        #expect(model.cards[0].showsPrompt)
        #expect(!model.cards[1].showsPrompt)
        #expect(model.cards[1].toolLabel == "EDIT")
        #expect(model.cards[0].projectName == "atelier")
        #expect(model.cards[0].summary == "Bash · pushes 3 commits straight to the default branch")
    }

    @Test func cardFallsBackWithoutSessionOrReason() {
        let orphan = Fixtures.decision(20, session: "gone", headline: "H", detail: "d", age: 1)
        let model = makeModel(pending: [orphan])
        #expect(model.cards[0].projectName == "unknown")
        #expect(model.cards[0].sessionName == "gone")
        #expect(model.cards[0].summary == "Bash")
    }

    // MARK: Clock

    @Test func clockTicksUntilCancelled() async {
        let model = AppModel(now: .distantPast)
        let task = Task { await model.runClock(interval: .milliseconds(1)) }
        while model.now == .distantPast {
            await Task.yield()
        }
        task.cancel()
        await task.value
        #expect(model.now > .distantPast)
        model.onSend(.listProjects)
    }
}
