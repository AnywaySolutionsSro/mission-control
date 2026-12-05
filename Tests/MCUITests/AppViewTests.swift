import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct AppViewTests {
    static let setupSize = CGSize(width: 900, height: 640)

    func shell(_ rig: ShellRig, options: Result<LaunchOptions, LaunchOptionsError>? = nil) -> AppShell {
        AppShell(environment: rig.environment(options: options))
    }

    // MARK: Snapshots

    @Test func rolePickerStudio() throws {
        let rig = try ShellRig()
        assertAppearances(of: ShellView(shell: shell(rig)), size: Self.setupSize, named: "role-studio")
    }

    @Test func rolePickerLaptop() throws {
        let rig = try ShellRig()
        let shell = shell(rig)
        shell.setup.role = .client
        shell.setup.host = "you@studio"
        assertAppearances(of: ShellView(shell: shell), size: Self.setupSize, named: "role-laptop")
    }

    @Test func rolePickerLaptopWithAProblem() throws {
        let rig = try ShellRig()
        let shell = shell(rig)
        shell.setup.role = .client
        shell.setup.host = "studio.local"
        shell.setup.socketPath = "/tmp/$(reboot)"
        assertAppearances(of: ShellView(shell: shell), size: Self.setupSize, named: "role-problem")
    }

    @Test func launchFailure() throws {
        let rig = try ShellRig()
        let shell = shell(rig, options: .failure(.invalidHostRoot))
        assertAppearances(of: ShellView(shell: shell), size: Self.setupSize, named: "launch-failed")
    }

    @Test func runningShowsTheInbox() async throws {
        let rig = try ShellRig()
        rig.store.save(role: .both, clientConfig: nil)
        let shell = shell(rig)
        // Rendered and laid out only: live host data is not deterministic.
        let controller = NSHostingController(rootView: ShellView(shell: shell))
        controller.view.frame = CGRect(origin: .zero, size: SnapshotSize.window)
        controller.view.layoutSubtreeIfNeeded()
        #expect(controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds) != nil)
        await shell.shutdown()
    }

    @Test func menuBarLabel() {
        let model = Models.typical()
        let rig = try? ShellRig()
        let shell = AppShell(environment: rig!.environment(), model: model)
        assertAppearances(
            of: Canvas { MenuBarLabel(shell: shell) },
            size: CGSize(width: 120, height: 60),
            named: "menubar-label"
        )
        let quiet = AppShell(environment: rig!.environment(), model: Models.empty())
        assertAppearances(
            of: Canvas { MenuBarLabel(shell: quiet) },
            size: CGSize(width: 120, height: 60),
            named: "menubar-label-quiet"
        )
    }

    /// Mixed Claude and Codex sessions under their projects, one selected.
    @Test func sidebarWithAgents() {
        let model = Models.typical()
        model.openLiveView(sessionId: "s-21c9")
        assertAppearances(
            of: Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout(isPinned: true))
                .padding(Metrics.windowInset)
                .background(Palette.canvas),
            size: CGSize(width: 260, height: 760),
            named: "sidebar-agents"
        )
    }

    @Test func sidebarRail() {
        let model = Models.typical()
        model.openLiveView(sessionId: "s-21c9")
        assertAppearances(
            of: Sidebar(model: model, hostLabel: "studio.local", layout: SidebarLayout())
                .padding(Metrics.windowInset)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.canvas),
            size: CGSize(width: 96, height: 760),
            named: "sidebar-rail"
        )
    }

    // MARK: Actions

    @Test func roleOptionsSelectTheirRole() throws {
        let form = SetupForm()
        RoleOption(form: form, choice: RoleOption.Choice.all[1]).select()
        #expect(form.role == .client)
        RoleOption(form: form, choice: RoleOption.Choice.all[0]).select()
        #expect(form.role == .both)
        #expect(RoleOption.Choice.all.map(\.id) == [.both, .client])
    }

    @Test func theWindowOpenerIsRegistered() throws {
        let rig = try ShellRig()
        let shell = shell(rig)
        WindowOpenerRegistration(shell: shell).register()
        #expect(shell.windowOpener != nil)
        shell.openWindow()
        #expect(rig.activations == 1)
    }

    @Test func commandsPerformIntentsOnlyWhileRunning() async throws {
        let rig = try ShellRig()
        let picking = shell(rig)
        let idle = CommandActions(shell: picking)
        #expect(!idle.isRunning)
        idle.newSession()
        #expect(!picking.model.isComposingSession)
        _ = AppCommands(shell: picking).body

        rig.store.save(role: .both, clientConfig: nil)
        rig.store.preferences.supervisorGoalsHidden = true
        rig.store.preferences.sessionInspectorShown = false
        let running = shell(rig)
        let actions = CommandActions(shell: running)
        #expect(actions.isRunning)
        // The Supervisor page's goals column starts as the user last left it.
        #expect(running.model.supervisorPage.columnsState.goalsCollapsed)
        // So does the session inspector, and its button saves the choice (SES1).
        #expect(!running.model.sessionInspector.state.isShown)
        #expect(!actions.canToggleInspector)
        // The View menu's item asks the model; with no session shown it does nothing.
        actions.toggleInspector()
        #expect(!running.model.sessionInspector.state.isShown)
        running.model.sessionInspector.saveShown(true)
        #expect(rig.store.preferences.sessionInspectorShown)
        // A running role lands on Home; ⌘0 comes back to it.
        #expect(running.model.selection.area == .home)
        actions.showSessions()
        actions.showHome()
        #expect(running.model.selection.area == .home)
        actions.showSessions()
        #expect(running.model.selection.area == .sessions)
        actions.showDecided()
        #expect(running.model.selection.area == .decided)
        actions.showSupervisor()
        #expect(running.model.selection.area == .supervisor)
        // ⌃⌘G on a wide page shows or hides the goals column and saves it; ⌃⌘U on a narrow
        // one shows the feed over the thread.
        running.model.supervisorPageResized(to: 1_700)
        // The View menu's items are on only where they do something.
        #expect(actions.canToggleGoalsColumn && !actions.canToggleFeedColumn)
        actions.toggleGoalsColumn()
        #expect(!rig.store.preferences.supervisorGoalsHidden)
        actions.toggleGoalsColumn()
        #expect(rig.store.preferences.supervisorGoalsHidden)
        running.model.supervisorPageResized(to: 900)
        actions.toggleFeedColumn()
        #expect(running.model.supervisorPage.columnsState.feedOverlay)
        actions.showDashboard()
        #expect(running.model.selection.area == .dashboard)
        actions.showInbox()
        #expect(running.model.selection.area == .inbox)
        // The session commands need an open session; in the inbox they change nothing.
        actions.toggleTerminal()
        actions.toggleTerminal(after: Self.keyEvent(repeat: true))
        actions.focusComposer()
        actions.interrupt()
        actions.endSession()
        #expect(running.model.endingSessionId == nil)
        #expect(!running.model.showsLiveTerminal && !running.model.isComposerFocused)
        actions.toggleSupervisor()
        #expect(running.model.supervisorPanel.isOpen)
        actions.toggleSupervisor()
        #expect(!running.model.supervisorPanel.isOpen)
        actions.toggleSupervisorDoctor()
        #expect(running.model.supervisorPanel.isDoctor && running.model.supervisorPanel.isOpen)
        actions.toggleSupervisorDoctor()
        #expect(!running.model.supervisorPanel.isDoctor)
        running.model.closeSupervisorPanel()
        actions.newSession()
        #expect(running.model.isComposingSession)
        actions.changeRole()
        #expect(running.phase == .choosingRole)
    }

    static func keyEvent(repeat isRepeat: Bool, type: NSEvent.EventType = .keyDown) -> NSEvent? {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            characters: "t", charactersIgnoringModifiers: "t", isARepeat: isRepeat, keyCode: 17)
    }

    /// ⌘T held down opens or returns once: the menu's repeats are ignored.
    @Test func aHeldCommandTActsOnce() {
        #expect(CommandActions.isKeyRepeat(Self.keyEvent(repeat: true)))
        #expect(!CommandActions.isKeyRepeat(Self.keyEvent(repeat: false)))
        #expect(!CommandActions.isKeyRepeat(Self.keyEvent(repeat: false, type: .keyUp)))
        #expect(!CommandActions.isKeyRepeat(nil))
        let click = NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1)
        #expect(!CommandActions.isKeyRepeat(click))
    }
}
