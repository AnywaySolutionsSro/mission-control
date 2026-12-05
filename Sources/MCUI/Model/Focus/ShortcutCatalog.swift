import Foundation
import MCProtocol
import SwiftUI

/// One row of the shortcut table: a key, what it does, and where it works.
public struct Shortcut: Equatable, Identifiable, Sendable {
    public let id: String
    public let keys: KeyInput
    public let title: String
    public let intent: KeyIntent
    public let scope: Scope
    /// How many presses in a row: 2 for Esc Esc.
    public let taps: Int
    /// The key pressed just before `keys`, for a chord of two keys (⌃X ⌃K).
    public let prefix: KeyInput?

    public enum Scope: Equatable, Sendable, CaseIterable {
        case anywhere, session, composer, list, approvalCard, transient
        /// A Supervisor thread's composer, a proposal card with the keyboard, and the goals
        /// board: their keys are routed by `AssistantKeys`, not by `KeyRouter`.
        case thread, proposalCard, board, briefSheet
        /// The command palette's field, the memory view's list and its note editor: their
        /// keys are their views' own, read from these rows (`AssistantKeys`).
        case palette, memory, noteEditor
        /// The suggestions feed's list: its keys are its view's own (`SuggestionKey`), listed
        /// here for the overlay and the hints.
        case suggestions
        /// The MCP servers sheet: its keys are its view's own, read from these rows.
        case mcpServers
        /// The full table view: its keys are its view's own (`TableViewerModel`), read from
        /// these rows.
        case tableViewer
    }

    public init(
        _ id: String, _ keys: KeyInput, _ title: String, _ intent: KeyIntent, _ scope: Scope, taps: Int = 1,
        prefix: KeyInput? = nil
    ) {
        self.id = id
        self.keys = keys
        self.title = title
        self.intent = intent
        self.scope = scope
        self.taps = taps
        self.prefix = prefix
    }

    /// The key as a hint draws it: "⌘K", "Y", "esc esc", "⌃X ⌃K".
    public var hint: String {
        ((prefix.map { [$0.display] } ?? []) + Array(repeating: keys.display, count: taps)).joined(separator: " ")
    }
}

/// Every shortcut, in one table (spec §8a.3). `KeyRouter` reads it to route a key, and every
/// hint on a card, a button or the overlay is drawn from it.
public enum ShortcutCatalog {
    private static func plain(_ key: Character) -> KeyInput { .character(key) }
    private static func command(_ key: Character) -> KeyInput { KeyInput(key: key, modifiers: .command) }
    private static let returnKey = KeyEquivalent.return.character
    private static let tabKey = KeyEquivalent.tab.character

    public static let all: [Shortcut] = anywhere + session + composer + list + approvalCard + transient + assistant + grants + suggestions
        + mcp + tableView + appLock

    /// The MCP servers sheet (a project's page, Settings › Agents, a session's MCP panel).
    static let mcp: [Shortcut] = [
        Shortcut("mcp-next", plain("j"), "Next server", .moveNext, .mcpServers),
        Shortcut("mcp-next-arrow", .down, "Next server", .moveNext, .mcpServers),
        Shortcut("mcp-previous", plain("k"), "Previous server", .movePrevious, .mcpServers),
        Shortcut("mcp-previous-arrow", .up, "Previous server", .movePrevious, .mcpServers),
        Shortcut("mcp-add", plain("n"), "Add a server", .addMcpServer, .mcpServers),
        Shortcut("mcp-edit", plain("e"), "Edit the server", .editMcpServer, .mcpServers),
        Shortcut("mcp-remove", .delete, "Remove the server (shows the command first)", .removeMcpServer, .mcpServers),
        Shortcut("mcp-sign-in", plain("s"), "Sign the server in", .signInMcpServer, .mcpServers),
        Shortcut("mcp-refresh", plain("r"), "Read the list again", .refreshMcpServers, .mcpServers),
        Shortcut("mcp-agent", plain("a"), "The other agent's servers", .switchMcpAgent, .mcpServers),
        Shortcut("mcp-use", plain("u"), "Use the server in Octopod, or turn it off there", .toggleMcpUse, .mcpServers),
        Shortcut("mcp-save", KeyInput(key: returnKey, modifiers: .command), "Show the command, then run it", .confirm, .mcpServers),
        Shortcut("mcp-close", .escape, "Back, or close", .cancel, .mcpServers),
    ]

