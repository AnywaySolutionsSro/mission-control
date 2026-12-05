import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// Rewind tied to its message (one at a time, a dry run first for files, a question for the
/// conversation, dropped once the conversation moves on), fork, and Stop on background work.
@MainActor
struct RewindModelTests {
    static let id = "s-e5d2"
    let sent = SentMessages()
    let clock = TestClock()

    func makeModel() -> AppModel {
        let (sent, clock) = (sent, clock)
        let model = AppModel(now: clock.date, clock: { clock.date })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: Self.id)
        model.apply(.timeline(sessionId: Self.id, items: TimelineFixtures.withPlan, reset: true))
        return model
    }

    var commands: [SessionCommand] {
        sent.all.compactMap { if case .runCommand(_, let command, _, _) = $0 { command } else { nil } }
    }

    func preview(_ model: AppModel, files: [String] = ["a.swift"]) {
        model.apply(.commandOutput(
            sessionId: Self.id, command: .rewindFiles, output: .rewindPreview(files: files, added: 1, removed: 0)))
    }

    /// The id and text of the first user message in the fixture.
    func firstUser(_ model: AppModel) throws -> (id: String, text: String) {
        for row in model.timelines[Self.id]?.rows ?? [] {
            if case .user(let id, _, let text) = row { return (id, text) }
        }
        throw CancellationError()
    }

    // MARK: Files

    /// A preview that names another request settles nothing; the one that names this dry run
    /// is shown (task I3: `commandOutput` carries the request id).
    @Test func aPreviewIsMatchedByItsRequestId() throws {
        let model = makeModel()
        let user = try firstUser(model)
        model.rewindFiles(to: user.id, sessionId: Self.id)
        let requestId = try #require(sent.all.compactMap { if case .runCommand(_, _, _, let id) = $0 { id } else { nil } }.last)
        let output = CommandOutput.rewindPreview(files: ["a.swift"], added: 1, removed: 0)
        model.apply(.commandOutput(sessionId: Self.id, command: .rewindFiles, output: output, requestId: UUID()))
        #expect(model.rewind?.isChecking == true)
        model.apply(.commandOutput(sessionId: Self.id, command: .rewindFiles, output: output, requestId: requestId))
        guard case .preview = model.rewind?.phase else {
            Issue.record("a preview")
            return
        }
        #expect(model.dryRunRequests[Self.id] == nil)
    }

    @Test func rewindingFilesAsksForADryRunFirstAndNamesTheMessage() throws {
        let model = makeModel()
        let user = try firstUser(model)
        model.rewindFiles(to: user.id, sessionId: Self.id)
        #expect(commands == [.rewindFiles(itemId: user.id, dryRun: true)])
        let request = try #require(model.rewind)
        #expect(request.excerpt == CardText.plain(user.text, maxLength: RewindRequest.excerptLength))
        #expect(RewindConfirmBar.title(request).contains(request.excerpt))
        #expect(RewindConfirmBar.detail(request) == RewindConfirmBar.checking)
        // No yes before the preview.
        model.confirmRewind()
        #expect(commands.count == 1)
        let files = (0..<60).map { "Sources/F\($0).swift" } + ["evil\u{1B}[31m.swift"]
        model.apply(.commandOutput(sessionId: Self.id, command: .rewindFiles, output: .rewindPreview(files: files, added: -4, removed: 9)))
        guard case .preview(let shown) = model.rewind?.phase else {
            Issue.record("a preview")
            return
        }
        #expect(shown.files.count == RewindRequest.maxFiles && shown.moreFiles == 11)
        #expect(shown.added == 0 && shown.removed == 9)
        // A second preview does not replace the one shown.
        preview(model, files: [])
        #expect(model.rewind?.phase == .preview(shown))
        model.confirmRewind()
        #expect(commands.last == .rewindFiles(itemId: user.id, dryRun: false))
        #expect(model.rewind == nil)
        model.apply(.commandOutput(sessionId: Self.id, command: .rewindFiles, output: .done))
        #expect(model.toast?.message == AppModel.filesRewoundMessage)
    }

    /// A then B: while A's dry run waits, B is refused, so A's preview can never be taken
    /// for B's.
    @Test func aSecondRewindWaitsForTheFirstsPreview() {
        let model = makeModel()
        model.rewindFiles(to: "u-a", sessionId: Self.id)
        model.rewindFiles(to: "u-b", sessionId: Self.id)
        model.rewindConversation(to: "u-b", sessionId: Self.id)
        #expect(commands == [.rewindFiles(itemId: "u-a", dryRun: true)])
        #expect(model.rewind?.itemId == "u-a")
        preview(model)
        #expect(model.rewind?.canConfirm == true)
        // Once A answered, B may replace it.
        model.rewindFiles(to: "u-b", sessionId: Self.id)
        #expect(model.rewind?.itemId == "u-b")
        #expect(model.rewind?.isChecking == true)
    }

    /// A preview the conversation has moved past is dropped: a new row, or the session's status.
    @Test func aStalePreviewIsDropped() throws {
        let model = makeModel()
        model.rewindFiles(to: "u-a", sessionId: Self.id)
        preview(model)
        model.apply(.timeline(sessionId: Self.id, items: [TimelineFixtures.withPlan[0]], reset: false))
        // The same rows again change nothing.
        #expect(model.rewind?.canConfirm == true)
        model.apply(.timeline(
            sessionId: Self.id,
            items: [TimelineFixtures.user("u-new", 100, "and one more thing")], reset: false))
        #expect(model.rewind == nil)
        #expect(model.toast?.message == AppModel.staleRewindMessage)

        model.rewindFiles(to: "u-a", sessionId: Self.id)
        preview(model)
        let info = try #require(model.sessions.first { $0.id == Self.id })
        model.apply(.sessionUpdated(info.with(status: .working, lastActivity: Fixtures.now)))
        #expect(model.rewind == nil)
        model.confirmRewind()
        #expect(commands.allSatisfy { $0 != .rewindFiles(itemId: "u-a", dryRun: false) })
    }

    @Test func aDryRunWithoutAnAnswerFailsAndSaysWhy() {
        let model = makeModel()
        model.rewindFiles(to: "u-a", sessionId: Self.id)
        model.apply(.error("not available"))
        #expect(model.rewind?.phase == .failed(AppModel.hostErrorMessage))
        #expect(model.rewind?.canConfirm == false)
        // A late preview for a failed dry run is not taken.
        preview(model)
        #expect(model.rewind?.canConfirm == false)
        model.cancelRewind()

        model.rewindFiles(to: "u-a", sessionId: Self.id)
        clock.advance(AppModel.commandAnswerWindow)
        model.tick()
        #expect(model.rewind?.phase == .failed(AppModel.noAnswerMessage))
        #expect(RewindConfirmBar.detail(model.rewind!) == AppModel.noAnswerMessage)
        model.apply(.reconnecting(attempt: 1))
        #expect(model.rewind?.phase == .failed(AppModel.noAnswerMessage))
        // A dropped link owes nothing any more: the next one may be asked.
        model.apply(.connected)
        model.rewindFiles(to: "u-b", sessionId: Self.id)
        #expect(model.rewind?.itemId == "u-b")
        model.apply(.reconnecting(attempt: 1))
        #expect(model.rewind?.phase == .failed(AppModel.offlineMessage))
    }

    @Test func aRewindIsDroppedWhenCancelledOrItsSessionGoes() {
        let model = makeModel()
        model.rewindFiles(to: "u-1", sessionId: Self.id)
        model.cancelRewind()
        #expect(model.rewind == nil)
        // The cancelled dry run's answer settles it; then the next may be asked.
        preview(model)
        #expect(model.rewind == nil)
        model.rewindFiles(to: "u-1", sessionId: Self.id)
        preview(model)
        model.apply(.reconnecting(attempt: 1))
        model.confirmRewind()
        #expect(commands == [.rewindFiles(itemId: "u-1", dryRun: true), .rewindFiles(itemId: "u-1", dryRun: true)])
        model.apply(.connected)
        model.rewindFiles(to: "u-2", sessionId: Self.id)
        model.apply(.event(seq: 3, .sessionRemoved(id: Self.id)))
        #expect(model.rewind == nil)
        model.rewindFiles(to: "u-2", sessionId: Self.id)
        #expect(model.rewind == nil)
    }

    // MARK: Conversation

    @Test func rewindingTheConversationAsksFirst() throws {
        let model = makeModel()
        model.rewindConversation(to: "u-1", sessionId: Self.id)
        #expect(commands.isEmpty)
        let request = try #require(model.rewind)
        #expect(request.kind == .conversation && request.phase == .confirming)
        #expect(RewindConfirmBar.detail(request) == RewindConfirmBar.conversationMessage)
        #expect(RewindConfirmBar.confirmTitle(.conversation) == "Rewind conversation")
        model.confirmRewind()
        #expect(commands == [.rewindConversation(itemId: "u-1")])
        model.apply(.commandOutput(sessionId: Self.id, command: .rewindConversation, output: .done))
        #expect(model.toast?.message == AppModel.conversationRewoundMessage)
    }

    /// Never while a turn runs: refused when asked, and checked again at the yes.
    @Test func theConversationIsNotRewoundWhileATurnRuns() throws {
        let working = makeModel()
        working.select(session: "s-9b10")
        working.rewindConversation(to: "u-1", sessionId: "s-9b10")
        #expect(working.rewind == nil)
        #expect(working.toast?.message == AppModel.busyRewindMessage)

        let model = makeModel()
        model.rewindConversation(to: "u-1", sessionId: Self.id)
        // The baseline moves with the status, so the question goes as the turn starts.
        let info = try #require(model.sessions.first { $0.id == Self.id })
        model.apply(.sessionUpdated(info.with(status: .working, lastActivity: Fixtures.now)))
        #expect(model.rewind == nil)
        model.confirmRewind()
        #expect(commands.isEmpty)
    }

    // MARK: Fork and Stop

    @Test func forkSendsOneCommandAndOnlyAForkAnswersIt() {
        let model = makeModel()
        model.fork(from: "u-1", sessionId: Self.id)
        #expect(commands == [.fork(itemId: "u-1")])
        model.apply(.commandOutput(sessionId: Self.id, command: .status, output: .forked(conversationId: "c-1")))
        #expect(model.toast == nil)
        model.apply(.commandOutput(sessionId: Self.id, command: .fork, output: .forked(conversationId: "c-1")))
        #expect(model.toast?.message == AppModel.forkedMessage)
        model.apply(.reconnecting(attempt: 1))
        model.fork(from: "u-1", sessionId: Self.id)
        model.rewindConversation(to: "u-1", sessionId: Self.id)
        model.rewindFiles(to: "u-1", sessionId: Self.id)
        #expect(commands.count == 1)
    }

    @Test func stopSendsStopTaskForATaskTheSessionReportsAndSaysItStopped() throws {
        let model = makeModel()
        let info = try #require(model.sessions.first { $0.id == Self.id })
        model.apply(.sessionUpdated(info.with(backgroundTasks: [BackgroundTaskInfo(id: "bixb61na7", kind: .shell, summary: "npm run dev")])))
        model.stopBackgroundTask("other", sessionId: Self.id)
        model.stopBackgroundTask("bixb61na7", sessionId: Self.id)
        #expect(commands == [.stopTask(id: "bixb61na7")])
        model.apply(.commandOutput(sessionId: Self.id, command: .stopTask, output: .done))
        #expect(model.toast?.message == AppModel.stoppedMessage)
        model.apply(.reconnecting(attempt: 1))
        model.stopBackgroundTask("bixb61na7", sessionId: Self.id)
        #expect(commands.count == 1)
    }

    // MARK: Late answers

    /// Cancel A, ask B: B waits until A's dry run is answered, so A's late preview can
    /// never be shown as B's.
    @Test func cancelThenBNeverTakesAsLatePreview() {
        let model = makeModel()
        model.rewindFiles(to: "u-a", sessionId: Self.id)
        model.cancelRewind()
        model.rewindFiles(to: "u-b", sessionId: Self.id)
        #expect(model.rewind == nil)
        #expect(model.toast?.message == AppModel.owedRewindMessage)
        #expect(commands == [.rewindFiles(itemId: "u-a", dryRun: true)])
        // A's late preview settles A and is shown for nobody.
        preview(model)
        #expect(model.rewind == nil)
        model.rewindFiles(to: "u-b", sessionId: Self.id)
        #expect(model.rewind?.itemId == "u-b" && model.rewind?.isChecking == true)
        preview(model)
        #expect(model.rewind?.canConfirm == true)
    }

    /// A times out, B is asked: refused until A is answered; A's late preview is not B's.
    @Test func timeoutThenBNeverTakesAsLatePreview() {
        let model = makeModel()
        model.rewindFiles(to: "u-a", sessionId: Self.id)
        clock.advance(AppModel.commandAnswerWindow)
        model.tick()
        model.rewindFiles(to: "u-b", sessionId: Self.id)
        #expect(model.rewind?.itemId == "u-a")
        #expect(model.toast?.message == AppModel.owedRewindMessage)
        preview(model)
        // A failed: its late preview is not taken, and only settles it.
        #expect(model.rewind?.phase == .failed(AppModel.noAnswerMessage))
        model.rewindFiles(to: "u-b", sessionId: Self.id)
        #expect(model.rewind?.itemId == "u-b")
        preview(model)
        guard case .preview = model.rewind?.phase else {
            Issue.record("B's own preview is taken")
            return
        }
        // A preview nobody owes is dropped.
        model.cancelRewind()
        preview(model)
        #expect(model.rewind == nil && model.owedDryRuns.isEmpty)
    }

    @Test func filesAreNotRewoundWhileATurnRuns() {
        let model = makeModel()
        model.select(session: "s-9b10")
        model.rewindFiles(to: "u-1", sessionId: "s-9b10")
        #expect(model.rewind == nil && commands.isEmpty)
        #expect(model.toast?.message == AppModel.busyRewindMessage)
    }

    /// "Show earlier" only widens what is drawn: a preview stays.
    @Test func showEarlierIsNotTheConversationMovingOn() throws {
        let model = makeModel()
        let many = (0..<(TimelineStore.Limits.window + 10)).map { TimelineFixtures.user("m-\($0)", TimeInterval($0), "message \($0)") }
        model.apply(.timeline(sessionId: Self.id, items: many, reset: true))
        model.rewindFiles(to: "m-1", sessionId: Self.id)
        preview(model)
        let store = try #require(model.timelines[Self.id])
        #expect(store.hiddenCount > 0)
        store.showEarlier()
        model.apply(.timeline(sessionId: Self.id, items: [], reset: false))
        #expect(model.rewind?.canConfirm == true)
    }

    /// A session whose conversation is not held yet: no excerpt, and an empty baseline.
    @Test func aRewindBeforeTheConversationIsHeldHasAnEmptyBaseline() throws {
        let sent = sent
        let model = AppModel(now: clock.date, clock: { [clock] in clock.date })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.rewindFiles(to: "u-1", sessionId: Self.id)
        let request = try #require(model.rewind)
        #expect(request.excerpt.isEmpty)
        #expect(request.baseline == RewindRequest.Baseline(status: .errored, lastItemId: nil, rowCount: 0))
        #expect(commands == [.rewindFiles(itemId: "u-1", dryRun: true)])
    }

    /// The host's error for this session's dry run ends it; one for another session does not.
    @Test func theHostsErrorForTheDryRunEndsIt() {
        let model = makeModel()
        model.rewindFiles(to: "u-a", sessionId: Self.id)
        func failure(_ sessionId: String) -> ServerMessage {
            .failure(HostError(.refused, message: "refused", subject: HostErrorSubject(
                request: RequestName.runCommand, sessionId: sessionId, path: nil, itemId: "rewindFiles")))
        }
        model.apply(failure("s-7f3a"))
        #expect(model.rewind?.isChecking == true)
        model.apply(failure(Self.id))
        #expect(model.rewind?.phase == .failed(AppModel.hostErrorMessage))
    }

    /// An error names no request, so it settles no dry run: after an unrelated error, B is
    /// still refused while A is owed. Only A's preview, a dropped link or 120 s settle it.
    @Test func anUnrelatedErrorSettlesNoDryRun() {
        let model = makeModel()
        model.rewindFiles(to: "u-a", sessionId: Self.id)
        model.cancelRewind()
        model.apply(.error("cannot scan projects"))
        model.rewindFiles(to: "u-b", sessionId: Self.id)
        #expect(model.rewind == nil)
        #expect(model.toast?.message == AppModel.owedRewindMessage)
        #expect(commands == [.rewindFiles(itemId: "u-a", dryRun: true)])
        // A's late preview settles A only.
        preview(model)
        #expect(model.rewind == nil)
        model.rewindFiles(to: "u-b", sessionId: Self.id)
        #expect(model.rewind?.itemId == "u-b")

        // Expiry: an answer that never comes blocks for 120 s at most.
        model.cancelRewind()
        clock.advance(AppModel.owedDryRunWindow - 1)
        model.tick()
        model.rewindFiles(to: "u-c", sessionId: Self.id)
        #expect(model.rewind == nil)
        clock.advance(1)
        model.tick()
        model.rewindFiles(to: "u-c", sessionId: Self.id)
        #expect(model.rewind?.itemId == "u-c")
    }
}
