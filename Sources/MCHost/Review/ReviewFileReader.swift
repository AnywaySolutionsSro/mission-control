import Darwin
import Foundation
import MCCore
import MCProtocol

/// Reads a text file under a session's directory for the review's file viewer.
///
/// The path is relative, without `..`, and must lie inside the directory by path and by
/// file identity with every symlink resolved (`ReadScope.reviewPlace`); secrets and
/// project files that commonly hold credentials are refused by name, also when a symlink
/// leads to them. A symlink that leads out of the directory is refused before anything is
/// resolved (`PathGuard`), so a link onto a network volume is never followed. The resolved
/// file is opened without following a final symlink, and the
/// opened descriptor's own path is checked again, so a swap between the check and the
/// open is caught. Only regular UTF-8 files without NUL bytes, up to
/// `ReviewLimits.maxFileBytes`, are served.
public struct ReviewFileReader: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// The file's lines (without their LF or CRLF breaks) and its size.
        case text(lines: [String], byteSize: Int)
        case refused(String, byteSize: Int)
    }

    static let invalidPath = "invalid path"
    static let sensitive = "sensitive file"
    static let outside = "outside the project"
    static let notFound = "file not found"
    static let notRegular = "not a regular file"
    static let binary = "binary file"
    static let tooLarge = "too large"

    let home: String

    public init(home: String = NSHomeDirectory()) {
        self.home = home
    }

    // MARK: - Names

    /// A relative path of at most `ReviewLimits.maxPathBytes` bytes, without NUL, `~` or `..`.
    static func isValid(_ path: String) -> Bool {
        guard !path.isEmpty, path.utf8.count <= ReviewLimits.maxPathBytes, !path.utf8.contains(0),
              !path.hasPrefix("/"), !path.hasPrefix("~") else { return false }
        return !path.split(separator: "/").contains("..")
    }

    private static let sensitiveNames: Set<String> = [
        ".env", ".envrc", ".netrc", ".npmrc", ".pypirc", ".pgpass", ".git-credentials", ".htpasswd", "credentials",
        "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "secrets.json", "secrets.yml", "secrets.yaml",
    ]
    private static let harmlessEnvFiles: Set<String> = [".env.example", ".env.sample", ".env.template"]
    private static let sensitiveExtensions: Set<String> = ["pem", "key", "p12", "pfx", "jks", "keystore", "kdbx"]
    private static let sensitiveDirectories: Set<String> = [".git", ".ssh", ".aws", ".gnupg", ".docker", ".kube"]

    /// Names that commonly hold credentials, matched case-insensitively on every component.
    static func isSensitive(_ path: String) -> Bool {
        let components = path.split(separator: "/").map { $0.lowercased() }
        if components.contains(where: sensitiveDirectories.contains) { return true }
        guard let name = components.last else { return false }
        if sensitiveNames.contains(name) { return true }
        if name.hasPrefix(".env."), !harmlessEnvFiles.contains(name) { return true }
        let parts = name.split(separator: ".")
        return parts.count > 1 && sensitiveExtensions.contains(String(parts[parts.count - 1]))
    }

    // MARK: - Reading

    public func read(root: URL, path: String, maxBytes: Int = ReviewLimits.maxFileBytes) -> Outcome {
        guard Self.isValid(path) else { return .refused(Self.invalidPath, byteSize: 0) }
        guard !Self.isSensitive(path) else { return .refused(Self.sensitive, byteSize: 0) }
        let rootPath = root.path(percentEncoded: false)
        let scope = ReadScope(projectRoot: root, cwd: root, home: home)
        guard let realRoot = Self.realPath(rootPath) else { return .refused(Self.notFound, byteSize: 0) }
        guard PathGuard.staysInside(root: realRoot, relative: path) else { return .refused(Self.outside, byteSize: 0) }
        guard let resolved = Self.realPath(rootPath + "/" + path) else { return .refused(Self.notFound, byteSize: 0) }
        if let refusal = Self.check(resolved, realRoot: realRoot, scope: scope) { return .refused(refusal, byteSize: 0) }
        let fd = open(resolved, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .refused(Self.notFound, byteSize: 0) }
        defer { close(fd) }
        return Self.read(opened: fd, realRoot: realRoot, scope: scope, maxBytes: maxBytes)
    }

    /// Reads an opened descriptor after checking its type and its own path (`openedPath`,
    /// the kernel's `F_GETPATH`): a swap after the path check is caught here.
    static func read(
        opened fd: Int32, realRoot: String, scope: ReadScope, maxBytes: Int,
        openedPath: (Int32) -> String? = descriptorPath
    ) -> Outcome {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .refused(Self.notRegular, byteSize: 0) }
        if let refusal = Self.check(openedPath(fd), realRoot: realRoot, scope: scope) {
            return .refused(refusal, byteSize: 0)
        }
        let data = FileHandle(fileDescriptor: fd, closeOnDealloc: false).readData(ofLength: maxBytes + 1)
        let size = max(Int(info.st_size), data.count)
        guard size <= maxBytes else { return .refused(Self.tooLarge, byteSize: size) }
        guard !data.contains(0), let text = String(validating: data, as: UTF8.self) else {
            return .refused(Self.binary, byteSize: size)
        }
        return .text(lines: Self.lines(text), byteSize: data.count)
    }

    /// A resolved path must lie in the project by path and identity (`ReadScope`), and no
    /// component of it below the root may be a sensitive name. Nil is outside.
    static func check(_ resolved: String?, realRoot: String, scope: ReadScope) -> String? {
        guard let resolved else { return outside }
        switch scope.reviewPlace(of: resolved) {
        case .sensitive:
            return sensitive
        case .outside:
            return outside
        case .allowed:
            return isSensitive(String(resolved.dropFirst(realRoot.count))) ? sensitive : nil
        }
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The path the kernel holds for an open descriptor (`F_GETPATH`), or nil.
    static func descriptorPath(_ fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    /// Lines without their breaks (LF or CRLF); a final line break adds no empty line.
    static func lines(_ text: String) -> [String] {
        var lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    // MARK: - Chunks

    /// Up to `maxLines` lines from `startLine` (1-based), sanitized, within
    /// `ReviewLimits.chunkBytes`; or why the file is refused.
    public func chunk(
        sessionId: String, root: URL, path: String, startLine: Int, maxLines: Int = ReviewLimits.chunkLines
    ) -> FileChunk {
        let first = max(startLine, 1)
        switch read(root: root, path: path) {
        case .refused(let reason, let size):
            return FileChunk(sessionId: sessionId, path: path, startLine: first, lines: [], totalLines: 0, byteSize: size, refusal: reason)
        case .text(let lines, let size):
            var served: [String] = []
            var bytes = 0
            for line in lines.dropFirst(first - 1).prefix(max(maxLines, 1)) {
                let clean = ReviewText.line(line)
                guard served.isEmpty || bytes + clean.utf8.count <= ReviewLimits.chunkBytes else { break }
                served.append(clean)
                bytes += clean.utf8.count
            }
            return FileChunk(sessionId: sessionId, path: path, startLine: first, lines: served, totalLines: lines.count, byteSize: size)
        }
    }
}
