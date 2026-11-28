import Foundation

/// Answers the TUI's blind dialogs (`DialogTable`) by reading the pane and pressing keys.
/// It holds the session's keystroke queue for the whole check, so no text the user sends
/// lands in the middle of an answer. It never presses a key on a screen it does not
/// recognise, and re-reads the screen after every move before it confirms.
public struct DialogWatcher: Sendable {
    public enum Outcome: Sendable, Equatable {
        /// The dialog with this id was answered.
        case answered(String)
        /// Claude at work or at its prompt.
        case busy
        /// Neither a known dialog nor a busy screen, or a known dialog whose answer could
        /// not be reached: the user should look at the terminal.
        case unrecognised
        /// The screen could not be read or a key not sent.
        case failed
    }

    /// The most Down presses spent looking for an option.
    public static let maxMoves = 6
    /// How long the TUI gets to redraw after a key, before the screen is read again.
    public static let settle: Duration = .milliseconds(150)

    private let tmux: TmuxController
    private let patterns: [DialogPattern]

    public init(tmux: TmuxController, patterns: [DialogPattern] = DialogTable.patterns) {
        self.tmux = tmux
        self.patterns = patterns
    }

    public func check(name: String) async -> Outcome {
        let patterns = patterns
        do {
            return try await tmux.withKeyboard(name: name) { keyboard in
                let screen = PaneScreen(try await keyboard.screen())
                guard let pattern = patterns.first(where: screen.matches) else {
                    return screen.looksBusy ? .busy : .unrecognised
                }
                switch pattern.action {
                case .press(let keys):
                    for key in keys { try await keyboard.press(key) }
                    return .answered(pattern.id)
                case .choose(let option):
                    return try await Self.choose(option, in: pattern, from: screen, keyboard)
                }
            }
        } catch {
            return .failed
        }
    }

    private static func choose(
        _ option: String, in pattern: DialogPattern, from first: PaneScreen, _ keyboard: PaneKeyboard
    ) async throws -> Outcome {
        var screen = first
        for move in 0...maxMoves {
            // The dialog must still be the one recognised, with exactly one line selected.
            guard screen.matches(pattern), let selection = screen.selection else { return .unrecognised }
            if selection == option {
                try await keyboard.press(.enter)
                return .answered(pattern.id)
            }
            guard move < maxMoves else { break }
            try await keyboard.press(.down)
            try await keyboard.pause(settle)
            screen = PaneScreen(try await keyboard.screen())
        }
        return .unrecognised
    }
}
