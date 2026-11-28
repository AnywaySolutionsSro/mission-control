import Foundation
import MCProtocol

/// The New session panel: choose a project, then a permission mode, then write a first
/// prompt. Return confirms each step and moves on; Return in the prompt starts the session.
extension AppModel {
    /// How long typed letters keep adding to one project name before a new one starts.
    static let typeaheadWindow: TimeInterval = 1

    public func beginNewSession() {
        if projects.isEmpty {
            onSend(.listProjects)
        }
        resetNewSessionSteps()
        preselectProject()
        git.newSessionIsolation = git.defaultIsolation
        isComposingSession = true
    }

    public func cancelNewSession() {
        endComposing()
    }

    /// Starts the session from any step. Refused (with the reason under the prompt) when the
    /// host would refuse the prompt; an empty prompt starts the session without one.
    public func submitNewSession() {
        guard let path = newSessionProjectPath else {
            goToNewSessionStep(.project)
            return
        }
        if let problem = NewSessionPrompt.problem(newSessionPrompt) {
            goToNewSessionStep(.prompt)
            newSessionError = problem
            return
        }
        lastProjectPath = path
        sessionDefaults?.save(lastProjectPath: path)
        startSession(
            projectPath: path, prompt: newSessionPrompt, permissionMode: newSessionPermissionMode,
            isolation: git.newSessionIsolation)
        newSessionPrompt = ""
        endComposing()
    }

    private func endComposing() {
        isComposingSession = false
        editingFields.remove(.newSessionPrompt)
        resetNewSessionSteps()
    }

    private func resetNewSessionSteps() {
        newSessionStep = .project
        newSessionError = nil
        newSessionTypeahead = ""
    }

    /// The last project a session was started in, else the first listed.
    func preselectProject() {
        let listed = projects.map(\.path)
        newSessionProjectPath = lastProjectPath.flatMap { listed.contains($0) ? $0 : nil } ?? listed.first
    }

    // MARK: Steps

    /// Return: confirms the current step and moves to the next; in the prompt, starts.
    public func confirmNewSessionStep() {
        switch newSessionStep {
        case .project:
            guard newSessionProjectPath != nil else { return }
            goToNewSessionStep(.permissions)
        case .permissions:
            goToNewSessionStep(.prompt)
        case .prompt:
            submitNewSession()
        }
    }

    /// Tab and Shift-Tab, wrapping at both ends.
    public func moveNewSessionStep(by offset: Int) {
        if let step = Self.step(NewSessionStep.allCases, from: newSessionStep, by: offset) {
            goToNewSessionStep(step)
        }
    }

    /// The keyboard follows the step: `PromptEditor` takes it for the prompt,
    /// `NewSessionKeyCatcher` for the others.
    public func goToNewSessionStep(_ step: NewSessionStep) {
        newSessionStep = step
        newSessionTypeahead = ""
    }

    /// Choosing a project (a click, or Return on the highlighted one) moves to permissions.
    public func chooseProject(_ path: String) {
        newSessionProjectPath = path
        goToNewSessionStep(.permissions)
    }

    /// Choosing a mode (a click or 1–3) moves to the prompt.
    public func choosePermissionMode(_ mode: PermissionMode) {
        newSessionPermissionMode = mode
        goToNewSessionStep(.prompt)
    }

    public func moveProjectHighlight(by offset: Int) {
        newSessionTypeahead = ""
        newSessionProjectPath = Self.step(projectChoices.map(\.id), from: newSessionProjectPath, by: offset)
    }

    public func movePermissionMode(by offset: Int) {
        if let mode = Self.step(PermissionMode.allCases, from: newSessionPermissionMode, by: offset) {
            newSessionPermissionMode = mode
        }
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
        case .move(let offset) where newSessionStep == .project: moveProjectHighlight(by: offset)
        case .move(let offset): movePermissionMode(by: offset)
        case .typeAhead(let character): typeProjectName(character)
        case .pickMode(let mode): choosePermissionMode(mode)
        }
        return true
    }
}
