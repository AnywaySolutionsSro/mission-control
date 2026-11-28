import Foundation

/// Changes a Claude Code session's effort for this session only (research lifecycle.md
/// §6.1, §7.5): `/effort` + Enter opens the slider, ←/→ moves it, `s` applies it to this
/// session. Typing `/effort <level>` is never used: it saves the level as the user's
/// default. Every step is checked on the screen; on anything unexpected the slider is
/// closed with Escape and the caller falls back to a restart with `--effort`.
enum ClaudeEffortSlider {
    /// The slider's levels, left to right (`ultracode` is launch-only).
    static let levels = ["low", "medium", "high", "xhigh", "max"]

    /// The level in the footer (`◐ medium · /effort`).
    static func currentLevel(in screen: String) -> String? {
        guard let match = screen.firstMatch(of: /(low|medium|high|xhigh|max) · \/effort/) else { return nil }
        return String(match.1)
    }

    /// The slider is open: its title is on the screen and the footer is not.
    static func isOpen(_ screen: String) -> Bool {
        screen.contains("ffort") && currentLevel(in: screen) == nil
    }

    /// True when the footer shows `target` afterwards; false when the screen could not be
    /// read or did not look as expected (nothing was saved in that case).
    static func apply(_ target: String, keyboard: PaneKeyboard, settle: Duration) async throws -> Bool {
        let first = try await keyboard.screen()
        // Nothing is typed unless Claude sits at its prompt (`IdlePrompt`).
        guard IdlePrompt.isShowing(first, agent: .claude), let goal = levels.firstIndex(of: target),
              let current = currentLevel(in: first), let start = levels.firstIndex(of: current)
        else { return false }
        if goal == start { return true }
        try await keyboard.type("/effort")
        try await keyboard.pause(settle)
        try await keyboard.press(.enter)
        try await keyboard.pause(settle)
        guard isOpen(try await keyboard.screen()) else {
            try await keyboard.press(.escape)
            return false
        }
        for _ in 0..<abs(goal - start) {
            try await keyboard.press(goal > start ? .right : .left)
        }
        try await keyboard.type("s")
        try await keyboard.pause(settle)
        guard currentLevel(in: try await keyboard.screen()) == target else {
            try await keyboard.press(.escape)
            return false
        }
        return true
    }
}
