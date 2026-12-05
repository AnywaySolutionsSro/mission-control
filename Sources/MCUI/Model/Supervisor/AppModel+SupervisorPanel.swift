import Foundation
import MCProtocol

/// The supervisor panel, available in every area (⌘J): the global thread, told what the
/// user is looking at. Opening subscribes this client to the thread (`openSupervisor`),
/// closing unsubscribes; the open state is remembered across launches. On Home the panel is
/// docked instead (`AppModel+HomeDock`).
extension AppModel {
    /// The longest message the host accepts, in UTF-8 bytes.
    static let supervisorMessageLimit = 16 * 1_024

    // MARK: What is on screen

    /// What the user is looking at now: the project page, the selected card or session, or the area.
    public var supervisorTarget: SupervisorContextTarget {
        if let path = selection.projectPath {
            return .project(path)
        }
        switch selection.area {
        case .inbox: return selectedCard.map { .decision($0.id) } ?? .inbox
        case .sessions: return selectedSession.map { .session($0.id) } ?? .sessions
        case .decided: return .decided
        case .supervisor: return supervisorPage.tab == .memory ? .memory : .supervisor
        case .dashboard: return .dashboard
        case .home: return .home
        }
    }

    /// What the next message is about: nil once the user removed the context.
    public var panelTarget: SupervisorContextTarget? {
        switch supervisorPanel.contextMode {
        case .following: supervisorTarget
        case .removed: nil
        case .pinned(let target): target
        }
    }

    /// The chip's label for what the next message is about ("" once removed).
    public var panelContextLabel: String {
        panelTarget.map(contextLabel(for:)) ?? ""
    }

    /// The project the next message is about (its own, or its session's), for the chip's logo.
    public var panelContextProject: (path: String, name: String)? {
        let path: String? = switch panelTarget {
        case .project(let path): path
        case .session(let id): projectPath(ofSession: id)
        case .decision(let id): decisionRecord(id).flatMap { projectPath(ofSession: $0.sessionId) }
        default: nil
        }
        return path.flatMap { $0.isEmpty ? nil : ($0, projectName($0)) }
    }

    /// The chip's text, cheap enough for every redraw (the excerpt is built only to send).
    public func contextLabel(for target: SupervisorContextTarget) -> String {
        let area: SupervisorContext.Area
        let item: String?
        switch target {
        case .inbox: (area, item) = (.inbox, "\(pending.count) waiting")
        case .decision(let id): (area, item) = (.inbox, decisionRecord(id).map { CardText.plain($0.headline, maxLength: 80) })
        case .sessions: (area, item) = (.sessions, "\(sessions.count) sessions")
        case .session(let id): (area, item) = (.sessions, sessions.first { $0.id == id }.map { SessionRowModel($0).name })
        case .decided: (area, item) = (.decided, "last \(min(decided.count, SupervisorContextBuilder.Limits.decided))")
        case .dashboard: (area, item) = (.dashboard, nil)
        case .project(let path): (area, item) = (.project, projectName(path))
        case .home: return "Home · \(pending.count) waiting"
        case .supervisor: (area, item) = (.supervisor, Self.goalCount(board.shownGoals.filter { GoalBoardStore.isOpen($0.goal) }.count))
        // Short enough for the chip: the Memory tab says where it is.
        case .memory: return "Memory · " + Self.noteCount(shownMemoryNotes.count)
        }
        return item.map { area.label + " · " + $0 } ?? area.label
    }

