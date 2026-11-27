import Foundation
import MCProtocol

/// The rules engine's verdict on one tool call.
public enum RuleOutcome: Equatable, Sendable {
    /// Safe to run without asking.
    case allow(rule: String)
    /// A hard rule: only an explicit user decision may allow it.
    case escalate(reason: String)
    /// No rule applies; the user decides.
    case undecided
}

/// Deterministic first-pass classification of agent tool calls.
///
/// Fail safe: anything the engine cannot model escalates or stays undecided, never allows.
public struct RuleEngine: Sendable {
    /// Longer `Bash` commands escalate without being parsed.
    public static let maxCommandLength = 16_384
    /// A command naming more escalate commands or shells in its arguments than this
    /// escalates instead of being scanned, which bounds the quadratic scan.
    static let maxScanStarts = 64

    static let readOnlyRule = "read-only-tool"
    static let editRule = "edit-in-project"
    static let editOutside = "edit outside project"
    static let invalidEditPath = "invalid edit path"
    static let editControlFile = "edit to control file"
    static let tooLong = "command too long"

    public let policy: Policy
    /// Command names worth checking when they appear as an argument (`xargs git push`).
    private let scanNames: Set<String>
    private let anywherePatterns: [CommandPattern]

    public init(policy: Policy = .default) {
        self.policy = policy
        scanNames = Set(policy.escalateCommands.compactMap { $0.argv.first?.lowercased() })
            .union(CommandNormalizer.shells)
        anywherePatterns = policy.escalateCommands.filter(\.matchesAnywhere)
    }

    public func evaluate(toolName: String, toolInput: JSONValue, projectRoot: URL) -> RuleOutcome {
        switch toolName {
        case "Read", "Glob", "Grep", "LS", "TodoWrite":
            return .allow(rule: Self.readOnlyRule)
        case "Edit", "Write", "MultiEdit":
            return evaluateEdit(path: toolInput["file_path"]?.stringValue, projectRoot: projectRoot)
        case "NotebookEdit":
            return evaluateEdit(path: toolInput["notebook_path"]?.stringValue, projectRoot: projectRoot)
        case "Bash":
            return evaluateBash(toolInput["command"]?.stringValue)
        default:
            return .undecided
        }
    }

    // MARK: - Edits

    private func evaluateEdit(path: String?, projectRoot: URL) -> RuleOutcome {
        guard projectRoot.isFileURL, let path,
              let root = PathResolver.resolve(projectRoot.path(percentEncoded: false)),
              let target = PathResolver.resolve(path) else {
            return .escalate(reason: Self.invalidEditPath)
        }
        let inside = target.count > root.count && zip(root, target).allSatisfy { Array($0.utf8) == Array($1.utf8) }
        guard inside else { return .escalate(reason: Self.editOutside) }
        guard !ControlFiles.contains(target.dropFirst(root.count)) else { return .escalate(reason: Self.editControlFile) }
        return .allow(rule: Self.editRule)
    }

    // MARK: - Bash

    private func evaluateBash(_ command: String?) -> RuleOutcome {
        let unparseable = RuleOutcome.escalate(reason: Refusal.unparseable.reason)
        guard let command else { return unparseable }
        guard command.unicodeScalars.count <= Self.maxCommandLength else { return .escalate(reason: Self.tooLong) }
        guard let segments = ShellSplitter.parse(command) else { return unparseable }
        var commands: [NormalizedCommand] = []
        do {
            for segment in segments {
                commands += try CommandNormalizer.normalize(segment, allowable: true, depth: 0)
            }
        } catch {
            return .escalate(reason: error.reason)
        }
        for command in commands {
            if let reason = escalation(for: command) { return .escalate(reason: reason) }
        }
        var firstRule: String?
        for command in commands {
            guard let rule = allowRule(for: command) else { return .undecided }
            firstRule = firstRule ?? rule
        }
        return firstRule.map { .allow(rule: $0) } ?? .undecided
    }

    private func allowRule(for command: NormalizedCommand) -> String? {
        guard command.isAllowable else { return nil }
        return policy.allowCommands.first { $0.allows(command.argv) }?.name
    }

