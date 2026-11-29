import Foundation
import MCProtocol

/// The argument sheet of a palette row that needs one (`CommandArgument`).
public struct CommandArgumentRequest: Equatable, Sendable {
    public let sessionId: String
    public let name: SessionCommand.Name
    public internal(set) var text = ""
    public internal(set) var review: CommandArgument.ReviewChoice = .uncommitted
    /// Why the last Return did not run, or why the typed argument did not pass.
    public internal(set) var error: String?
    /// The composer draft that opened the sheet (`/add-dir …`), cleared when the sheet runs.
    public let draft: String?
    public let returnTo: FocusReturn
}

/// The palette's other surfaces: rows that open something Octopod already has (the model
/// and effort menus, modes, rename, resume, end), and the argument sheet.
extension AppModel {
    static let mentionHint = "Type @ in the message to mention a file."
    static let backgroundHint = "Background work is shown on the session's status chip."

    // MARK: Surfaces

    /// A row naming one of Octopod's own surfaces, for the shown session. With an argument
    /// (`/model opus`) it applies at once when the argument names a choice the session
    /// offers and can take now; otherwise the surface opens. False (with a reason) when it
    /// did nothing, so a typed command keeps its draft.
    func show(_ surface: AgentCommandInfo.Surface, argument: String?, sessionId: String) -> Bool {
        guard let session = selectedSession, session.id == sessionId else { return false }
        switch surface {
        case .model: return chooseModel(argument, session: session)
        case .effort: return chooseEffort(argument, session: session)
        case .mode: chooseMode(argument, sessionId: sessionId)
        case .plan: setMode(.plan, sessionId: sessionId)
        case .rename: rename(sessionId: sessionId, to: argument)
        case .resume: beginResume(projectPath: session.projectPath)
        case .help: togglePalette()
        case .endSession: requestEndSelected()
        case .review: openReview(sessionId: sessionId)
        case .mention:
            showToast(.info, Self.mentionHint)
            return false
        case .background:
            showToast(.info, Self.backgroundHint)
            return false
        case .unknown:
            showToast(.info, "Octopod can't run this command here.")
            return false
        }
        return true
    }

    private func chooseModel(_ argument: String?, session: SessionRowModel) -> Bool {
        let lifecycle = menuChoices(for: session).lifecycle
        guard let argument, let model = lifecycle.models.first(where: {
            $0.id == argument || $0.label.caseInsensitiveCompare(argument) == .orderedSame
        }) else {
            composerMenu = .model
            return true
        }
        guard canChangeModel(lifecycle) else { return false }
        chooseSessionModel(model.id)
        return true
    }

    private func chooseEffort(_ argument: String?, session: SessionRowModel) -> Bool {
        let lifecycle = menuChoices(for: session).lifecycle
        guard let argument, let effort = lifecycle.efforts.first(where: { $0.caseInsensitiveCompare(argument) == .orderedSame })
        else {
            composerMenu = .effort
            return true
        }
        guard canChangeModel(lifecycle) else { return false }
        chooseSessionEffort(effort)
        return true
    }

    /// The model menu's own rule (a live link, a settled session, no change in flight),
    /// said out loud for a typed `/model x`.
    private func canChangeModel(_ lifecycle: SessionLifecycleModel) -> Bool {
        guard connection == .connected, lifecycle.isSettled, !lifecycle.isSwitching, !lifecycle.isBusy else {
            showToast(.info, "The model can change once this turn ends.")
            return false
        }
        return true
    }

    /// `/mode plan` switches to a mode the catalog offers ("Allow everything" still asks);
    /// without one it moves to the next mode, as ⇧⇥ does.
    private func chooseMode(_ argument: String?, sessionId: String) {
        if let mode = argument.flatMap(PermissionMode.init(rawValue:)) {
            setMode(mode, sessionId: sessionId)
        } else {
            cycleMode(sessionId: sessionId)
        }
    }

    private func rename(sessionId: String, to title: String?) {
        if let title {
            renameSession(sessionId: sessionId, title: title)
        } else {
            beginRename(sessionId: sessionId)
        }
    }

    // MARK: Argument sheet

    /// Opens the sheet for `name`. A typed argument is put in its field (a review's target
    /// chosen from it) with the reason it did not pass.
    func askArgument(
        _ name: SessionCommand.Name, sessionId: String, prefill: String? = nil, draft: String? = nil, refs: KnownRefs = .none
    ) {
        let returnTo: FocusReturn = isComposerFocused || draft != nil ? .composer : .none
        let review: CommandArgument.ReviewChoice = prefill == nil ? .uncommitted : CommandArgument.reviewChoice(for: prefill, refs: refs)
        let text = prefill.map { String($0.prefix(CommandArgument.maxBytes + 1)) } ?? ""
        let error = prefill == nil ? nil : Self.argumentError(name, review: review)
        commandArgument = CommandArgumentRequest(
            sessionId: sessionId, name: name, text: text, review: review, error: error, draft: draft, returnTo: returnTo)
        isComposerFocused = false
        editingFields.insert(.commandArgument)
        raiseBackdrop(for: sessionId)
    }

    public func setArgumentText(_ text: String) {
        guard var request = commandArgument else { return }
        // Long enough to be refused for its length, never more.
        request.text = String(text.prefix(CommandArgument.maxBytes + 1))
        request.error = nil
        commandArgument = request
    }

    public func chooseReviewTarget(_ choice: CommandArgument.ReviewChoice) {
        guard var request = commandArgument else { return }
        request.review = choice
        request.error = nil
        commandArgument = request
    }

    /// ←/→ in the review sheet: the previous or next target, wrapping.
    public func moveReviewTarget(by offset: Int) {
        guard let request = commandArgument, request.name == .review else { return }
        chooseReviewTarget(request.review.moved(by: offset))
    }

    /// ⌘1…⌘4 in the review sheet.
    public func chooseReviewTarget(at position: Int) {
        guard commandArgument?.name == .review, let choice = CommandArgument.ReviewChoice.at(position: position) else { return }
        chooseReviewTarget(choice)
    }

    /// Return in the sheet: runs the command when the text passes, else says why and stays.
    public func submitArgument() {
        guard var request = commandArgument else { return }
        guard let command = CommandArgument.command(request.name, text: request.text, review: request.review) else {
            request.error = Self.argumentError(request.name, review: request.review)
            commandArgument = request
            return
        }
        guard runSessionCommand(command, sessionId: request.sessionId) else { return }
        if let draft = request.draft, composerDrafts[request.sessionId] == draft {
            composerDrafts[request.sessionId] = nil
        }
        closeArgument(request)
    }

    /// Escape, Cancel or a click outside.
    public func cancelArgument() {
        guard let request = commandArgument else { return }
        closeArgument(request)
    }

    private func closeArgument(_ request: CommandArgumentRequest) {
        commandArgument = nil
        editingFields.remove(.commandArgument)
        lowerBackdrop()
        returnFocus(request.returnTo)
    }

    static func argumentError(_ name: SessionCommand.Name, review: CommandArgument.ReviewChoice) -> String {
        switch (name, review) {
        case (.addDirectory, _): "Enter the folder's absolute path, without “..”."
        case (.review, .baseBranch), (.review, .commit): "Enter one name, not starting with “-”."
        default: "Enter one line of text."
        }
    }
}
