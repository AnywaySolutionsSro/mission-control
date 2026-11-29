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
        case .openPanel(let panel): return showPanel(panel, sessionId: sessionId)
        case .show(let surface, let argument): return show(surface, argument: argument, sessionId: sessionId)
        case .openTerminal(let reason):
            showToast(.info, reason)
            openTerminalPane()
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
        if case .rewindFiles(let itemId, true) = command {
            rewindPreviews[sessionId] = itemId
        }
        onSend(.runCommand(sessionId: sessionId, command: command))
        return true
    }

    /// A panel's content: its command's answer shows in the output view (the session
    /// panels replace this).
    @discardableResult
    func showPanel(_ panel: SessionPanel, sessionId: String) -> Bool {
        runSessionCommand(Self.command(for: panel), sessionId: sessionId)
    }

    static func command(for panel: SessionPanel) -> SessionCommand {
        switch panel {
        case .mcp: .mcpList
        case .context: .context
        case .usage: .usage
        case .rules: .permissionRules
        case .hooks: .hooks
        case .memory: .memoryFiles
        case .info: .status
        }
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
        guard let action = CommandPalette.resolve(typed: text, catalog: catalog(for: sessionId), refs: refs) else {
            return false
        }
        let parsed = CommandPalette.parse(text)
        switch action {
        case .show(.unknown, _):
            let name = CardText.plain(parsed?.name ?? "", maxLength: SessionCatalogStore.Text.name)
            showToast(.info, "Octopod can't run /\(name) from the composer.")
        case .needsArgument(let name):
            askArgument(name, sessionId: sessionId, prefill: parsed?.argument, draft: text, refs: refs)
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
        if commandBackdrop != nil {
            commandBackdrop = nil
        }
    }

    /// After the sessions change: rows, answers and rewinds of sessions that went go with
    /// them, and so does a palette or sheet open over one.
    func reconcileCommands(live: Set<String>) {
        let indexes = paletteIndexes.filter { live.contains($0.key) }
        if indexes.count != paletteIndexes.count {
            paletteIndexes = indexes
        }
        let outputs = commandOutputs.filter { live.contains($0.key) }
        if outputs.count != commandOutputs.count {
            commandOutputs = outputs
        }
        rewindPreviews = rewindPreviews.filter { live.contains($0.key) }
        let open = palette?.sessionId ?? commandArgument?.sessionId
        if let open, !live.contains(open) {
            closeCommandTransients()
        }
    }
}
