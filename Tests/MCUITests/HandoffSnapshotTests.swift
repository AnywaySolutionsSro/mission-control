import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// The hand-off in the window, dark and light: the terminal with "Return to Octopod" in
/// place of the composer, "Interrupt and open?", the banners and the rewind question. And
/// what each of their buttons does.
@MainActor
@Suite(.snapshots(record: .missing))
struct HandoffSnapshotTests {
    let sent = SentMessages()

    func open(_ id: String, items: [TimelineItem]? = TimelineFixtures.toolHeavy) -> AppModel {
        let model = SessionViewSnapshotTests.open(id, items: items)
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    func window(_ model: AppModel) -> RootView {
        SessionViewSnapshotTests.window(model)
    }

    func view(_ model: AppModel) throws -> SessionView {
        SessionView(model: model, session: try #require(model.selectedSession), host: nil)
    }

    // MARK: Snapshots

    @Test func terminalStateShowsTheTerminalAndTheReturnBar() {
        let model = open("s-7f3a")
        model.handToTerminal()
        assertAppearances(of: window(model), size: SnapshotSize.window, named: "handoff-terminal")
    }

    @Test func aWorkingSessionAsksBeforeItOpens() {
        let model = open("s-9b10")
        model.openInTerminal(sessionId: "s-9b10")
        assertAppearances(of: window(model), size: SnapshotSize.window, named: "handoff-confirm")
    }

    @Test func bannersAboveTheConversation() throws {
        let model = open("s-21c9")
        let info = try #require(model.sessions.first { $0.id == "s-21c9" })
        model.apply(.event(seq: 60, .sessionUpdated(info.with(restriction: .untrustedFolder))))
        model.apply(.sessionCatalog(SessionCatalog(
            sessionId: "s-21c9", commands: [], agents: [], models: [], modes: [],
            mcp: [McpServerInfo(name: "cloudflare", state: .needsAuth, toolCount: nil)])))
        assertAppearances(of: window(model), size: SnapshotSize.window, named: "session-banners")
    }

    static func request(_ phase: RewindRequest.Phase, kind: RewindRequest.Kind = .files, excerpt: String = "Produce the report") -> RewindRequest {
        RewindRequest(
            kind: kind, sessionId: "s", itemId: "u-1", excerpt: excerpt, phase: phase,
            baseline: RewindRequest.Baseline(status: .idle, lastItemId: nil, rowCount: 0))
    }

    @Test func theRewindQuestionBeforeAndAfterItsDryRun() {
        let preview = RewindRequest.preview(files: ["Sources/App.swift", "README.md"], added: 12, removed: 3)
        let gallery = Canvas(alignment: .top) {
            VStack(spacing: Metrics.md) {
                RewindConfirmBar(request: Self.request(.checking(since: Fixtures.now)), onConfirm: {}, onCancel: {})
                RewindConfirmBar(request: Self.request(.preview(preview)), onConfirm: {}, onCancel: {})
                RewindConfirmBar(request: Self.request(.confirming, kind: .conversation), onConfirm: {}, onCancel: {})
            }
        }
        assertAppearances(of: gallery, size: CGSize(width: 860, height: 420), named: "rewind-bars")
        #expect(RewindConfirmBar.summary(preview) == "2 files go back · +12 −3 lines. The conversation stays.")
        #expect(RewindConfirmBar.summary(RewindRequest.preview(files: ["a"], added: 1, removed: 0)).hasPrefix("1 file goes back"))
        #expect(RewindConfirmBar.title(Self.request(.confirming, excerpt: "")) == "Rewind files to this message?")
        #expect(RewindConfirmBar.title(Self.request(.confirming, kind: .conversation)) == "Rewind the conversation to “Produce the report”?")
        let many = Self.request(.preview(RewindRequest.preview(files: (0..<60).map { "f\($0)" }, added: 0, removed: 0)))
        let failed = Self.request(.failed(AppModel.noAnswerMessage))
        for request in [many, failed] {
            #expect(renderPNG(NSHostingController(rootView: RewindConfirmBar(request: request, onConfirm: {}, onCancel: {})), size: SnapshotSize.card) != nil)
        }
    }

    /// The question sits under the message it goes back to.
    @Test func theRewindQuestionSitsAtItsMessage() {
        let model = open("s-e5d2", items: TimelineFixtures.withPlan)
        model.rewindFiles(to: "u-1", sessionId: "s-e5d2")
        model.apply(.commandOutput(
            sessionId: "s-e5d2", command: .rewindFiles, output: .rewindPreview(files: ["Sources/App.swift"], added: 4, removed: 1)))
        assertAppearances(of: window(model), size: SnapshotSize.window, named: "rewind-at-row")
        // A message not drawn (not held): the question shows above the composer instead.
        model.cancelRewind()
        model.rewindConversation(to: "u-old", sessionId: "s-e5d2")
        #expect(renderPNG(NSHostingController(rootView: window(model)), size: SnapshotSize.window) != nil)
    }

    // MARK: Buttons

    @Test func theSessionViewsButtonsActOnTheirOwnSession() throws {
        let model = open("s-e5d2", items: TimelineFixtures.withPlan)
        let view = try view(model)
        view.openInTerminal()
        model.handToTerminal()
        view.returnFromTerminal()
        model.handToTerminal(.structured)
        view.stopTask("missing")
        let body = ConversationBody(model: model, session: try #require(model.selectedSession), store: model.selectedTimeline)
        body.rewindFiles("u-1")
        body.fork("u-1")
        // Refused while the dry run waits for its preview.
        body.rewindConversation("u-1")
        #expect(body.rewindBar?.request.itemId == "u-1")
        view.openMcp()
        view.signInMcp("nothing")
        #expect(sent.all.filter { if case .watchTimeline = $0 { false } else if case .unwatchTimeline = $0 { false } else { true } } == [
            .openInTerminal(sessionId: "s-e5d2", interrupt: false, proof: nil),
            .returnFromTerminal(sessionId: "s-e5d2"),
            .runCommand(sessionId: "s-e5d2", command: .rewindFiles(itemId: "u-1", dryRun: true), requestId: model.dryRunRequests["s-e5d2"]),
            .runCommand(sessionId: "s-e5d2", command: .fork(itemId: "u-1")),
            .runCommand(sessionId: "s-e5d2", command: .mcpList),
        ])
        #expect(view.isPanelShown.wrappedValue)
        #expect(renderPNG(NSHostingController(rootView: view.panelSheet()), size: SessionPanelSheet.size) != nil)
        view.isPanelShown.wrappedValue = false
        #expect(model.panels.open == nil)
        #expect(!view.isPanelShown.wrappedValue)
        #expect(body.userRowActions != nil)
    }

    @Test func anEndedSessionsMessagesOfferNoMenu() throws {
        let model = open("s-e5d2", items: TimelineFixtures.withPlan)
        let row = try #require(model.selectedSession)
        model.apply(.event(seq: 61, .sessionRemoved(id: "s-e5d2")))
        let view = SessionView(model: model, session: row, host: nil)
        #expect(ConversationBody(model: model, session: row, store: model.timelines["s-e5d2"]).userRowActions == nil)
        #expect(renderPNG(NSHostingController(rootView: view.frame(width: 900, height: 700)), size: CGSize(width: 900, height: 700)) != nil)
    }

    @Test func theUserMessageMenuNamesItsMessage() {
        var done: [String] = []
        let actions = UserRowActions(
            rewindFiles: { done.append("files:" + $0) }, fork: { done.append("fork:" + $0) },
            rewindConversation: { done.append("conversation:" + $0) })
        let menu = UserRowMenu(itemId: "u-7", actions: actions)
        _ = menu.body
        menu.rewindFiles()
        menu.fork()
        menu.rewindConversation()
        #expect(done == ["files:u-7", "fork:u-7", "conversation:u-7"])
        let row = TimelineRowView(row: .user(id: "u-7", at: Fixtures.now, text: "hi"), userRowActions: actions)
        #expect(renderPNG(NSHostingController(rootView: row), size: CGSize(width: 400, height: 80)) != nil)
    }

    @Test func theBarsButtonsCallTheirActions() {
        var returned = 0
        let bar = TerminalHandoffBar(agent: .claude, onReturn: { returned += 1 })
        bar.onReturn()
        #expect(returned == 1)
        // While the return is on its way the button waits, with no key to press.
        #expect(TerminalHandoffBar.returnButton(isReturning: false) == (TerminalHandoffBar.returnTitle, "⌘T"))
        #expect(TerminalHandoffBar.returnButton(isReturning: true) == ("Returning…", nil))
        #expect(renderPNG(NSHostingController(rootView: bar), size: SnapshotSize.card) != nil)
        #expect(renderPNG(NSHostingController(rootView: OpenInTerminalConfirmBar(onConfirm: {}, onCancel: {})), size: SnapshotSize.card) != nil)
    }

    @Test func theMoreMenuOpensTheTerminalAndThePanels() throws {
        let model = open("s-e5d2", items: TimelineFixtures.withPlan)
        let row = try #require(model.selectedSession)
        let more = SessionMoreButton(model: model, session: row, isLocal: false)
        #expect(more.panelAction != nil)
        more.openPanel(.rules)
        #expect(model.panels.open?.panel == .rules)
        more.toggleTerminal()
        #expect(sent.all.last == .openInTerminal(sessionId: "s-e5d2", interrupt: false, proof: nil))
        model.handToTerminal()
        #expect(more.panelAction == nil)
        more.toggleTerminal()
        #expect(sent.all.last == .returnFromTerminal(sessionId: "s-e5d2"))

        let here = SessionMoreTerminal(isInTerminal: false, perform: {})
        let there = SessionMoreTerminal(isInTerminal: true, perform: {})
        #expect(here.title == "Open in terminal" && there.title == "Return to Octopod")
        #expect(here.detail != there.detail && here.symbol != there.symbol)
        var picked: [SessionPanel] = []
        PanelMenuRow(panel: .hooks, onPanel: { picked.append($0) }).open()
        #expect(picked == [.hooks])
        let menu = SessionMoreMenu(
            reviewTitle: "Review", portsTitle: "Ports", onReview: {}, onPorts: {}, onArtifacts: {}, onRename: {},
            terminal: here, onPanel: { picked.append($0) })
        assertAppearances(of: Canvas(alignment: .top) { menu }, size: CGSize(width: 360, height: 640), named: "more-menu")
    }

    @Test func stopSitsOnEachBackgroundTask() {
        var stopped: [String] = []
        let task = BackgroundTaskRow(BackgroundTaskInfo(id: "bixb61na7", kind: .shell, summary: "npm run dev"))
        let button = BackgroundStopButton(task: task, onStop: { stopped.append($0) })
        button.stop()
        #expect(stopped == ["bixb61na7"])
        let view = BackgroundWorkView(tasks: [task], agent: .claude, isExpanded: true, onToggle: {}, onStop: { stopped.append($0) })
        assertAppearances(of: Canvas(alignment: .top) { view }, size: SnapshotSize.gallery, named: "background-stop")
    }
}