    /// The full table view (a table's Open in the conversation).
    static let tableView: [Shortcut] = {
        let shift = { (key: Character) in KeyInput(key: key, modifiers: .shift) }
        let up = KeyEquivalent.upArrow.character, down = KeyEquivalent.downArrow.character
        let left = KeyEquivalent.leftArrow.character, right = KeyEquivalent.rightArrow.character
        return [
            Shortcut("table-up", .up, "Move between cells", .movePrevious, .tableViewer),
            Shortcut("table-down", .down, "Move between cells", .moveNext, .tableViewer),
            Shortcut("table-left", .left, "Move between cells", .moveLeft, .tableViewer),
            Shortcut("table-right", .right, "Move between cells", .moveRight, .tableViewer),
            Shortcut("table-extend-up", shift(up), "Extend the selection", .extendUp, .tableViewer),
            Shortcut("table-extend-down", shift(down), "Extend the selection", .extendDown, .tableViewer),
            Shortcut("table-extend-left", shift(left), "Extend the selection", .extendLeft, .tableViewer),
            Shortcut("table-extend-right", shift(right), "Extend the selection", .extendRight, .tableViewer),
            Shortcut("table-select-all", command("a"), "Select every cell", .selectAllCells, .tableViewer),
            Shortcut("table-copy", command("c"), "Copy the selection (TSV)", .copySelection, .tableViewer),
            Shortcut("table-filter", command("f"), "Filter the rows", .focusSearch, .tableViewer),
            Shortcut("table-sort", .return, "Sort by the column (again: descending, then off)", .sortColumn, .tableViewer),
            Shortcut("table-close", .escape, "Close", .cancel, .tableViewer),
        ]
    }()

    /// Revoking every standing grant (assistant spec §8.4): one chord, from anywhere. Listed in
    /// the overlay only while the host has grants switched on (`active(for:session:grants:)`).
    static let grants: [Shortcut] = [
        Shortcut("revoke-grants", KeyInput(key: ".", modifiers: [.control, .command]), "Revoke all grants", .revokeAllGrants, .anywhere),
    ]

    /// Locking the app by hand, from anywhere. Listed in the overlay only while the laptop's
    /// app lock is offered (`active(for:session:grants:appLock:)`). The same key as the menu's
    /// Octopod › Lock Octopod.
    static let appLock: [Shortcut] = [
        Shortcut("lock-app", KeyInput(key: "l", modifiers: [.control, .command]), "Lock Octopod", .lockApp, .anywhere),
    ]