    /// The context sent with a message about `target`, built from what is held now. An item
    /// that has gone (a resolved decision no longer listed, an ended session) falls back to
    /// its area.
    public func supervisorContext(for target: SupervisorContextTarget) -> SupervisorContext {
        switch target {
        case .inbox:
            return SupervisorContextBuilder.inbox(pending: pending)
        case .decision(let id):
            guard let record = decisionRecord(id) else { return SupervisorContextBuilder.inbox(pending: pending) }
            return SupervisorContextBuilder.decision(record, session: sessions.first { $0.id == record.sessionId })
        case .sessions:
            return SupervisorContextBuilder.sessions(sessions)
        case .session(let id):
            guard let info = sessions.first(where: { $0.id == id }) else { return SupervisorContextBuilder.sessions(sessions) }
            let store = timelines[id]
            return SupervisorContextBuilder.session(info, rows: store?.visibleRows ?? [], plan: store?.now.steps ?? [])
        case .decided:
            return SupervisorContextBuilder.decided(decided)
        case .dashboard:
            return SupervisorContextBuilder.dashboard(usage: usage, health: dashboardHealth)
        case .home:
            return SupervisorContextBuilder.home(
                usage: usage, health: dashboardHealth, pending: pending, sessions: sessions, projectCount: sidebarProjects.count)
        case .supervisor:
            return SupervisorContextBuilder.goals(board.shownGoals)
        case .memory:
            return SupervisorContextBuilder.memory(shownMemoryNotes)
        case .project(let path):
            let page = projectPage?.projectPath == path ? projectPage : nil
            return SupervisorContextBuilder.project(
                path: path, name: projectName(path), summary: page?.summary?.body, ideas: page?.ideas.map(\.title) ?? [])
        }
    }

    nonisolated static func goalCount(_ count: Int) -> String {
        count == 1 ? "1 open goal" : "\(count) open goals"
    }

    nonisolated static func noteCount(_ count: Int) -> String {
        count == 1 ? "1 note" : "\(count) notes"
    }

    /// The Studio's health as the dashboard shows it, label and value.
    var dashboardHealth: [(label: String, value: String)] {
        [
            ("Sessions", "\(sessions.count)"),
            ("Working", "\(sessions.filter { $0.status == .working }.count)"),
            ("Waiting for you", "\(pending.count)"),
            ("Connection", connection == .connected ? "connected" : "not connected"),
        ]
    }

    /// The questions offered for `target`.
    public func quickActions(for target: SupervisorContextTarget) -> [SupervisorQuickAction] {
        switch target {
        case .decision(let id) where pending.contains { $0.id == id }: [.secondOpinion]
        case .session: [.sessionDoing, .sessionProgress]
        case .decided: [.decidedToday]
        case .project: [.projectIdeas]
        case .dashboard: [.dashboardWorry]
        case .home: [.homeFirst, .dashboardWorry]
        default: []
        }
    }

    /// None in Doctor mode: those questions are about the screen.
    public var supervisorQuickActions: [SupervisorQuickAction] {
        supervisorPanel.isDoctor ? [] : panelTarget.map(quickActions(for:)) ?? []
    }

    /// What a message carries: in Doctor mode only the doctor area and the project on screen
    /// (so the doctor may read its files), else what is on screen.
    var supervisorMessageContext: SupervisorContext? {
        guard supervisorPanel.isDoctor else { return panelTarget.map(supervisorContext(for:)) }
        return SupervisorContext(area: .doctor, projectPath: panelContextProject?.path, excerpt: "")
    }

    public var supervisorPanelBudget: BudgetPillModel? {
        supervisorBudget.map(BudgetPillModel.init)
    }

    /// Messages may be sent: connected, the budget allows work, and no answer is pending.
    public var canSendSupervisorMessage: Bool {
        connection == .connected && (supervisorPanelBudget?.allowsWork ?? true) && !supervisorPanel.isAwaitingReply
    }

    private func decisionRecord(_ id: UUID) -> DecisionRecord? {
        pending.first { $0.id == id } ?? decided.first { $0.id == id }
    }

    private func projectName(_ path: String) -> String {
        sidebarProjects.first { $0.id == path }?.name ?? CardText.projectName(path)
    }

    // MARK: Intents

    /// Restores whether the panel was open, and remembers each change.
    public func useSupervisorPanelMemory(_ memory: SupervisorPanelMemory) {
        supervisorPanel.memory = memory
        if memory.isOpen {
            openSupervisorPanel()
        }
    }

