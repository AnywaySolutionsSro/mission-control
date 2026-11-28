import Foundation
import MCProtocol

/// Where a read may happen without asking: inside the project (checked by path and by file
/// identity, like edits) or under a read-only toolchain root. Reads of secrets always
/// escalate. Anything that cannot be pinned down (an unresolvable or relative path without a
/// cwd, `~`, a glob or `..` in a pattern) is outside.
public struct ReadScope {
    public enum Place: Equatable, Sendable {
        case allowed
        case outside
        case sensitive
    }

    static let sensitiveReason = "read of sensitive path"

    /// Read-only toolchain roots: absolute ones and ones under the home directory.
    private static let systemRoots: [[String]] = [["usr"], ["bin"], ["System"], ["Library", "Developer"], ["opt", "homebrew"]]
    private static let homeRoots: [[String]] = [
        ["Library", "Developer"], [".swiftpm"], [".cargo", "registry"], [".npm"], [".cache"],
    ]
    /// Firmlinks back into the data volume (and so into the home directory).
    private static let excludedRoots: [[String]] = [["System", "Volumes"]]
    /// Under the home directory; matched case-insensitively.
    private static let secrets: [[String]] = [
        [".ssh"], [".aws"], [".gnupg"], ["Library", "Keychains"], ["Library", "Application Support", "MissionControl"],
        ["Library", "Application Support", "Octopod"],
    ]

    private let root: [String]?
    private let rootID: FileID?
    private let cwd: [String]?
    private let home: [String]

    public init(projectRoot: URL, cwd: URL?, home: String) {
        let root = projectRoot.isFileURL ? PathResolver.resolve(projectRoot.path(percentEncoded: false)) : nil
        self.root = root
        rootID = root.flatMap { FileID(ArraySlice($0)) }
        self.cwd = cwd.flatMap { $0.isFileURL ? PathResolver.resolve($0.path(percentEncoded: false)) : nil }
        self.home = PathResolver.resolve(home) ?? []
    }

    /// The working directory itself, read when a command names no path.
    var cwdPlace: Place {
        guard let cwd else { return .outside }
        return isSecret(cwd) ? .sensitive : (isInProject(cwd) ? .allowed : .outside)
    }

    /// Where `path` (absolute, or relative to the cwd) lies.
    func place(of path: String) -> Place {
        if isSecret(lexical: path) { return .sensitive }
        guard !path.hasPrefix("~"), let resolved = resolve(path) else { return .outside }
        if isSecret(resolved) { return .sensitive }
        return isInProject(resolved) || isToolchain(resolved) ? .allowed : .outside
    }

    /// The most restrictive of `places`: sensitive, then outside, then allowed.
    static func combine(_ places: [Place]) -> Place {
        places.contains(.sensitive) ? .sensitive : (places.contains(.outside) ? .outside : .allowed)
    }

    // MARK: - Tools

    /// The place a read-only tool (Read, Glob, or LS and Grep, which read `path`) reads.
    func place(tool: String, input: JSONValue) -> Place {
        switch tool {
        case "Read":
            return input["file_path"]?.stringValue.map(place(of:)) ?? .outside
        case "Glob":
            guard let pattern = input["pattern"]?.stringValue else { return .outside }
            return Self.combine([base(input["path"]), globPlace(pattern)])
        default:
            return base(input["path"])
        }
    }

    /// A tool's optional `path`, or the cwd when there is none.
    private func base(_ path: JSONValue?) -> Place {
        guard let path else { return cwdPlace }
        return path.stringValue.map(place(of:)) ?? .outside
    }

    /// An absolute pattern is judged by its literal directory prefix; a relative one stays
    /// under the base unless it climbs out with `..` or starts at `~`.
    private func globPlace(_ pattern: String) -> Place {
        let components = pattern.split(separator: "/", omittingEmptySubsequences: true)
        if isSecret(lexical: pattern) { return .sensitive }
        // Brace alternatives (`{../x,src}`) are components too.
        let alternatives = pattern.split(whereSeparator: { "/{},".contains($0) })
        guard !pattern.hasPrefix("~"), !alternatives.contains("..") else { return .outside }
        guard pattern.hasPrefix("/") else { return .allowed }
        let literal = components.prefix { !$0.contains(where: "*?[{".contains) }
        return place(of: "/" + literal.joined(separator: "/"))
    }

    // MARK: - Paths

    private func resolve(_ path: String) -> [String]? {
        if path.hasPrefix("/") { return PathResolver.resolve(path) }
        guard let cwd else { return nil }
        return PathResolver.resolve("/" + (cwd + [path]).joined(separator: "/"))
    }

    private func isInProject(_ target: [String]) -> Bool {
        guard let root, let rootID, target.count >= root.count,
              zip(root, target).allSatisfy({ Array($0.utf8) == Array($1.utf8) }) else { return false }
        return FileID.ancestors(of: target).contains(rootID)
    }

    private func isToolchain(_ target: [String]) -> Bool {
        guard !Self.excludedRoots.contains(where: { target.starts(with: $0) }) else { return false }
        if Self.systemRoots.contains(where: { target.starts(with: $0) }) { return true }
        if target.count >= 2, target[0] == "Applications", target[1].hasPrefix("Xcode"), target[1].hasSuffix(".app") {
            return true
        }
        return Self.homeRoots.contains { target.starts(with: home + $0) }
    }

