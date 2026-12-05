import AppKit
import SwiftUI

/// The main window's content for the shell's phase.
public struct ShellView: View {
    let shell: AppShell

    /// The smallest the window gets while no role runs (choosing one, locked, failed).
    static let minimumSize = CGSize(width: 760, height: 560)

    public init(shell: AppShell) {
        self.shell = shell
    }

    public var body: some View {
        content
            .environment(\.renderProbe, shell.diagnostics.probe)
            .background { frameMeter }
            .environment(\.terminalFont, shell.settings.terminalFont)
            .environment(\.sshOptions, shell.sshOptions)
            .environment(\.terminalAccess, shell.terminalAccess)
            .environment(\.terminalProver, TerminalProver { [model = shell.model] in await model.terminalProof(window: $0) })
            .modifier(WindowOpenerRegistration(shell: shell))
    }

    /// The frame clock, while performance diagnostics are on.
    @ViewBuilder private var frameMeter: some View {
        if let probe = shell.diagnostics.probe {
            FrameMeter(probe: probe)
        }
    }

    @ViewBuilder private var content: some View {
        switch shell.phase {
        case .choosingRole:
            RoleSetupView(shell: shell)
                .windowMinimum(width: Self.minimumSize.width, height: Self.minimumSize.height)
        case .running where shell.lock.isLocked:
            // Nothing of the sessions is built, let alone shown, while locked.
            LockScreen(lock: shell.lock)
                .windowMinimum(width: Self.minimumSize.width, height: Self.minimumSize.height)
        case .running:
            RootView(model: shell.model, terminalHost: shell.terminalHost, sidebar: shell.sidebar, settings: shell.settings)
        case .failed(let message):
            EmptyStateView(symbol: "exclamationmark.triangle", title: "Octopod can’t start", message: message)
                .windowMinimum(width: Self.minimumSize.width, height: Self.minimumSize.height)
                .background { Backdrop(isWaiting: false) }
        }
    }
}

/// The menu bar icon: the octopus mark as a template image (`BrandMark.menuBarImage`), so
/// macOS tints it for the menu bar's appearance, with the pending count in the signal colour.
public struct MenuBarLabel: View {
    let shell: AppShell

    public init(shell: AppShell) {
        self.shell = shell
    }

    public var body: some View {
        HStack(spacing: Metrics.xs) {
            Image(nsImage: BrandMark.menuBarImage)
            if shell.model.waitingCount > 0 {
                Text(verbatim: "\(shell.model.waitingCount)")
                    .foregroundStyle(Palette.warning)
            }
        }
        .modifier(WindowOpenerRegistration(shell: shell))
    }
}

/// Hands the shell a way to open the main window (notifications and the menu bar need it).
struct WindowOpenerRegistration: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    let shell: AppShell

    func body(content: Content) -> some View {
        content.onAppear(perform: register)
    }

    func register() {
        let open = openWindow
        shell.windowOpener = { open(id: AppShell.windowID) }
    }
}

/// App menu commands, so ⌘N, ⌘1–⌘3, ⌘T, ⌘L, ⌘., ⌘E, ⌘K, ⌃⇥ / ⌃⇧⇥, ⌘↩, ⌘/ and ⌃⌘S work even while the terminal has focus.
public struct AppCommands: Commands {
    let actions: CommandActions

    public init(shell: AppShell) {
        actions = CommandActions(shell: shell)
    }

