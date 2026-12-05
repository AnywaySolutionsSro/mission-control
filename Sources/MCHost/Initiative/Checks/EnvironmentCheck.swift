import CryptoKit
import Foundation
import MCProtocol

/// Environment problems (spec §17.1): each problem the host's own check-up of the agents'
/// setup finds (`AgentSetupCheck`, the doctor's `agent_setup`), and each MCP server a session
/// reports as needing sign-in or failed, is one `.environment` item. Its action opens the
/// Doctor with a prompt the host wrote for that kind of problem: no text of a config or a
/// server name ever reaches the prompt. The problem's own text (already redacted by the
/// check-up) is only the item's detail.
///
/// Items are the Studio's (`projectPath` nil) or a project's. A suggestion's id is
/// `kind:subject` and global, so a project's subject holds a digest of its path: dismissing
/// an item in one project never hides another project's.
enum EnvironmentCheck {
    /// How often the loop runs the check-up.
    static let interval: TimeInterval = 6 * 3600
    /// At most this many listed projects are read in one run.
    static let maxProjects = 64
    /// At most this many sessions of a project are asked for their MCP servers, and at most
    /// `maxServers` servers of each are read.
    static let maxSessions = 64
    /// At most this many MCP items per project (or for the Studio).
    static let maxServers = 64
    /// At most this many server entries are examined in one call (and for the Studio in all).
    static let maxExamined = 512
    /// The bytes of a problem's text kept in the detail.
    static let maxProblemBytes = 600

    static let titles: [String: String] = [
        AgentSetupCheck.hookFileMissing: "A hook names a file that does not exist",
        AgentSetupCheck.hookNotExecutable: "A hook's script is not executable",
        ConfigValidity.unknownHookEvent: "A hook uses an event Octopod does not know",
        ConfigValidity.invalidJSON: "An agent config file is not valid JSON",
        ConfigValidity.invalidConfig: "An agent config file has a setting of the wrong shape",
        AgentSetupCheck.sameKey: "A Claude setting is set for you and for the project",
    ]
    static let problemPrompts: [String: String] = [
        AgentSetupCheck.hookFileMissing: doctorPrompt("a hook that names a file that does not exist"),
        AgentSetupCheck.hookNotExecutable: doctorPrompt("a hook whose script is not executable"),
        ConfigValidity.unknownHookEvent: doctorPrompt("a hook with an event Octopod does not know"),
        ConfigValidity.invalidJSON: doctorPrompt("an agent config file that is not valid JSON"),
        ConfigValidity.invalidConfig: doctorPrompt("an agent config file with a setting of the wrong shape"),
        AgentSetupCheck.sameKey: doctorPrompt("a Claude setting that is set both for me and for the project"),
    ]
    static let otherTitle = "The agents' setup has a problem"
    static let otherPrompt = doctorPrompt("a problem with the agents' setup")
    static let needsAuthPrompt =
        "Octopod's check-up found an MCP server that needs sign-in. Run agent_setup, find which one, and tell me how to sign it in."
    static let failedPrompt =
        "Octopod's check-up found an MCP server that failed. Run agent_setup and mcp_config, find out why, and tell me how to fix it."

    private static func doctorPrompt(_ problem: String) -> String {
        "Octopod's check-up found \(problem). Run agent_setup, find it, and tell me how to fix it."
    }

    /// The items for one check-up and the MCP servers of the sessions it covers, for
    /// `projectPath` (exactly as the host lists it) or the Studio.
    static func facts(_ report: AgentSetupReport, mcp: [McpServerInfo], projectPath: String? = nil) -> [SuggestionFact] {
        factsCounting(report, mcp: mcp, projectPath: projectPath).facts
    }

    /// `facts`, and how many servers were dropped because their name is empty or withheld.
    static func factsCounting(
        _ report: AgentSetupReport, mcp: [McpServerInfo], projectPath: String? = nil
    ) -> (facts: [SuggestionFact], dropped: Int) {
        let scope = projectPath.map { "p" + digest($0) } ?? "studio"
        let problems = report.problems.map { problemFact($0, scope: scope, projectPath: projectPath) }
        let servers = serverFacts(mcp, scope: scope, projectPath: projectPath)
        return (problems + servers.facts, servers.dropped)
    }

    // MARK: - Problems

