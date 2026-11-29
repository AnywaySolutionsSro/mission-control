import SwiftUI

/// The parts of a key event the key map reads. `KeyPress` conforms; tests use a fake.
public protocol KeyEventRepresentable {
    var key: KeyEquivalent { get }
    var modifiers: EventModifiers { get }
}

extension KeyPress: KeyEventRepresentable {}

/// A key and its modifiers, without lock and keypad state.
public struct KeyInput: Equatable, Sendable {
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
}

/// Everything the keyboard can ask for.
public enum KeyIntent: Equatable, Sendable {
    case moveNext, movePrevious
    case approve, deny, reply
    case openLiveView
    case newSession
    case focusSearch
    case cancel
    case showArea(AppArea)
    /// The session view: focus the composer (⌘L), switch Conversation / Terminal (⌘T),
    /// interrupt the agent (⌘.), end the session (⌘E, twice). Escape never interrupts.
    case focusComposer, toggleTerminal, interrupt, endSession
    /// The project page of the selected card's or session's project (`p`).
    case openProject
    /// Opens or closes the supervisor panel (`⌘J`), in every area.
    case toggleSupervisor
    /// Turns the supervisor panel's Doctor mode on or off (`⇧⌘J`), opening the panel to turn it on.
    case toggleSupervisorDoctor
    /// The next or previous session of the current project (`⌘]` / `⌘[`), and the next
    /// session that needs you in any project (`⌃Tab`).
    case nextSession, previousSession, nextNeedingYou
    /// Names the open session (`⌘⇧R`, W4-NAME).
    case renameSession
    /// Opens or closes the command palette over the open session (`⌘K`).
    case openPalette

    /// The window's own shortcuts: the only intents a ⌘ chord may run while a text field
    /// has the keyboard. Never a decision.
    var isWindowShortcut: Bool {
        switch self {
        case .newSession, .focusSearch, .showArea: true
        default: false
        }
    }
}

/// The keyboard map from spec §6a: `j`/`k`, `a`, `d`, `r`, `⌘N` and `⌘0`–`⌘4` (`⌘0` Home), plus the
/// session view's `⌘L`, `⌘T`, `⌘.` and `⌘E`, `p` for the selection's project page, and the
/// session switch keys `⌘]`, `⌘[` and `⌃Tab`, `⌘⇧R` to name the open session, `⌘K` for the command palette,
/// and `⇧⌘J` for the supervisor's Doctor mode.
public enum KeyMap {
    private static let plain: [Character: KeyIntent] = [
        "j": .moveNext,
        KeyEquivalent.downArrow.character: .moveNext,
        "k": .movePrevious,
        KeyEquivalent.upArrow.character: .movePrevious,
        "a": .approve,
        "d": .deny,
        "r": .reply,
        "o": .openLiveView,
        KeyEquivalent.return.character: .openLiveView,
        "/": .focusSearch,
        "p": .openProject,
        KeyEquivalent.escape.character: .cancel,
    ]

    private static let command: [Character: KeyIntent] = [
        "n": .newSession,
        "f": .focusSearch,
        "0": .showArea(.home),
        "1": .showArea(.inbox),
        "2": .showArea(.sessions),
        "3": .showArea(.decided),
        "l": .focusComposer,
        "t": .toggleTerminal,
        ".": .interrupt,
        "4": .showArea(.dashboard),
        "e": .endSession,
        "j": .toggleSupervisor,
        "]": .nextSession,
        "[": .previousSession,
        "k": .openPalette,
    ]

    /// With Shift a letter may arrive in either case.
    private static let commandShift: [Character: KeyIntent] = [
        "r": .renameSession,
        "R": .renameSession,
        "j": .toggleSupervisorDoctor,
        "J": .toggleSupervisorDoctor,
    ]

    private static let control: [Character: KeyIntent] = [
        KeyEquivalent.tab.character: .nextNeedingYou,
    ]

    public static func intent(for input: KeyInput) -> KeyIntent? {
        switch input.modifiers {
        case []: plain[input.key]
        case .command: command[input.key]
        case .control: control[input.key]
        case [.command, .shift]: commandShift[input.key]
        default: nil
        }
    }
}
