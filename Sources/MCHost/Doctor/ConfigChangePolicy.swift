import Darwin
import Foundation
import MCCore
import MCProtocol

/// What a doctor's config change may do (spec §15.4), checked when it is proposed and again
/// at the click. The host builds the change, not the model: it reads the file, applies the
/// model's exact edits, checks the result and makes the diff.
///
/// Refused: a file that is not a `WritableTarget` or does not resolve to its allowlisted
/// place; a result over `maxBytes` or one that fails the file's check; an edit that does not
/// match exactly once; any change under a permission or credential key (in Claude settings
/// only `editableSettingsKeys` may change; in `.mcp.json` a server's `env` and `headers`
/// never; in `config.toml` only `features.*` and `mcp_servers.*.enabled`); and a changed
/// line that holds anything shaped like a secret or a hidden character.
enum ConfigChangePolicy {
    static let maxFiles = ThreadAction.maxConfigFiles, maxEdits = 8, maxBytes = 64 << 10
    /// All the diffs of one change together.
    static let maxDiffBytes = 64 << 10
    static let editableSettingsKeys: Set<String> = ["hooks", "enabledPlugins", "enabledMcpjsonServers", "disabledMcpjsonServers"]
    /// A server's fields in `.mcp.json` that never change.
    static let protectedServerFields: Set<String> = ["env", "headers"]

    enum Refusal: Error, Equatable {
        case notAllowed(String), sensitive, tooLarge, editNotFound(Int), editAmbiguous(Int), invalid([String]), protectedKey(String)
        case unchanged
    }

    /// Where a target's file is, and whether it exists yet.
    struct Place: Equatable, Sendable {
        let path: String
        let exists: Bool
    }

    // MARK: - Places

    static func realTarget(_ target: WritableTarget, path: String?, roots: AgentConfigRoots) throws(Refusal) -> String {
        try place(target, path: path, roots: roots).path
    }

    /// The target's file, resolved: through symlinks that stay inside the home or the
    /// project and lead to no credential name. A file that does not exist yet must have a
    /// folder that does. `path`, when the model gives one, must name the target's own file.
    static func place(_ target: WritableTarget, path: String?, roots: AgentConfigRoots) throws(Refusal) -> Place {
        guard let base = target.isProjectScope ? roots.project : roots.home else { throw .notAllowed(target.relativePath) }
        let written = base + "/" + target.relativePath
        if let path, roots.expand(path) != written { throw .notAllowed(ConfigRedactor.shownName(path, maxBytes: 120)) }
        switch roots.resolve(written) {
        case .success(let real):
            guard isRegularFile(real) else { throw .notAllowed(roots.tilde(written)) }
            return Place(path: real, exists: true)
        case .failure(.missing):
            return try newPlace(written, roots: roots)
        case .failure(.forbidden):
            throw isForbiddenName(written, roots: roots) ? .sensitive : .notAllowed(roots.tilde(written))
        case .failure:
            throw .notAllowed(roots.tilde(written))
        }
    }

    /// A file to create: nothing is at `written` (not even a dangling link), and its folder
    /// resolves inside the roots.
    private static func newPlace(_ written: String, roots: AgentConfigRoots) throws(Refusal) -> Place {
        var info = stat()
        let folder = (written as NSString).deletingLastPathComponent
        // The roots are resolved already, and `resolve` never opens a root itself.
        let isRoot = folder == roots.home || folder == roots.project
        guard lstat(written, &info) != 0, case .success(let realFolder) = isRoot ? .success(folder) : roots.resolve(folder),
              isDirectory(realFolder) else {
            throw .notAllowed(roots.tilde(written))
        }
        let real = realFolder + "/" + (written as NSString).lastPathComponent
        guard !roots.isForbidden(real) else { throw .sensitive }
        return Place(path: real, exists: false)
    }

    /// Whether the path, or where it leads, holds a credential name below its root (rather
    /// than leading out of the roots).
    private static func isForbiddenName(_ written: String, roots: AgentConfigRoots) -> Bool {
        let real = ProjectFiles.realPath(written) ?? written
        let inside = [roots.home, roots.project].compactMap { $0 }.contains { real.hasPrefix($0 + "/") }
        return inside && roots.isForbidden(real)
    }

    private static func isRegularFile(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
    }

    private static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    // MARK: - Checks

