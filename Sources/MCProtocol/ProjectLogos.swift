import Foundation

/// The bounds of project logos, shared by the host (which enforces them) and the clients
/// (which check again what they are sent).
public enum ProjectLogoLimits {
    /// The largest image file accepted as a logo's source.
    public static let maxSourceBytes = 1 << 20
    /// A stored logo's longest side, in pixels.
    public static let maxPixels = 256
    /// A stored logo as PNG: it travels in one protocol line.
    public static let maxPNGBytes = 400 << 10
    /// A candidate's thumbnail: its longest side and its PNG.
    public static let thumbnailPixels = 96
    public static let maxThumbnailBytes = 48 << 10
    /// Candidates in one list, and their thumbnails together.
    public static let maxCandidates = 24
    public static let maxCandidateBytes = 480 << 10
    /// Candidates the supervisor may propose in one message, and their thumbnails together.
    public static let maxProposed = 6
    public static let maxProposedBytes = 96 << 10
    public static let maxPathBytes = 1_024
}

/// A project's logo as the host stores it: a PNG of at most `ProjectLogoLimits.maxPixels`,
/// named by the SHA-256 of its bytes so a client fetches each one once.
public struct ProjectLogo: Codable, Sendable, Hashable {
    public let projectPath: String
    /// Lower-case hex SHA-256 of `png`.
    public let hash: String
    public let png: Data

    public init(projectPath: String, hash: String, png: Data) {
        self.projectPath = projectPath
        self.hash = hash
        self.png = png
    }
}

/// An image in the project's repository that could be its logo, validated and rasterized by
/// the host. Only a suggestion: nothing is set until the user picks it.
public struct ProjectLogoCandidate: Codable, Sendable, Hashable, Identifiable {
    /// Relative to the project root; what `setProjectLogo` takes back.
    public let relativePath: String
    /// A PNG of at most `ProjectLogoLimits.thumbnailPixels`.
    public let thumbnail: Data

    public var id: String { relativePath }

    public init(relativePath: String, thumbnail: Data) {
        self.relativePath = relativePath
        self.thumbnail = thumbnail
    }
}
