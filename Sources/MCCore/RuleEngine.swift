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
    /// The user's home directory, where the secrets and per-user toolchain roots are.
    public let home: String
    /// Command names worth checking when they appear as an argument (`xargs git push`).
    private let scanNames: Set<String>
    private let anywherePatterns: [CommandPattern]

    public init(policy: Policy = .default, home: String = FileManager.default.homeDirectoryForCurrentUser.path) {
        self.policy = policy
        self.home = home
        scanNames = Set(policy.escalateCommands.compactMap { $0.argv.first?.lowercased() })
            .union(CommandNormalizer.shells)
        anywherePatterns = policy.escalateCommands.filter(\.matchesAnywhere)
    }

    /// `cwd` is the agent's working directory: relative paths and commands that name no
    /// path read there.
    public func evaluate(toolName: String, toolInput: JSONValue, projectRoot: URL, cwd: URL? = nil) -> RuleOutcome {
        let scope = ReadScope(projectRoot: projectRoot, cwd: cwd, home: home)
        switch toolName {
        case "TodoWrite":
            return .allow(rule: Self.readOnlyRule)
        case "Read", "Glob", "Grep", "LS":
            switch scope.place(tool: toolName, input: toolInput) {
            case .allowed?: return .allow(rule: Self.readOnlyRule)
            case .sensitive?: return .escalate(reason: ReadScope.sensitiveReason)
            case .outside?, nil: return .undecided
            }
        case "Edit", "Write", "MultiEdit":
            return evaluateEdit(path: toolInput["file_path"]?.stringValue, projectRoot: projectRoot)
        case "NotebookEdit":
            return evaluateEdit(path: toolInput["notebook_path"]?.stringValue, projectRoot: projectRoot)
        case "Bash":
            let context = BashContext(gitReadable: Self.isRepositoryRoot(cwd: cwd, projectRoot: projectRoot), scope: scope)
            return evaluateBash(toolInput["command"]?.stringValue, context)
        default:
            return .undecided
        }
    }

    /// `path` resolved the way edits are judged (symlinks followed, `..` applied to the
    /// resolved parent), as an absolute path; `nil` when it is relative or cannot be resolved.
    public static func resolvedPath(_ path: String) -> String? {
        PathResolver.resolve(path).map { "/" + $0.joined(separator: "/") }
    }

    // MARK: - Edits

    private func evaluateEdit(path: String?, projectRoot: URL) -> RuleOutcome {
        guard projectRoot.isFileURL, let path,
              let root = PathResolver.resolve(projectRoot.path(percentEncoded: false)),
              let target = PathResolver.resolve(path),
              let rootID = FileID(ArraySlice(root)) else {
            return .escalate(reason: Self.invalidEditPath)
        }
        // Both the path bytes and a directory's identity must agree, so any mismatch escalates.
        let inside = target.count > root.count && zip(root, target).allSatisfy { Array($0.utf8) == Array($1.utf8) }
            && FileID.ancestors(of: target).contains(rootID)
        guard inside else { return .escalate(reason: Self.editOutside) }
        guard !ControlFiles.contains(target.dropFirst(root.count)) else { return .escalate(reason: Self.editControlFile) }
        return .allow(rule: Self.editRule)
    }

    // MARK: - Bash

    /// Read-only git commands run repository config (`core.fsmonitor`, diff drivers),
    /// and git finds the repository from the working directory. They are allowed only
    /// when `cwd` resolves to exactly `projectRoot` and `projectRoot/.git` is a real
    /// directory or gitfile, so a bare repository planted in the project is not used.
    private static func isRepositoryRoot(cwd: URL?, projectRoot: URL) -> Bool {
        guard let cwd, cwd.isFileURL, projectRoot.isFileURL,
              let resolvedCwd = PathResolver.resolve(cwd.path(percentEncoded: false)),
              let root = PathResolver.resolve(projectRoot.path(percentEncoded: false)),
              resolvedCwd.elementsEqual(root, by: { Array($0.utf8) == Array($1.utf8) }) else { return false }
        let gitPath = "/" + (root + [".git"]).joined(separator: "/")
        let type = (try? FileManager.default.attributesOfItem(atPath: gitPath))?[.type] as? FileAttributeType
        switch type {
        case .typeDirectory?: return true
        case .typeRegular?: return gitfilePointsOutside(gitPath, root: root)
        default: return false
        }
    }

    /// A gitfile (`gitdir: <path>`) counts only when its repository is an existing
    /// directory outside the project: inside it, outside `.git`, its config would be
    /// editable without asking. "Inside" is decided by file identity, not path bytes,
    /// because APFS paths differ in case, normalization and firmlink prefix.
    private static func gitfilePointsOutside(_ gitfile: String, root: [String]) -> Bool {
        guard let data = FileManager.default.contents(atPath: gitfile),
              let target = gitfileTarget(Array(data)),
              let rootID = FileID(ArraySlice(root)) else { return false }
        let absolute = target.hasPrefix("/") ? target : "/" + (root + [target]).joined(separator: "/")
        guard let resolved = PathResolver.resolve(absolute), FileID(ArraySlice(resolved))?.isDirectory == true else { return false }
        let ancestors = FileID.ancestors(of: resolved)
        return !ancestors.contains(nil) && !ancestors.contains(rootID)
    }

    private static let gitfilePrefix = Array("gitdir: ".utf8)
    private static let gitfileTargetBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/~-".utf8)

    /// The path git reads from a gitfile: the bytes after `gitdir: ` with only trailing
    /// `\n`/`\r` removed (git's `read_gitfile_gently`). Only plain ASCII path bytes are
    /// accepted, so whitespace, control characters and non-ASCII cannot be read differently.
    private static func gitfileTarget(_ bytes: [UInt8]) -> String? {
        guard bytes.starts(with: gitfilePrefix) else { return nil }
        let content = bytes.dropFirst(gitfilePrefix.count)
        let end = content.lastIndex { $0 != UInt8(ascii: "\n") && $0 != UInt8(ascii: "\r") }
        guard let end else { return nil }
        let target = content[...end]
        guard target.allSatisfy(gitfileTargetBytes.contains) else { return nil }
        return String(decoding: target, as: UTF8.self)
    }

    /// What a Bash command's rules depend on besides its words.
    struct BashContext {
        let gitReadable: Bool
        let scope: ReadScope
    }

    private func evaluateBash(_ command: String?, _ context: BashContext) -> RuleOutcome {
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
            if let reason = escalation(for: command, context) { return .escalate(reason: reason) }
        }
        // A read-only command naming a secret escalates, allowable or not.
        if commands.contains(where: { context.scope.place(command: $0.argv) == .sensitive }) {
            return .escalate(reason: ReadScope.sensitiveReason)
        }
        var firstRule: String?
        for command in commands {
            guard let rule = allowRule(for: command, context) else { return .undecided }
            firstRule = firstRule ?? rule
        }
        return firstRule.map { .allow(rule: $0) } ?? .undecided
    }

    /// Read-only commands are allowed only when everything they read is in scope.
    private func allowRule(for command: NormalizedCommand, _ context: BashContext) -> String? {
        guard command.isAllowable, context.scope.place(command: command.argv) == .allowed else { return nil }
        let usable = policy.allowCommands.lazy.filter { context.gitReadable || $0.argv.first != "git" }
        return usable.first { $0.allows(command.argv) }?.name
    }

    /// The escalate rule `command` hits: at its head, anywhere for `matchesAnywhere`
    /// patterns, and, unless it is allowed, behind any word that names a command.
    private func escalation(for command: NormalizedCommand, _ context: BashContext) -> String? {
        let argv = command.argv
        for index in argv.indices {
            let name = CommandNormalizer.commandName(argv[index])
            let eligible = index == 0 ? policy.escalateCommands : anywherePatterns
            guard eligible.contains(where: { $0.matchesHead(name) }) else { continue }
            let candidate = [name] + argv[(index + 1)...]
            if let hit = eligible.first(where: { $0.escalates(candidate) }) { return hit.name }
        }
        guard allowRule(for: command, context) == nil else { return nil }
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
                let reason = inner.isFromScript
                    ? escalation(for: inner, context) : headEscalation(for: inner)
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
        // The files that make any directory a (bare) git repository.
        "head", "commondir", "gitdir", "packed-refs", "fetch_head", "orig_head",
    ]

    /// Whether the project-relative, resolved `components` name a control file.
    static func contains(_ components: ArraySlice<String>) -> Bool {
        let folded = components.map(CommandNormalizer.fold)
        let inWorkflows = zip(folded, folded.dropFirst()).contains { $0 == ".github" && $1 == "workflows" }
        return folded.contains(where: directories.contains) || inWorkflows || folded.suffix(1).contains(where: files.contains)
    }
}

/// A file's identity: two paths name the same file exactly when these are equal.
struct FileID: Equatable {
    let device: dev_t
    let inode: ino_t
    let isDirectory: Bool

    /// The identity of the resolved path `components`, or `nil` when it cannot be stat'ed.
    init?(_ components: ArraySlice<String>) {
        var info = stat()
        guard stat("/" + components.joined(separator: "/"), &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        isDirectory = info.st_mode & S_IFMT == S_IFDIR
    }

    /// Identity is the device and inode only.
    static func == (lhs: FileID, rhs: FileID) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode
    }

    /// The identities of `components` and each of its ancestors up to `/`; `nil`
    /// where one cannot be stat'ed (for example a file that does not exist yet).
    static func ancestors(of components: [String]) -> [FileID?] {
        (0...components.count).reversed().map { FileID(components.prefix($0)) }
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
