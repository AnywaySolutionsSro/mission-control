import Foundation

/// Changes a Claude Code session's effort for this session only (research lifecycle.md
/// §6.1, §7.5): `/effort` + Enter opens the slider, ←/→ moves it, `s` applies it to this
/// session. Typing `/effort <level>` is never used: it saves the level as the user's
/// default. Every step is checked on the screen; on anything unexpected the slider is
/// closed with Escape and the caller falls back to a restart with `--effort`.
///
/// Claude Code 2.1.332 shows the effort footer (`◐ medium · /effort`) only until the first
/// turn, so the start level is read from the open slider (its `▲` marker over the level
/// labels) and success from the line it prints, `Set effort level to <level> (this session
/// only)` (live check V3, W4-LIVE B2). The footer still serves where it is shown.
enum ClaudeEffortSlider {
    /// The slider's levels, left to right (`ultracode` is launch-only).
    static let levels = ["low", "medium", "high", "xhigh", "max"]
    /// The slider's position marker, on the track above the level labels.
    static let marker: Character = "▲"

    /// The level in the footer (`◐ medium · /effort`).
    static func currentLevel(in screen: String) -> String? {
        guard let match = screen.firstMatch(of: /(low|medium|high|xhigh|max) · \/effort/) else { return nil }
        return String(match.1)
    }

    /// The slider is open: its title is on the screen and the footer is not.
    static func isOpen(_ screen: String) -> Bool {
        screen.contains("ffort") && currentLevel(in: screen) == nil
    }

    /// The level under the open slider's marker: the label (on the line right below the
    /// marker's line, which names every level) whose middle is closest to the marker's
    /// column. `nil` when no such pair of lines is on the screen.
    static func sliderLevel(in screen: String) -> String? {
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false)
        guard let row = lines.lastIndex(where: { $0.contains(marker) }), row + 1 < lines.count,
              let column = lines[row].firstIndex(of: marker).map({ lines[row].distance(from: lines[row].startIndex, to: $0) })
        else { return nil }
        let labels = labelColumns(in: lines[row + 1])
        guard Set(labels.map(\.level)) == Set(levels) else { return nil }
        return labels.min { abs($0.middle - column) < abs($1.middle - column) }?.level
    }

    /// Each level word on `line` with the column of its middle character.
    private static func labelColumns(in line: Substring) -> [(level: String, middle: Int)] {
        var found: [(level: String, middle: Int)] = []
        var column = 0
        for word in line.split(separator: " ", omittingEmptySubsequences: false) {
            if levels.contains(String(word)) {
                found.append((String(word), column + (word.count - 1) / 2))
            }
            column += word.count + 1
        }
        return found
    }

    /// True when the screen says `target` now holds for this session: the latest
    /// `Set effort level to …` line names it as "this session only", or, with no such line
    /// on the screen, the footer shows it.
    static func confirms(_ target: String, in screen: String) -> Bool {
        let pattern = /Set effort level to (low|medium|high|xhigh|max)(\s+\(this\s+session\s+only\))?/
        guard let last = screen.matches(of: pattern).last else { return currentLevel(in: screen) == target }
        return last.1 == target && last.2 != nil
    }

    /// True when the slider set `target` for this session; false when the screen could not
    /// be read or did not look as expected (nothing was saved in that case).
    static func apply(_ target: String, keyboard: PaneKeyboard, settle: Duration) async throws -> Bool {
        let first = try await keyboard.screen()
        // Nothing is typed unless Claude sits at its prompt (`IdlePrompt`).
        guard IdlePrompt.isShowing(first, agent: .claude), let goal = levels.firstIndex(of: target) else { return false }
        let footer = currentLevel(in: first)
        if footer == target { return true }
        try await keyboard.type("/effort")
        try await keyboard.pause(settle)
        try await keyboard.press(.enter)
        try await keyboard.pause(settle)
        let opened = try await keyboard.screen()
        guard isOpen(opened), let current = sliderLevel(in: opened) ?? footer, let start = levels.firstIndex(of: current)
        else {
            try await keyboard.press(.escape)
            return false
        }
        if goal == start {
            try await keyboard.press(.escape)
            return true
        }
        for _ in 0..<abs(goal - start) {
            try await keyboard.press(goal > start ? .right : .left)
        }
        try await keyboard.type("s")
        try await keyboard.pause(settle)
        guard confirms(target, in: try await keyboard.screen()) else {
            try await keyboard.press(.escape)
            return false
        }
        return true
    }
}
