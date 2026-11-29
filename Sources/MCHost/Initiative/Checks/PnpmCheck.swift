import Foundation
import MCProtocol

/// Outdated global pnpm packages (spec §17.1): `pnpm outdated -g --format json`, daily. An
/// **Update** runs `pnpm add -g <name>@<version>`. pnpm exits 1 when something is outdated,
/// and prints the same shape as npm.
struct PnpmCheck: InitiativeCheck {
    static let arguments = ["outdated", "-g", "--format", "json"]

    let id = "pnpm"
    let kinds: [Suggestion.Kind] = [.pnpmGlobal]
    let interval = CheckLimits.daily

    /// The one command an update runs, after `pnpm`.
    static func add(_ name: String, _ version: String) -> [String] { ["add", "-g", "\(name)@\(version)"] }

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        await PackageCheckRun.run("pnpm", label: "pnpm", Self.arguments, accepting: [0, 1], runner: runner, tools: tools) {
            json, pnpm in
            NpmCheck.parseNode(json, label: "pnpm") { package in
                package.fact(.pnpmGlobal, source: "pnpm", action: .runUpdate(command: [pnpm.path] + Self.add(package.name, package.target)))
            }
        }
    }
}
