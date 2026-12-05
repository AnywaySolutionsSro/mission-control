import Foundation
import MCProtocol

/// Outdated pip packages in the user's site (spec §17.1):
/// `python3 -E -m pip list --user --outdated --format=json` (`PYTHON*` variables ignored), daily. An **Update** runs
/// `python3 -E -m pip install --user --upgrade <name>==<version>`.
struct PipCheck: InitiativeCheck {
    static let arguments = ["-E", "-m", "pip", "list", "--user", "--outdated", "--format=json"]

    let id = "pip"
    let kinds: [Suggestion.Kind] = [.pipUser]
    let interval = CheckLimits.daily

    /// The one command an update runs, after `python3`.
    static func upgrade(_ name: String, _ version: String) -> [String] {
        ["-E", "-m", "pip", "install", "--user", "--upgrade", "\(name)==\(version)"]
    }

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult {
        await PackageCheckRun.run("python3", label: "pip", Self.arguments, runner: runner, tools: tools) { json, python in
            Self.parse(json, python: python)
        }
    }

    static func parse(_ json: Any, python: URL) -> CheckResult {
        guard let list = json as? [Any] else { return PackageCheckRun.unexpectedShape("pip") }
        return .tally(list, label: "pip") { value in
            let object = value as? [String: Any]
            let package = OutdatedPackage(
                name: (object?["name"] as? String).map(lowercasedASCII), installed: object?["version"],
                target: object?["latest_version"], manager: .pip)
            return PackageEntry.of(package) { package in
                package.fact(.pipUser, source: "pip",
                             action: .runUpdate(command: [python.path] + upgrade(package.name, package.target)))
            }
        }
    }

    /// pip names are case-insensitive (`PyYAML` is `pyyaml`). Only ASCII letters are folded,
    /// so a look-alike such as the Kelvin sign cannot fold into a different, valid name.
    private static func lowercasedASCII(_ name: String) -> String {
        String(decoding: name.utf8.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }, as: UTF8.self)
    }
}
