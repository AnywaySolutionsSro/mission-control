import Foundation
import MCProtocol

/// The palette's other surfaces: rows that open something Octopod already has (the model
/// and effort menus, modes, rename, resume, end), the argument sheet, and the answers
/// (`commandOutput`) with the rewind confirmation.
extension AppModel {
    // MARK: Surfaces

    /// A row naming one of Octopod's own surfaces, for the shown session. With an argument
    /// (`/model opus`) it applies at once when the argument names a choice the session
    /// offers; otherwise the surface opens.
    func show(_ surface: AgentCommandInfo.Surface, argument: String?, sessionId: String) -> Bool {
        guard let session = selectedSession, session.id == sessionId else { return false }
        switch surface {
        case .model: chooseModel(argument, session: session)
        case .effort: chooseEffort(argument, session: session)
        case .mode: chooseMode(argument, sessionId: sessionId)
        case .plan: setMode(.plan, sessionId: sessionId)
        case .rename: rename(sessionId: sessionId, to: argument)
        case .resume: beginResume(projectPath: session.projectPath)
        case .help: togglePalette()
        case .endSession: requestEndSelected()
        case .unknown:
            showToast(.info, "Octopod can't run this command here.")
            return false
        }
        return true
    }

    private func chooseModel(_ argument: String?, session: SessionRowModel) {
        let models = menuChoices(for: session).lifecycle.models
        guard let argument, let model = models.first(where: {
            $0.id == argument || $0.label.caseInsensitiveCompare(argument) == .orderedSame
        }) else {
            composerMenu = .model
            return
        }
        chooseSessionModel(model.id)
    }

    private func chooseEffort(_ argument: String?, session: SessionRowModel) {
        let efforts = menuChoices(for: session).lifecycle.efforts
        guard let argument, let effort = efforts.first(where: { $0.caseInsensitiveCompare(argument) == .orderedSame }) else {
            composerMenu = .effort
            return
        }
        chooseSessionEffort(effort)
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

    func askArgument(_ name: SessionCommand.Name, sessionId: String) {
        let returns = isComposerFocused
        commandArgument = CommandArgumentRequest(sessionId: sessionId, name: name, returnsToComposer: returns)
        isComposerFocused = false
        editingFields.insert(.commandArgument)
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

    /// Return in the sheet: runs the command when the text passes, else says why and stays.
    public func submitArgument() {
        guard var request = commandArgument else { return }
        guard let command = CommandArgument.command(request.name, text: request.text, review: request.review) else {
            request.error = Self.argumentError(request.name, review: request.review)
            commandArgument = request
            return
        }
        guard runSessionCommand(command, sessionId: request.sessionId) else { return }
        closeArgument(request)
    }

    /// Escape or Cancel.
    public func cancelArgument() {
        guard let request = commandArgument else { return }
        closeArgument(request)
    }

    private func closeArgument(_ request: CommandArgumentRequest) {
        commandArgument = nil
        editingFields.remove(.commandArgument)
        if request.returnsToComposer {
            focusComposer()
        }
    }

    static func argumentError(_ name: SessionCommand.Name, review: CommandArgument.ReviewChoice) -> String {
        switch (name, review) {
        case (.addDirectory, _): "Enter the folder's absolute path, without “..”."
        case (.review, .baseBranch), (.review, .commit): "Enter one name, not starting with “-”."
        default: "Enter one line of text."
        }
    }

    // MARK: Answers

    /// A command's answer for a session this client knows; outputs of sessions that went
    /// go with them.
    func applyCommandOutput(sessionId: String, command: SessionCommand.Name, output: CommandOutput) {
        let live = Set(sessions.map(\.id))
        guard live.contains(sessionId) else { return }
        var outputs = commandOutputs.filter { live.contains($0.key) }
        outputs[sessionId] = ShownCommandOutput(command: command, output: output)
        commandOutputs = outputs
        rewindPreviews = rewindPreviews.filter { live.contains($0.key) }
    }

    public func dismissCommandOutput(sessionId: String) {
        commandOutputs[sessionId] = nil
    }

    /// The preview's "Rewind files": offered only while the shown answer is the preview of
    /// the dry run this client sent.
    public func canConfirmRewind(sessionId: String) -> Bool {
        guard rewindPreviews[sessionId] != nil, let shown = commandOutputs[sessionId], shown.command == .rewindFiles,
              case .rewindPreview = shown.content else { return false }
        return true
    }

    /// Sends the rewind the preview showed, without `dryRun`. Checked again here; kept on
    /// screen when it could not be sent.
    public func confirmRewind(sessionId: String) {
        guard canConfirmRewind(sessionId: sessionId), let itemId = rewindPreviews[sessionId],
              runSessionCommand(.rewindFiles(itemId: itemId, dryRun: false), sessionId: sessionId) else { return }
        rewindPreviews[sessionId] = nil
        commandOutputs[sessionId] = nil
    }
}
