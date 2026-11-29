import Foundation

/// The loops of spec §8a.6, by the name the spec's table gives each, with the chords the
/// table allows Octopod. `specRows` reads the table from the spec itself, so a loop added
/// there without a test here fails `KeystrokeLoopTests.everyLoopOfTheSpecHasATest`.
enum EfficiencyLoop: String, CaseIterable, Sendable {
    case reply = "Reply in the open session"
    case replyWhileWorking = "Reply while the agent works"
    case approve = "Approve"
    case approveForSession = "Approve for the session"
    case denyWithNote = "Deny with a note"
    case answerQuestion = "Answer a one-question prompt"
    case interrupt = "Interrupt"
    case cycleMode = "Cycle the mode"
    case slashCommand = "Run a slash command by prefix"
    case mention = "Mention a file by prefix"
    case recall = "Recall the last prompt and resend"
    case nextSession = "Switch to the next session"
    case jumpAndApprove = "Jump to the session that needs me, and approve"
    case startSession = "Start a session in the current project"
    case terminal = "Open in a terminal (idle) / return"
    case rewind = "Rewind to the previous user message"

    /// The chords the spec's Octopod column allows: the first number of the cell, so
    /// "1 / 1 (⌘T)" allows one chord each way.
    var allowed: Int {
        EfficiencyLoops.table[rawValue] ?? 0
    }
}

enum EfficiencyLoops {
    /// The spec, from this file's place in the repository.
    static let spec = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/superpowers/specs/2026-11-29-structured-sessions-design.md")

    /// The loop names of the table in §8a.6, in the spec's order.
    static var specRows: [String] {
        rows.map(\.loop)
    }

    /// Each loop's allowed chords, by its name.
    static let table: [String: Int] = Dictionary(rows.map { ($0.loop, $0.chords) }, uniquingKeysWith: { first, _ in first })

    /// The rows of the table under "### 8a.6", read from the spec: the header and the rule
    /// are skipped, and the table ends at the first line that is not a row.
    static let rows: [(loop: String, chords: Int)] = {
        guard let text = try? String(contentsOf: spec, encoding: .utf8),
              let section = text.range(of: "### 8a.6") else { return [] }
        let lines = text[section.upperBound...].split(separator: "\n", omittingEmptySubsequences: false)
        let table = lines.drop { !$0.hasPrefix("|") }.prefix { $0.hasPrefix("|") }
        return table.dropFirst(2).compactMap { line in
            let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count >= 2, let count = Int(cells[1].prefix { $0.isNumber }) else { return nil }
            return (cells[0], count)
        }
    }()
}