    static let anywhere: [Shortcut] = [
        Shortcut("new-session", command("n"), "New session", .newSession, .anywhere),
        Shortcut("search", command("f"), "Search", .focusSearch, .anywhere),
        Shortcut("area-home", command("0"), "Home", .showArea(.home), .anywhere),
        Shortcut("area-inbox", command("1"), "Inbox", .showArea(.inbox), .anywhere),
        Shortcut("area-sessions", command("2"), "Sessions", .showArea(.sessions), .anywhere),
        Shortcut("area-decided", command("3"), "Decided for you", .showArea(.decided), .anywhere),
        Shortcut("area-supervisor", command("4"), "Supervisor page", .showArea(.supervisor), .anywhere),
        Shortcut("area-dashboard", command("5"), "Dashboard", .showArea(.dashboard), .anywhere),
        Shortcut("palette", command("k"), "Command palette", .openPalette, .anywhere),
        Shortcut("supervisor", command("j"), "Supervisor", .toggleSupervisor, .anywhere),
        Shortcut(
            "supervisor-doctor", KeyInput(key: "j", modifiers: [.command, .shift]), "Supervisor Doctor",
            .toggleSupervisorDoctor, .anywhere),
        Shortcut("next-session", KeyInput(key: tabKey, modifiers: .control), "Next session", .nextSession, .anywhere),
        Shortcut(
            "previous-session", KeyInput(key: tabKey, modifiers: [.control, .shift]), "Previous session",
            .previousSession, .anywhere),
        Shortcut("next-session-bracket", command("]"), "Next session", .nextSession, .anywhere),
        Shortcut("previous-session-bracket", command("["), "Previous session", .previousSession, .anywhere),
        Shortcut("jump-to-approval", command(returnKey), "Go to what needs you", .jumpToApproval, .anywhere),
        Shortcut("shortcuts", command("/"), "Keyboard shortcuts", .showShortcuts, .anywhere),
        Shortcut(
            "goals-column", KeyInput(key: "g", modifiers: [.control, .command]), "Supervisor page: goals column",
            .toggleGoalsColumn, .anywhere),
        Shortcut(
            "feed-column", KeyInput(key: "u", modifiers: [.control, .command]), "Supervisor page: suggestions (narrow window)",
            .toggleFeedColumn, .anywhere),
        Shortcut(
            "session-inspector", KeyInput(key: "i", modifiers: [.control, .command]), "Session inspector",
            .toggleInspector, .anywhere),
    ] + (0..<KeyIntent.sessionKeys).map { index in
        Shortcut(
            "session-\(index + 1)", KeyInput(key: Character("\(index + 1)"), modifiers: [.option, .command]),
            "Session \(index + 1)", .session(index), .anywhere)
    }

    static let session: [Shortcut] = [
        Shortcut("focus-composer", command("l"), "Message the session", .focusComposer, .session),
        Shortcut(
            "focus-conversation", KeyInput(key: "l", modifiers: [.command, .shift]), "Conversation",
            .focusConversation, .session),
        Shortcut("terminal", command("t"), "Open in terminal or return", .toggleTerminal, .session),
        Shortcut("interrupt", command("."), "Interrupt", .interrupt, .session),
        Shortcut("end-session", command("e"), "End session (twice)", .endSession, .session),
        Shortcut(
            "rename-session", KeyInput(key: "r", modifiers: [.command, .shift]), "Rename session", .renameSession,
            .session),
        Shortcut("agents", KeyInput(key: "a", modifiers: [.command, .shift]), "Agents and background tasks", .openAgents, .session),
    ]

    static let composer: [Shortcut] = [
        Shortcut("escape-interrupt", .escape, "Interrupt while the agent works", .interrupt, .composer),
        Shortcut("rewind", .escape, "Rewind (idle, empty composer)", .openRewind, .composer, taps: 2),
        Shortcut("cycle-mode", .backtab, "Next permission mode", .cycleMode, .composer),
        Shortcut("history-previous", .up, "Previous prompt (caret on the first line)", .historyPrevious, .composer),
        Shortcut("history-next", .down, "Next prompt (caret on the last line)", .historyNext, .composer),
        Shortcut("accept-completion", .tab, "Accept the highlighted completion", .acceptCompletion, .composer),
        Shortcut(
            "accept-completion-right", .right, "Accept the completion (caret at the end)", .acceptCompletion,
            .composer),
    ]

