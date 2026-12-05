import Foundation
import MCProtocol

/// Where focus goes back when a palette or argument sheet closes: where it was taken from.
public enum FocusReturn: Equatable, Sendable {
    case composer, search, none
    /// The Supervisor's thread composer: the ⌘J panel's, or the one docked on Home or the
    /// Supervisor page.
    case supervisorComposer
    /// A project page's thread composer.
    case projectComposer
    /// The goals board, on that row.
    case board(row: UUID?)
    /// The memory view's list, on that note.
    case memory(row: UUID?)
    /// The suggestions feed (Home's, the Supervisor page's or a project page's), on that row.
    case feed(row: String?, project: Bool)
}

/// The command palette (⌘K): its rows, the query and the highlight. Over a session it lists
/// that session's commands first; over any other view (`sessionId` nil) the Supervisor's rows.
public struct PaletteState: Equatable, Sendable {
    public let sessionId: String?
    /// The session's rows, built once when the palette opened or the catalog changed.
    public internal(set) var index: PaletteIndex
    public internal(set) var query = ""
    public internal(set) var rows: [PaletteRow]
    /// Matches past the shown rows ("N more").
    public internal(set) var hidden = 0
    public internal(set) var selection = 0
    /// ↑/↓ moved the highlight since the query last changed.
    public internal(set) var hasMoved = false
    public let returnTo: FocusReturn
    /// The row an empty query lists first and highlights, so ⌘K, Return does it: the next step
    /// of the goals on screen (`AppModel.nextStepRow`).
    public let lead: PaletteRow?
    /// Which opening of the palette this is: a late report from an earlier one's field
    /// (it lost the keyboard as it went) never closes this one.
    let opening: Int

    /// How many rows the palette lists before "N more".
    static let rowLimit = 50

    /// The rows for `query`. Sessions and projects to go to are listed only once the user
    /// types: an empty query lists the session's own commands (outside a session, the
    /// Supervisor's), and the Supervisor's rows join a session's once the user types. A query
    /// that matches no row is offered to the Supervisor as a question, first.
    static func ranked(_ index: PaletteIndex, query: String, inSession: Bool, lead: PaletteRow? = nil) -> RankedRows {
        let typed = !query.isEmpty
        if !typed, let lead {
            let rest = ranked(index, query: query, inSession: inSession)
            return RankedRows(rows: Array(([lead] + rest.rows).prefix(rowLimit)), hidden: rest.hidden)
        }
        let ranked = index.ranked(query: query, limit: rowLimit) { row in
            switch row.section {
            case CommandPalette.Section.sessions, CommandPalette.Section.projects: typed
            case SupervisorPaletteRows.section: typed || !inSession
            case AppLockPaletteRow.section: typed
            default: true
            }
        }
        guard ranked.rows.isEmpty, let ask = SupervisorPaletteRows.askRow(for: query) else { return ranked }
        return RankedRows(rows: [ask], hidden: 0)
    }

    /// A row is highlighted once the user typed or moved: Return right after ⌘K has nothing
    /// to choose, unless the palette leads with the next step. Over a session the row that
    /// would ask the Supervisor is never highlighted: there only ⌥↩ asks.
    public var showsHighlight: Bool {
        if sessionId != nil, rows.count == 1, case .askSupervisor = rows[0].action, !hasMoved { return false }
        return !query.isEmpty || hasMoved || lead != nil
    }

    init(sessionId: String?, index: PaletteIndex, returnTo: FocusReturn, opening: Int = 0, lead: PaletteRow? = nil) {
        self.sessionId = sessionId
        self.index = index
        self.returnTo = returnTo
        self.opening = opening
        self.lead = lead
        let ranked = Self.ranked(index, query: "", inSession: sessionId != nil, lead: lead)
        rows = ranked.rows
        hidden = ranked.hidden
    }

    /// The same palette ranked for `query`, highlight back on the first row.
    func querying(_ query: String) -> PaletteState {
        var next = self
        let ranked = Self.ranked(index, query: query, inSession: sessionId != nil, lead: lead)
        next.query = query
        next.rows = ranked.rows
        next.hidden = ranked.hidden
        next.selection = 0
        next.hasMoved = false
        return next
    }
}

/// The click-catcher behind the palette and the argument sheet. It stays a moment after they
/// close (`lingering`), so the rest of a double-click never lands on what is under it.
public struct CommandBackdrop: Equatable, Sendable {
    /// The session it covers; nil over any other view (the palette opened outside a session).
    public let sessionId: String?
    public internal(set) var lingering = false
    let generation: Int
}

