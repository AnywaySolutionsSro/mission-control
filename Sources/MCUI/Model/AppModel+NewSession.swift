import Foundation
import MCProtocol

/// The New session panel: choose a project, then (with two usable agents) an agent, then a
/// permission mode, then an optional name, then write a first prompt. Return confirms each
/// step and moves to the next, the Name step included; Return in the prompt starts the
/// session, and ⌘↩ starts it from any step. With a listed project on screen the panel opens
/// on that project at the prompt (spec §8a.6: ⌘N, the prompt, Return). In resume mode the
/// project is followed by the permission mode and the project's saved conversations, and
/// Return resumes the highlighted one.
extension AppModel {
    /// How long typed letters keep adding to one project name before a new one starts.
    static let typeaheadWindow: TimeInterval = 1

    public func beginNewSession() {
        // Always fresh: a source added since the last list adds projects (W4-ROOTS).
        onSend(.listProjects)
        newSessionMode = .start
        // Read afresh each time: the user may have trusted a folder in Codex meanwhile.
        folderTrust = [:]
        resetNewSessionSteps()
        resetNewSessionChoices()
        preselectProject()
        git.newSessionIsolation = git.defaultIsolation
        isComposingSession = true
        openOnCurrentProject()
    }

    /// The project on screen (its page, or the shown session's), when the host lists it:
    /// chosen, and the keyboard at the prompt. ⇧⇥ walks back to the other steps.
    private func openOnCurrentProject() {
        guard let path = currentProjectPath, projects.contains(where: { $0.path == path }) else { return }
        newSessionProjectPath = path
        goToNewSessionStep(.prompt)
    }

    public func cancelNewSession() {
        endComposing()
    }

    /// Starts the session from any step (or resumes the highlighted conversation). Refused
    /// (with the reason under the prompt) when the host would refuse the prompt; an empty
    /// prompt starts the session without one. **Allow everything** in a folder Codex does not
    /// trust (or not yet known to) is never sent: the panel goes to its permissions instead.
    public func submitNewSession() {
        guard !newSessionStarting else { return }
        guard let path = newSessionProjectPath else {
            goToNewSessionStep(.project)
            return
        }
        if newSessionBypassBlock != nil {
            goToNewSessionStep(.permissions)
            return
        }
        if newSessionMode == .resume {
            submitResume(projectPath: path)
            return
        }
        let title: String?
        switch SessionTitle.check(newSessionName) {
        case .success(let checked): title = checked
        case .failure(let refusal):
            goToNewSessionStep(.name)
            newSessionNameError = refusal.message
            return
        }
        if let problem = NewSessionPrompt.problem(newSessionPrompt, agent: newSessionAgent) {
            goToNewSessionStep(.prompt)
            newSessionError = problem
            return
        }
        rememberProject(path)
        let choice = newSessionLaunchChoice
        startSession(
            projectPath: path, prompt: newSessionPrompt, permissionMode: newSessionPermissionMode,
            agent: newSessionAgent, model: choice.model, effort: choice.effort,
            isolation: isGitProject(path) ? git.newSessionIsolation : .sameCheckout, title: title)
        startSent()
    }

    private func submitResume(projectPath: String) {
        guard let conversation = newSessionConversation else {
            goToNewSessionStep(.conversation)
            return
        }
        rememberProject(projectPath)
        resume(
            projectPath: projectPath, agent: conversation.agent, conversationId: conversation.id,
            mode: newSessionPermissionMode)
        startSent()
    }

    private func rememberProject(_ path: String) {
        lastProjectPath = path
        sessionDefaults?.save(lastProjectPath: path)
    }

    func endComposing() {
        isComposingSession = false
        newSessionStarting = false
        newSessionStartFailure = nil
        editingFields.remove(.newSessionPrompt)
        editingFields.remove(.newSessionName)
        newSessionName = ""
        resetNewSessionSteps()
    }

    private func resetNewSessionSteps() {
        newSessionStep = .project
        newSessionError = nil
        newSessionNameError = nil
        newSessionTypeahead = ""
    }

    /// The last project a session was started in, else the first listed.
    func preselectProject() {
        let listed = projects.map(\.path)
        newSessionProjectPath = lastProjectPath.flatMap { listed.contains($0) ? $0 : nil } ?? listed.first
    }

    // MARK: Steps

    /// The steps the keyboard walks now.
    public var newSessionSteps: [NewSessionStep] {
        newSessionMode.steps(showsAgent: showsAgentStep)
    }

    /// Return: confirms the current step and moves to the next, in the order shown; in the
    /// last, starts.
    public func confirmNewSessionStep() {
        if newSessionStep == .project, newSessionProjectPath == nil {
            return
        }
        // A name the host would refuse is explained here, before moving on.
        if newSessionStep == .name, case .failure(let refusal) = SessionTitle.check(newSessionName) {
            newSessionNameError = refusal.message
            return
        }
        guard let next = stepAfter(newSessionStep) else {
            submitNewSession()
            return
        }
        goToNewSessionStep(next)
    }

