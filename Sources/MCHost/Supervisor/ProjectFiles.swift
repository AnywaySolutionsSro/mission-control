import Foundation
import MCCore

/// The supervisor's read-only view of one project: reading, listing and searching files,
/// confined to the project root. Every path is resolved with `realpath` (so a symlink can
/// never lead out), checked to lie inside the root, and refused when any component looks
/// like a secret or git's own data. Files are opened without following a final symlink.
/// A symlink that leads out of the root is refused before anything is resolved, and so is
/// a path on a network volume: either could stall the host on a mount (`PathGuard`). One
/// search reads at most `maxSearchBytes`.
struct ProjectFiles: Sendable {
    static let maxReadBytes = 32 << 10
    static let maxLines = 400
    static let maxFileBytes = 1 << 20
    static let maxEntries = 300
    static let maxMatches = 50
    static let maxScannedFiles = 2000
    /// File bytes one search may read, whether or not anything matches.
    static let maxSearchBytes = 16 << 20
    static let searchStopped = "(search stopped: it read all it may; narrow the path)"
    static let maxPatternLength = 200
    static let maxMatchLineBytes = 200
    static let skippedDirectories: Set<String> = ["node_modules", ".build", "deriveddata", "pods", ".swiftpm"]

    enum Failure: Error, Equatable {
        case outside, sensitive, notFound, notAFile, notADirectory, binary, network, tooLarge
        case invalid(String)

        var message: String {
            switch self {
            case .outside: "refused: the path is outside the project"
            case .sensitive: "refused: the path may hold secrets"
            case .notFound: "not found"
            case .notAFile: "not a regular file"
            case .notADirectory: "not a directory"
            case .binary: "binary file, not shown"
            case .network: "refused: the path is on a network volume"
            case .tooLarge: "the file is too large"
            case .invalid(let reason): "invalid request: \(reason)"
            }
        }
    }

    /// The resolved project root.
    let root: String
    /// The mount flags of a path's volume (`PathGuard.mountFlags`).
    let mountFlags: @Sendable (String) -> UInt32?
    let maxSearchBytes: Int
    /// A doctor run's view (`hidingAgentConfig`): names that hold `doctorHiddenWords` and
    /// the `doctorHiddenNames` folders are refused too, as secrets are.
    private(set) var hidesAgentConfig = false
    /// A view whose reader redacts what it returns (`openingAgentConfig`): the names in
    /// `redactedNames` are read although `SensitiveNames` refuses them.
    private(set) var opensAgentConfig = false
    /// `realpath`; tests stand in for a path that is swapped while it is being checked.
    let resolveLinks: @Sendable (String) -> String?
    /// The mount flags of an open file's volume (`fstatfs`), asked of each folder a walk opens.
    let descriptorFlags: @Sendable (Int32) -> UInt32?

    /// `nil` when the root cannot be resolved.
    init?(
        root: URL, mountFlags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags,
        maxSearchBytes: Int = ProjectFiles.maxSearchBytes,
        resolveLinks: @escaping @Sendable (String) -> String? = ProjectFiles.realPath,
        descriptorFlags: @escaping @Sendable (Int32) -> UInt32? = ProjectFiles.mountFlags(ofDescriptor:)
    ) {
        guard let resolved = Self.realPath(root.path) else { return nil }
        self.root = resolved
        self.mountFlags = mountFlags
        self.maxSearchBytes = maxSearchBytes
        self.resolveLinks = resolveLinks
        self.descriptorFlags = descriptorFlags
    }

    // MARK: - Tools

