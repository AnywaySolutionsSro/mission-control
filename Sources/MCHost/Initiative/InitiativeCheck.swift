import Foundation
import MCProtocol

/// One deterministic initiative check (spec §17.1): it runs one fixed, read-only command and
/// turns the validated output into facts. A check never installs, upgrades or writes.
protocol InitiativeCheck: Sendable {
    /// The id the schedule keys the check by, e.g. `"brew"`.
    var id: String { get }
    /// The kinds of suggestion the check reports; the service replaces those kinds' items.
    var kinds: [Suggestion.Kind] { get }
    /// How often the check runs.
    var interval: TimeInterval { get }
    /// True when the check runs once at every launch, whatever its last run (spec §17.1:
    /// the environment check runs "every 6 h and at app start").
    var runsAtStart: Bool { get }

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult
}

extension InitiativeCheck {
    var runsAtStart: Bool { false }
}

/// What one run of a check found.
enum CheckResult: Equatable, Sendable {
    /// The facts, and how many entries failed validation and were dropped.
    case facts([SuggestionFact], skipped: Int)
    /// The tool is at none of its candidate paths: the check is skipped silently.
    case notInstalled
    /// The run failed; the text, written by the host and holding no tool output, is logged.
    case failed(String)
    /// What the check reads is not there yet (the agent inventory before its first probe):
    /// the run is not recorded and the store is not touched, so the check stays due.
    case notReady
}

/// The limits a check's runner is built with (spec §17.1).
enum CheckLimits {
    static let timeout: Duration = .seconds(60)
    static let outputLimit = 1 << 20
    /// More entries than this in one run fail it: no real machine has that many outdated.
    static let maxEntries = 2_000
    static let daily: TimeInterval = 24 * 3600
}
