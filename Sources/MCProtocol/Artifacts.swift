import CryptoKit
import Foundation

/// Session artifacts (spec §7a): files a session made or changed, build outputs and pinned
/// paths, listed, previewed and downloaded over the control connection.
public enum ArtifactLimits {
    /// The most one `readArtifactChunk`/`readDownloadChunk` may ask for. Base64 makes it
    /// about 683 KiB on the wire, well inside `LineCodec.maxLineBytes`.
    public static let maxChunkBytes = 512 * 1024
    /// The largest file or packed bundle the host serves.
    public static let maxDownloadBytes: Int64 = 2 * 1024 * 1024 * 1024
    /// The most artifacts one listing carries.
    public static let maxListed = 500
    /// The longest relative path accepted (bytes).
    public static let maxPathBytes = 1024
}

public enum ArtifactKind: String, Codable, Sendable, Hashable, CaseIterable {
    case html, pdf, image, markdown, text, archive, appBundle, diskImage, package, other

    /// A newer host's kind decodes as `.other`.
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .other
    }

    private static let byExtension: [String: ArtifactKind] = {
        var table: [String: ArtifactKind] = [:]
        let groups: [(ArtifactKind, [String])] = [
            (.html, ["html", "htm", "xhtml"]),
            (.pdf, ["pdf"]),
            (.image, ["png", "jpg", "jpeg", "gif", "heic", "tiff", "tif", "bmp", "webp", "svg", "icns"]),
            (.markdown, ["md", "markdown", "mdown"]),
            (.text, [
                "txt", "log", "json", "csv", "tsv", "xml", "yaml", "yml", "toml", "swift", "js", "ts", "py",
                "rb", "go", "rs", "c", "h", "m", "cpp", "css", "sh", "sql", "plist", "strings",
            ]),
            (.archive, ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "xcarchive"]),
            (.appBundle, ["app", "framework", "bundle", "appex", "plugin"]),
            (.diskImage, ["dmg", "iso"]),
            (.package, ["pkg", "ipa", "apk", "aab", "deb", "rpm", "msi"]),
        ]
        for (kind, extensions) in groups {
            for ext in extensions { table[ext] = kind }
        }
        return table
    }()

    /// The kind of `path` by its extension; a directory is a bundle only with a bundle extension.
    public static func classify(_ path: String, isDirectory: Bool) -> ArtifactKind {
        let ext = (path as NSString).pathExtension.lowercased()
        let kind = byExtension[ext] ?? .other
        guard isDirectory else { return kind == .appBundle ? .other : kind }
        return kind == .appBundle || kind == .archive ? kind : .other
    }

    /// A directory the host packs with `ditto` before sending (never a plain folder).
    public static func isBundleDirectory(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return byExtension[ext] == .appBundle || ext == "xcarchive"
    }
}

public enum ArtifactOrigin: String, Codable, Sendable, Hashable, CaseIterable {
    case changedInGit, buildOutput, pinned
    /// A path the agent wrote in one of its messages (A2).
    case mentioned

    /// A newer host's origin decodes as `.buildOutput`.
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .buildOutput
    }
}

/// Which folder an artifact's `relativePath` is relative to (A2).
public enum ArtifactRoot: String, Codable, Sendable, Hashable, CaseIterable {
    /// The session's project (or worktree).
    case project
    /// The session's own Claude Code scratchpad,
    /// `/private/tmp/claude-<uid>/<project>/<session id>/scratchpad`.
    case scratchpad

    /// A newer host's root decodes as `.project`.
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .project
    }
}

public struct ArtifactInfo: Codable, Sendable, Hashable, Identifiable {
    /// `ArtifactInfo.id(for:root:)` of `relativePath`.
    public let id: String
    /// The folder `relativePath` is relative to: the project, or the scratchpad (`root`).
    public let projectPath: String
    public let relativePath: String
    public let kind: ArtifactKind
    public let sizeBytes: Int64
    public let modifiedAt: Date
    public let isDirectory: Bool
    public let origin: ArtifactOrigin
    /// Nil for the project (and from an older host), so an older client reads the same line.
    public let root: ArtifactRoot?

    public init(
        projectPath: String, relativePath: String, kind: ArtifactKind, sizeBytes: Int64, modifiedAt: Date,
        isDirectory: Bool, origin: ArtifactOrigin, root: ArtifactRoot = .project
    ) {
        id = Self.id(for: relativePath, root: root)
        self.root = root == .project ? nil : root
        self.projectPath = projectPath
        self.relativePath = relativePath
        self.kind = kind
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.isDirectory = isDirectory
        self.origin = origin
    }

    /// A stable id: the first 16 bytes of the SHA-256 of the relative path, in hex. A
    /// scratchpad path is hashed as `scratchpad:<path>`, so it never takes a project path's id.
    public static func id(for relativePath: String, root: ArtifactRoot = .project) -> String {
        let key = root == .project ? relativePath : root.rawValue + ":" + relativePath
        return SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// In the session's scratchpad rather than its project.
    public var isInScratchpad: Bool { root == .scratchpad }

    /// The last path component (the file or bundle name).
    public var name: String { (relativePath as NSString).lastPathComponent }
}

/// Why the host refused an artifact request. A newer host's code decodes as `.failed`.
public enum ArtifactErrorCode: String, Codable, Sendable, Hashable, CaseIterable {
    /// No such artifact, or it is gone.
    case notFound
    /// Outside the project, a symlink escape, a sensitive file, or not a file or bundle.
    case refused
    case tooLarge
    /// Too many chunk reads: retry after a short wait.
    case rateLimited
    /// A download is already being prepared for this client.
    case busy
    /// The prepared download expired or belonged to an earlier connection: prepare again.
    case unknownDownload
    case failed

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .failed
    }

    /// Worth retrying after a pause (the same request may succeed).
    public var isTransient: Bool { self == .rateLimited || self == .busy }
}

/// A directory or bundle packed by the host, ready to be read with `readDownloadChunk`.
public struct PreparedDownload: Codable, Sendable, Hashable {
    public let artifactId: String
    public let downloadId: UUID
    public let sizeBytes: Int64
    /// Lowercase hex SHA-256 of the whole zip.
    public let sha256: String

    public init(artifactId: String, downloadId: UUID, sizeBytes: Int64, sha256: String) {
        self.artifactId = artifactId
        self.downloadId = downloadId
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
    }
}
