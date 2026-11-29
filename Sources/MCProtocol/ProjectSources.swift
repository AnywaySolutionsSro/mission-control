import Foundation

/// An entry of the host's project list (W4-ROOTS, P1): a folder whose repositories the host
/// suggests as projects, or one project the user added explicitly. Only explicit projects
/// are projects: sessions, the supervisor, the project page and git accept nothing else.
public enum ProjectSourceKind: String, Codable, Sendable, Hashable, CaseIterable {
    case folder, project

    /// A kind from a newer peer reads as `.folder`, the behaviour every host has.
    public init(from decoder: any Decoder) throws {
        self = ProjectSourceKind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .folder
    }
}

/// The bounds every peer applies to project sources.
public enum ProjectSourceLimits {
    /// Folder sources, at most.
    public static let maxSources = 32
    /// Explicit projects, at most.
    public static let maxProjects = 200
    /// Suggestions all sources together offer, at most (P1).
    public static let maxSuggestions = 200
    public static let maxPathBytes = 1_024
    /// A folder's repositories are looked for this many levels down at most.
    public static let depths: ClosedRange<Int> = 1...2
    /// Directory names a browse answers with at most.
    public static let maxListed = 200
    /// Project names a preview shows at most.
    public static let maxSampleNames = 8

    /// `depth` clamped into `depths` (an older or newer peer's value is never trusted).
    public static func depth(_ depth: Int?) -> Int {
        min(max(depth ?? depths.lowerBound, depths.lowerBound), depths.upperBound)
    }
}

/// One configured source: the path as stored (`~/…` or absolute), its kind and, for a
/// folder, how deep its repositories may sit (1: direct children; 2: also their children).
public struct ProjectSource: Codable, Sendable, Hashable {
    public let path: String
    public let kind: ProjectSourceKind
    public let depth: Int

    public init(path: String, kind: ProjectSourceKind = .folder, depth: Int = 1) {
        self.path = path
        self.kind = kind
        self.depth = depth
    }

    private enum CodingKeys: String, CodingKey { case path, kind, depth }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        kind = try container.decodeIfPresent(ProjectSourceKind.self, forKey: .kind) ?? .folder
        depth = ProjectSourceLimits.depth(try container.decodeIfPresent(Int.self, forKey: .depth))
    }
}

/// A source as the host last scanned it.
public struct ProjectSourceStatus: Codable, Sendable, Hashable, Identifiable {
    public let source: ProjectSource
    /// A folder: the suggestions it offers; an explicit project: 1, or 0 when it is gone.
    public let projectCount: Int
    /// Of those, how many another source listed first (each project is listed once).
    public let sharedCount: Int
    /// Why it yields nothing it could (unreadable, gone, on a network volume), if so.
    public let problem: String?
    /// A folder's suggestions (P1): repositories in it that are not projects yet, sorted, at
    /// most `ProjectSourceLimits.maxSuggestions`. Absent from a host that predates them.
    public let suggestions: [ProjectInfo]

    public var id: String { source.path }

    public init(
        source: ProjectSource, projectCount: Int, sharedCount: Int = 0, problem: String? = nil,
        suggestions: [ProjectInfo] = []
    ) {
        self.source = source
        self.projectCount = projectCount
        self.sharedCount = sharedCount
        self.problem = problem
        self.suggestions = Array(suggestions.prefix(ProjectSourceLimits.maxSuggestions))
    }

    private enum CodingKeys: String, CodingKey { case source, projectCount, sharedCount, problem, suggestions }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            source: try container.decode(ProjectSource.self, forKey: .source),
            projectCount: try container.decode(Int.self, forKey: .projectCount),
            sharedCount: try container.decodeIfPresent(Int.self, forKey: .sharedCount) ?? 0,
            problem: try container.decodeIfPresent(String.self, forKey: .problem),
            suggestions: try container.decodeIfPresent([ProjectInfo].self, forKey: .suggestions) ?? [])
    }
}

/// What adding `path` would do, before anything is changed.
public struct ProjectSourcePreview: Codable, Sendable, Hashable {
    /// The path as asked (the client matches the answer to its field with it).
    public let path: String
    /// The kind it would be added as: the one asked for, or the one the host detected.
    public let kind: ProjectSourceKind?
    public let depth: Int
    public let projectCount: Int
    /// A few of the projects' names, sorted.
    public let sampleNames: [String]
    /// The home folder itself: added only once the user confirms it.
    public let needsConfirmation: Bool
    /// Why it cannot be added, or nil.
    public let refusal: String?

    public init(
        path: String, kind: ProjectSourceKind?, depth: Int, projectCount: Int = 0, sampleNames: [String] = [],
        needsConfirmation: Bool = false, refusal: String? = nil
    ) {
        self.path = path
        self.kind = kind
        self.depth = depth
        self.projectCount = projectCount
        self.sampleNames = sampleNames
        self.needsConfirmation = needsConfirmation
        self.refusal = refusal
    }
}

/// The child directories of an allowed directory on the host: names only, never what is
/// inside them, at most `ProjectSourceLimits.maxListed`.
public struct DirectoryListing: Codable, Sendable, Hashable {
    /// The path as asked.
    public let path: String
    public let names: [String]
    /// More directories than were listed.
    public let truncated: Bool
    /// Why it cannot be browsed, or nil.
    public let refusal: String?

    public init(path: String, names: [String], truncated: Bool = false, refusal: String? = nil) {
        self.path = path
        self.names = names
        self.truncated = truncated
        self.refusal = refusal
    }
}