    private static func problemFact(_ problem: AgentSetupReport.Problem, scope: String, projectPath: String?) -> SuggestionFact {
        let known = titles[problem.code] != nil
        let code = known ? problem.code : "other"
        let text = ConfigRedactor.hideTokens(SupervisorText.line(problem.text, maxBytes: maxProblemBytes))
        let quiet = [ConfigValidity.unknownHookEvent, AgentSetupCheck.sameKey].contains(code)
        return SuggestionFact(
            kind: .environment, subject: "\(scope):\(code):\(digest(problem.code + "\n" + problem.text))", projectPath: projectPath,
            title: titles[code] ?? otherTitle, detail: text + ". The Doctor can look into it.",
            urgency: quiet ? .info : .soon, facts: code, action: .openDoctor(prompt: problemPrompts[code] ?? otherPrompt))
    }

    // MARK: - MCP servers

    private static func serverFacts(
        _ mcp: [McpServerInfo], scope: String, projectPath: String?
    ) -> (facts: [SuggestionFact], dropped: Int) {
        var facts: [SuggestionFact] = []
        var seen = Set<String>()
        var dropped = 0
        for server in mcp.prefix(maxExamined) where facts.count < maxServers {
            guard let words = stateWords(server.state) else { continue }
            guard let name = shownName(server.name) else {
                dropped += 1
                continue
            }
            let subject = "\(scope):mcp-\(server.state.rawValue):\(digest(server.name))"
            guard seen.insert(subject).inserted else { continue }
            facts.append(SuggestionFact(
                kind: .environment, subject: subject, projectPath: projectPath, title: "MCP server \(name) \(words.title)",
                detail: "A session reports that the MCP server \(name) \(words.detail). The Doctor can look into it.",
                urgency: .soon, facts: server.state.rawValue, action: .openDoctor(prompt: words.prompt)))
        }
        return (facts, dropped)
    }

    private static func stateWords(_ state: McpServerInfo.State) -> (title: String, detail: String, prompt: String)? {
        switch state {
        case .needsAuth: ("needs sign-in", "needs sign-in", needsAuthPrompt)
        case .failed: ("failed", "failed to start or connect", failedPrompt)
        case .connected, .pending, .disabled, .unknown: nil
        }
    }

    /// The name as the doctor shows it (bare when plain, else quoted); nil when it is empty
    /// or withheld.
    private static func shownName(_ raw: String) -> String? {
        let shown = DoctorReadTools.shownName(raw)
        guard shown != SessionReadTools.withheld else { return nil }
        let blank = SupervisorText.line(raw, maxBytes: DoctorReadTools.maxPlainBytes).trimmingCharacters(in: .whitespaces).isEmpty
        return blank ? nil : shown
    }

    /// The first 16 hex digits of the SHA-256 of `text`: a fixed-size part of a subject.
    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Where the environment check looks: the user's home folder (the doctor's root), the
/// projects the host lists and the sessions it stores. `none` reads nothing.
struct EnvironmentSources: Sendable {
    var home: String
    var projects: @Sendable () async -> [ProjectInfo]?
    var sessions: @Sendable () async -> [SessionInfo]?

    static let none = EnvironmentSources(home: "", projects: { [] }, sessions: { [] })

    /// The app's sources: the sessions are those `store` holds; nil when it cannot be read.
    static func stored(home: String, projects: @escaping @Sendable () async -> [ProjectInfo]?, store: Store) -> EnvironmentSources {
        EnvironmentSources(home: home, projects: projects, sessions: { try? store.sessions() })
    }
}

/// The environment check as the loop runs it: the check-up of the Studio (no project), then
/// of each listed project, with the MCP servers its running sessions report. It runs at every
/// launch (`runsAtStart`) and every 6 hours, at quiet moments like the package checks.
///
/// - A project's problem that the Studio's check-up also finds is the Studio's item only.
/// - A live MCP server is the project's item only when the project's own files (its
///   `.mcp.json`, or its entry in `~/.claude.json`) name it; any other (the user's servers,
///   plugins, connectors) is the Studio's, once.
/// - Sessions are matched to projects by resolved path, so two spellings of one folder match;
///   the items carry the path exactly as the host lists the project.
///
/// Nothing here runs a process or a hook. Without a home folder there is nothing to check
/// (`notInstalled`); a project or session list that cannot be read fails the run.
struct EnvironmentInitiative: InitiativeCheck {
    let sources: EnvironmentSources
    let agents: @Sendable () async -> [AgentStatus]
    let sessionState: @Sendable (_ sessionId: String) async -> SupervisorSessionState?