    /// Every check of a result against the file it replaces (`old` nil: a new file).
    static func check(_ target: WritableTarget, old: String?, new: String) throws(Refusal) {
        guard new.utf8.count <= maxBytes else { throw .tooLarge }
        guard old.map({ !$0.utf8.elementsEqual(new.utf8) }) ?? true else { throw .unchanged }
        if let configTarget = target.configTarget {
            let before = old.map { ConfigValidity.problems(in: Data($0.utf8), target: configTarget) } ?? []
            let introduced = introducedProblems(before, ConfigValidity.problems(in: Data(new.utf8), target: configTarget))
            guard introduced.isEmpty else { throw .invalid(introduced) }
        }
        if target.format == .json, let after = try? JSONDecoder().decode(JSONValue.self, from: Data(new.utf8)) {
            let before = old.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
            if let key = protectedKeyChanges(old: before, new: after, target: target).first { throw .protectedKey(key) }
        }
        try ConfigChangeLines.check(target, old: old ?? "", new: new)
    }

    /// The problems of the result that the file did not have before. A problem is told by
    /// its text with its line numbers left out (an edit above it moves it, it does not make
    /// it new), and counted: a second line of the same kind is new.
    static func introducedProblems(_ before: [String], _ after: [String]) -> [String] {
        var left = Dictionary(before.map { (withoutLines($0), 1) }, uniquingKeysWith: +)
        return after.filter { problem in
            let key = withoutLines(problem)
            guard let count = left[key], count > 0 else { return true }
            left[key] = count - 1
            return false
        }
    }

    private static let lineNumbers = try! NSRegularExpression(pattern: #"line \d+"#)

    private static func withoutLines(_ problem: String) -> String {
        lineNumbers.stringByReplacingMatches(
            in: problem, range: NSRange(location: 0, length: (problem as NSString).length), withTemplate: "line")
    }

    /// The key paths a change touches that no proposal may change, in order. In Claude
    /// settings every top-level key but `editableSettingsKeys`, and below those any key
    /// named like a secret; in `.mcp.json` every top-level key but `mcpServers`, and a
    /// server's `env`, `headers` or a field named like a secret.
    static func protectedKeyChanges(old: JSONValue?, new: JSONValue, target: WritableTarget) -> [String] {
        let before = members(old), after = members(new)
        var found: [String] = []
        for key in Set(before.keys).union(after.keys).sorted() where before[key] != after[key] {
            if target.isClaudeSettings {
                found += editableSettingsKeys.contains(key) ? secretKeys(before[key], after[key], path: [key]) : [key]
            } else if target == .projectMcp {
                found += key == "mcpServers" ? serverChanges(before[key], after[key]) : [key]
            }
        }
        return found
    }

    private static func members(_ value: JSONValue?) -> [String: JSONValue] {
        guard case .object(let members)? = value else { return [:] }
        return members
    }

    private static func serverChanges(_ old: JSONValue?, _ new: JSONValue?) -> [String] {
        let before = members(old), after = members(new)
        var found: [String] = []
        for name in Set(before.keys).union(after.keys).sorted() where before[name] != after[name] {
            let fields = members(before[name]), changed = members(after[name])
            for field in Set(fields.keys).union(changed.keys).sorted() where fields[field] != changed[field] {
                let path = ["mcpServers", name, field]
                if protectedServerFields.contains(field) || ConfigRedactor.isSecretName(field) {
                    found.append(path.joined(separator: "."))
                } else {
                    found += secretKeys(fields[field], changed[field], path: path)
                }
            }
        }
        return found
    }

    /// The keys named like a secret, below the first level under `path`, whose values differ.
    private static func secretKeys(_ old: JSONValue?, _ new: JSONValue?, path: [String]) -> [String] {
        let before = members(old), after = members(new)
        var found: [String] = []
        for key in Set(before.keys).union(after.keys).sorted() where before[key] != after[key] {
            let deeper = path + [key]
            if deeper.count > 2, ConfigRedactor.isSecretName(key) {
                found.append(deeper.joined(separator: "."))
            } else {
                found += secretKeys(before[key], after[key], path: deeper)
            }
        }
        return found
    }
}

extension ConfigChangePolicy.Refusal {
    /// What the model, or the user at the click, is told.
    var text: String {
        switch self {
        case .notAllowed(let name):
            "\(name) cannot be changed. A change may name only: " + WritableTarget.allCases.map(\.rawValue).joined(separator: ", ")
        case .sensitive: "the change touches a credential file or a line that holds a secret; describe the fix in words instead"
        case .tooLarge: "a file, an edit or the change is over 64 KiB"
        case .editNotFound(let index): "edit \(index) does not match the file exactly; read the file again"
        case .editAmbiguous(let index): "edit \(index) matches more than once; include more of the text around it"
        case .invalid(let problems): "the result fails its check: " + problems.joined(separator: "; ")
        case .protectedKey(let path):
            "\(path) cannot be changed: permissions, credentials and environment values never change through a proposal; "
                + "describe such a fix in words instead"
        case .unchanged: "the change changes nothing"
        }
    }
}
