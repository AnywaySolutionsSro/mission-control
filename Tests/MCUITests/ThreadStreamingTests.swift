import Foundation
import MCProtocol
import Observation
import Synchronization
import AppKit
import SwiftUI
import Testing
@testable import MCUI

/// A11: the Supervisor's answers as they are written, Stop and New conversation, on the client.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct ThreadStreamingTests {
    static let global = ThreadMessage.globalThread
    static let reply = Fixtures.id(901)
    static let streaming: Set<HostFeature> = [.supervisorAssistant, .supervisorStreaming]

    func model(features: Set<HostFeature> = streaming) -> (AppModel, SentMessages) {
        let model = Models.projectPage()
        model.apply(hostFeatures: features)
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        return (model, sent)
    }

    static func delta(_ offset: Int, _ text: String, thread: String = global, id: UUID = reply) -> ServerMessage {
        .threadDelta(thread: thread, messageId: id, offset: offset, text: text)
    }

    static func whole(_ body: String, thread: String = global, id: UUID = reply) -> ServerMessage {
        .threadMessage(ThreadMessage(id: id, projectPath: thread, role: .supervisor, body: body, at: Fixtures.now, ideaId: nil))
    }

    @Test func deltasAppendByOffsetAndAMismatchWaitsForTheWholeMessage() throws {
        let (model, _) = model()
        model.apply(Self.delta(3, "lost"))
        #expect(model.threadStreams.draft(for: Self.global) == nil)
        model.apply(Self.delta(0, "Hé"))
        model.apply(Self.delta(2, "llo"))
        let draft = try #require(model.threadStreams.draft(for: Self.global))
        #expect(draft.text == "Héllo" && draft.id == Self.reply)
        // A delta that does not fit: the draft keeps what it has and waits.
        model.apply(Self.delta(9, "gap"))
        model.apply(Self.delta(5, " world"))
        #expect(draft.text == "Héllo")
        // Offset 0 starts it again.
        model.apply(Self.delta(0, "New"))
        #expect(draft.text == "New")
        // Another reply's delta waits for its own start; the whole message replaces the draft.
        model.apply(Self.delta(3, "x", id: Fixtures.id(902)))
        #expect(model.threadStreams.draft(for: Self.global)?.id == Self.reply)
        model.apply(Self.whole("New and whole."))
        #expect(model.threadStreams.draft(for: Self.global) == nil)
        #expect(model.supervisorPanel.thread.last?.body == "New and whole.")
        // A user's message ends nothing; a whole thread clears the draft.
        model.apply(Self.delta(0, "Again"))
        model.apply(.threadMessage(ThreadMessage(
            id: Fixtures.id(903), projectPath: Self.global, role: .user, body: "Hi", at: Fixtures.now, ideaId: nil)))
        #expect(model.threadStreams.draft(for: Self.global) != nil)
        model.apply(.supervisorThread([]))
        #expect(model.threadStreams.draft(for: Self.global) == nil)
    }

    @Test func oneDeltaInvalidatesOneRow() throws {
        let (model, _) = model()
        model.apply(Self.delta(0, "He"))
        let draft = try #require(model.threadStreams.draft(for: Self.global))
        let threadChanged = Mutex(0)
        let rowChanged = Mutex(0)
        withObservationTracking {
            _ = model.threadStreams.drafts
            _ = model.supervisorPanel.thread
        } onChange: { threadChanged.withLock { $0 += 1 } }
        withObservationTracking { _ = draft.text } onChange: { rowChanged.withLock { $0 += 1 } }
        model.apply(Self.delta(2, "llo"))
        #expect(rowChanged.withLock { $0 } == 1 && threadChanged.withLock { $0 } == 0)
    }

    @Test func activityLinesComeAndGoAndAnEndedTurnDropsItsDraft() throws {
        let (model, _) = model()
        model.supervisorPanel.isAwaitingReply = true
        let path = ProjectFixtures.path
        model.apply(.threadActivity(thread: path, messageId: Self.reply, activity: .tool(name: "read_file", phase: .running)))
        let draft = try #require(model.threadStreams.draft(for: path))
        #expect(draft.activity == "Read file…" && draft.text.isEmpty)
        model.apply(.threadActivity(thread: path, messageId: Self.reply, activity: .tool(name: "read_file", phase: .running)))
        model.apply(.threadActivity(thread: path, messageId: Self.reply, activity: .tool(name: "read_file", phase: .finished)))
        #expect(draft.activity == nil)
        // Another reply's activity, or end, leaves it alone.
        model.apply(.threadActivity(thread: path, messageId: Fixtures.id(902), activity: .tool(name: "x", phase: .refused)))
        model.apply(.threadActivity(thread: path, messageId: Fixtures.id(902), activity: .ended))
        #expect(model.threadStreams.draft(for: path) === draft)
        model.apply(.threadActivity(thread: path, messageId: Self.reply, activity: .ended))
        #expect(model.threadStreams.draft(for: path) == nil && model.supervisorPanel.isAwaitingReply)
        // The panel's turn ended with no reply: its wait ends too.
        model.apply(.threadActivity(thread: Self.global, messageId: Self.reply, activity: .ended))
        #expect(!model.supervisorPanel.isAwaitingReply)
        // A project's state pushed while it is busy keeps the draft; one that is not busy clears it.
        model.apply(Self.delta(0, "x", thread: path))
        model.apply(.projectState(ProjectFixtures.state(busy: true)))
        #expect(model.threadStreams.draft(for: path) != nil)
        model.apply(.projectState(ProjectFixtures.state()))
        #expect(model.threadStreams.draft(for: path) == nil)
        // A delta already applied changes nothing, and does not make the draft wait.
        model.apply(Self.delta(0, "Hello"))
        model.apply(Self.delta(2, "llo"))
        model.apply(Self.delta(5, "!"))
        #expect(model.threadStreams.draft(for: Self.global)?.text == "Hello!")
        #expect(ThreadStreams.line("") == "…")
    }

    @Test func escapeStopsTheSupervisorsTurnAndNothingElse() {
        let (model, sent) = model()
        // Nothing runs: Esc does what it does otherwise.
        #expect(!model.stopSupervisorTurn(in: Self.global))
        model.supervisorPanel.draft = "next question"
        model.supervisorPanel.isFocused = true
        model.supervisorPanel.isAwaitingReply = true
        #expect(model.stopSupervisorTurn(in: Self.global))
        #expect(sent.all == [.stopSupervisorTurn(thread: Self.global)])
        #expect(model.supervisorPanel.isFocused && model.supervisorPanel.draft == "next question" && model.supervisorPanel.isOpen == false)
        // A busy project (a summary, ideas, a wake) is not the user's turn: Esc leaves it.
        let path = ProjectFixtures.path
        model.apply(.projectState(ProjectFixtures.state(busy: true)))
        #expect(!model.stopSupervisorTurn(in: path) && !model.stopSupervisorTurn(in: "/elsewhere"))
        // The reply to a message this client sent there is.
        model.apply(.projectState(ProjectFixtures.state()))
        model.projectPage?.draft = "What next?"
        model.sendThreadMessage()
        model.apply(.projectState(ProjectFixtures.state(busy: true)))
        #expect(model.stopSupervisorTurn(in: path))
        #expect(sent.all.last == .stopSupervisorTurn(thread: path))
        // So is a reply drafting there that another of the user's clients asked for.
        model.apply(.projectState(ProjectFixtures.state()))
        model.apply(Self.delta(0, "Looking", thread: path))
        #expect(model.stopSupervisorTurn(in: path))
        // An older Studio is never sent it.
        let (old, oldSent) = self.model(features: [.supervisorAssistant])
        old.supervisorPanel.isAwaitingReply = true
        #expect(!old.stopSupervisorTurn(in: Self.global) && oldSent.all.isEmpty)
    }

    @Test func stopHidesTheDraftAtOnceAndNothingMoreOfThatReplyShows() throws {
        let (model, sent) = model()
        model.supervisorPanel.isAwaitingReply = true
        model.apply(Self.delta(0, "Half"))
        #expect(model.stopSupervisorTurn(in: Self.global))
        #expect(model.threadStreams.draft(for: Self.global) == nil && sent.all == [.stopSupervisorTurn(thread: Self.global)])
        model.apply(Self.delta(4, " more"))
        model.apply(Self.delta(0, "Again"))
        model.apply(.threadActivity(thread: Self.global, messageId: Self.reply, activity: .tool(name: "read_file", phase: .running)))
        #expect(model.threadStreams.draft(for: Self.global) == nil)
        // The wait lasts until the turn ends.
        #expect(model.supervisorPanel.isAwaitingReply)
        model.apply(.threadActivity(thread: Self.global, messageId: Self.reply, activity: .ended))
        #expect(!model.supervisorPanel.isAwaitingReply)
        // Stopped before its first delta: that reply never shows; a new message's does.
        model.supervisorPanel.draft = "Next"
        model.sendSupervisorMessage()
        #expect(model.stopSupervisorTurn(in: Self.global))
        let late = Fixtures.id(904)
        model.apply(Self.delta(0, "Late", id: late))
        model.apply(.threadActivity(thread: Self.global, messageId: late, activity: .tool(name: "x", phase: .running)))
        #expect(model.threadStreams.draft(for: Self.global) == nil)
        model.apply(.threadActivity(thread: Self.global, messageId: late, activity: .ended))
        model.supervisorPanel.draft = "Third"
        model.sendSupervisorMessage()
        model.apply(Self.delta(0, "Shown", id: Fixtures.id(905)))
        #expect(model.threadStreams.draft(for: Self.global)?.text == "Shown")
        // At most the newest stopped replies are remembered.
        for n in 0..<(ThreadStreams.maxStopped + 2) {
            model.apply(Self.delta(0, "x", id: Fixtures.id(910 + n)))
            #expect(model.stopSupervisorTurn(in: Self.global))
        }
        #expect(model.threadStreams.stopped.count == ThreadStreams.maxStopped)
    }

    @Test func aRefusedOrFailedTurnEndsThisClientsWait() {
        let (model, _) = model()
        let path = ProjectFixtures.path
        model.projectPage?.draft = "Hi"
        model.sendThreadMessage()
        #expect(model.isSupervisorAnswering(in: path))
        model.apply(.failure(HostError(.failed, message: "busy", subject: HostErrorSubject(request: "sendThreadMessage", path: path))))
        #expect(!model.isSupervisorAnswering(in: path))
        model.projectPage?.draft = "Again"
        model.sendThreadMessage()
        model.apply(.failure(HostError(.failed, message: "run failed", subject: HostErrorSubject(path: path))))
        #expect(!model.isSupervisorAnswering(in: path))
        model.supervisorPanel.draft = "Hi"
        model.sendSupervisorMessage()
        model.apply(.failure(HostError(
            .failed, message: "no", subject: HostErrorSubject(request: RequestName.sendSupervisorMessage))))
        #expect(!model.isSupervisorAnswering(in: Self.global))
        // A busy project offers no New conversation; the stop key's hint is the catalog's.
        model.apply(.projectState(ProjectFixtures.state(busy: true)))
        #expect(!model.canStartNewSupervisorConversation(in: path))
        #expect(AppModel.stopHint == AssistantKeys.hint(for: .cancel, in: .thread))
    }

    @Test func newConversationIsAskedForOnlyWhenNothingAnswers() {
        let (model, sent) = model()
        #expect(model.canStartNewSupervisorConversation(in: Self.global))
        model.startNewSupervisorConversation(in: Self.global)
        #expect(sent.all == [.newSupervisorConversation(thread: Self.global)])
        model.supervisorPanel.isAwaitingReply = true
        model.startNewSupervisorConversation(in: Self.global)
        #expect(sent.all.count == 1)
        let (old, _) = self.model(features: [])
        #expect(!old.canStartNewSupervisorConversation(in: Self.global))
    }

    @Test func theSettingsPaneShowsTheDollarsAndTodaysUnattendedWork() {
        let start = Date(timeIntervalSince1970: 1_794_744_000)
        let today = UnattendedToday(scheduledUSD: 0.4, scheduledCeilingUSD: 1.5, wakes: 3, maxWakes: 24)
        let budget = SupervisorBudget(
            state: .active, monthlyCapUSD: 200, spentUSD: 42.18, periodStart: start, periodEnd: start.addingTimeInterval(86_400),
            reason: nil, today: today)
        #expect(SupervisorSpendCard.spend(budget) == "$42.18 of $200.00")
        #expect(SupervisorSpendCard.today(budget) == "Unattended today: $0.40 of $1.50 on scheduled runs · 3 of 24 wakes")
        let older = SupervisorBudget(
            state: .active, monthlyCapUSD: 200, spentUSD: 0, periodStart: start, periodEnd: start, reason: nil)
        #expect(SupervisorSpendCard.today(older) == nil)
        #expect(SupervisorBrainCard.source.contains("own API key") && SupervisorBrainCard.source.contains("never uses your Claude"))
        #expect(SupervisorBrainCard.models.contains("Haiku") && SupervisorBrainCard.streaming.contains("To stop the answer to your message, press \(AppModel.stopHint)."))
    }
}

