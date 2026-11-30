import Foundation
import MCProtocol
import SwiftUI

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

    /// "Open Idea" (the suggestions feed): the idea's project page, open or opened now, shows
    /// the idea with the keyboard on its card, when its ideas are in (`ProjectPageStore.reveal`).
    func openIdea(_ id: UUID, projectPath: String) {
        openProject(projectPath)
        guard let page = projectPage, page.projectPath == projectPath else { return }
        page.reveal(id, now: clock())
    }

    /// A text input or a list of the page holds the keyboard: an idea shown later than its
    /// "Open Idea" leaves it there (`ProjectPageStore.settleReveal`).
    var pageKeyboardIsTaken: Bool {
        isTextInputFocused || textFieldHasKeyboard() || board.hasKeyboard
            || projectFeed?.hasKeyboard == true || projectPage?.ideaWithKeyboard != nil
    }

    /// Keeps the page's store and the host subscription in step with `selection.projectPath`.
    func projectSelectionChanged(from old: String?) {
        if let old {
            onSend(.closeProject(projectPath: old))
        }
        projectPage = selection.projectPath.map { path in
            let name = sidebarProjects.first { $0.id == path }?.name ?? CardText.projectName(path)
            let page = ProjectPageStore(projectPath: path, name: name, budget: supervisorBudget)
            page.onRevealFailed = { [weak self] note in self?.showToast(.info, note) }
            page.keyboardIsTaken = { [weak self] in self?.pageKeyboardIsTaken == true }
            return page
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
        case .inbox, .home: selectedCard.flatMap { card in sessions.first { $0.id == card.sessionId }?.projectPath }
        case .sessions: selectedSession?.projectPath
        case .decided, .supervisor, .dashboard: nil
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

    // MARK: Starting a session from the supervisor

    /// "Start session" on an idea card or a thread proposal: opens its permission picker.
    public func openStartPicker(_ target: StartTarget) {
        guard connection == .connected, let page = projectPage, page.startRequest(target) != nil else { return }
        page.openStartPicker(target)
    }

    public func cancelStartPicker() {
        projectPage?.closeStartPicker()
        editingFields.remove(.startName)
    }

    /// The user's permission pick, which is the consent: starts the session in the page's
    /// project with the idea's (or proposal's) prompt and the default agent, remembers the
    /// mode, and marks the idea accepted without asking for a New session draft. The new
    /// session opens by itself when it appears (`openIfJustStarted`). It is named as the
    /// picker's Name field says (the idea's title unless edited); a name the host would
    /// refuse starts it unnamed.
    ///
    /// `approvedPrompt` is the prompt the card's `FullTextGate` showed in full. When the live
    /// prompt is no longer exactly that, UTF-8 for UTF-8 (the message was replaced while the
    /// picker was open), a sanitizer limit changed it, or its layout verdict
    /// (`CardLayoutStore`) is not `.fits`, nothing starts: the picker closes and a toast
    /// says why.
    public func startFromSupervisor(_ target: StartTarget, mode: PermissionMode, approvedPrompt: String) {
        guard connection == .connected, let page = projectPage, let request = page.startRequest(target) else { return }
        if let refusal = Self.startRefusal(target, prompt: request.prompt, approvedPrompt: approvedPrompt, in: page) {
            cancelStartPicker()
            showToast(.conflict, refusal)
            return
        }
        let title = (try? SessionTitle.check(page.startName).get()) ?? nil
        editingFields.remove(.startName)
        newSessionPermissionMode = mode
        // The host records which proposal it was, so it is never started again (W4-FIX).
        let origin = switch target {
        case .idea(let id): StartOrigin(messageId: nil, ideaId: id)
        case .message(let id): StartOrigin(messageId: id, ideaId: request.ideaId)
        }
        startSession(projectPath: page.projectPath, prompt: request.prompt, permissionMode: mode, origin: origin, title: title)
        if let id = request.ideaId, page.idea(id) != nil {
            onSend(.acceptIdea(id: id, startsSession: true))
        }
        page.markStarted(target)
    }

    /// Why the live `prompt` can't be started from the card that approved `approvedPrompt`;
    /// nil when it can. A verdict no longer kept (the store holds 512) reads as `.pending`,
    /// which starts a new measurement: that refusal says it is still being checked.
    static func startRefusal(
        _ target: StartTarget, prompt: String, approvedPrompt: String, in page: ProjectPageStore,
        layout: CardLayoutStore = .shared
    ) -> String? {
        guard prompt.utf8.elementsEqual(approvedPrompt.utf8) else { return changedPromptMessage }
        guard isIntact(target, in: page) else { return cutPromptMessage }
        switch layout.verdict(for: prompt) {
        case .fits: return nil
        case .pending: return stillCheckingMessage
        case .overflows, .tooSlow: return layoutPromptMessage
        }
    }

    /// What a start refused while its prompt's layout is being measured again says.
    static let stillCheckingMessage = "Still checking… Try again in a moment."

    /// What a start refused because its prompt can't be shown whole on a card says.
    static let layoutPromptMessage = "This prompt can't be started: it can't be shown whole on a card."

    /// What a start refused because its prompt lost characters to the sanitizer says.
    static let cutPromptMessage = "This prompt can't be started: some of its characters were removed."

    /// No sanitizer limit changed the target's prompt (`SupervisorText.multilineResult`).
    static func isIntact(_ target: StartTarget, in page: ProjectPageStore) -> Bool {
        switch target {
        case .idea(let id): page.idea(id)?.startPromptIntact == true
        case .message(let id): page.thread.first { $0.id == id }?.proposal?.intact == true
        }
    }

    /// What a start refused because its prompt changed after it was shown says.
    static let changedPromptMessage = "This prompt changed after you read it. Read it again, then start."

    /// Keys on a focused idea card or proposal: `s` opens the picker, then `1`–`3` pick a
    /// mode and Escape closes it. Anything else is not the card's. With no `approvedPrompt`
    /// (the card has not shown all of it) only Escape is taken.
    public func handleStartKey(_ input: KeyInput, target: StartTarget, approvedPrompt: String?) -> Bool {
        // Typing the session's name in the picker: its letters and digits are the name's.
        guard input.modifiers.isEmpty, !editingFields.contains(.startName), let page = projectPage else { return false }
        guard page.startPicker == target else {
            guard input.key == "s", approvedPrompt != nil else { return false }
            openStartPicker(target)
            return page.startPicker == target
        }
        if input.key == KeyEquivalent.escape.character {
            cancelStartPicker()
            return true
        }
        guard let approvedPrompt, let digit = input.key.wholeNumberValue,
              PermissionModeStyle.startModes.indices.contains(digit - 1) else {
            return false
        }
        startFromSupervisor(target, mode: PermissionModeStyle.startModes[digit - 1], approvedPrompt: approvedPrompt)
        return true
    }

    /// Hides the idea at once and sends the dismissal when its Undo toast goes; Undo puts
    /// it back and sends nothing.
    public func dismissIdea(_ id: UUID) {
        guard connection == .connected, let page = projectPage, page.idea(id) != nil else { return }
        page.removeIdea(id)
        showUndoToast(
            Self.ideaDismissedMessage,
            commit: { [weak self] in self?.sendIdeaDismissal(id, page: page) },
            undo: { page.restoreIdea(id) })
    }

    /// The toast went: sent now, or the idea comes back when the Studio is out of reach.
    func sendIdeaDismissal(_ id: UUID, page: ProjectPageStore) {
        guard connection == .connected else {
            page.restoreIdea(id)
            showToast(.error, Self.ideaNotDismissedMessage)
            return
        }
        onSend(.dismissIdea(id: id, reason: nil))
    }

    static let ideaDismissedMessage = "Idea dismissed"
    static let ideaNotDismissedMessage = "Not connected to the Studio: the idea was not dismissed."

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
        threadStreams.noteSent(page.projectPath)
        onSend(.sendThreadMessage(projectPath: page.projectPath, text: message.text, ideaId: message.ideaId))
    }

    /// Sends `text` to the open page's thread as if typed there, leaving the composer's draft
    /// as it is (the board's "Write the brief for step N"). False when it cannot be sent now.
    @discardableResult
    func sendThreadMessage(_ text: String) -> Bool {
        guard canSendThreadMessage, let page = projectPage, text.utf8.count <= Self.threadMessageLimit else { return false }
        threadStreams.noteSent(page.projectPath)
        onSend(.sendThreadMessage(projectPath: page.projectPath, text: text, ideaId: nil))
        return true
    }
}
