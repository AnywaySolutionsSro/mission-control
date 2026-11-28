import Foundation
import MCProtocol

/// Which project files may be served as artifacts, checked every time one is read: the same
/// file-identity rules as `ReadScope` (symlinks resolved, inside the project by path and by
/// identity), secrets refused by name anywhere in the path, and only regular files or bundle
/// directories within the size cap.
public struct ArtifactScope: Sendable {
    public enum Target: Equatable, Sendable {
        case file(path: String, size: Int64, modified: Date, identity: Identity)
        /// A bundle directory (`.app`, `.framework`, …); `size` is the sum of its files.
        case bundle(path: String, size: Int64, modified: Date)

        public var path: String {
            switch self {
            case .file(let path, _, _, _), .bundle(let path, _, _): path
            }
        }
    }

    /// A file's device and inode: what was checked is what gets read.
    public struct Identity: Equatable, Sendable {
        public let device: UInt64
        public let inode: UInt64

        public init(device: UInt64, inode: UInt64) {
            self.device = device
            self.inode = inode
        }
    }

    public enum Refusal: Error, Equatable, Sendable {
        /// Empty, absolute, `~`, `..`, NUL or control characters, or too long.
        case invalidPath
        case outside
        case sensitive
        case notFound
        /// Not a regular file or a bundle directory.
        case notServable
        case tooLarge

        public var code: ArtifactErrorCode {
            switch self {
            case .notFound: .notFound
            case .tooLarge: .tooLarge
            case .invalidPath, .outside, .sensitive, .notServable: .refused
            }
        }
    }

    /// Entries walked inside one bundle before it is refused as too large.
    public static let defaultMaxBundleEntries = 100_000

    private static let sensitiveNames: Set<String> = [
        ".env", ".netrc", ".npmrc", ".pypirc", ".git-credentials", ".git", ".ssh", ".aws", ".gnupg", ".docker",
        ".kube", ".azure", ".config", "credentials", "keychains", "secrets",
    ]
    private static let sensitivePrefixes = [".env.", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "credentials.", "secrets."]
    private static let sensitiveSuffixes = [
        ".pem", ".key", ".p12", ".pfx", ".p8", ".keystore", ".jks", ".keychain", ".keychain-db", ".ppk", ".gpg",
        ".secret", ".secrets",
    ]

    private let projectRoot: String
    private let home: String
    private let maxBytes: Int64
    private let maxBundleEntries: Int

    public init(
        projectRoot: String, home: String, maxBytes: Int64 = ArtifactLimits.maxDownloadBytes,
        maxBundleEntries: Int = ArtifactScope.defaultMaxBundleEntries
    ) {
        self.projectRoot = projectRoot
        self.home = home
        self.maxBytes = maxBytes
        self.maxBundleEntries = maxBundleEntries
    }

    /// Whether one path component names a secret (case-insensitively).
    public static func isSensitive(component: String) -> Bool {
        let name = CommandNormalizer.fold(component)
        return sensitiveNames.contains(name)
            || sensitivePrefixes.contains(where: name.hasPrefix)
            || sensitiveSuffixes.contains(where: name.hasSuffix)
    }

    /// What `relativePath` (relative to the project) names, if it may be served.
    public func check(_ relativePath: String) -> Result<Target, Refusal> {
        guard let components = Self.components(of: relativePath) else { return .failure(.invalidPath) }
        if components.contains(where: Self.isSensitive(component:)) { return .failure(.sensitive) }
        guard let root = PathResolver.resolve(projectRoot), let rootID = FileID(ArraySlice(root)) else {
            return .failure(.outside)
        }
        guard let resolved = PathResolver.resolve("/" + (root + components).joined(separator: "/")) else {
            return .failure(.notFound)
        }
        guard resolved.count > root.count, zip(root, resolved).allSatisfy({ Array($0.utf8) == Array($1.utf8) }),
              FileID.ancestors(of: resolved).contains(rootID)
        else { return .failure(.outside) }
        let absolute = "/" + resolved.joined(separator: "/")
        if resolved.dropFirst(root.count).contains(where: Self.isSensitive(component:))
            || ReadScope(projectRoot: URL(fileURLWithPath: projectRoot), cwd: nil, home: home).place(of: absolute) == .sensitive {
            return .failure(.sensitive)
        }
        return inspect(absolute)
    }

    /// The relative path's components, or nil when it is not a plain relative path.
    static func components(of relativePath: String) -> [String]? {
        guard !relativePath.isEmpty, relativePath.utf8.count <= ArtifactLimits.maxPathBytes,
              !relativePath.hasPrefix("/"), !relativePath.hasPrefix("~"),
              !relativePath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { return nil }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty, !components.contains(".."), !components.contains(".") else { return nil }
        return components
    }

    private func inspect(_ path: String) -> Result<Target, Refusal> {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .failure(.notFound) }
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            guard Int64(info.st_size) <= maxBytes else { return .failure(.tooLarge) }
            let identity = Identity(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
            return .success(.file(path: path, size: Int64(info.st_size), modified: modified, identity: identity))
        case S_IFDIR where ArtifactKind.isBundleDirectory(path):
            return bundleSize(path).map { .bundle(path: path, size: $0, modified: modified) }
        default:
            return .failure(.notServable)
        }
    }

    /// The bundle's total size, refusing it when it holds a secret or is too large. Symlinks
    /// inside are counted as links (ditto packs them as links, never their targets).
    private func bundleSize(_ path: String) -> Result<Int64, Refusal> {
        let walker = FileManager.default.enumerator(atPath: path)
        var total: Int64 = 0
        var entries = 0
        while let entry = walker?.nextObject() as? String {
            entries += 1
            guard entries <= maxBundleEntries else { return .failure(.tooLarge) }
            if Self.isSensitive(component: (entry as NSString).lastPathComponent) { return .failure(.sensitive) }
            var info = stat()
            if lstat(path + "/" + entry, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
                total += Int64(info.st_size)
                guard total <= maxBytes else { return .failure(.tooLarge) }
            }
        }
        return .success(total)
    }

    // MARK: - Reading

    public enum ReadError: Error, Equatable, Sendable {
        /// The file is gone, or changed identity or type since it was checked.
        case changed
    }

    /// Up to `length` bytes of a checked file from `offset`, and whether the end was
    /// reached. Opened without following a final symlink and re-identified by device and
    /// inode, so a swap after the check is refused.
    public static func read(_ path: String, identity: Identity, offset: Int64, length: Int) throws(ReadError) -> (Data, eof: Bool) {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw .changed }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              UInt64(info.st_dev) == identity.device, UInt64(info.st_ino) == identity.inode
        else { throw .changed }
        let size = Int64(info.st_size)
        let count = Int(max(0, min(Int64(length), size - offset)))
        var buffer = Data(count: count)
        // A file shrunk since fstat reads short: what was read is sent, and that is the end.
        let got = max(0, buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) })
        return (buffer.prefix(got), got < count || offset + Int64(got) >= size)
    }
}