/// The keys and buttons of a streamed answer, in the views that hold them.
@MainActor
@Suite(.timeLimit(.minutes(15))) struct ThreadStreamingKeyTests {
    static let streaming: Set<HostFeature> = [.supervisorAssistant, .supervisorStreaming]

    @Test func escapeInThePanelsComposerStopsTheTurnAndKeepsThePanel() {
        let model = Models.supervisorPanel()
        model.apply(hostFeatures: Self.streaming)
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.supervisorPanel.isAwaitingReply = true
        let composer = SupervisorPanelComposer(model: model, panel: model.supervisorPanel)
        #expect(composer.command(.cancel))
        #expect(sent.all == [.stopSupervisorTurn(thread: ThreadMessage.globalThread)] && model.supervisorPanel.isOpen)
        // Nothing to stop: Escape closes the panel as before.
        model.supervisorPanel.isAwaitingReply = false
        #expect(!composer.command(.cancel))
        #expect(!model.supervisorPanel.isOpen && sent.all.filter { $0.supervisorThread != nil }.count == 1)
    }

    @Test func escapeInTheProjectsComposerStopsItsRun() throws {
        let model = Models.projectPage(state: ProjectFixtures.state(busy: true))
        model.apply(hostFeatures: Self.streaming)
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.apply(.threadDelta(thread: ProjectFixtures.path, messageId: Fixtures.id(906), offset: 0, text: "Look"))
        let page = try #require(model.projectPage)
        let editor = ThreadEditorCoordinator(model: model, page: page)
        #expect(editor.perform(#selector(NSResponder.cancelOperation(_:)), shift: false))
        #expect(sent.all == [.stopSupervisorTurn(thread: ProjectFixtures.path)] && model.isShowingProject)
    }

    @Test func theNewConversationButtonAsksForOne() {
        let model = Models.supervisorPanel()
        model.apply(hostFeatures: Self.streaming)
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        NewConversationButton(model: model, thread: ThreadMessage.globalThread).start()
        #expect(sent.all == [.newSupervisorConversation(thread: ThreadMessage.globalThread)])
    }
}