    /// Lines `offset...` (1-based) of a file, numbered, at most `limit` lines and 32 KiB.
    /// Lines end at the newline byte, as in `search`, so a hit's line number is this one's.
    func readFile(_ path: String, offset: Int?, limit: Int?) -> Result<String, Failure> {
        let first = offset ?? 1
        let count = min(limit ?? Self.maxLines, Self.maxLines)
        guard first >= 1, count >= 1 else { return .failure(.invalid("offset and limit must be positive")) }
        let data: Data
        switch resolve(path).flatMap(readBelowRoot) {
        case .success(let read): data = read
        case .failure(let failure): return .failure(failure)
        }
        guard !data.contains(0) else { return .failure(.binary) }
        let lines = data.split(separator: LiteralMatcher.newline, omittingEmptySubsequences: false)
        let numbered = lines.enumerated().dropFirst(first - 1).prefix(count)
            .map { String(format: "%6d\t", $0.offset + 1) + String(decoding: Self.withoutReturn($0.element), as: UTF8.self) }
        let text = numbered.isEmpty ? "(no lines at offset \(first); the file has \(lines.count))" : numbered.joined(separator: "\n")
        return .success(SupervisorText.clean(text, maxBytes: Self.maxReadBytes))
    }

    /// A line without the carriage return that ends it in a CR LF file.
    private static func withoutReturn(_ line: Data) -> Data {
        line.last == UInt8(ascii: "\r") ? line.dropLast() : line
    }

    /// At most `maxFileBytes` of the regular file at a path `resolve` returned. It is opened
    /// from the root one component at a time, never through a link (`openBelowRoot`), so a
    /// folder swapped for a link after the check is not followed.
    private func readBelowRoot(_ resolved: String) -> Result<Data, Failure> {
        let node = openBelowRoot(resolved)
        guard node.descriptor >= 0 else { return .failure(.notFound) }
        return Self.read(node, upTo: Self.maxFileBytes).map(Result.success) ?? .failure(.notAFile)
    }

