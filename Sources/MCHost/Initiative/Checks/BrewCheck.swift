import Foundation
import MCProtocol

/// Outdated Homebrew formulae and casks (spec §17.1): `brew outdated --json=v2`, daily.
///
/// A formula gets an **Update** that runs `brew upgrade --formula <name>`. A cask only shows
/// the command to copy (ruling R36): a cask may ask for an administrator password.
struct BrewCheck: InitiativeCheck {
    static let arguments = ["outdated", "--json=v2"]
    /// Left out: the agent inventory reports Claude Code and Codex, and a Codex beyond the
    /// supported minor must be a warning, never a nudge (ruling R37).
    static let agentCLIs: Set<String> = ["codex", "claude-code"]

    let id = "brew"
    let kinds: [Suggestion.Kind] = [.brewFormula, .brewCask]
    let interval = CheckLimits.daily

    /// The one command an update of formula `name` runs, after `brew`.
    static func upgrade(_ name: String) -> [String] { ["upgrade", "--formula", name] }

    /// The command a cask's card shows for the user to run themselves.
    static func upgradeCask(_ name: String) -> [String] { ["brew", "upgrade", "--cask", name] }

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        await PackageCheckRun.run("brew", label: "brew", Self.arguments, runner: runner, tools: tools) { json, brew in
            Self.parse(json, brew: brew)
        }
    }

    static func parse(_ json: Any, brew: URL) -> CheckResult {
        guard let root = json as? [String: Any],
              let formulae = (root["formulae"] ?? [Any]()) as? [Any],
              let casks = (root["casks"] ?? [Any]()) as? [Any]
        else { return PackageCheckRun.unexpectedShape("brew") }
        let formulaEntries = formulae.map { entry($0) { package in
            package.fact(.brewFormula, source: "Homebrew",
                         action: .runUpdate(command: [brew.path] + upgrade(package.name)))
        } }
        let caskEntries = casks.map { entry($0) { package in
            package.fact(.brewCask, source: "Homebrew cask", action: .copyCommand(upgradeCask(package.name)))
        } }
        return .tally(formulaEntries + caskEntries)
    }

    /// One formula or cask. A pinned formula is left out: `brew upgrade` would not touch it.
    private static func entry(_ value: Any, fact: (OutdatedPackage) -> SuggestionFact) -> PackageEntry {
        guard let object = value as? [String: Any] else { return .hostile }
        if object["pinned"] as? Bool == true { return .ignored }
        // Newer brew lists the installed versions; older brew gives one string for a cask.
        let installed = (object["installed_versions"] as? [Any])?.last ?? object["installed_versions"]
        let package = OutdatedPackage(
            name: object["name"], installed: installed, target: object["current_version"], allowsTap: true)
        return .of(package, excluding: agentCLIs, fact: fact)
    }
}
