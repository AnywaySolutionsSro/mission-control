import Foundation

/// Claude Code's input box: the rows between the last two horizontal rules on the pane, the
/// first one starting with the `❯` prompt.
///
/// An interrupt before Claude answered puts the prompt back into the box (Claude Code
/// 2.1.332, live check V3), and the next message typed would be appended to it: one user
/// record holding both. The interrupt check clears the box (`clear`) once Claude is back at
/// its prompt. The prompt itself is not lost: its user record is already in the transcript,
/// so the conversation shows it.
enum ClaudeInputBox {
    struct Contents: Equatable {
        /// The rows' text without the prompt marker and indentation, joined by newlines.
        let text: String
        /// How many rows of the pane the box's text takes.
        let rows: Int
    }

    /// Rounds of `Ctrl-U` at most: a box that keeps changing is left after this many.
    static let maxRounds = 10
    /// Between a round's keys and the next look at the pane.
    static let settle: Duration = .milliseconds(250)
    /// A rule is at least this many `─` (Claude draws them the pane's full width).
    private static let minRuleLength = 3
    private static let prompt: Character = "❯"

    /// What the box holds; nil when the pane shows no input box.
    static func read(_ screen: String) -> Contents? {
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false)
        let rules = lines.indices.filter { isRule(lines[$0]) }
        guard rules.count >= 2 else { return nil }
        let (top, bottom) = (rules[rules.count - 2], rules[rules.count - 1])
        let rows = lines[(top + 1)..<bottom]
        guard let first = rows.first, first.first == prompt else { return nil }
        let text = ([first.dropFirst()] + rows.dropFirst())
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Contents(text: text, rows: rows.count)
    }

    /// Empties the box with `Ctrl-U` (it deletes one row back to its start, then joins the
    /// row above): two per row, then a fresh look, for at most `maxRounds` rounds. Nothing is
    /// pressed unless Claude sits at its prompt (`IdlePrompt`), so a key never lands on a
    /// dialog. Stops when the box is empty or did not change (a suggestion Claude draws
    /// there looks like text and stays). True when any key was pressed.
    static func clear(keyboard: PaneKeyboard) async throws -> Bool {
        var previous: String?
        var pressed = false
        for _ in 0..<maxRounds {
            let screen = try await keyboard.screen()
            guard IdlePrompt.isShowing(screen, agent: .claude), let box = read(screen), !box.text.isEmpty,
                  box.text != previous
            else { break }
            previous = box.text
            try await keyboard.press(Array(repeating: .ctrlU, count: box.rows * 2))
            pressed = true
            try await keyboard.pause(settle)
        }
        return pressed
    }

    private static func isRule(_ line: Substring) -> Bool {
        line.count >= minRuleLength && line.allSatisfy { $0 == "─" }
    }
}
