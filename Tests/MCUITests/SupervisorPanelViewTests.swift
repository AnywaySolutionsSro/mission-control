import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

@MainActor
extension Models {
    /// The typical window with the supervisor panel open, its budget and thread answered.
    static func supervisorPanel(
        budget: SupervisorBudget? = ProjectFixtures.budget(.active), thread: [ThreadMessage]? = SupervisorPanelFixtures.thread,
        _ setUp: (AppModel) -> Void = { _ in }
    ) -> AppModel {
        let model = typical()
        setUp(model)
        if let budget {
            model.apply(.supervisorBudget(budget))
        }
        model.openSupervisorPanel()
        if let thread {
            model.apply(.supervisorThread(thread))
        }
        return model
    }
}

enum SupervisorPanelFixtures {
    static func global(_ n: Int, _ role: ThreadMessage.Role, _ body: String, label: String? = nil) -> ThreadMessage {
        ThreadMessage(
            id: Fixtures.id(400 + n), projectPath: ThreadMessage.globalThread, role: role, body: body,
            at: Fixtures.ago(Double(600 - n * 60)), ideaId: nil, contextLabel: label)
    }

    static let thread: [ThreadMessage] = [
        global(1, .user, "Second opinion: is this safe to approve?", label: "Inbox · Push to main"),
        global(2, .supervisor, """
            **Not yet.** It pushes 3 commits straight to `main`:

            - CI has not run on them.
            - Open a PR instead, or push to a branch.
            """),
    ]
}

/// The panel's buttons and helpers, called directly.
@MainActor
struct SupervisorPanelActionTests {
    let sent = SentMessages()

    func opened() -> AppModel {
        let model = Models.supervisorPanel()
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    @Test func headerTabAndChipButtons() {
        let model = opened()
        SupervisorDoctorSwitch(model: model).setDoctor(true)
        #expect(model.supervisorPanel.isDoctor)
        #expect(SupervisorPanelComposer.placeholder(model) == "Ask the doctor about your agents' setup…")
        SupervisorDoctorSwitch(model: model).setDoctor(false)
        #expect(!model.supervisorPanel.isDoctor)
        SupervisorPanelHeader(model: model).close()
        #expect(!model.supervisorPanel.isOpen)
        SupervisorEdgeTab(model: model).open()
        #expect(model.supervisorPanel.isOpen)
        let chip = SupervisorContextChip(model: model, panel: model.supervisorPanel)
        chip.pin()
        #expect(model.supervisorPanel.contextMode == .pinned(.decision(Fixtures.decisions[0].id)))
        chip.remove()
        #expect(model.supervisorPanel.contextMode == .removed)
        chip.follow()
        #expect(model.supervisorPanel.contextMode == .following)
        #expect(SupervisorContextChip.symbol(.following) == "eye")
        #expect(SupervisorContextChip.symbol(.pinned(.decided)) == "pin.fill")
        #expect(SupervisorContextChip.symbol(.removed) == "eye.slash")
        #expect(SupervisorContextChip.text(.following, label: "Inbox") == "Looking at: Inbox")
        #expect(SupervisorContextChip.text(.pinned(.decided), label: "D") == "Pinned: D")
        #expect(SupervisorPanelOverlay.animation(reduceMotion: true) == nil)
        #expect(SupervisorPanelOverlay.animation(reduceMotion: false) != nil)
        model.removePanelContext()
        #expect(model.panelContextLabel == "")
        model.followPanelContext()
        #expect(SupervisorContextChip.text(.removed, label: "x") == "No context attached")
    }

    @Test func threadQuickActionsAndComposer() {
        let model = opened()
        let panel = model.supervisorPanel
        #expect(SupervisorPanelThread.placeholder(panel).hasPrefix("Ask about anything"))
        #expect(SupervisorPanelThread.placeholder(SupervisorPanelStore()) == "Loading the supervisor’s thread…")
        SupervisorQuickActionButton(model: model, action: .secondOpinion).send()
        #expect(sent.all.last == .sendSupervisorMessage(
            text: SupervisorQuickAction.secondOpinion.prompt,
            context: model.supervisorContext(for: .decision(Fixtures.decisions[0].id))))
        model.apply(.error("x"))

