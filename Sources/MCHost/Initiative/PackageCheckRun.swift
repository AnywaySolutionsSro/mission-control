import Foundation
import MCProtocol

/// One outdated package whose name and both versions passed their patterns.
struct OutdatedPackage: Equatable, Sendable {
    let name: String
    let installed: String
    let target: String

    /// Validates untrusted values from the tool's JSON; nil when any of them fails. A cask's
    /// versions may hold `,` (`allowsComma`); they are only shown.
    init?(name: Any?, installed: Any?, target: Any?, manager: PackageName.Manager, allowsComma: Bool = false) {
        func version(_ value: Any?) -> String? { (value as? String).flatMap { PackageVersion.parse($0, allowsComma: allowsComma) } }
        guard let name = (name as? String).flatMap({ PackageName.parse($0, for: manager) }),
              let installed = version(installed), let target = version(target)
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

    /// The agent CLIs, by the last part of their name: the agent inventory reports Claude Code
    /// and Codex, and a Codex beyond the supported minor must be a warning, never a nudge
    /// (ruling R37). So `@openai/codex`, `openai/tap/codex` and `codex@0.172` are all left out.
    static let agentCLIs: Set<String> = ["codex", "claude-code"]

    static func isAgentCLI(_ name: String) -> Bool {
        let last = name[(name.lastIndex(of: "/").map { name.index(after: $0) } ?? name.startIndex)...]
        return agentCLIs.contains(String(last.prefix { $0 != "@" }))
    }

    /// The entry for `package` (nil when it failed validation), leaving out the agent CLIs and
    /// packages already at their target.
    static func of(_ package: OutdatedPackage?, fact: (OutdatedPackage) -> SuggestionFact) -> PackageEntry {
        guard let package else { return .hostile }
        if isAgentCLI(package.name) || package.installed == package.target { return .ignored }
        return .fact(fact(package))
    }
}

extension CheckResult {
    /// The facts of `values`, in order, with the hostile ones counted. More than
    /// `CheckLimits.maxEntries` values fail the run before any is validated.
    static func tally<T>(_ values: [T], label: String, entry: (T) -> PackageEntry) -> CheckResult {
        guard values.count <= CheckLimits.maxEntries else { return .failed("\(label) printed too many entries") }
        var facts: [SuggestionFact] = []
        var skipped = 0
        for value in values {
            switch entry(value) {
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
            return tooLarge(label)
        } catch {
            return .failed("\(label) could not run")
        }
        let exited = CheckResult.failed("\(label) exited with status \(output.status)")
        guard statuses.contains(output.status) else { return exited }
        guard output.stdout.count <= CheckLimits.outputLimit else { return tooLarge(label) }
        // Nothing outdated: some tools print nothing at all. Only a clean exit says so; npm's
        // "outdated" status 1 with no output is a failure.
        if output.stdout.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) {
            return output.status == 0 ? .facts([], skipped: 0) : exited
        }
        // Text before the JSON (a warning on stdout) fails the whole run: no guessing.
        guard let json = try? JSONSerialization.jsonObject(with: output.stdout) else {
            return .failed("\(label) printed something that is not JSON")
        }
        return parse(json, executable)
    }

    static func tooLarge(_ label: String) -> CheckResult {
        .failed("\(label) printed more than \(CheckLimits.outputLimit) bytes")
    }

    static func unexpectedShape(_ label: String) -> CheckResult { .failed("\(label) printed an unexpected shape") }
}