    static let list: [Shortcut] = [
        Shortcut("move-next", plain("j"), "Next", .moveNext, .list),
        Shortcut("move-next-arrow", .down, "Next", .moveNext, .list),
        Shortcut("move-previous", plain("k"), "Previous", .movePrevious, .list),
        Shortcut("move-previous-arrow", .up, "Previous", .movePrevious, .list),
        Shortcut("open", plain("o"), "Open", .openLiveView, .list),
        Shortcut("open-return", .return, "Open", .openLiveView, .list),
        Shortcut("reply", plain("r"), "Reply", .reply, .list),
        Shortcut("project", plain("p"), "Project page", .openProject, .list),
        Shortcut("search-slash", plain("/"), "Search", .focusSearch, .list),
        Shortcut("shortcuts-question", plain("?"), "Keyboard shortcuts", .showShortcuts, .list),
        Shortcut("shortcuts-question-shift", KeyInput(key: "?", modifiers: .shift), "Keyboard shortcuts", .showShortcuts, .list),
        Shortcut("leave", .escape, "Close or leave", .cancel, .list),
        // The conversation's only: in the composer End and ⌘↓ move the caret.
        Shortcut("jump-to-latest", .end, "Jump to the latest message", .jumpToLatest, .list),
        Shortcut(
            "jump-to-latest-command", KeyInput(key: KeyEquivalent.downArrow.character, modifiers: .command),
            "Jump to the latest message", .jumpToLatest, .list),
    ]

    static let approvalCard: [Shortcut] = [
        Shortcut("approval-allow", plain("y"), "Allow", .approvalAllow, .approvalCard),
        Shortcut("approval-deny", plain("n"), "Deny, with a note", .approvalDeny, .approvalCard),
        Shortcut(
            "approval-allow-session", plain("a"), "Allow for this session (when offered)", .approvalAllowForSession,
            .approvalCard),
    ]

    static let transient: [Shortcut] = [
        Shortcut("close", .escape, "Close", .cancel, .transient),
        Shortcut("transient-up", .up, "Up, or an earlier message", .movePrevious, .transient),
        Shortcut("transient-down", .down, "Down, or a later message", .moveNext, .transient),
        Shortcut("transient-confirm", .return, "Confirm", .confirm, .transient),
        Shortcut("transient-page-up", .pageUp, "Page up", .pagePrevious, .transient),
        Shortcut("transient-page-down", .pageDown, "Page down", .pageNext, .transient),
        Shortcut("agents-next", plain("j"), "Next", .moveNext, .transient),
        Shortcut("agents-previous", plain("k"), "Previous", .movePrevious, .transient),
        Shortcut("agents-stop", plain("x"), "Stop the selected agent or task", .stopAgent, .transient),
        Shortcut(
            "agents-stop-all", KeyInput(key: "k", modifiers: .control), "Stop all of them (asks first)", .stopAllAgents,
            .transient, prefix: stopAllPrefix),
    ]

