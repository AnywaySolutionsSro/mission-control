import Foundation
import MCProtocol

/// The command palette open over a session (⌘K): its query, its rows and the highlighted one.
public struct PaletteState: Equatable, Sendable {
    public let sessionId: String
    public internal(set) var query = ""
    public internal(set) var rows: [PaletteRow]
    public internal(set) var selection = 0
    /// The composer had the keyboard when the palette opened: closing gives it back.
    public let returnsToComposer: Bool
}

/// The argument sheet of a palette row that needs one (`CommandArgument`).
public struct CommandArgumentRequest: Equatable, Sendable {
    public let sessionId: String
    public let name: SessionCommand.Name
    public internal(set) var text = ""
    public internal(set) var review: CommandArgument.ReviewChoice = .uncommitted
    /// Why the last Return did not send.
    public internal(set) var error: String?
    public let returnsToComposer: Bool
}

/// Commands from the palette (⌘K) and from a typed `/name` (spec §8, §9). Filtering is
/// local and pure (`CommandPalette`): nothing reaches the host until a row is chosen.
/// Native rows run a `SessionCommand` or open an Octopod surface; passthrough rows only fill
/// the composer; a typed command Octopod handles never reaches the agent as text. Answers
/// (`commandOutput`) show in `CommandOutputView`; a link in one is never opened by itself.
extension AppModel {
    /// The longest palette query, in Characters.
    static let paletteQueryLimit = 256

    // MARK: Palette

    /// ⌘K: opens the palette over the shown session, its field taking the keyboard; again
    /// while open, closes it. False when no session is shown.
    @discardableResult
    public func togglePalette() -> Bool {
        guard palette == nil else {
            closePalette()
            return true
        }
        guard isShowingSession, let session = selectedSession else { return false }
        let rows = CommandPalette.rows(catalog: catalog(for: session.id), agent: session.agent, query: "")
        palette = PaletteState(sessionId: session.id, rows: rows, returnsToComposer: isComposerFocused)
        composerMenu = nil
        isComposerFocused = false
        editingFields.insert(.palette)
        return true
    }

    /// Escape, or a row chosen: the palette goes and focus returns where it was.
    public func closePalette() {
        guard let closed = palette else { return }
        palette = nil
        editingFields.remove(.palette)
        if closed.returnsToComposer {
            focusComposer()
        }
    }

    public func setPaletteQuery(_ query: String) {
        guard var state = palette, let session = sessions.first(where: { $0.id == state.sessionId }) else { return }
        state.query = String(query.prefix(Self.paletteQueryLimit))
        state.rows = CommandPalette.rows(catalog: catalog(for: session.id), agent: session.agent, query: state.query)
        state.selection = 0
        palette = state
    }

    /// ↑/↓ in the palette, wrapping.
    public func movePaletteSelection(by offset: Int) {
        guard var state = palette, !state.rows.isEmpty else { return }
        let count = state.rows.count
        state.selection = ((state.selection + offset % count) + count) % count
        palette = state
    }

    /// Return or a click: closes the palette and does the row's action (the highlighted
    /// row when `index` is nil).
    public func choosePaletteRow(at index: Int? = nil) {
        guard let state = palette else { return }
        let chosen = index ?? state.selection
        guard state.rows.indices.contains(chosen) else { return }
        closePalette()
        perform(state.rows[chosen].action, sessionId: state.sessionId)
    }

    // MARK: Actions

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

    /// Return on a draft that names a command Octopod handles: true when it took the draft
    /// (cleared once the command went). False sends the draft as typed.
    func runTypedCommand(_ text: String, sessionId: String) -> Bool {
        guard let action = CommandPalette.resolve(typed: text, catalog: catalog(for: sessionId)) else { return false }
        if case .show(.unknown, _) = action {
            let name = CardText.plain(CommandPalette.parse(text)?.name ?? "", maxLength: SessionCatalogStore.Text.name)
            showToast(.info, "Octopod can't run /\(name) from the composer.")
            return true
        }
        if perform(action, sessionId: sessionId) {
            composerDrafts[sessionId] = nil
        }
        return true
    }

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
    }
}