    /// The escalate rule `command` hits: at its head, anywhere for `matchesAnywhere`
    /// patterns, and, unless it is allowed, behind any word that names a command.
    private func escalation(for command: NormalizedCommand) -> String? {
        let argv = command.argv
        for index in argv.indices {
            let name = CommandNormalizer.commandName(argv[index])
            let eligible = index == 0 ? policy.escalateCommands : anywherePatterns
            guard eligible.contains(where: { $0.matchesHead(name) }) else { continue }
            let candidate = [name] + argv[(index + 1)...]
            if let hit = eligible.first(where: { $0.escalates(candidate) }) { return hit.name }
        }
        guard allowRule(for: command) == nil else { return nil }
        let starts = argv.indices.dropFirst().filter { scanNames.contains(CommandNormalizer.commandName(argv[$0])) }
        guard starts.count <= Self.maxScanStarts else { return Refusal.unparseable.reason }
        for index in starts {
            let suffix: [NormalizedCommand]
            do {
                suffix = try CommandNormalizer.normalize(command.words[index...], allowable: false, depth: command.depth)
            } catch {
                return error.reason
            }
            for inner in suffix {
                // Words from a script are new, so they get the full check; the rest were
                // already scanned here and only need their head checked.
                let reason = inner.isFromScript ? escalation(for: inner) : headEscalation(for: inner)
                if let reason { return reason }
            }
        }
        return nil
    }

    private func headEscalation(for command: NormalizedCommand) -> String? {
        policy.escalateCommands.first { $0.escalates(command.argv) }?.name
    }
}

/// Paths inside a project whose contents configure tools that run code or grant
/// permissions (git config and hooks, Claude settings, CI workflows, env loaders).
enum ControlFiles {
    private static let directories: Set<String> = [".git", ".claude", ".husky", ".vscode", ".idea"]
    private static let files: Set<String> = [
        ".mcp.json", ".envrc", ".npmrc", ".yarnrc", ".yarnrc.yml", ".gitattributes", ".gitmodules", ".git",
        ".tool-versions", ".nvmrc",
    ]

    /// Whether the project-relative, resolved `components` name a control file.
    static func contains(_ components: ArraySlice<String>) -> Bool {
        let folded = components.map(fold)
        let inWorkflows = zip(folded, folded.dropFirst()).contains { $0 == ".github" && $1 == "workflows" }
        return folded.contains(where: directories.contains) || inWorkflows || folded.suffix(1).contains(where: files.contains)
    }

    /// NFKC and Unicode case folding, as a case-insensitive file system compares names.
    private static func fold(_ name: String) -> String {
        name.precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: nil)
            .precomposedStringWithCompatibilityMapping
    }
}

/// Resolves an absolute path the way the kernel would when writing it: symlinks
/// are followed component by component, `..` applies to the resolved parent, and
/// components that do not exist yet are kept literally (a new file or directory).
enum PathResolver {
    private static let maxSymlinks = 40

    /// The resolved path components, or `nil` when the path is not absolute,
    /// contains NUL, loops, or a component cannot be inspected.
    static func resolve(_ path: String) -> [String]? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        var pending = Array(components(path).reversed())
        var resolved: [String] = []
        var hops = 0
        while let component = pending.popLast() {
            switch component {
            case "", ".":
                continue
            case "..":
                _ = resolved.popLast()
                continue
            default:
                break
            }
            let candidate = "/" + (resolved + [component]).joined(separator: "/")
            switch readLink(candidate) {
            case .target(let target):
                hops += 1
                guard hops <= maxSymlinks else { return nil }
                if target.hasPrefix("/") { resolved = [] }
                pending += components(target).reversed()
            case .plain:
                resolved.append(component)
            case .failed:
                return nil
            }
        }
        return resolved
    }

    private static func components(_ path: String) -> [String] {
        path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    private enum Link {
        case target(String)
        /// Not a symlink, or does not exist.
        case plain
        case failed
    }

    private static func readLink(_ path: String) -> Link {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = buffer.withUnsafeMutableBufferPointer { pointer in
            pointer.withMemoryRebound(to: CChar.self) { readlink(path, $0.baseAddress, $0.count) }
        }
        guard count >= 0 else {
            return errno == EINVAL || errno == ENOENT ? .plain : .failed
        }
        guard let target = String(validating: buffer[..<count], as: UTF8.self) else { return .failed }
        return .target(target)
    }
}
