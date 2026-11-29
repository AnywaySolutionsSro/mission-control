import Foundation
import MCProtocol

/// Outdated global npm packages (spec §17.1): `npm outdated -g --json`, daily. An **Update**
/// runs `npm install -g <name>@<version>`. npm exits 1 when something is outdated.
struct NpmCheck: InitiativeCheck {
    static let arguments = ["outdated", "-g", "--json"]
    /// Left out: the agent inventory reports Claude Code and Codex, and a Codex beyond the
    /// supported minor must be a warning, never a nudge (ruling R37).
    static let agentCLIs: Set<String> = ["@anthropic-ai/claude-code", "@openai/codex"]

    let id = "npm"
    let kinds: [Suggestion.Kind] = [.npmGlobal]
    let interval = CheckLimits.daily

    /// The one command an update runs, after `npm`.
    static func install(_ name: String, _ version: String) -> [String] { ["install", "-g", "\(name)@\(version)"] }

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        await PackageCheckRun.run("npm", label: "npm", Self.arguments, accepting: [0, 1], runner: runner, tools: tools) {
            json, npm in
            Self.parseNode(json, label: "npm") { package in
                package.fact(.npmGlobal, source: "npm", action: .runUpdate(command: [npm.path] + Self.install(package.name, package.target)))
            }
        }
    }

    /// The shape npm and pnpm share: an object of package name to `current` and `latest`,
    /// in name order. npm's own error report (`"error": {"code": …}`) fails the run.
    static func parseNode(_ json: Any, label: String, fact: (OutdatedPackage) -> SuggestionFact) -> CheckResult {
        guard let root = json as? [String: Any] else { return PackageCheckRun.unexpectedShape(label) }
        if let error = root["error"] as? [String: Any], error["current"] == nil { return .failed("\(label) reported an error") }
        let entries = root.sorted { $0.key < $1.key }.map { name, value in
            let object = value as? [String: Any]
            let package = OutdatedPackage(name: name, installed: object?["current"], target: object?["latest"])
            return PackageEntry.of(package, excluding: agentCLIs, fact: fact)
        }
        return .tally(entries)
    }
}
