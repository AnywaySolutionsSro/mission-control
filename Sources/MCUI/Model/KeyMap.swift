import SwiftUI

/// The parts of a key event the key router reads. `KeyPress` conforms; tests use a fake.
public protocol KeyEventRepresentable {
    var key: KeyEquivalent { get }
    var modifiers: EventModifiers { get }
}

extension KeyPress: KeyEventRepresentable {}

/// A key and its modifiers, without lock and keypad state.
public struct KeyInput: Hashable, Sendable {
    public let key: Character
    public let modifiers: EventModifiers

    private static let ignoredModifiers: EventModifiers = [.capsLock, .numericPad]

    public init(key: Character, modifiers: EventModifiers) {
        self.key = key
        self.modifiers = modifiers.subtracting(Self.ignoredModifiers)
    }

    public init(_ event: some KeyEventRepresentable) {
        self.init(key: event.key.character, modifiers: event.modifiers)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(modifiers.rawValue)
    }

    public static let escape = KeyInput(key: KeyEquivalent.escape.character, modifiers: [])
    public static let tab = KeyInput(key: KeyEquivalent.tab.character, modifiers: [])
    public static let backtab = KeyInput(key: KeyEquivalent.tab.character, modifiers: .shift)
    public static let `return` = KeyInput(key: KeyEquivalent.return.character, modifiers: [])
    public static let up = KeyInput(key: KeyEquivalent.upArrow.character, modifiers: [])
    public static let down = KeyInput(key: KeyEquivalent.downArrow.character, modifiers: [])
    public static let right = KeyInput(key: KeyEquivalent.rightArrow.character, modifiers: [])
    public static let left = KeyInput(key: KeyEquivalent.leftArrow.character, modifiers: [])
    public static let end = KeyInput(key: KeyEquivalent.end.character, modifiers: [])
    public static let pageUp = KeyInput(key: KeyEquivalent.pageUp.character, modifiers: [])
    public static let pageDown = KeyInput(key: KeyEquivalent.pageDown.character, modifiers: [])
    public static let delete = KeyInput(key: KeyEquivalent.delete.character, modifiers: [])

    /// A plain character key.
    public static func character(_ key: Character) -> KeyInput {
        KeyInput(key: key, modifiers: [])
    }

    /// The character AppKit sends for ⇧⇥.
    static let backtabCharacter: Character = "\u{19}"

    /// The same key as the tables spell it: ⇧⇥ arrives as Tab or as the backtab character,
    /// and a shifted letter in either case.
    var canonical: KeyInput {
        if key == Self.backtabCharacter {
            return KeyInput(key: KeyEquivalent.tab.character, modifiers: modifiers.union(.shift))
        }
        if let letter = controlLetter {
            return KeyInput(key: letter, modifiers: modifiers)
        }
        guard !modifiers.isEmpty, key.isLetter, key.isUppercase else { return self }
        return KeyInput(key: Character(key.lowercased()), modifiers: modifiers)
    }

    /// The letter of a ⌃-letter key that arrives as its control character (⌃K as U+000B).
    /// Tab and Return keep their own keys.
    private var controlLetter: Character? {
        guard modifiers.contains(.control), let scalar = key.unicodeScalars.first, key.unicodeScalars.count == 1,
              (0x01...0x1A).contains(scalar.value), scalar.value != 0x09, scalar.value != 0x0D,
              let letter = Unicode.Scalar(scalar.value + 0x60) else { return nil }
        return Character(letter)
    }

    /// The key types a character into a text: no ⌘, ⌃ or ⌥, and not a control or arrow key.
    public var isPrintable: Bool {
        guard modifiers.subtracting(.shift).isEmpty else { return false }
        return key.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F && !(0xF700...0xF8FF).contains(scalar.value)
        }
    }

    /// What the key types: the character, a letter in capitals with Shift.
    var typedText: String {
        modifiers.contains(.shift) ? String(key).uppercased() : String(key)
    }

    /// How a hint draws the key: "⌘K", "⌃⇧⇥", "Y", "esc".
    public var display: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text + Self.name(of: key)
    }

    private static let names: [Character: String] = [
        KeyEquivalent.escape.character: "esc",
        KeyEquivalent.tab.character: "⇥",
        KeyEquivalent.return.character: "↩",
        KeyEquivalent.upArrow.character: "↑",
        KeyEquivalent.downArrow.character: "↓",
        KeyEquivalent.rightArrow.character: "→",
        KeyEquivalent.leftArrow.character: "←",
        KeyEquivalent.end.character: "End",
        KeyEquivalent.pageUp.character: "⇞",
        KeyEquivalent.pageDown.character: "⇟",
        KeyEquivalent.delete.character: "⌫",
    ]

    static func name(of key: Character) -> String {
        names[key] ?? String(key).uppercased()
    }
}