    /// The Supervisor's thread, its proposal cards and the goals board (spec §8.4).
    static let assistant: [Shortcut] = [
        Shortcut("card-previous", KeyInput(key: KeyEquivalent.upArrow.character, modifiers: .option), "Previous card", .previousCard, .thread),
        Shortcut("card-next", KeyInput(key: KeyEquivalent.downArrow.character, modifiers: .option), "Next card", .nextCard, .thread),
        Shortcut("thread-stop", .escape, "Stop the Supervisor's answer, while it answers", .cancel, .thread),
        Shortcut("card-primary", .return, "The card's main action", .cardPrimary, .proposalCard),
        Shortcut("card-dismiss", plain("x"), "Dismiss the card", .dismissCard, .proposalCard),
        Shortcut("card-leave", .escape, "Back to the composer", .cancel, .proposalCard),
        Shortcut("board-next", plain("j"), "Next", .moveNext, .board),
        Shortcut("board-next-arrow", .down, "Next", .moveNext, .board),
        Shortcut("board-previous", plain("k"), "Previous", .movePrevious, .board),
        Shortcut("board-previous-arrow", .up, "Previous", .movePrevious, .board),
        Shortcut("board-open", .return, "Open the step's brief, or ask for one", .boardOpen, .board),
        Shortcut("board-new", plain("n"), "New goal", .newGoal, .board),
        Shortcut("board-edit", plain("e"), "Edit the goal's title", .editGoal, .board),
        Shortcut("board-done", plain("x"), "Done, or to do again", .markDone, .board),
        Shortcut("board-follow", plain("f"), "Follow the goal, or stop", .toggleFollow, .board),
        Shortcut("board-remove", .delete, "Remove the goal", .removeGoal, .board),
        Shortcut("board-move-up", KeyInput(key: KeyEquivalent.upArrow.character, modifiers: .option), "Move the goal up", .moveGoalUp, .board),
        Shortcut(
            "board-move-down", KeyInput(key: KeyEquivalent.downArrow.character, modifiers: .option), "Move the goal down", .moveGoalDown,
            .board),
        Shortcut("board-collapse", KeyInput(key: KeyEquivalent.leftArrow.character, modifiers: []), "Fold the goal's steps", .collapseGoal, .board),
        Shortcut("board-expand", .right, "Unfold the goal's steps", .expandGoal, .board),
        Shortcut("board-leave", .escape, "Leave the board", .cancel, .board),
        Shortcut("brief-start", KeyInput(key: returnKey, modifiers: .command), "Start the session as shown", .startBrief, .briefSheet),
        Shortcut("brief-close", .escape, "Close without starting", .cancel, .briefSheet),
        Shortcut("palette-ask", KeyInput(key: returnKey, modifiers: .option), "Ask the Supervisor", .askSupervisor, .palette),
        Shortcut("memory-next", plain("j"), "Next", .moveNext, .memory),
        Shortcut("memory-next-arrow", .down, "Next", .moveNext, .memory),
        Shortcut("memory-previous", plain("k"), "Previous", .movePrevious, .memory),
        Shortcut("memory-previous-arrow", .up, "Previous", .movePrevious, .memory),
        Shortcut("memory-open", .return, "Confirm a note marked check, or edit it", .openNote, .memory),
        Shortcut("memory-edit", plain("e"), "Edit the note", .editNote, .memory),
        Shortcut("memory-delete", .delete, "Delete the note", .deleteNote, .memory),
        Shortcut("memory-leave", .escape, "Leave the list", .cancel, .memory),
        Shortcut("note-save", .return, "Save the note", .confirm, .noteEditor),
        Shortcut("note-cancel", .escape, "Keep the note as it was", .cancel, .noteEditor),
    ]

    /// The suggestions feed's keys while its list has the keyboard (`SuggestionsFeed`).
    static let suggestions: [Shortcut] = [
        Shortcut("suggestion-next", plain("j"), "Next", .moveNext, .suggestions),
        Shortcut("suggestion-next-arrow", .down, "Next", .moveNext, .suggestions),
        Shortcut("suggestion-previous", plain("k"), "Previous", .movePrevious, .suggestions),
        Shortcut("suggestion-previous-arrow", .up, "Previous", .movePrevious, .suggestions),
        Shortcut("suggestion-act", .return, "The row's button (an update shows its command first)", .actOnSuggestion, .suggestions),
        Shortcut("suggestion-dismiss", plain("d"), "Dismiss", .dismissSuggestion, .suggestions),
        Shortcut("suggestion-dismiss-delete", .delete, "Dismiss", .dismissSuggestion, .suggestions),
        Shortcut("suggestion-snooze-day", plain("s"), "Snooze for a day", .snoozeSuggestionDay, .suggestions),
        Shortcut("suggestion-snooze-week", KeyInput(key: "s", modifiers: .shift), "Snooze for a week", .snoozeSuggestionWeek, .suggestions),
        Shortcut("suggestion-leave", .escape, "Put the command away, then leave the list", .cancel, .suggestions),
    ]