    public var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…", action: actions.checkForUpdates)
                .disabled(!actions.canCheckForUpdates)
            if actions.hasPostponedUpdate {
                Button("Install Update & Restart Now", action: actions.installPostponedUpdate)
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("New Session", action: actions.newSession)
                .keyboardShortcut("n")
                .disabled(!actions.isRunning)
        }
        CommandMenu("Go") {
            Button("Home", action: actions.showHome)
                .keyboardShortcut("0")
            Button("Inbox", action: actions.showInbox)
                .keyboardShortcut("1")
            Button("Sessions", action: actions.showSessions)
                .keyboardShortcut("2")
            Button("Decided for You", action: actions.showDecided)
                .keyboardShortcut("3")
            Button("Supervisor", action: actions.showSupervisor)
                .keyboardShortcut("4")
            Button("Dashboard", action: actions.showDashboard)
                .keyboardShortcut("5")
            Divider()
            Button("Command Palette…", action: actions.openPalette)
                .keyboardShortcut("k")
        }
        CommandMenu("Session") {
            Button("Open in Terminal or Return", action: actions.toggleTerminal)
                .keyboardShortcut("t")
            Button("Message Session", action: actions.focusComposer)
                .keyboardShortcut("l")
            Button("Go to Conversation", action: actions.focusConversation)
                .keyboardShortcut("l", modifiers: [.shift, .command])
            Button("Interrupt", action: actions.interrupt)
                .keyboardShortcut(".")
            Button("Rename Session…", action: actions.renameSession)
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Agents…", action: actions.openAgents)
                .keyboardShortcut("a", modifiers: [.command, .shift])
            Divider()
            Button("Next Session", action: actions.nextSession)
                .keyboardShortcut(.tab, modifiers: .control)
            Button("Previous Session", action: actions.previousSession)
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
            Button("Go to What Needs You", action: actions.jumpToApproval)
                .keyboardShortcut(.return)
            Menu("Go to Session") {
                Button("Next Session (Alternate)", action: actions.nextSession)
                    .keyboardShortcut("]")
                Button("Previous Session (Alternate)", action: actions.previousSession)
                    .keyboardShortcut("[")
                ForEach(0..<KeyIntent.sessionKeys, id: \.self, content: sessionItem)
            }
            Divider()
            Button("Restart Session (Apply Update)", action: actions.restartSession)
                .disabled(!actions.canRestartSession)
            Button("Resume a Conversation…", action: actions.resumeConversation)
                .disabled(!actions.isRunning)
            Button("End Session…", action: actions.endSession)
                .keyboardShortcut("e")
        }
        CommandGroup(after: .sidebar) {
            Toggle("Keep Sidebar Open", isOn: actions.keepSidebarOpen)
                .keyboardShortcut("s", modifiers: [.control, .command])
            Button("Supervisor", action: actions.toggleSupervisor)
                .keyboardShortcut("j")
            Button("Keyboard Shortcuts", action: actions.showShortcuts)
                .keyboardShortcut("/")
            Button("Supervisor Doctor", action: actions.toggleSupervisorDoctor)
                .keyboardShortcut("j", modifiers: [.shift, .command])
            Button("Show or Hide Goals Column", action: actions.toggleGoalsColumn)
                .keyboardShortcut("g", modifiers: [.control, .command])
                .disabled(!actions.canToggleGoalsColumn)
            Button("Show or Hide Suggestions", action: actions.toggleFeedColumn)
                .keyboardShortcut("u", modifiers: [.control, .command])
                .disabled(!actions.canToggleFeedColumn)
            Button("Show or Hide Inspector", action: actions.toggleInspector)
                .keyboardShortcut("i", modifiers: [.control, .command])
                .disabled(!actions.canToggleInspector)
        }
        CommandGroup(after: .appSettings) {
            Button("Change Role…", action: actions.changeRole)
                .disabled(!actions.isRunning)
            Button("Lock Octopod", action: actions.lockNow)
                .keyboardShortcut("l", modifiers: [.control, .command])
                .disabled(!actions.canLock)
        }
    }

    /// "Session n" in Go to Session: ⌥⌘n opens the nth session of the sidebar (`index`
    /// counts from 0).
    func sessionItem(_ index: Int) -> some View {
        Button("Session \(index + 1)", action: actions.session(index))
            .keyboardShortcut(Self.sessionKey(index), modifiers: [.option, .command])
    }

    /// The digit of the nth session's key equivalent: 1 for the first.
    static func sessionKey(_ index: Int) -> KeyEquivalent {
        KeyEquivalent(Character("\(index + 1)"))
    }
}

/// What the commands do: the same intents as the keyboard map, only while a role runs.
@MainActor
struct CommandActions {
    let shell: AppShell

    var isRunning: Bool {
        if case .running = shell.phase { return true }
        return false
    }