        let composer = SupervisorPanelComposer(model: model, panel: panel)
        #expect(SupervisorPanelComposer.placeholder(model) == "Ask about what you're looking at…")
        model.removePanelContext()
        #expect(SupervisorPanelComposer.placeholder(model) == "Ask the supervisor…")
        panel.draft = "Hello"
        composer.send()
        #expect(sent.all.last == .sendSupervisorMessage(text: "Hello", context: nil))
        composer.focusEditor()
        #expect(panel.isFocused)
        #expect(!composer.command(.submit))
        #expect(panel.isOpen)
        #expect(!composer.command(.cancel))
        #expect(!panel.isOpen)
        model.apply(.supervisorBudget(ProjectFixtures.budget(.stopped)))
        #expect(SupervisorPanelComposer.placeholder(model) == "The supervisor is stopped for this month.")

        let offline = Models.supervisorPanel { _ in }
        offline.apply(.reconnecting(attempt: 1))
        SupervisorPanelComposer(model: offline, panel: offline.supervisorPanel).focusEditor()
        #expect(!offline.supervisorPanel.isFocused)
    }
}

/// The panel over the window, dark and light.
@MainActor
@Suite(.snapshots(record: .missing))
struct SupervisorPanelSnapshotTests {
    static func window(_ model: AppModel) -> some View {
        RootView(model: model, terminalHost: HostAddress("studio.local"))
    }

    /// Over the Inbox, about the selected approval, waiting for an answer.
    @Test func overInboxWithADecision() {
        let model = Models.supervisorPanel()
        model.supervisorPanel.isAwaitingReply = true
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "panel-inbox-decision")
    }

    /// Over an open session, pinned to it, before the thread arrived.
    @Test func overASession() {
        let model = Models.supervisorPanel(thread: nil) { model in
            model.show(.sessions)
            model.select(session: "s-7f3a")
            model.apply(.timeline(sessionId: "s-7f3a", items: SessionViewSnapshotTests.planAndTools, reset: true))
        }
        model.pinPanelContext()
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "panel-session")
    }

    @Test func notConfigured() {
        let model = Models.supervisorPanel(budget: ProjectFixtures.budget(.notConfigured))
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "panel-not-configured")
    }

    /// In Doctor mode over the Dashboard, with an empty thread.
    @Test func inDoctorMode() {
        let model = Models.supervisorPanel(thread: []) { $0.show(.dashboard) }
        model.setSupervisorDoctor(true)
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "panel-doctor")
    }

    /// Over Decided for you with the context removed and an empty thread.
    @Test func withoutContext() {
        let model = Models.supervisorPanel(thread: []) { $0.show(.decided) }
        model.removePanelContext()
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "panel-no-context")
    }
}

/// The real window: the panel's editor takes the keyboard when asked (⌘J or a click), the
/// window's root steps aside, and Escape closes the panel and gives the keyboard back.
@MainActor
struct SupervisorPanelHitTests {
    func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        return view as? View ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    @Test func focusingThePanelInTheRealWindowGivesItTheKeyboard() async throws {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView(model: model, terminalHost: nil)
            .environment(\.terminalLauncher, .inert)
            .environment(\.terminalSurface, .preview))
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        #expect(model.perform(.toggleSupervisor))
        var textView: ComposerTextView?
        for _ in 0..<50 where textView == nil {
            try await Task.sleep(for: .milliseconds(40))
            textView = find(ComposerTextView.self, in: window.contentView)
        }
        let editor = try #require(textView)
        for _ in 0..<50 where window.firstResponder !== editor {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(window.firstResponder === editor)
        #expect(!model.rootTakesKeyboard)
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(!model.supervisorPanel.isOpen)
        for _ in 0..<50 where !model.rootTakesKeyboard {
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(model.rootTakesKeyboard)
        #expect(window.firstResponder !== editor)
    }
}