/// Everything the keyboard can ask for.
public enum KeyIntent: Hashable, Sendable {
    case moveNext, movePrevious
    /// `r`: a reply to the card in front (a deny with a note), or the composer.
    case reply
    case openLiveView
    case newSession
    case focusSearch
    /// Escape on the topmost thing that closes.
    case cancel
    /// Return on a transient that asks (Rewind).
    case confirm
    case showArea(AppArea)
    /// The session view: the composer (⌘L), the terminal hand-off (⌘T),
    /// interrupt (⌘., or Escape with nothing to close), end the session (⌘E, twice).
    case focusComposer, toggleTerminal, interrupt, endSession
    /// ⌘⇧L: the conversation takes the keyboard.
    case focusConversation
    /// Page Up / Page Down in the shortcut overlay.
    case pagePrevious, pageNext
    /// The project page of the selected card's or session's project (`p`).
    case openProject
    /// Opens or closes the supervisor panel (`⌘J`), in every area.
    case toggleSupervisor
    /// Turns the supervisor panel's Doctor mode on or off (`⇧⌘J`), opening the panel to turn it on.
    case toggleSupervisorDoctor
    /// Revokes every standing grant at once (`⌃⌘.`), in every area.
    case revokeAllGrants
    /// Locks the app now (`⌃⌘L`), while the laptop's app lock is offered (`AppModel.canLockApp`).
    case lockApp
    /// The next or previous session in the sidebar's order (⌃⇥ / ⌃⇧⇥), and the nth (⌥⌘1…9,
    /// counted from 0).
    case nextSession, previousSession, session(Int)
    /// Names the open session (`⌘⇧R`, W4-NAME).
    case renameSession
    /// Opens or closes the command palette (`⌘K`): over the open session, or over any area.
    case openPalette
    /// Esc Esc, idle with an empty composer: Rewind at the last user message.
    case openRewind
    /// ⇧⇥ in the composer: the next permission mode.
    case cycleMode
    /// ↑ / ↓ with the caret on the composer's first / last line: this session's prompts.
    case historyPrevious, historyNext
    /// Tab, or → at the end of the text: the highlighted completion goes in.
    case acceptCompletion
    /// `y`, `n`, `a` on a focused approval card (spec §8a.3, R17).
    case approvalAllow, approvalDeny, approvalAllowForSession
    /// ⌘↩: the oldest pending approval of the session, or the next session that waits.
    case jumpToApproval
    /// `?` on a list, ⌘/ anywhere: the shortcut overlay.
    case showShortcuts
    /// End or ⌘↓ with the conversation focused: back to its newest row, following again.
    case jumpToLatest
    /// ⌘⇧A: opens or closes the Agents view over the open session.
    case openAgents
    /// `x` in the Agents view: stops the highlighted subagent or background task.
    case stopAgent
    /// ⌃X in the Agents view: the first key of ⌃X ⌃K.
    case armStopAll
    /// ⌃K right after ⌃X in the Agents view: asks once, then stops every one.
    case stopAllAgents
    /// ⌥↑ / ⌥↓ in a Supervisor thread: the keyboard moves to the previous or next proposal card.
    case previousCard, nextCard
    /// Return and `x` on the proposal card the keyboard is on: its main action, or dismiss it.
    case cardPrimary, dismissCard
    /// The goals board: Return opens the selected step's brief (or asks for one), `n` a new
    /// goal, `e` edits the goal's title, `x` marks done, `f` follows, ⌫ removes the goal.
    case boardOpen, newGoal, editGoal, markDone, toggleFollow, removeGoal
    /// ⌥↑ / ⌥↓ on the board: the selected goal moves up or down; ← / → fold or unfold it.
    case moveGoalUp, moveGoalDown, collapseGoal, expandGoal
    /// Return and Escape on the brief's start sheet: start it (revised if edited), or close.
    case startBrief
    /// ⌥↩ in the command palette: the typed text goes to the Supervisor as a question.
    case askSupervisor
    /// The memory view: Return confirms a note marked "check" (else edits it), `e` edits,
    /// ⌫ deletes.
    case openNote, editNote, deleteNote
    /// The suggestions feed, while its list has the keyboard: Return acts on the row (its
    /// button), `d` or ⌫ dismisses, `s` and `S` snooze (`SuggestionKey`).
    case actOnSuggestion, dismissSuggestion, snoozeSuggestionDay, snoozeSuggestionWeek
    /// The Supervisor page's goals column (`⌃⌘G`), and its feed on a narrow page (`⌃⌘U`).
    case toggleGoalsColumn, toggleFeedColumn
    /// The open session's inspector (`⌃⌘I`).
    case toggleInspector
    /// The MCP servers sheet: `n` adds, `e` edits, ⌫ removes, `s` signs in, `r` reads the
    /// list again, `a` shows the other agent's, `u` flips the server's **Use in Octopod**.
    case addMcpServer, editMcpServer, removeMcpServer, signInMcpServer, refreshMcpServers, switchMcpAgent, toggleMcpUse
    /// The full table view: ← / → move between cells (↑ / ↓ are `movePrevious` / `moveNext`),
    /// ⇧ with an arrow extends the selection, ⌘A selects every cell, ⌘C copies the selection,
    /// Return sorts by the selected cell's column.
    case moveLeft, moveRight, extendUp, extendDown, extendLeft, extendRight, selectAllCells, copySelection, sortColumn

