import Darwin
import Foundation
import MCCore

/// Where the doctor's readers may look (spec §15.2): the user's home folder and, when a
/// project is attached, that project. Injected, so tests use a temporary home.
///
/// A path is read only when it lies below one of the two roots and no component below the
/// root names a credential (`isForbidden`), both as written and where it really leads
/// after symlinks. The roots are expected resolved (`resolved(home:project:)`).
struct AgentConfigRoots: Sendable, Equatable {
    enum ReadFailure: Error, Equatable {
        /// Never read, whatever is asked: outside the roots or named like a credential.
        case forbidden
        case missing, notAFile, tooLarge
        /// On a volume this Mac does not hold itself.
        case network
        /// A project's file, and no project is attached.
        case noProject
    }

    /// Words no component of a path the doctor reads may hold (case- and width-insensitive).
    static let hiddenWords = ["auth", "credential", "token", "secret", "keychain"]
    /// The two names `SensitiveNames` refuses that the doctor's redacted readers open.
    static let readableNames: Set<String> = [".claude", ".mcp.json"]
    static let maxPathBytes = 1024

    let home: String
    let project: String?
    /// The mount flags of a path's volume (`PathGuard.mountFlags`).
    let mountFlags: @Sendable (String) -> UInt32?

    init(home: String, project: String?, mountFlags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags) {
        self.home = home
        self.project = project
        self.mountFlags = mountFlags
    }

    static func == (left: AgentConfigRoots, right: AgentConfigRoots) -> Bool {
        left.home == right.home && left.project == right.project
    }

    /// The roots with every symlink resolved; nil when there is no home folder to resolve.
    /// A project that cannot be resolved is no project.
    static func resolved(home: String, project: String?) -> AgentConfigRoots? {
        guard !home.isEmpty, let realHome = ProjectFiles.realPath(home) else { return nil }
        return AgentConfigRoots(home: realHome, project: project.flatMap(ProjectFiles.realPath))
    }

    // MARK: - Places

    /// Where a target's file is; nil when the target needs a project and there is none.
    func path(of target: ConfigTarget) -> String? {
        guard target.isProjectScope else { return home + "/" + target.relativePath }
        return project.map { $0 + "/" + target.relativePath }
    }

    /// The folders whose scripts are hook scripts by their place.
    func hookScriptRoots() -> [String] {
        [home + "/.codex/hooks", home + "/.claude/hooks"] + (project.map { [$0 + "/.claude/hooks"] } ?? [])
    }

    /// A path as a config file or a model writes it, made absolute: `~`, `$HOME` and
    /// `$CLAUDE_PROJECT_DIR` (braced or not) are expanded and a relative path is the
    /// project's. Nil for an empty path, another user's home, or a project's path without
    /// a project. Nothing is resolved or checked here.
    func expand(_ written: String) -> String? {
        guard !written.isEmpty else { return nil }
        if written == "~" { return home }
        for prefix in ["~/", "$HOME/", "${HOME}/"] where written.hasPrefix(prefix) {
            return home + "/" + written.dropFirst(prefix.count)
        }
        if written.hasPrefix("/") { return written }
        guard let project, !written.hasPrefix("~") else { return nil }
        for prefix in ["$CLAUDE_PROJECT_DIR/", "${CLAUDE_PROJECT_DIR}/", "./"] where written.hasPrefix(prefix) {
            return project + "/" + written.dropFirst(prefix.count)
        }
        return written.hasPrefix("$") ? nil : project + "/" + written
    }