    var id: String { "environment" }
    var kinds: [Suggestion.Kind] { [.environment] }
    var interval: TimeInterval { EnvironmentCheck.interval }
    var runsAtStart: Bool { true }

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        guard let studio = AgentConfigRoots.resolved(home: sources.home, project: nil) else { return .notInstalled }
        guard let projects = await sources.projects() else { return .failed("the projects could not be listed") }
        guard let sessions = await sources.sessions() else { return .failed("the sessions could not be read") }
        let agents = await agents()
        let base = AgentSetupCheck.run(roots: studio, agents: agents)
        let studioProblems = Set(base.problems.map(Self.key))
        let running = Self.byResolvedPath(sessions.filter(\.isRunning))
        var facts: [SuggestionFact] = []
        var studioServers: [McpServerInfo] = []
        var dropped = 0
        for (project, roots, real) in Self.listed(projects, home: sources.home) {
            let report = AgentSetupCheck.run(roots: roots, agents: agents)
            let own = AgentSetupReport(lines: [], problems: report.problems.filter { !studioProblems.contains(Self.key($0)) })
            let live = await servers(of: running[real] ?? [])
            let named = Self.projectServerNames(roots)
            let found = EnvironmentCheck.factsCounting(own, mcp: live.filter { named.contains($0.name) }, projectPath: project.path)
            facts += found.facts
            dropped += found.dropped
            studioServers += live.filter { !named.contains($0.name) }.prefix(EnvironmentCheck.maxExamined - studioServers.count)
        }
        let machine = EnvironmentCheck.factsCounting(base, mcp: studioServers)
        return .facts(machine.facts + facts, skipped: dropped + machine.dropped)
    }

    private static func key(_ problem: AgentSetupReport.Problem) -> String {
        problem.code + "\n" + problem.text
    }

    /// The listed projects that resolve, each folder once, at most `maxProjects`, with their
    /// roots and their resolved folder.
    private static func listed(_ projects: [ProjectInfo], home: String) -> [(ProjectInfo, AgentConfigRoots, String)] {
        var seen = Set<String>()
        var listed: [(ProjectInfo, AgentConfigRoots, String)] = []
        for project in projects where listed.count < EnvironmentCheck.maxProjects {
            guard let roots = AgentConfigRoots.resolved(home: home, project: project.path), let real = roots.project,
                  seen.insert(real).inserted
            else { continue }
            listed.append((project, roots, real))
        }
        return listed
    }

    /// Sessions by the resolved path of their project; a path that does not resolve is left out.
    private static func byResolvedPath(_ sessions: [SessionInfo]) -> [String: [SessionInfo]] {
        var resolved: [String: String?] = [:]
        var grouped: [String: [SessionInfo]] = [:]
        for session in sessions {
            if resolved[session.projectPath] == nil { resolved[session.projectPath] = ProjectFiles.realPath(session.projectPath) }
            guard case let real?? = resolved[session.projectPath] else { continue }
            grouped[real, default: []].append(session)
        }
        return grouped
    }

    /// The MCP servers the project's own files name: its `.mcp.json` and its entry in
    /// `~/.claude.json`.
    private static func projectServerNames(_ roots: AgentConfigRoots) -> Set<String> {
        let own: Set<String> = [ConfigTarget.projectMcp.rawValue, "claude-local"]
        return Set(McpCatalog.snapshot(roots: roots).servers.filter { own.contains($0.source) }.map(\.name))
    }

    /// The MCP servers the sessions report, as the engine holds them: at most `maxSessions`
    /// sessions and `maxServers` servers of each.
    private func servers(of sessions: [SessionInfo]) async -> [McpServerInfo] {
        var servers: [McpServerInfo] = []
        for session in sessions.prefix(EnvironmentCheck.maxSessions) {
            servers += (await sessionState(session.id)?.mcp ?? []).prefix(EnvironmentCheck.maxServers)
        }
        return servers
    }
}

private extension SessionInfo {
    /// Working, waiting or idle: a finished session's servers are only its last known state.
    var isRunning: Bool {
        [.working, .waitingOnMe, .idle].contains(status)
    }
}