    /// The window's own shortcuts: the only intents a ⌘ chord may run while a text field
    /// has the keyboard. Never a decision.
    var isWindowShortcut: Bool {
        switch self {
        case .newSession, .focusSearch, .showArea, .showShortcuts: true
        default: false
        }
    }

    /// How many sessions ⌥⌘1…9 reach.
    public static let sessionKeys = 9

    /// Every action a user can ask for by key. Each has a row in `ShortcutCatalog`.
    public static let userActions: [KeyIntent] = [
        .moveNext, .movePrevious, .reply, .openLiveView, .newSession, .focusSearch, .cancel, .confirm,
        .focusComposer, .focusConversation, .pagePrevious, .pageNext, .toggleTerminal, .interrupt, .endSession, .openProject, .toggleSupervisor,
        .toggleSupervisorDoctor, .revokeAllGrants, .lockApp,
        .nextSession, .previousSession, .renameSession, .openPalette, .openRewind, .cycleMode,
        .historyPrevious, .historyNext, .acceptCompletion, .approvalAllow, .approvalDeny,
        .approvalAllowForSession, .jumpToApproval, .showShortcuts, .jumpToLatest, .openAgents, .stopAgent,
        .stopAllAgents, .previousCard, .nextCard, .cardPrimary, .dismissCard, .boardOpen, .newGoal, .editGoal, .markDone,
        .toggleFollow, .removeGoal, .moveGoalUp, .moveGoalDown, .collapseGoal, .expandGoal, .startBrief,
        .askSupervisor, .openNote, .editNote, .deleteNote,
        .actOnSuggestion, .dismissSuggestion, .snoozeSuggestionDay, .snoozeSuggestionWeek,
        .toggleGoalsColumn, .toggleFeedColumn, .toggleInspector,
        .addMcpServer, .editMcpServer, .removeMcpServer, .signInMcpServer, .refreshMcpServers, .switchMcpAgent, .toggleMcpUse,
        .moveLeft, .moveRight, .extendUp, .extendDown, .extendLeft, .extendRight, .selectAllCells, .copySelection, .sortColumn,
    ] + AppArea.allCases.map(KeyIntent.showArea) + (0..<sessionKeys).map(KeyIntent.session)
}

/// A key's meaning on a list with nothing open: what `KeyRouter` answers for the sidebar's
/// focus. Kept for the callers that ask about a key without a focus.
public enum KeyMap {
    public static func intent(for input: KeyInput) -> KeyIntent? {
        KeyRouter.intent(for: input, focus: .sidebar, context: KeyContext(), lastEscapeAt: nil, now: .distantPast)
    }
}