/// A reply being written, in the panel and on the project page.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct ThreadStreamingSnapshotTests {
    @Test func thePanelShowsTheDraftAndWhatItDoes() {
        let model = Models.supervisorPanel()
        model.apply(hostFeatures: ThreadStreamingKeyTests.streaming)
        model.supervisorPanel.isAwaitingReply = true
        let global = ThreadMessage.globalThread
        model.apply(.threadDelta(thread: global, messageId: Fixtures.id(901), offset: 0, text: "Looking at the approval: it pushes "))
        model.apply(.threadDelta(thread: global, messageId: Fixtures.id(901), offset: 35, text: "to main, which your rules…"))
        model.apply(.threadActivity(thread: global, messageId: Fixtures.id(901), activity: .tool(name: "read_file", phase: .running)))
        assertAppearances(of: SupervisorPanelSnapshotTests.window(model), size: SnapshotSize.window, named: "panel-streaming")
    }

    @Test func theProjectThreadShowsTheDraft() throws {
        let model = Models.projectPage(state: ProjectFixtures.state(busy: true))
        model.apply(hostFeatures: ThreadStreamingKeyTests.streaming)
        model.apply(.threadActivity(
            thread: ProjectFixtures.path, messageId: Fixtures.id(902), activity: .tool(name: "git_log", phase: .running)))
        let page = try #require(model.projectPage)
        let view = ScrollView { ProjectThreadView(model: model, page: page).padding(Metrics.lg) }
            .frame(width: 520, height: 900)
            .background { Backdrop(isWaiting: false) }
        assertAppearances(of: view, size: CGSize(width: 520, height: 900), named: "project-thread-streaming")
    }
}