/// Commands from the palette (⌘K) and from a typed `/name` (spec §8, §9). Each session's rows
/// are built and sanitized once per catalog (`paletteIndexes`); a keystroke only ranks them,
/// and nothing reaches the host until a row is chosen. Native rows run a `SessionCommand` or
/// open an Octopod surface; passthrough rows only fill the composer; a typed command Octopod
/// handles never reaches the agent as text.
extension AppModel {
    /// The longest palette query, in Characters.
    static let paletteQueryLimit = 256
    /// How long the backdrop outlasts the palette: the exit transition.
    public static let backdropLinger: Duration = .milliseconds(300)

    // MARK: Rows

    /// The session's prebuilt rows: its catalog's, or the agent's fallback list.
    public func paletteIndex(for sessionId: String) -> PaletteIndex {
        if let index = paletteIndexes[sessionId] { return index }
        let agent = sessions.first { $0.id == sessionId }?.agent ?? .unknown
        return CommandPalette.fallbackIndex(agent)
    }

    /// A new catalog: its rows are built once here, and an open palette ranks them.
    func rebuildPaletteIndex(for sessionId: String) {
        guard let session = sessions.first(where: { $0.id == sessionId }), let catalog = catalog(for: sessionId) else { return }
        let index = CommandPalette.index(catalog: catalog, agent: session.agent)
        paletteIndexes[sessionId] = index
        if var state = palette, state.sessionId == sessionId {
            state.index = paletteWithPlaces(for: sessionId)
            palette = state.querying(state.query)
        }
    }

    /// ⌘K's rows: the session's own (none outside a session), the Supervisor's, then the
    /// other sessions and the projects to go to.
    func paletteWithPlaces(for sessionId: String?) -> PaletteIndex {
        let own = sessionId.map { paletteIndex(for: $0).rows } ?? []
        return PaletteIndex(rows: own + SupervisorPaletteRows.rows(hostServesAssistant: hostServesAssistant, grantsLive: hasLiveGrants)
            + CommandPalette.placeRows(sessions: sessionRows, projects: projects, except: sessionId ?? "")
            + (canLockApp ? [AppLockPaletteRow.row] : []))
    }

    // MARK: Palette

    /// ⌘K: opens the palette, its field taking the keyboard (in place of an open Agents view);
    /// again while open, closes it. Over the shown session it lists that session's commands;
    /// anywhere else the Supervisor's rows and the places to go.
    @discardableResult
    public func togglePalette() -> Bool {
        guard palette == nil else {
            closePalette()
            return true
        }
        let session = isShowingSession ? selectedSession : nil
        // In place of the Agents view, focus goes back where the view took it from.
        let fromComposer = isComposerFocused
            || (agentsView.open != nil && session.map { focus.underlying == .composer(sessionId: $0.id) } == true)
        let returnTo = fromComposer ? .composer : takeFocusForPalette()
        agentsView.open = nil
        raiseBackdrop(for: session?.id)
        palette = PaletteState(
            sessionId: session?.id, index: paletteWithPlaces(for: session?.id), returnTo: returnTo,
            opening: commandBackdropGeneration, lead: nextStepRow())
        composerMenu = nil
        isComposerFocused = false
        editingFields.insert(.palette)
        return true
    }

    /// Escape, a click outside, the field losing the keyboard, or a row chosen: the palette
    /// goes and focus returns where it was.
    public func closePalette() {
        guard let closed = palette else { return }
        palette = nil
        editingFields.remove(.palette)
        lowerBackdrop()
        returnFocus(closed.returnTo)
    }

    /// The field of the palette's `opening` lost the keyboard: that palette closes. A palette
    /// opened since (⌘K again within the exit animation) stays.
    public func closePalette(opening: Int?) {
        guard let opening, palette?.opening == opening else { return }
        closePalette()
    }

    public func setPaletteQuery(_ query: String) {
        guard let state = palette else { return }
        palette = state.querying(String(query.prefix(Self.paletteQueryLimit)))
    }

    /// ↑/↓ in the palette, wrapping.
    public func movePaletteSelection(by offset: Int) {
        guard var state = palette, !state.rows.isEmpty else { return }
        let count = state.rows.count
        state.selection = ((state.selection + offset % count) + count) % count
        state.hasMoved = true
        palette = state
    }

