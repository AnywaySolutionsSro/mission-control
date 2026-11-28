import Foundation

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
    /// `realpath`; tests stand in for a path that is swapped while it is being checked.
    let resolveLinks: @Sendable (String) -> String?

    /// `nil` when the root cannot be resolved.
    init?(
        root: URL, mountFlags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags,
        maxSearchBytes: Int = ProjectFiles.maxSearchBytes,
        resolveLinks: @escaping @Sendable (String) -> String? = ProjectFiles.realPath
    ) {
        guard let resolved = Self.realPath(root.path) else { return nil }
        self.root = resolved
        self.mountFlags = mountFlags
        self.maxSearchBytes = maxSearchBytes
        self.resolveLinks = resolveLinks
    }

    // MARK: - Tools

    /// Lines `offset...` (1-based) of a file, numbered, at most `limit` lines and 32 KiB.
    func readFile(_ path: String, offset: Int?, limit: Int?) -> Result<String, Failure> {
        let first = offset ?? 1
        let count = min(limit ?? Self.maxLines, Self.maxLines)
        guard first >= 1, count >= 1 else { return .failure(.invalid("offset and limit must be positive")) }
        let data: Data
        switch resolve(path).flatMap(Self.readRegularFile) {
        case .success(let read): data = read
        case .failure(let failure): return .failure(failure)
        }
        guard !data.contains(0) else { return .failure(.binary) }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        let numbered = lines.enumerated().dropFirst(first - 1).prefix(count)
            .map { String(format: "%6d\t", $0.offset + 1) + $0.element }
        let text = numbered.isEmpty ? "(no lines at offset \(first); the file has \(lines.count))" : numbered.joined(separator: "\n")
        return .success(SupervisorText.clean(text, maxBytes: Self.maxReadBytes))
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
        let visible = names.sorted().filter { !Self.isSensitive($0) }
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

    /// Lines holding `pattern` (literal text, case-insensitive) under `path`, as
    /// `file:line: text`. Never a regular expression, so no pattern can make it slow.
    func search(_ pattern: String, in path: String?) -> Result<String, Failure> {
        guard !pattern.isEmpty, pattern.count <= Self.maxPatternLength, !pattern.contains("\n") else {
            return .failure(.invalid("pattern must be one line of 1 to \(Self.maxPatternLength) characters"))
        }
        let base: String
        switch resolve(path ?? ".") {
        case .success(let resolved): base = resolved
        case .failure(let failure): return .failure(failure)
        }
        var matches: [String] = []
        var scanned = 0
        var bytes = 0
        for file in files(under: base) {
            guard matches.count < Self.maxMatches, scanned < Self.maxScannedFiles else { break }
            guard bytes < maxSearchBytes else {
                matches.append(Self.searchStopped)
                break
            }
            scanned += 1
            guard case .success(let data) = Self.readRegularFile(file) else { continue }
            bytes += data.count
            guard !data.contains(0) else { continue }
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            for (number, line) in lines.enumerated() where line.range(of: pattern, options: .caseInsensitive) != nil {
                let text = SupervisorText.line(String(line), maxBytes: Self.maxMatchLineBytes)
                matches.append("\(relative(file)):\(number + 1): \(text)")
                if matches.count == Self.maxMatches { break }
            }
        }
        return .success(SupervisorText.clean(
            matches.isEmpty ? "(no matches)" : matches.joined(separator: "\n"), maxBytes: Self.maxReadBytes))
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
        if written.split(separator: "/").contains(where: { Self.isSensitive(String($0)) }) { return .failure(.sensitive) }
        // No link out of the root is followed, so resolving cannot wait on another volume.
        guard PathGuard.staysInside(root: root, relative: written) else { return .failure(.outside) }
        guard let resolved = resolveLinks(joined) else { return .failure(.notFound) }
        // Still checked where the kernel says the path leads: a link swapped in after the walk.
        guard resolved == root || resolved.hasPrefix(root + "/") else { return .failure(.outside) }
        guard PathGuard.isLocal(flags: mountFlags(resolved)) else { return .failure(.network) }
        let inside = resolved.dropFirst(root.count).split(separator: "/")
        return inside.contains(where: { Self.isSensitive(String($0)) }) ? .failure(.sensitive) : .success(resolved)
    }

    func relative(_ path: String) -> String {
        String(path.dropFirst(root.count + 1))
    }

    /// Regular files under `base` in a stable order, not descending into symlinks, git
    /// data, secret-looking or build directories.
    private func files(under base: String) -> [String] {
        guard Self.kind(of: base) == S_IFDIR else { return [base] }
        var found: [String] = []
        var pending = [base]
        while let directory = pending.popLast(), found.count < Self.maxScannedFiles {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
            for name in names where !Self.isSensitive(name) && !Self.skippedDirectories.contains(name.lowercased()) {
                let path = directory + "/" + name
                switch Self.kind(of: path) {
                case S_IFDIR: pending.insert(path, at: 0)
                case S_IFREG: found.append(path)
                default: continue
                }
            }
        }
        return found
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

    static let sensitiveNames: Set<String> = [
        ".git", ".ssh", ".aws", ".gnupg", ".docker", ".kube", ".netrc", ".npmrc", ".pypirc", ".htpasswd",
        ".pgpass", ".mcp.json", ".claude", ".yarnrc.yml", "auth.json", ".dockercfg", ".vault-token", ".s3cfg", ".boto",
        "googleservice-info.plist", "google-services.json",
    ]
    /// `id_`: every ssh key name (`id_rsa`, `id_ed25519_sk`, `id_ecdsa.pub`, ...).
    static let sensitivePrefixes = [".env", "secret", "credential", "id_", "service-account", ".git-credentials"]
    /// `.env`: `prod.env`, `trello.env` and the like, which the `.env` prefix does not match.
    static let sensitiveSuffixes = [
        ".env", ".pem", ".key", ".p12", ".pfx", ".p8", ".ppk", ".keystore", ".jks", ".kdbx", ".gpg", ".asc",
        ".mobileprovision", ".tfstate", ".tfstate.backup", ".tfvars", ".xcconfig", ".sqlite", ".db",
    ]

    /// Case-insensitive: names of secrets, keys, credentials, environment files and git data.
    static func isSensitive(_ name: String) -> Bool {
        let folded = name.lowercased()
        return sensitiveNames.contains(folded) || sensitivePrefixes.contains(where: folded.hasPrefix)
            || sensitiveSuffixes.contains(where: folded.hasSuffix)
    }
}