    /// On Home with the panel docked, ⌘J moves the keyboard to (or out of) the docked panel
    /// instead of opening a second copy over it.
    public func toggleSupervisorPanel() {
        if isSupervisorDocked {
            toggleDockedSupervisorFocus()
        } else if supervisorPanel.isOpen {
            closeSupervisorPanel()
        } else {
            openSupervisorPanel()
            supervisorPanel.isFocused = true
        }
    }

    public func openSupervisorPanel() {
        guard !supervisorPanel.isOpen else { return }
        supervisorPanel.setOpen(true)
        syncSupervisorSubscription()
    }

    /// Closes the panel; if its editor had the keyboard, the window takes it back.
    public func closeSupervisorPanel() {
        guard supervisorPanel.isOpen else { return }
        supervisorPanel.askedFrom = nil
        supervisorPanel.setOpen(false)
        if supervisorPanel.isFocused {
            supervisorPanel.isFocused = false
            blurToken += 1
        }
        syncSupervisorSubscription()
    }

    /// The link went down (Z3 I5): an answer that was awaited may never come (its turn can end
    /// while the link is down), so the panel stops waiting and the replies being drafted go.
    /// The typed draft stays. After the reconnect the thread is sent again.
    ///
    /// A control card clicked but not yet marked sent by the host no longer reads "Sent" (Z3
    /// M20): the thread sent again after the reconnect says whether it ran, and the host claims
    /// a card once (`runsProposedControls`), so a second click cannot run it twice.
    func supervisorPanelLinkLost() {
        supervisorPanel.noteError()
        threadStreams.clear(ThreadMessage.globalThread)
        if let path = projectPage?.projectPath { threadStreams.clear(path) }
        if hostFeatures.contains(.runsProposedControls) { controlledProposals.removeAll() }
    }

    /// After a reconnect the host has forgotten this client's subscription.
    func resubscribeSupervisorPanel() {
        if wantsSupervisorThread {
            onSend(.openSupervisor)
        }
    }

    public func removePanelContext() {
        supervisorPanel.contextMode = .removed
    }

    public func followPanelContext() {
        supervisorPanel.contextMode = .following
    }

    /// Keeps the panel about what is on screen now, wherever the user goes next.
    public func pinPanelContext() {
        supervisorPanel.contextMode = .pinned(panelTarget ?? supervisorTarget)
    }

    /// The panel's "Doctor" switch.
    public func setSupervisorDoctor(_ isOn: Bool) {
        supervisorPanel.isDoctor = isOn
    }

    /// ⇧⌘J: flips Doctor mode. Turning it on shows the panel (opened, or the docked one on
    /// Home) with the keyboard in its editor.
    public func toggleSupervisorDoctor() {
        setSupervisorDoctor(!supervisorPanel.isDoctor)
        guard supervisorPanel.isDoctor else { return }
        if !isSupervisorDocked {
            openSupervisorPanel()
        }
        supervisorPanel.isFocused = true
    }

    /// Return in the panel's composer.
    public func sendSupervisorMessage() {
        guard canSendSupervisorMessage else { return }
        guard supervisorPanel.draft.utf8.count <= Self.supervisorMessageLimit else {
            showToast(.error, "That message is too long for the supervisor (16 KB at most).")
            return
        }
        guard let text = supervisorPanel.takeDraft() else { return }
        sendToSupervisor(text)
    }

    /// Not in Doctor mode, which offers none: they are about the screen.
    public func sendSupervisorQuickAction(_ action: SupervisorQuickAction) {
        guard canSendSupervisorMessage, !supervisorPanel.isDoctor else { return }
        sendToSupervisor(action.prompt)
    }

    private func sendToSupervisor(_ text: String) {
        supervisorPanel.isAwaitingReply = true
        threadStreams.noteSent(ThreadMessage.globalThread)
        onSend(.sendSupervisorMessage(text: text, context: supervisorMessageContext))
    }

    // MARK: Host messages

    func applySupervisorThread(_ messages: [ThreadMessage]) {
        supervisorPanel.apply(messages)
    }
}