    /// The Supervisor's rows the shortcut overlay lists: the threads' and cards' while a thread
    /// is on screen, the board's while a page shows it, the memory view's while it shows, and
    /// the palette's ⌥↩ (the palette opens anywhere).
    static func assistant(thread: Bool, board: Bool, memory: Bool = false, palette: Bool = false) -> [Shortcut] {
        assistant.filter { shortcut in
            switch shortcut.scope {
            case .thread, .proposalCard: thread
            case .board: board
            case .memory, .noteEditor: memory
            case .palette: palette
            default: false
            }
        }
    }

    /// The first key of the Agents view's ⌃X ⌃K.
    static let stopAllPrefix = KeyInput(key: "x", modifiers: .control)

    /// The keys only the Agents view has (its rows' ids start with `agents-`): in any other
    /// transient `j`, `k` and `x` are text or nothing.
    static let agentsOnlyKeys = Set(transient.filter { $0.id.hasPrefix("agents-") }.map(\.keys))

    /// `shortcut`, of the transient scope, works while `transient` is open.
    static func works(_ shortcut: Shortcut, in transient: FocusTarget.Transient) -> Bool {
        transientIntents(of: transient).contains(shortcut.intent)
            && (transient == .agents || !agentsOnlyKeys.contains(shortcut.keys))
    }

    /// What each transient's keys do, beyond none: Escape closes every one; Rewind picks and
    /// confirms; "Allow everything?" confirms; the shortcut overlay scrolls; the Agents view
    /// moves, opens and stops.
    static func transientIntents(of transient: FocusTarget.Transient) -> Set<KeyIntent> {
        switch transient {
        case .agents: [.cancel, .movePrevious, .moveNext, .confirm, .stopAgent, .stopAllAgents]
        case .rewind: [.cancel, .movePrevious, .moveNext, .confirm]
        case .sheet(FocusSheet.bypass): [.cancel, .confirm]
        case .shortcuts: [.cancel, .movePrevious, .moveNext, .pagePrevious, .pageNext]
        default: [.cancel]
        }
    }

    /// What typing does in the composer. These are text, not shortcuts: the editor handles
    /// them, and the overlay lists them beside the composer's keys.
    public static let typing: [(keys: String, title: String)] = [
        ("↩", "Send, also while the agent works"),
        ("⇧↩", "New line"),
        ("/", "Commands, at the start"),
        ("@", "Mention a file, an agent or a skill"),
    ]

    private static let table: [Shortcut.Scope: [KeyInput: KeyIntent]] = {
        var table: [Shortcut.Scope: [KeyInput: KeyIntent]] = [:]
        // The first row of a key in a scope is the one a single press means.
        for shortcut in all where shortcut.taps == 1 && table[shortcut.scope]?[shortcut.keys] == nil {
            table[shortcut.scope, default: [:]][shortcut.keys] = shortcut.intent
        }
        return table
    }()

    /// What `key` means in the first of `scopes` that has it.
    static func intent(for key: KeyInput, in scopes: [Shortcut.Scope]) -> KeyIntent? {
        for scope in scopes {
            if let intent = table[scope]?[key] { return intent }
        }
        return nil
    }

    /// Pairs of rows that claim the same presses of the same key in one scope.
    public static var collisions: [[String]] {
        collisions(in: all)
    }

    /// Pairs of `shortcuts` (by id) that claim the same presses of the same key in one scope.
    static func collisions(in shortcuts: [Shortcut]) -> [[String]] {
        var seen: [String: String] = [:]
        var found: [[String]] = []
        for shortcut in shortcuts {
            let claim = "\(shortcut.scope)|\(shortcut.keys.display)|\(shortcut.taps)"
            if let other = seen[claim] {
                found.append([other, shortcut.id])
            } else {
                seen[claim] = shortcut.id
            }
        }
        return found
    }

