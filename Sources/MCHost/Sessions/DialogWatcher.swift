import Foundation

/// Looks at a session's pane for the TUI's blind dialogs (`DialogTable`) and answers the
/// ones the host may answer. It holds the session's keystroke queue for the whole check,
/// so no text the user sends lands in the middle of an answer.
///
/// What it will not do, because the pane also shows whatever the session's agent prints:
/// - press a key on a screen that shows the agent at work or at its prompt (that is looked
///   at first, before any dialog text);
/// - take a dialog's text from anywhere but the bottom of the pane, or choose an option
///   that is not listed next to the selected one;
/// - answer anything once the session's agent has run (`Permit.launching`), or a bypass
///   confirmation in a session that was not started in bypass mode;
/// - ever answer the trust dialog by itself: that is the user's (`answerTrust`).
/// It re-reads the screen after every move before it confirms.
public struct DialogWatcher: Sendable {
    public enum Outcome: Sendable, Equatable {
        /// The dialog with this id was answered.
        case answered(String)
        /// Claude at work or at its prompt.
        case busy
        /// The dialog with this id is showing, and only the user may answer it.
        case awaitsUser(String)
        /// Neither a known dialog nor a busy screen, a known dialog the host may not answer
        /// now, or one whose answer could not be reached: the user should look at the terminal.
        case unrecognised
        /// The screen could not be read or a key not sent.
        case failed
    }

    /// What the host may answer by itself at this moment.
    public struct Permit: Sendable, Equatable {
        /// The session has just started and its agent has not run yet: nothing on the pane
        /// is the agent's own output.
        public var launching: Bool
        /// The user started the session in bypass mode.
        public var bypass: Bool

        public init(launching: Bool, bypass: Bool) {
            self.launching = launching
            self.bypass = bypass
        }

        /// Looks, never presses a key.
        public static let none = Permit(launching: false, bypass: false)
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

    public func check(name: String, permit: Permit) async -> Outcome {
        await check(name: name) { permit }
    }

    /// `permit` is asked once a dialog is on the screen, not when the look begins, and
    /// again before every key: an agent that ran while the look waited for the keyboard,
    /// read the pane or pressed a key gets nothing (more) typed into its output.
    public func check(name: String, permit: @escaping @Sendable () async -> Permit) async -> Outcome {
        let patterns = patterns
        let stillLaunching: @Sendable () async -> Bool = { await permit().launching }
        do {
            return try await tmux.withKeyboard(name: name) { keyboard in
                let screen = PaneScreen(try await keyboard.screen())
                // First of all: text an agent prints while it works is never a dialog.
                guard !screen.looksBusy else { return .busy }
                guard let pattern = patterns.first(where: screen.matches) else { return .unrecognised }
                let permit = await permit()
                switch pattern.answeredBy {
                case .user:
                    return .awaitsUser(pattern.id)
                case .host where permit.launching, .hostInBypassSessions where permit.launching && permit.bypass:
                    return try await Self.answer(pattern, on: screen, keyboard, while: stillLaunching)
                case .host, .hostInBypassSessions:
                    return .unrecognised
                }
            }
        } catch is Withdrawn {
            return .unrecognised
        } catch {
            return .failed
        }
    }

    /// The permit was withdrawn during an answer: no further key goes out.
    private struct Withdrawn: Error {}

    /// The user's own answer to the trust dialog, from its card: "Yes, I trust this
    /// folder", or "No, exit". Keys are pressed only if that dialog is what the pane shows
    /// now; otherwise `.busy` or `.unrecognised` and nothing was pressed.
    public func answerTrust(name: String, trust: Bool) async -> Outcome {
        let pattern = DialogTable.trustFolder
        let option = trust ? DialogTable.trustYes : DialogTable.trustNo
        do {
            return try await tmux.withKeyboard(name: name) { keyboard in
                let screen = PaneScreen(try await keyboard.screen())
                guard !screen.looksBusy else { return .busy }
                // The user's click: nothing withdraws it.
                return try await Self.choose(option, in: pattern, from: screen, GuardedKeyboard(keyboard: keyboard) { true })
            }
        } catch {
            return .failed
        }
    }

    /// The Codex first-run dialog a pane shows, if any. Only reads the screen: no key is
    /// ever pressed in a Codex dialog (`CodexDialog`).
    public func codexDialog(name: String) async -> CodexDialog? {
        let screen = try? await tmux.withKeyboard(name: name) { try await $0.screen() }
        return screen.flatMap(CodexDialog.detect)
    }

    private static func answer(
        _ pattern: DialogPattern, on screen: PaneScreen, _ keyboard: PaneKeyboard,
        while allowed: @escaping @Sendable () async -> Bool
    ) async throws -> Outcome {
        let keyboard = GuardedKeyboard(keyboard: keyboard, allowed: allowed)
        switch pattern.action {
        case .press(let keys):
            for key in keys { try await keyboard.press(key) }
            return .answered(pattern.id)
        case .choose(let option):
            return try await choose(option, in: pattern, from: screen, keyboard)
        }
    }

    /// Presses a key only while the host may still answer; otherwise throws `Withdrawn`.
    private struct GuardedKeyboard: Sendable {
        let keyboard: PaneKeyboard
        let allowed: @Sendable () async -> Bool

        func press(_ key: TmuxKey) async throws {
            guard await allowed() else { throw Withdrawn() }
            try await keyboard.press(key)
        }

        func pause(_ duration: Duration) async throws { try await keyboard.pause(duration) }
        func screen() async throws -> String { try await keyboard.screen() }
    }

    private static func choose(
        _ option: String, in pattern: DialogPattern, from first: PaneScreen, _ keyboard: GuardedKeyboard
    ) async throws -> Outcome {
        var screen = first
        for move in 0...maxMoves {
            // The dialog must still be the one recognised, at the bottom of the pane, with
            // exactly one line selected and the wanted option listed with it.
            guard let dialog = screen.dialog(pattern), let selection = dialog.selection, dialog.options.contains(option)
            else { return .unrecognised }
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