    /// The step shown after `step`, or nil when it is the last.
    private func stepAfter(_ step: NewSessionStep) -> NewSessionStep? {
        let steps = newSessionSteps
        guard let index = steps.firstIndex(of: step), index + 1 < steps.count else { return nil }
        return steps[index + 1]
    }

    /// Tab and Shift-Tab, wrapping at both ends.
    public func moveNewSessionStep(by offset: Int) {
        if let step = Self.step(newSessionSteps, from: newSessionStep, by: offset) {
            goToNewSessionStep(step)
        }
    }

    /// The keyboard follows the step: `PromptEditor` takes it for the prompt,
    /// `NewSessionKeyCatcher` for the others. A step this mode does not show is ignored.
    public func goToNewSessionStep(_ step: NewSessionStep) {
        guard newSessionSteps.contains(step) else { return }
        newSessionStep = step
        newSessionTypeahead = ""
        if step == .conversation {
            loadConversations()
        }
        ensureFolderTrust()
    }

    /// Choosing a project (a click, or Return on the highlighted one) moves to the next step.
    public func chooseProject(_ path: String) {
        newSessionProjectPath = path
        goToNewSessionStep(newSessionSteps[1])
    }

    /// Choosing a mode (a click or 1–4) moves to the next step: Name, or the conversations
    /// when resuming.
    public func choosePermissionMode(_ mode: PermissionMode) {
        newSessionPermissionMode = mode
        if let next = stepAfter(.permissions) {
            goToNewSessionStep(next)
        }
    }

    public func moveProjectHighlight(by offset: Int) {
        newSessionTypeahead = ""
        newSessionProjectPath = Self.step(projectChoices.map(\.id), from: newSessionProjectPath, by: offset)
    }

    public func movePermissionMode(by offset: Int) {
        if let mode = Self.step(PermissionModeStyle.startModes, from: newSessionPermissionMode, by: offset) {
            newSessionPermissionMode = mode
        }
        ensureFolderTrust()
    }

    /// Type-to-select: letters typed within `typeaheadWindow` of each other spell a name
    /// prefix and highlight the first project it matches; a letter that matches nothing
    /// together with the earlier ones starts a new prefix.
    public func typeProjectName(_ character: Character) {
        let fresh = String(character).lowercased()
        let typed = (isTypingProjectName ? newSessionTypeahead : "") + fresh
        newSessionTypedAt = clock()
        let match = firstProject(prefix: typed).map { (typed, $0) } ?? firstProject(prefix: fresh).map { (fresh, $0) }
        newSessionTypeahead = match?.0 ?? fresh
        if let path = match?.1 {
            newSessionProjectPath = path
        }
    }

    var isTypingProjectName: Bool {
        !newSessionTypeahead.isEmpty && clock().timeIntervalSince(newSessionTypedAt) < Self.typeaheadWindow
    }

    private func firstProject(prefix: String) -> String? {
        projectChoices.first { $0.name.lowercased().hasPrefix(prefix) }?.id
    }

    /// The Name field gained or lost the keyboard; clicking into it makes it the step.
    public func nameFocusChanged(_ focused: Bool) {
        setEditing(.newSessionName, focused)
        if focused {
            newSessionStep = .name
        }
    }

    /// The prompt editor gained or lost the keyboard; clicking into it makes it the step.
    public func promptFocusChanged(_ focused: Bool) {
        setEditing(.newSessionPrompt, focused)
        if focused {
            newSessionStep = .prompt
        }
    }

    // MARK: Keys

    func handleNewSessionKey(_ input: KeyInput) -> Bool {
        let key = NewSessionKeyMap.key(for: input, step: newSessionStep, isTyping: isTypingProjectName)
        guard let key else { return false }
        switch key {
        case .cancel: return perform(.cancel)
        case .start: submitNewSession()
        case .confirm: confirmNewSessionStep()
        case .nextStep: moveNewSessionStep(by: 1)
        case .previousStep: moveNewSessionStep(by: -1)
        case .move(let offset): moveNewSessionHighlight(by: offset)
        case .typeAhead(let character): typeProjectName(character)
        case .pickMode(let mode): choosePermissionMode(mode)
        case .pickAgent(let index): pickAgent(at: index)
        }
        return true
    }

    private func moveNewSessionHighlight(by offset: Int) {
        switch newSessionStep {
        case .project: moveProjectHighlight(by: offset)
        case .agent: moveAgent(by: offset)
        case .conversation: moveConversationHighlight(by: offset)
        case .permissions, .prompt, .name: movePermissionMode(by: offset)
        }
    }
}