    /// Return (`index` nil: the highlighted row) or a click: closes the palette and does the
    /// row's action. Return right after ⌘K, with no query typed and the highlight not moved,
    /// does nothing: no row is highlighted yet (a stray ⌘K, Return must not compact, fork,
    /// or open the mode or plan surface). The help row keeps the palette open and clears the
    /// query.
    public func choosePaletteRow(at index: Int? = nil) {
        guard let state = palette else { return }
        let chosen = index ?? state.selection
        guard state.rows.indices.contains(chosen) else { return }
        let action = state.rows[chosen].action
        if index == nil, !state.showsHighlight { return }
        if case .show(.help, _) = action {
            setPaletteQuery("")
            return
        }
        if case .askSupervisor = action {
            // Over a session Return on it does nothing (⌥↩ asks); a click still does.
            if index == nil, state.sessionId != nil { return }
            return askSupervisorFromPalette()
        }
        closePalette()
        if case .supervisor(let row) = action {
            return performSupervisorRow(row)
        }
        if case .startStep(let id) = action {
            return startStep(id)
        }
        if action == .lockApp {
            _ = lockApp()
            return
        }
        // A session's own rows need that session; outside one only places and the
        // Supervisor's rows are listed.
        if let sessionId = state.sessionId {
            perform(action, sessionId: sessionId)
        } else if case .openSession(let id) = action {
            openLiveView(sessionId: id)
        } else if case .openProject(let path) = action {
            openProject(path)
        }
    }

    func returnFocus(_ target: FocusReturn) {
        switch target {
        case .composer: focusComposer()
        case .search: requestSearchFocus()
        case .none: break
        case .supervisorComposer: if wantsSupervisorThread { supervisorPanel.isFocused = true }
        case .projectComposer: projectPage?.focusComposer()
        case .board(let row): takeBoard(row: row)
        case .memory(let row): takeMemory(row: row)
        case .feed(let row, let project):
            guard let feed = project ? projectFeed : suggestions else { return }
            row.map(feed.select)
            feed.takeKeyboard()
        }
    }

    /// Where the keyboard is outside a session's composer, as the palette will give it back;
    /// the place lets go of it, since the palette's field takes it.
    func takeFocusForPalette() -> FocusReturn {
        if editingFields.contains(.search) { return .search }
        if supervisorPanel.isFocused {
            supervisorPanel.isFocused = false
            return .supervisorComposer
        }
        if editingFields.contains(.threadMessage), projectPage != nil { return .projectComposer }
        if board.hasKeyboard {
            board.hasKeyboard = false
            return .board(row: board.selection)
        }
        if supervisorPage.memory.hasKeyboard {
            supervisorPage.memory.hasKeyboard = false
            return .memory(row: supervisorPage.memory.selection)
        }
        for (feed, project) in [(suggestions, false), (projectFeed, true)] {
            guard let feed, feed.hasKeyboard else { continue }
            feed.keyboardChanged(false)
            return .feed(row: feed.selection, project: project)
        }
        return .none
    }

    // MARK: Backdrop

    func raiseBackdrop(for sessionId: String?) {
        commandBackdropGeneration &+= 1
        commandBackdrop = CommandBackdrop(sessionId: sessionId, generation: commandBackdropGeneration)
    }

    /// The palette, sheet or Agents view closed: the backdrop lingers until `lingerBackdrop` ends it.
    func lowerBackdrop() {
        guard palette == nil, commandArgument == nil, agentsView.open == nil, var backdrop = commandBackdrop else { return }
        backdrop.lingering = true
        commandBackdrop = backdrop
    }

    /// A click on the backdrop: closes what it is behind; while lingering it only swallows.
    public func tapBackdrop() {
        if commandArgument != nil {
            cancelArgument()
        } else if agentsView.open != nil {
            closeAgents()
        } else {
            closePalette()
        }
    }

    /// The view's task, run again whenever the backdrop changes: ends a lingering one
    /// `backdropLinger` later.
    public func lingerBackdrop() async {
        await lingerBackdrop(for: Self.backdropLinger)
    }

    func lingerBackdrop(for duration: Duration) async {
        guard let backdrop = commandBackdrop, backdrop.lingering,
              (try? await Task.sleep(for: duration)) != nil else { return }
        endBackdrop(generation: backdrop.generation)
    }

    /// Ends a lingering backdrop of `generation` (a newer one, or one still in use, stays).
    func endBackdrop(generation: Int) {
        guard let backdrop = commandBackdrop, backdrop.generation == generation, backdrop.lingering else { return }
        commandBackdrop = nil
    }
}
