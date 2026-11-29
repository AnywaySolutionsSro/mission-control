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

    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult
}

/// What one run of a check found.
enum CheckResult: Equatable, Sendable {
    /// The facts, and how many entries failed validation and were dropped.
    case facts([SuggestionFact], skipped: Int)
    /// The tool is at none of its candidate paths: the check is skipped silently.
    case notInstalled
    /// The run failed; the text, written by the host and holding no tool output, is logged.
    case failed(String)
}

/// The limits a check's runner is built with (spec §17.1).
enum CheckLimits {
    static let timeout: Duration = .seconds(60)
    static let outputLimit = 1 << 20
    static let daily: TimeInterval = 24 * 3600
}

/// One outdated package whose name and both versions passed their patterns.
struct OutdatedPackage: Equatable, Sendable {
    let name: String
    let installed: String
    let target: String

    /// Validates untrusted values from the tool's JSON; nil when any of them fails.
    init?(name: Any?, installed: Any?, target: Any?, allowsTap: Bool = false) {
        guard let name = (name as? String).flatMap({ PackageName.parse($0, allowsTap: allowsTap) }),
              let installed = (installed as? String).flatMap(PackageVersion.parse),
              let target = (target as? String).flatMap(PackageVersion.parse)
        else { return nil }
        self.name = name
        self.installed = installed
        self.target = target
    }

    /// The suggestion for updating this package, built only from validated values.
    func fact(_ kind: Suggestion.Kind, source: String, action: Suggestion.Action) -> SuggestionFact {
        SuggestionFact(
            kind: kind, subject: name, projectPath: nil, title: "Update \(name)",
            detail: "\(installed) → \(target) (\(source))", urgency: .info,
            facts: "\(installed)->\(target)", action: action)
    }
}

/// What a check makes of one entry of its tool's output.
enum PackageEntry {
    case fact(SuggestionFact)
    /// Valid but not suggested: up to date, pinned, or an agent CLI the inventory reports.
    case ignored
    /// Failed validation: dropped and counted.
    case hostile

    /// The entry for `package` (nil when it failed validation), leaving out `excluded` names
    /// and packages already at their target.
    static func of(_ package: OutdatedPackage?, excluding excluded: Set<String>,
                   fact: (OutdatedPackage) -> SuggestionFact) -> PackageEntry {
        guard let package else { return .hostile }
        if excluded.contains(package.name) || package.installed == package.target { return .ignored }
        return .fact(fact(package))
    }
}

extension CheckResult {
    /// The facts of `entries`, in order, with the hostile ones counted.
    static func tally(_ entries: [PackageEntry]) -> CheckResult {
        var facts: [SuggestionFact] = []
        var skipped = 0
        for entry in entries {
            switch entry {
            case .fact(let fact): facts.append(fact)
            case .ignored: break
            case .hostile: skipped += 1
            }
        }
        return .facts(facts, skipped: skipped)
    }
}

/// The shared run of a package check: locate the tool, run its fixed arguments, accept only
/// the expected exit statuses and at most `CheckLimits.outputLimit` bytes of JSON.
enum PackageCheckRun {
    static func run(
        _ tool: String, label: String, _ args: [String], accepting statuses: Set<Int32> = [0],
        runner: any ProcessRunning, tools: ToolLocator, parse: (Any, URL) -> CheckResult
    ) async -> CheckResult {
        guard let executable = tools.locate(tool) else { return .notInstalled }
        let output: ProcessResult
        do {
            output = try await runner.run(executable, args, stdin: nil)
        } catch ProcessRunnerError.timedOut {
            return .failed("\(label) timed out")
        } catch ProcessRunnerError.outputTooLarge {
            return .failed("\(label) printed more than 1 MiB")
        } catch {
            return .failed("\(label) could not run")
        }
        guard statuses.contains(output.status) else { return .failed("\(label) exited with status \(output.status)") }
        guard output.stdout.count <= CheckLimits.outputLimit else { return .failed("\(label) printed more than 1 MiB") }
        // Nothing outdated: some tools print nothing at all.
        if output.stdout.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return .facts([], skipped: 0) }
        // Text before the JSON (a warning on stdout) fails the whole run: no guessing.
        guard let json = try? JSONSerialization.jsonObject(with: output.stdout) else {
            return .failed("\(label) printed something that is not JSON")
        }
        return parse(json, executable)
    }

    static func unexpectedShape(_ label: String) -> CheckResult { .failed("\(label) printed an unexpected shape") }
}