    /// The directory's entries, sorted: "/" after directories, "@" after symlinks. Entries
    /// that look like secrets are left out.
    func listDirectory(_ path: String) -> Result<String, Failure> {
        let directory: String
        switch resolve(path) {
        case .success(let resolved): directory = resolved
        case .failure(let failure): return .failure(failure)
        }
        guard Self.kind(of: directory) == S_IFDIR, let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return .failure(.notADirectory)
        }
        let visible = names.sorted().filter { !hides($0) }
        var lines = visible.prefix(Self.maxEntries).map { name in
            switch Self.kind(of: directory + "/" + name) {
            case S_IFDIR: name + "/"
            case S_IFLNK: name + "@"
            default: name
            }
        }
        if visible.count > Self.maxEntries { lines.append("… \(visible.count - Self.maxEntries) more") }
        return .success(SupervisorText.clean(lines.isEmpty ? "(empty)" : lines.joined(separator: "\n"), maxBytes: Self.maxReadBytes))
    }

    /// Lines holding `pattern` (literal text; ASCII letters in either case) under `path`, as
    /// `file:line: text`. Never a regular expression, and matched in linear time
    /// (`LiteralMatcher`), so no pattern can make it slow. At
    /// most `maxMatches` lines, and `maxSearchBytes` read (`ProjectFiles+Tree.swift`).
    func search(_ pattern: String, in path: String?) -> Result<String, Failure> {
        if let invalid = Self.invalidPattern(pattern) { return .failure(invalid) }
        // Asked here only to say why a path is refused; the bounded search resolves it again.
        if case .failure(let failure) = resolve(path ?? ".") { return .failure(failure) }
        let found = search(pattern, in: path, maxBytes: maxSearchBytes, maxMatches: Self.maxMatches)
        let lines = found.matches + (found.stopped ? [Self.searchStopped] : [])
        return .success(SupervisorText.clean(lines.isEmpty ? "(no matches)" : lines.joined(separator: "\n"), maxBytes: Self.maxReadBytes))
    }

    // MARK: - Paths

    /// The resolved absolute path of `path` (relative to the root, or absolute inside it).
    func resolve(_ path: String) -> Result<String, Failure> {
        guard !path.isEmpty, !path.hasPrefix("~"), !path.utf8.contains(0) else { return .failure(.invalid("bad path")) }
        let joined = path.hasPrefix("/") ? path : root + "/" + path
        // An absolute path elsewhere is never resolved: it is outside as written.
        guard joined == root || joined.hasPrefix(root + "/") else { return .failure(.outside) }
        // As written (before symlinks), only the part below the root: the root's own name never counts.
        let written = String(joined.dropFirst(root.count))
        if written.split(separator: "/").contains(where: { hides(String($0)) }) { return .failure(.sensitive) }
        // No link out of the root is followed, so resolving cannot wait on another volume.
        guard PathGuard.staysInside(root: root, relative: written) else { return .failure(.outside) }
        guard let resolved = resolveLinks(joined) else { return .failure(.notFound) }
        // Still checked where the kernel says the path leads: a link swapped in after the walk.
        guard resolved == root || resolved.hasPrefix(root + "/") else { return .failure(.outside) }
        guard PathGuard.isLocal(flags: mountFlags(resolved)) else { return .failure(.network) }
        let inside = resolved.dropFirst(root.count).split(separator: "/")
        return inside.contains(where: { hides(String($0)) }) ? .failure(.sensitive) : .success(resolved)
    }

    func relative(_ path: String) -> String {
        String(path.dropFirst(root.count + 1))
    }

    // MARK: - Files

    @Sendable static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The `lstat` file type (`S_IFDIR`, `S_IFREG`, `S_IFLNK`, ...), 0 when it cannot be read.
    static func kind(of path: String) -> mode_t {
        var info = stat()
        // On failure `info` stays zeroed: type 0, which matches nothing.
        _ = lstat(path, &info)
        return info.st_mode & S_IFMT
    }

    /// At most `maxFileBytes` of a regular file, opened without following a symlink.
    static func readRegularFile(_ path: String) -> Result<Data, Failure> {
        readRegularFile(path, refusingOver: nil)
    }

    /// With `limit`, a file larger than it is refused rather than cut.
    static func readRegularFile(_ path: String, refusingOver limit: Int?) -> Result<Data, Failure> {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return .failure(.notFound) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .failure(.notAFile) }
        if let limit, info.st_size > off_t(limit) { return .failure(.tooLarge) }
        return .success((try? handle.read(upToCount: limit ?? maxFileBytes)) ?? Data())
    }

    // MARK: - Secrets

    /// Case-insensitive: names of secrets, keys, credentials, environment files and git data
    /// (`SensitiveNames`, shared with artifacts, the review and attachments).
    static func isSensitive(_ name: String) -> Bool {
        SensitiveNames.isSensitive(component: name)
    }

    /// Words a doctor run never opens a name holding (case- and width-insensitive): the agents'
    /// credential and token files are named so (spec §15.2).
    static let doctorHiddenWords = ["auth", "credential", "token", "secret"]
    /// Folders of agent config a doctor run never reads through the file tools.
    static let doctorHiddenNames: Set<String> = [".codex"]

    /// The same project with agent config and credential-like names hidden as well.
    var hidingAgentConfig: ProjectFiles {
        var copy = self
        copy.hidesAgentConfig = true
        return copy
    }

    /// The agent config a doctor run reads through `ConfigRedactor`: exactly these names, as
    /// written. Any other spelling (`.Claude`) stays refused.
    static let redactedNames: Set<String> = [".claude", ".mcp.json"]

    /// The same view with `redactedNames` readable, when it is the doctor's
    /// (`hidingAgentConfig`); on any other view this changes nothing. Only for a caller that
    /// passes every byte it returns through `ConfigRedactor` (`ProjectReadTools`, in a doctor
    /// run): everything else stays hidden as before, credential-like names under `.claude`
    /// included.
    var openingAgentConfig: ProjectFiles {
        var copy = self
        copy.opensAgentConfig = true
        return copy
    }

    /// Whether one path component is refused and left out of listings and searches.
    func hides(_ name: String) -> Bool {
        if hidesAgentConfig {
            let folded = name.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: nil)
            if Self.doctorHiddenNames.contains(folded) || Self.doctorHiddenWords.contains(where: folded.contains) { return true }
            // Opened only in the doctor's view, after its own names were refused.
            if opensAgentConfig, Self.redactedNames.contains(name) { return false }
        }
        return Self.isSensitive(name)
    }
}