    func newSession() { perform(.newSession) }
    func showHome() { perform(.showArea(.home)) }
    func showInbox() { perform(.showArea(.inbox)) }
    func showSessions() { perform(.showArea(.sessions)) }
    func showDecided() { perform(.showArea(.decided)) }
    func showSupervisor() { perform(.showArea(.supervisor)) }
    /// ⌘T from the menu. A held key repeats a menu's key equivalent; only the first press
    /// opens or returns.
    func toggleTerminal() { toggleTerminal(after: NSApplication.shared.currentEvent) }

    func toggleTerminal(after event: NSEvent?) {
        guard !Self.isKeyRepeat(event) else { return }
        perform(.toggleTerminal)
    }

    /// A held key's repeat. `isARepeat` is only defined for key events (a menu click is not one).
    static func isKeyRepeat(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        return event.isARepeat
    }

    func focusComposer() { perform(.focusComposer) }
    func interrupt() { perform(.interrupt) }
    func renameSession() { perform(.renameSession) }
    func openPalette() { perform(.openPalette) }
    func openAgents() { perform(.openAgents) }
    func showDashboard() { perform(.showArea(.dashboard)) }
    func nextSession() { perform(.nextSession) }
    func previousSession() { perform(.previousSession) }
    /// ⌘↩ from the menu. While the New session panel is up the key is the panel's (Start
    /// session): it goes there, never to an approval behind the panel.
    func jumpToApproval() {
        guard isRunning, !shell.lock.isLocked else { return }
        if shell.model.isComposingSession {
            _ = shell.model.handle(KeyInput(key: KeyInput.return.key, modifiers: .command))
        } else {
            perform(.jumpToApproval)
        }
    }

    func focusConversation() { perform(.focusConversation) }

    func session(_ index: Int) -> () -> Void {
        { perform(.session(index)) }
    }

    func showShortcuts() { perform(.showShortcuts) }

    /// The shown session runs an older build than the one installed, and is idle.
    var canRestartSession: Bool {
        isRunning && shell.model.canRestartShownSession
    }

    func restartSession() {
        guard isRunning else { return }
        shell.model.restartShownSession()
    }

    func resumeConversation() {
        guard isRunning else { return }
        shell.model.beginResume()
    }

    func endSession() { perform(.endSession) }
    func toggleSupervisor() { perform(.toggleSupervisor) }
    func toggleSupervisorDoctor() { perform(.toggleSupervisorDoctor) }
    func toggleGoalsColumn() { perform(.toggleGoalsColumn) }
    /// On the Supervisor page only; the feed's only while the page is too narrow for its column.
    var canToggleGoalsColumn: Bool { isRunning && shell.model.canToggleGoalsColumn }
    var canToggleFeedColumn: Bool { isRunning && shell.model.canToggleFeedColumn }
    func toggleFeedColumn() { perform(.toggleFeedColumn) }
    /// With a session shown on the Sessions page.
    var canToggleInspector: Bool { isRunning && shell.model.canToggleInspector }
    func toggleInspector() { perform(.toggleInspector) }

    /// The sidebar's pin, for the View menu. It applies in every phase.
    var keepSidebarOpen: Binding<Bool> {
        let sidebar = shell.sidebar
        return Binding(get: { sidebar.isPinned }, set: { sidebar.setPinned($0) })
    }

    func changeRole() {
        shell.changeRole()
    }

    var canCheckForUpdates: Bool {
        shell.updater?.canCheckForUpdates ?? false
    }

    func checkForUpdates() {
        shell.updater?.checkForUpdates()
    }

    var hasPostponedUpdate: Bool {
        shell.updater?.hasPostponedUpdate ?? false
    }

    func installPostponedUpdate() {
        shell.updater?.installPostponedUpdate()
    }

    var canLock: Bool {
        shell.lock.canLockNow
    }

    /// Locks by hand: the lock screen does not ask for Touch ID at once (`AppLock.lockNow`).
    func lockNow() {
        shell.lock.lockNow()
    }

    private func perform(_ intent: KeyIntent) {
        guard isRunning, !shell.lock.isLocked else { return }
        _ = shell.model.perform(intent, isCommandChord: true)
    }
}
