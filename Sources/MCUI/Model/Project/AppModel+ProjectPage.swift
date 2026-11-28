import Foundation
import MCProtocol

/// The project page: navigation, the supervisor's messages, and what the page can ask for.
///
/// The page is a selection state, not an area: `selection.projectPath` names the open
/// project and covers whichever area was showing, so leaving it (Escape, an area, a
/// session) returns there. Opening subscribes this client to the project's supervisor
/// state (`openProject`), leaving unsubscribes (`closeProject`).
extension AppModel {
    /// The longest thread message the host accepts, in UTF-8 bytes.
    static let threadMessageLimit = 16 * 1_024

    public var isShowingProject: Bool {
        selection.projectPath != nil
    }

    /// The open project's sessions, in the board's order.
    public var projectPageSessions: [SessionRowModel] {
        guard let path = selection.projectPath else { return [] }
        return sidebarProjects.first { $0.id == path }?.sessions ?? []
    }

    // MARK: Navigation

    public func openProject(_ path: String) {
        guard !path.isEmpty else { return }
        selection.projectPath = path
    }

    public func closeProjectPage() {
        selection.projectPath = nil
    }

    /// Keeps the page's store and the host subscription in step with `selection.projectPath`.
    func projectSelectionChanged(from old: String?) {
        if let old {
            onSend(.closeProject(projectPath: old))
        }
        projectPage = selection.projectPath.map { path in
            let name = sidebarProjects.first { $0.id == path }?.name ?? CardText.projectName(path)
            return ProjectPageStore(projectPath: path, name: name, budget: supervisorBudget)
        }
        if let path = selection.projectPath {
            onSend(.openProject(projectPath: path))
        }
    }

    /// After a reconnect the host has forgotten this client's subscription.
    func resubscribeProjectPage() {
        if let path = selection.projectPath {
            onSend(.openProject(projectPath: path))
        }
    }

    /// `p`: the project of the selected card (inbox) or session (sessions).
    func openSelectedProject() -> Bool {
        let path: String? = switch selection.area {
        case .inbox: selectedCard.flatMap { card in sessions.first { $0.id == card.sessionId }?.projectPath }
        case .sessions: selectedSession?.projectPath
        case .decided, .dashboard: nil
        }
        guard let path else { return false }
        openProject(path)
        return true
    }

    // MARK: Supervisor messages

    func applySupervisor(budget: SupervisorBudget) {
        supervisorBudget = budget
        projectPage?.apply(budget)
    }

    /// An accepted idea's prompt: opens New session on that project at the prompt step. The
    /// user still presses Return; nothing starts by itself. A draft for a project the host
    /// never listed, or one that would replace a prompt being written, is ignored.
    func applyDraft(projectPath: String, prompt: String) {
        let known = projects.contains { $0.path == projectPath } || projectPath == selection.projectPath
        guard known, !(isComposingSession && !newSessionPrompt.isEmpty) else { return }
        beginNewSession()
        newSessionProjectPath = projectPath
        newSessionPrompt = SupervisorText.multiline(prompt, maxLength: SupervisorText.Limits.prompt)
        goToNewSessionStep(.prompt)
    }

    // MARK: Page intents

    private var canAskSupervisor: Bool {
        connection == .connected && projectPage?.allowsWork == true
    }

    public var canRefreshProject: Bool {
        canAskSupervisor && projectPage?.busy == false
    }

    public func refreshProjectSummary() {
        guard canRefreshProject, let page = projectPage else { return }
        onSend(.refreshProjectSummary(projectPath: page.projectPath))
    }

    public func requestIdeas() {
        guard canRefreshProject, let page = projectPage else { return }
        onSend(.requestIdeas(projectPath: page.projectPath))
    }

    public func acceptIdea(_ id: UUID) {
        guard connection == .connected, projectPage?.idea(id) != nil else { return }
        onSend(.acceptIdea(id: id))
    }

    public func dismissIdea(_ id: UUID) {
        guard connection == .connected, let page = projectPage, page.idea(id) != nil else { return }
        page.removeIdea(id)
        onSend(.dismissIdea(id: id, reason: nil))
    }

    public func discussIdea(_ id: UUID) {
        guard let page = projectPage, page.idea(id) != nil else { return }
        page.discuss(id)
    }

    public var canSendThreadMessage: Bool {
        canAskSupervisor
    }

    /// Return in the thread composer.
    public func sendThreadMessage() {
        guard canSendThreadMessage, let page = projectPage else { return }
        guard page.draft.utf8.count <= Self.threadMessageLimit else {
            showToast(.error, "That message is too long for the supervisor (16 KB at most).")
            return
        }
        guard let message = page.takeMessage() else { return }
        onSend(.sendThreadMessage(projectPath: page.projectPath, text: message.text, ideaId: message.ideaId))
    }
}