    /// Case-insensitively under one of the secret directories.
    private func isSecret(_ target: [String]) -> Bool {
        let folded = target.map(CommandNormalizer.fold)
        return Self.secrets.contains { secret in
            folded.starts(with: (home + secret).map(CommandNormalizer.fold))
        }
    }

    /// The path as written, with `~` expanded and `.`/`..` applied but no symlink followed:
    /// a secret named directly escalates even when it cannot be resolved.
    private func isSecret(lexical path: String) -> Bool {
        var start: [String]
        var rest = Substring(path)
        if path == "~" || path.hasPrefix("~/") {
            start = home
            rest = rest.dropFirst()
        } else if path.hasPrefix("/") {
            start = []
        } else {
            guard let cwd else { return false }
            start = cwd
        }
        for component in rest.split(separator: "/") where component != "." {
            if component == ".." { _ = start.popLast() } else { start.append(String(component)) }
        }
        return isSecret(start)
    }
}

// MARK: - Read-only shell commands

extension ReadScope {
    /// The read-only commands whose path operands are checked.
    static let commands: Set<String> = ["cat", "head", "tail", "wc", "grep", "rg", "find", "ls"]

    /// Options that make a command follow symlinks while recursing, out of any scope.
    private static func followsLinks(_ name: String, _ word: String) -> Bool {
        let cluster = word.hasPrefix("-") && !word.hasPrefix("--") ? word.dropFirst() : ""
        switch name {
        case "grep": return cluster.contains("R") || word == "--dereference-recursive"
        case "rg", "ls": return cluster.contains("L") || (name == "rg" && word == "--follow")
        case "find": return cluster.contains("L") || cluster.contains("H") || word == "-follow"
        default: return false
        }
    }

    /// Where a read-only command reads: every operand (any word that is not an option, an
    /// over-approximation) and every `=value` of an option. Options holding a path in any
    /// other form, and options that follow symlinks, are outside. With no operand, the
    /// command reads the cwd.
    func place(command argv: [String]) -> Place {
        if argv.count >= 2, argv[0] == "git", Self.gitHistory.contains(argv[1]) {
            return gitPlace(Array(argv.dropFirst(2)))
        }
        guard let name = argv.first, Self.commands.contains(name) else { return .allowed }
        var places: [Place] = []
        var operands = 0
        var afterDoubleDash = false
        for word in argv.dropFirst() {
            if afterDoubleDash || !word.hasPrefix("-") || word == "-" {
                operands += 1
                places.append(place(of: word))
            } else if word == "--" {
                afterDoubleDash = true
            } else {
                places.append(optionPlace(name, word))
            }
        }
        if operands == 0 { places.append(cwdPlace) }
        return Self.combine(places)
    }

    private func optionPlace(_ name: String, _ word: String) -> Place {
        let value = word.firstIndex(of: "=").map { String(word[word.index(after: $0)...]) }
        if let value, isSecret(lexical: value) { return .sensitive }
        guard !Self.followsLinks(name, word), !word.contains("/"), !word.contains("~") else { return .outside }
        return .allowed
    }

    // MARK: - git diff, show and log

    static let gitHistory: Set<String> = ["diff", "show", "log"]
    /// A revision (`HEAD~2`, `main@{u}`, `HEAD:src/x`) or a path, as far as characters go.
    private static let revisionCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/~^@{}:-")

    /// git silently reads files outside the repository (`--no-index`, or two paths of which
    /// one is outside it), so every operand must be a revision or a path in the project:
    /// one that exists or holds "/" is a path, and must resolve inside the project.
    private func gitPlace(_ args: [String]) -> Place {
        var afterDoubleDash = false
        var places: [Place] = []
        for word in args {
            if !afterDoubleDash, word == "--no-index" { return .outside }
            if !afterDoubleDash, word == "--" {
                afterDoubleDash = true
                continue
            }
            // Options come from the allow rule's closed set.
            if !afterDoubleDash, word.hasPrefix("-") { continue }
            places.append(gitOperandPlace(word, isPath: afterDoubleDash))
        }
        return Self.combine(places)
    }

    private func gitOperandPlace(_ word: String, isPath: Bool) -> Place {
        // The shell expands a leading `~` (`~`, `~/x`, `~-`, `~user`) before git sees it.
        if word.hasPrefix("~") { return isSecret(lexical: word) ? .sensitive : .outside }
        guard !word.isEmpty, word.allSatisfy(Self.revisionCharacters.contains), !word.hasPrefix("/"),
              !word.split(separator: "/").contains("..") else { return .outside }
        guard isPath || word.contains("/") || exists(word) else { return .allowed }
        return place(projectPath: word)
    }

    private func exists(_ relative: String) -> Bool {
        guard let cwd else { return true }
        var info = stat()
        return lstat("/" + (cwd + [relative]).joined(separator: "/"), &info) == 0
    }

    /// Inside the project only (no toolchain roots), by path and identity.
    func place(projectPath path: String) -> Place {
        if isSecret(lexical: path) { return .sensitive }
        guard let resolved = resolve(path) else { return .outside }
        return isInProject(resolved) ? .allowed : .outside
    }
}
