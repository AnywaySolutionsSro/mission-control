import Foundation
import MCProtocol

/// Whether a pane shows its agent's main screen at rest: the only screen the host types a
/// command into (`/restart`, `/exit`, `/quit`, `/model …`, `/effort`).
///
/// The host's Enter lands on whatever the pane really shows. On a dialog nobody recognised
/// (a permission prompt a hook did not cover, an MCP consent, a trust question) it would
/// confirm the focused option. So before typing, the screen must be one this table knows
/// as "waiting for a prompt", and must show nothing that asks a question. What the input
/// line already holds cannot be told from a suggestion the TUI draws there, so it is not
/// judged.
enum IdlePrompt {
    /// Shown by both agents while a turn runs.
    static let working = "esc to interrupt"
    /// Footers of Claude Code's main screen at rest: its permission mode (2.1.332 shows
    /// `⏸ manual mode on`; Shift-Tab also reaches `auto mode on`), or the shortcut hint of
    /// older builds. A dialog replaces them.
    static let claudeFooters = [
        "manual mode on", "accept edits on", "bypass permissions on", "plan mode on", "auto mode on", "don't ask on",
        "? for shortcuts",
    ]

    static func isShowing(_ raw: String, agent: AgentKind) -> Bool {
        guard !raw.contains(working) else { return false }
        let screen = PaneScreen(raw)
        // A numbered option under the pointer is a dialog asking, whatever else is on screen.
        guard !screen.lines.contains(where: { $0.selected && $0.numbered }),
              !DialogTable.patterns.contains(where: screen.matches)
        else { return false }
        if agent == .codex {
            // The composer: the one line that starts with Codex's `›`.
            return CodexDialog.detect(in: raw) == nil && screen.lines.filter(\.selected).count == 1
        }
        // The effort footer (`◐ medium · /effort`) shows only at the prompt.
        return claudeFooters.contains(where: raw.contains) || raw.firstMatch(of: /(low|medium|high|xhigh|max) · \/effort/) != nil
    }
}