    /// A path with the home folder written as "~", for text the model reads.
    func tilde(_ path: String) -> String {
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    // MARK: - What is never read

    /// Whether `path` is never read: not absolute and plain (no `.` or `..`), too long,
    /// outside the home and the project, a root itself, or with a component below its root
    /// that names a credential (`isForbiddenName`). The names of the root's own folders
    /// never count, so a project called `auth-service` is readable when it is attached.
    func isForbidden(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= Self.maxPathBytes else { return true }
        guard let below = below(path), !below.isEmpty, !below.contains("."), !below.contains("..") else { return true }
        return below.contains(where: Self.isForbiddenName)
    }

    /// The components of `path` below the project, or else below the home; nil outside both.
    private func below(_ path: String) -> [String]? {
        for root in [project, home].compactMap({ $0 }) where path == root || path.hasPrefix(root + "/") {
            return path.dropFirst(root.count).split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        }
        return nil
    }

    /// The root `path` lies in: the project when it is inside it, else the home.
    private func root(of path: String) -> String {
        if let project, path == project || path.hasPrefix(project + "/") { return project }
        return home
    }

    /// Whether one path component names something the doctor never opens: a name holding one
    /// of `hiddenWords`, or one `SensitiveNames` refuses other than `.claude` and `.mcp.json`.
    static func isForbiddenName(_ name: String) -> Bool {
        let folded = name.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
        if name.isEmpty || hiddenWords.contains(where: folded.contains) { return true }
        return !readableNames.contains(name) && SensitiveNames.isSensitive(component: name)
    }

    // MARK: - Reading

    /// Where `path` really lies, when it may be read there too. A symlink that leads out of
    /// its root is refused before the kernel resolves anything (`PathGuard`), so a link to a
    /// network mount cannot stall the host.
    func resolve(_ path: String) -> Result<String, ReadFailure> {
        guard !isForbidden(path) else { return .failure(.forbidden) }
        let root = root(of: path)
        guard PathGuard.staysInside(root: root, relative: String(path.dropFirst(root.count))) else { return .failure(.forbidden) }
        guard let resolved = ProjectFiles.realPath(path) else { return .failure(.missing) }
        guard !isForbidden(resolved) else { return .failure(.forbidden) }
        return PathGuard.isLocal(flags: mountFlags(resolved)) ? .success(resolved) : .failure(.network)
    }

    /// The bytes of the regular file at `path`, which `isForbidden` and `resolve` must let
    /// through. A file larger than `maxBytes` is refused, not cut. Never opened for writing.
    func read(_ path: String, maxBytes: Int) -> Result<Data, ReadFailure> {
        opened(path, maxBytes: maxBytes).map(\.data)
    }

    /// A config target's bytes, at most `ConfigTarget.maxBytes`.
    func read(_ target: ConfigTarget) -> Result<Data, ReadFailure> {
        file(target).map(\.data)
    }

    /// A config target's bytes and when the file was last changed.
    func file(_ target: ConfigTarget) -> Result<(data: Data, modified: Date), ReadFailure> {
        guard let path = path(of: target) else { return .failure(.noProject) }
        return opened(path, maxBytes: ConfigTarget.maxBytes)
    }

    /// Reads where `resolve` says the path lies, by descriptor: the file is opened from its
    /// root one component at a time, never through a link (`open(_:)`), so a folder swapped
    /// for a link after the check is not followed. What cannot be opened so is missing.
    private func opened(_ path: String, maxBytes: Int) -> Result<(data: Data, modified: Date), ReadFailure> {
        resolve(path).flatMap { resolved in
            let node = open(resolved)
            guard node.descriptor >= 0 else { return .failure(.missing) }
            return withExtendedLifetime(node) {
                var info = stat()
                // The descriptor is open, so this succeeds; a zeroed `info` would be an empty file of 1970.
                _ = fstat(node.descriptor, &info)
                guard node.type == S_IFREG else { return .failure(.notAFile) }
                guard info.st_size <= off_t(maxBytes) else { return .failure(.tooLarge) }
                // Reading at the end of a file gives nil: an empty file.
                let data = (try? FileHandle(fileDescriptor: node.descriptor, closeOnDealloc: false).read(upToCount: maxBytes)) ?? Data()
                return .success((data, Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))))
            }
        }
    }

    /// A resolved path that is not forbidden, opened from its root downwards with
    /// `O_NOFOLLOW` at every step. Such a path has at least one component below its root.
    private func open(_ resolved: String) -> OpenNode {
        let root = root(of: resolved)
        let parts = resolved.dropFirst(root.count).split(separator: "/").map(String.init)
        var node = OpenNode(descriptor: Darwin.open(root, OpenNode.passing))
        for part in parts.dropLast() {
            node = OpenNode.open(part, in: node, flags: OpenNode.passing)
        }
        return OpenNode.open(parts[parts.count - 1], in: node)
    }
}
