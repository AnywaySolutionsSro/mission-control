import Foundation
import MCProtocol

/// Agent CLI updates (spec §17.1), from the agent inventory the app already keeps, never from
/// a package manager. A Claude Code update, and a Codex update that stays in the one minor
/// this Octopod supports, is an `.agentUpdate` with the app's own Update (`updateAgent`). A
/// Codex outside that minor, installed or offered, is an `.agentUnsupported` warning with no
/// action: "Codex 0.180 is not supported by this Octopod".
///
/// Versions come from the inventory's probes, which read the CLIs' output: each must pass
/// `PackageVersion.parse` and hold an `N.N.N`, or the agent's item is dropped.
enum AgentCliCheck {
    /// What each item is about; the agents are machine-wide, so the subject is the agent.
    static let claudeSubject = "claude"
    static let codexSubject = "codex"

    /// The items for `agents`; only the first status of each agent is read.
    static func facts(_ agents: [AgentStatus], supportedCodexMinor: String) -> [SuggestionFact] {
        let claude = agents.first { $0.agent == .claude }.map(claudeFacts) ?? []
        let codex = agents.first { $0.agent == .codex }.map { codexFacts($0, supportedMinor: supportedCodexMinor) } ?? []
        return claude + codex
    }

    // MARK: - Claude

    private static func claudeFacts(_ status: AgentStatus) -> [SuggestionFact] {
        guard let installed = installedVersion(status), let latest = offeredVersion(status), latest.parsed > installed.parsed
        else { return [] }
        return [update(.claude, name: "Claude Code", subject: claudeSubject, from: installed.text, to: latest.text)]
    }

    // MARK: - Codex

    private static func codexFacts(_ status: AgentStatus, supportedMinor: String) -> [SuggestionFact] {
        guard let supported = minor(supportedMinor), let installed = installedVersion(status) else { return [] }
        var found: [SuggestionFact] = []
        let installedMinor = (installed.parsed.major, installed.parsed.minor)
        if installedMinor != supported {
            found.append(warning(
                minor: installed.parsed, facts: "installed \(installed.text)",
                detail: "This Mac has Codex \(installed.text); this Octopod supports Codex \(supportedMinor) only, "
                    + "so Codex sessions cannot start."))
        }
        guard let latest = offeredVersion(status), latest.parsed > installed.parsed else { return found }
        let latestMinor = (latest.parsed.major, latest.parsed.minor)
        if latestMinor == supported {
            found.append(update(.codex, name: "Codex", subject: codexSubject, from: installed.text, to: latest.text))
        } else if latestMinor > supported, found.isEmpty {
            found.append(warning(
                minor: latest.parsed, facts: "latest \(latest.text)",
                detail: "Codex \(latest.text) is available, but this Octopod supports Codex \(supportedMinor) only: "
                    + "do not update yet."))
        }
        return found
    }

    /// `"0.172"` as (major, minor); nil for anything else.
    private static func minor(_ text: String) -> (Int, Int)? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ (1...6).contains($0.count) && $0.allSatisfy { ("0"..."9").contains($0) } }),
              let major = Int(parts[0]), let minor = Int(parts[1])
        else { return nil }
        return (major, minor)
    }

    // MARK: - Items

    private static func update(_ agent: AgentKind, name: String, subject: String, from: String, to: String) -> SuggestionFact {
        SuggestionFact(
            kind: .agentUpdate, subject: subject, projectPath: nil, title: "Update \(name) \(from) → \(to)",
            detail: "\(name) \(to) is available; this Mac has \(from). Update restarts the sessions that are idle.",
            urgency: .info, facts: "\(from)->\(to)", action: .updateAgent(agent))
    }

    private static func warning(minor version: AgentVersion, facts: String, detail: String) -> SuggestionFact {
        SuggestionFact(
            kind: .agentUnsupported, subject: codexSubject, projectPath: nil,
            title: "Codex \(version.major).\(version.minor) is not supported by this Octopod", detail: detail,
            urgency: .soon, facts: facts, action: .none)
    }

    // MARK: - Versions

    private typealias Version = (text: String, parsed: AgentVersion)

    /// The installed version of an installed agent, when it passes.
    private static func installedVersion(_ status: AgentStatus) -> Version? {
        guard status.installed else { return nil }
        return checked(status.version)
    }

    /// The version an update would bring, when the inventory says one is available.
    private static func offeredVersion(_ status: AgentStatus) -> Version? {
        guard status.updateAvailable == true else { return nil }
        return checked(status.latestVersion)
    }

    private static func checked(_ text: String?) -> Version? {
        guard let text, let shown = PackageVersion.parse(text), let parsed = AgentVersion.parse(shown) else { return nil }
        return (shown, parsed)
    }
}

/// The agent CLI check as the loop runs it: it reads the inventory the app keeps (no process
/// runs). An empty inventory (before its first probe) fails the run, so the items stay.
struct AgentCliInitiative: InitiativeCheck {
    /// The inventory is read this often; it is only memory.
    static let every: TimeInterval = 3600
    var id: String { "agents" }
    var kinds: [Suggestion.Kind] { [.agentUpdate, .agentUnsupported] }
    var interval: TimeInterval { Self.every }
    let agents: @Sendable () async -> [AgentStatus]

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        let agents = await agents()
        guard !agents.isEmpty else { return .failed("the agent inventory is not known yet") }
        return .facts(AgentCliCheck.facts(agents, supportedCodexMinor: CodexVersionGate.supported), skipped: 0)
    }
}
