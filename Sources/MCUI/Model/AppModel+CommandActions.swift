import Foundation
import MCProtocol

/// What a palette row or a typed command does: run a `SessionCommand`, open a panel, the
/// argument sheet or a surface, or fill the composer.
extension AppModel {
    /// Does what a row says, for `sessionId`. False when nothing happened (it says why).
    @discardableResult
    public func perform(_ action: PaletteRow.Action, sessionId: String) -> Bool {
        switch action {
        case .run(let command): return runSessionCommand(command, sessionId: sessionId)
        case .needsArgument(let name): askArgument(name, sessionId: sessionId)
        case .insert(let text): insertIntoComposer(text, sessionId: sessionId)
        case .openPanel(let panel): open(panel, sessionId: sessionId)
        case .show(let surface, let argument): return show(surface, argument: argument, sessionId: sessionId)
        case .openTerminal: openInTerminal(sessionId: sessionId)
        case .rewind(let kind): return rewind(kind, sessionId: sessionId)
        case .openSession(let id): select(session: id)
        case .openProject(let path): openProject(path)
        case .supervisor(let row): performSupervisorRow(row)
        case .startStep(let id): startStep(id)
        case .lockApp: return lockApp()
        case .askSupervisor(let text): askSupervisor(text, context: supervisorContext(for: supervisorTarget), returnTo: .none)
        }
        return true
    }

    /// Sends `command` to the session's agent. Only on a live link: a command is never
    /// queued for later, and a refusal says so.
    @discardableResult
    public func runSessionCommand(_ command: SessionCommand, sessionId: String) -> Bool {
        guard connection == .connected, sessions.contains(where: { $0.id == sessionId }) else {
            showToast(.error, "Not connected: the command was not sent.")
            return false
        }
        sendCommand(command, sessionId: sessionId)
        return true
    }

    static let nothingToRewindMessage = "There is no message to go back to yet."

    /// A rewind or fork row, through the rewind surface: rewinds to the session's last
    /// message of the user's, a fork from its newest item. False when there is none.
    func rewind(_ kind: PaletteRow.RewindKind, sessionId: String) -> Bool {
        // Echoes are not in the agent's conversation yet: never a rewind target.
        let rows = hostRows(of: sessionId)
        let lastUser = rows.last { if case .user = $0 { true } else { false } }?.id
        guard let target = kind == .fork ? timelines[sessionId]?.lastId : lastUser else {
            showToast(.info, Self.nothingToRewindMessage)
            return false
        }
        switch kind {
        case .files: rewindFiles(to: target, sessionId: sessionId)
        case .conversation: rewindConversation(to: target, sessionId: sessionId)
        case .fork: fork(from: target, sessionId: sessionId)
        }
        return true
    }

    /// A passthrough row: its text goes into the composer, which takes the keyboard with the
    /// caret at the end. It replaces a draft that is blank or only a `/word`, and is put in
    /// front of any other draft. Nothing is sent.
    func insertIntoComposer(_ text: String, sessionId: String) {
        let draft = composerDraft(for: sessionId)
        let replaces = draft.allSatisfy(\.isWhitespace) || SlashCommands.query(in: draft) != nil
        setComposerDraft(replaces ? text : text + draft, for: sessionId)
        composerCaretRequest &+= 1
        focusComposer()
    }

    // MARK: Typed commands

    /// Return on a draft that names a command Octopod handles: true when it took the draft.
    /// The draft is cleared once the command went; it stays when the command could not go,
    /// was refused, or opened the argument sheet (prefilled with the typed argument; the
    /// sheet clears the draft when it runs).
    func runTypedCommand(_ text: String, sessionId: String) -> Bool {
        let refs = knownRefs(for: sessionId)
        guard let parsed = CommandPalette.parse(text),
              let action = CommandPalette.resolve(typed: text, catalog: catalog(for: sessionId), refs: refs)
        else { return false }
        switch action {
        case .show(.unknown, _):
            let name = CardText.plain(parsed.name, maxLength: SessionCatalogStore.Text.name)
            showToast(.info, "Octopod can't run /\(name) from the composer.")
        case .needsArgument(let name):
            askArgument(name, sessionId: sessionId, prefill: parsed.argument, draft: text, refs: refs)
        default:
            if perform(action, sessionId: sessionId) {
                composerDrafts[sessionId] = nil
            }
        }
        return true
    }

    /// The session's branch, its upstream (with and without the remote) and recent commits,
    /// from the git panel's last report.
    func knownRefs(for sessionId: String) -> KnownRefs {
        guard let info = git.info[.session(id: sessionId)] else { return .none }
        var branches = Set([info.branch, info.upstream].compactMap { $0 })
        if let upstream = info.upstream, let slash = upstream.firstIndex(of: "/") {
            branches.insert(String(upstream[upstream.index(after: slash)...]))
        }
        return KnownRefs(branches: branches, commits: info.commits.map(\.sha))
    }

    // MARK: Lifecycle

    /// Closes the palette and the argument sheet: the session they were for is no longer shown.
    func closeCommandTransients() {
        if palette != nil {
            palette = nil
            editingFields.remove(.palette)
        }
        if commandArgument != nil {
            commandArgument = nil
            editingFields.remove(.commandArgument)
        }
        if agentsView.open != nil {
            agentsView.open = nil
            agentsView.chordStartedAt = nil
        }
        if commandBackdrop != nil {
            commandBackdrop = nil
        }
    }

    /// After the sessions change: rows and answers of sessions that went go with them, and
    /// so does a palette, sheet or Agents view open over one.
    func reconcileCommands(live: Set<String>) {
        let indexes = paletteIndexes.filter { live.contains($0.key) }
        if indexes.count != paletteIndexes.count {
            paletteIndexes = indexes
        }
        let outputs = commandOutputs.filter { live.contains($0.key) }
        if outputs.count != commandOutputs.count {
            commandOutputs = outputs
        }
        let open = palette?.sessionId ?? commandArgument?.sessionId ?? agentsView.open?.sessionId
        if let open, !live.contains(open) {
            closeCommandTransients()
        }
    }
}
