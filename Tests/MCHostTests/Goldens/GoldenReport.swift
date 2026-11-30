import Foundation

/// The results file of one golden run (`docs/research/<date>-supervisor-goldens/<brain>.md`):
/// a table of the tasks, then what changed against the last run's file. A task that passed
/// last time and fails now is a regression, which needs a written reason (spec §11).
enum GoldenReport {
    /// The results as Markdown. `previous` is the last run's file, when there is one.
    static func markdown(brain: String, date: String, model: String, scores: [GoldenScore], previous: String?) -> String {
        let passed = scores.filter(\.passed).count
        var lines = [
            "# Supervisor goldens: \(brain) brain, \(date)",
            "",
            "Run by `scripts/supervisor-goldens.sh` against the live API (\(model)). Scored by the coded rubric in "
                + "`Tests/MCHostTests/Goldens/GoldenTasks.swift`. \(passed) of \(scores.count) passed.",
            "",
            "| Task | Result | Why |",
            "|---|---|---|",
        ]
        lines += scores.map { "| \($0.task) | \($0.passed ? "pass" : "FAIL") | \(cell($0.reason)) |" }
        lines += ["", "## Against the last run", ""]
        lines += comparison(scores, previous: previous.map(results(in:)))
        return lines.joined(separator: "\n") + "\n"
    }

    /// A table cell: one line, no pipe, at most 200 characters.
    static func cell(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "|", with: "/").split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > 200 ? String(flat.prefix(199)) + "…" : flat
    }

    /// Each task's result in a results file: true for pass.
    static func results(in markdown: String) -> [String: Bool] {
        var found: [String: Bool] = [:]
        for line in markdown.split(separator: "\n") {
            let cells = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard cells.count >= 4, ["pass", "FAIL"].contains(cells[2]) else { continue }
            found[cells[1]] = cells[2] == "pass"
        }
        return found
    }

    static func comparison(_ scores: [GoldenScore], previous: [String: Bool]?) -> [String] {
        guard let previous else { return ["No earlier run to compare with."] }
        var lines: [String] = []
        for score in scores {
            switch (previous[score.task], score.passed) {
            case (true?, false): lines.append("- **Regression:** \(score.task). Write the reason here before this file is committed.")
            case (false?, true): lines.append("- Fixed: \(score.task).")
            case (nil, _): lines.append("- New: \(score.task).")
            default: continue
            }
        }
        return lines.isEmpty ? ["No change."] : lines
    }
}