    /// The scopes whose keys work with focus on `focus`.
    static func scopes(for focus: FocusTarget, hasSession: Bool) -> [Shortcut.Scope] {
        var scopes: [Shortcut.Scope] = [.anywhere]
        if hasSession { scopes.append(.session) }
        switch focus {
        case .composer: scopes.append(.composer)
        case .transient(.completion): scopes += [.composer, .transient]
        case .transient: scopes.append(.transient)
        case .approval: scopes += [.approvalCard, .list]
        // Escape means on the conversation what it means in the composer.
        case .conversation: scopes += [.composer, .list]
        case .sidebar: scopes.append(.list)
        case .terminal: break
        }
        return scopes
    }

    /// Every shortcut that works with focus on `focus`, in the table's order. The session's
    /// own (`session`, `composer`) only with a session on screen; revoking grants only with
    /// `grants`; locking the app only with `appLock`.
    public static func active(for focus: FocusTarget, session: SessionInfo?, grants: Bool = false, appLock: Bool = false) -> [Shortcut] {
        let scopes = scopes(for: focus, hasSession: session != nil)
        return all.filter { shortcut in
            guard scopes.contains(shortcut.scope), grants || shortcut.intent != .revokeAllGrants,
                appLock || shortcut.intent != .lockApp
            else { return false }
            switch (shortcut.scope, focus) {
            case (.transient, .transient(let transient)):
                return works(shortcut, in: transient)
            case (.composer, .conversation): return shortcut.keys == .escape
            case (.list, _) where shortcut.intent == .jumpToLatest: return isConversation(focus)
            default: return true
            }
        }
    }

    /// Focus is on a session's conversation list.
    static func isConversation(_ focus: FocusTarget) -> Bool {
        if case .conversation = focus { return true }
        return false
    }

    /// The hint of the first key that asks for `intent` ("Y", "⌘↩"), or nil when none does.
    public static func hint(for intent: KeyIntent) -> String? {
        all.first { $0.intent == intent }?.hint
    }

    /// " (⌃⌘.)": a help text's key, in brackets after it; "" when no key asks for it.
    public static func helpSuffix(_ hint: String?) -> String {
        hint.map { " (\($0))" } ?? ""
    }
}

/// The keys of the Supervisor's thread, its proposal cards and the goals board, read from
/// the same rows as their hints (`ShortcutCatalog.assistant`). Only a key with no ⌘ or ⌃ is
/// theirs; the window keeps the rest.
public enum AssistantKeys {
    /// What `input` asks for in `scope`; nil when it is not one of that scope's keys.
    public static func intent(for input: KeyInput, in scope: Shortcut.Scope) -> KeyIntent? {
        let key = input.canonical
        // The brief sheet's Start and the MCP sheet's Show the command / Run are ⌘↩, and the
        // table view has ⌘A, ⌘C and ⌘F;
        // everywhere else ⌘ and ⌃ stay the window's.
        guard scope == .briefSheet || scope == .mcpServers || scope == .tableViewer || key.modifiers.isDisjoint(with: [.command, .control]) else { return nil }
        return ShortcutCatalog.intent(for: key, in: [scope])
    }

    /// The SwiftUI shortcut of `intent`'s first key in `scope`, for a button that must answer it
    /// in a sheet (where the window's key handling does not reach).
    public static func keyboardShortcut(for intent: KeyIntent, in scope: Shortcut.Scope) -> KeyboardShortcut? {
        ShortcutCatalog.all.first { $0.scope == scope && $0.intent == intent }
            .map { KeyboardShortcut(KeyEquivalent($0.keys.key), modifiers: $0.keys.modifiers) }
    }

    /// The hint of `intent`'s first key in `scope` ("↩", "X", "⌥↑").
    public static func hint(for intent: KeyIntent, in scope: Shortcut.Scope) -> String? {
        ShortcutCatalog.all.first { $0.scope == scope && $0.intent == intent }?.hint
    }

    /// `hint(for:in:)`, or `fallback` when no key in `scope` asks for `intent`.
    public static func hint(for intent: KeyIntent, in scope: Shortcut.Scope, or fallback: String) -> String {
        hint(for: intent, in: scope) ?? fallback
    }
}
