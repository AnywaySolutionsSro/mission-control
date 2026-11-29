import Darwin
import Foundation
import MCProtocol

/// The explicit projects, the folders' suggestions, and what each source contributed.
public struct ProjectScanReport: Sendable, Equatable {
    /// The projects the user added (P1): the only ones sessions and the supervisor may use.
    public let projects: [ProjectInfo]
    /// Repositories in the folder sources that are not projects yet, sorted, at most
    /// `ProjectSourceLimits.maxSuggestions`.
    public let suggestions: [ProjectInfo]
    /// One per source, in order.
    public let statuses: [ProjectSourceStatus]
}

/// Lists projects and suggests more (W4-ROOTS, P1). An explicit project (a `.project`
/// source) is a project while it is a real folder that is not a linked worktree. A folder
/// source only suggests: its non-hidden, non-link child folders that carry the project
/// marker (`ProjectMarker.repository`); with depth 2 a child without one groups suggestions
/// one level down. Never suggested: linked worktrees, folders of mostly worktrees (nor
/// anything inside them), anything inside `excluded` (Octopod's own session worktrees),
/// folders without the marker, and projects already listed. A folder two sources reach
/// (the same path, or the same directory through a linked root) is listed once, under the
/// first; explicit projects claim theirs before any folder.
public struct ProjectScanner: Sendable {
    public static let maxProjects = 1000
    /// Children examined across all sources before the scan stops.
    static let maxScanned = 5000

    static let missing = "Can’t be found on the Studio."
    static let unreadable = "Can’t be read."
    static let onNetwork = "On a network volume: not scanned."
    static let notFolder = "No longer a folder."
    static let worktree = "A git worktree of another project: not listed."

    private let entries: [(source: ProjectSource, url: URL)]
    private let excluded: [String]
    private let attributes: @Sendable (URL) throws -> URLResourceValues
    private let mountFlags: @Sendable (String) -> UInt32?

    /// `excluded` are folders nothing inside of which is ever suggested.
    public init(sources: [(source: ProjectSource, url: URL)], excluded: [String] = []) {
        self.init(sources: sources, excluded: excluded, attributes: Self.readAttributes)
    }

    init(
        sources: [(source: ProjectSource, url: URL)],
        excluded: [String] = [],
        attributes: @escaping @Sendable (URL) throws -> URLResourceValues,
        mountFlags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags
    ) {
        self.entries = sources
        self.excluded = excluded.map(Self.resolved)
        self.attributes = attributes
        self.mountFlags = mountFlags
    }

    @Sendable static func readAttributes(_ url: URL) throws -> URLResourceValues {
        try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    }

    /// Scans every source; one that cannot be scanned yields nothing and says why.
    public func report() -> ProjectScanReport {
        var state = ScanState(budget: Self.maxScanned)
        var statuses: [Int: ProjectSourceStatus] = [:]
        var projects: [ProjectInfo] = []
        var suggestions: [ProjectInfo] = []
        // Explicit projects first: a folder never suggests one of them.
        for (index, entry) in entries.enumerated() where entry.source.kind == .project {
            let (found, problem) = explicitCandidate(entry)
            let claimed = found.filter { state.claim($0) }
            state.explicit.formUnion(claimed.map(\.identity))
            projects += claimed.map(\.info)
            statuses[index] = ProjectSourceStatus(source: entry.source, projectCount: claimed.count, problem: problem)
        }
        for (index, entry) in entries.enumerated() where entry.source.kind != .project {
            let (all, problem) = folderCandidates(entry, state: &state)
            // A project already added is neither suggested nor counted as shared.
            let found = all.filter { !state.explicit.contains($0.identity) }
            let offered = found.filter { state.claim($0) }
            let shown = offered.prefix(ProjectSourceLimits.maxSuggestions - suggestions.count).map(\.info)
            suggestions += shown
            statuses[index] = ProjectSourceStatus(
                source: entry.source, projectCount: offered.count, sharedCount: found.count - offered.count,
                problem: problem, suggestions: Self.sorted(shown))
        }
        return ProjectScanReport(
            projects: Array(Self.sorted(projects).prefix(Self.maxProjects)), suggestions: Self.sorted(suggestions),
            statuses: entries.indices.compactMap { statuses[$0] })
    }

    private func explicitCandidate(_ entry: (source: ProjectSource, url: URL)) -> ([Candidate], String?) {
        guard let flags = mountFlags(entry.url.path) else { return ([], Self.missing) }
        guard PathGuard.isLocal(flags: flags) else { return ([], Self.onNetwork) }
        guard let values = try? attributes(entry.url), Self.isRealDirectory(values) else { return ([], Self.notFolder) }
        let marker = ProjectMarker.of(entry.url.path)
        guard marker != .linkedWorktree, !isExcluded(entry.url.path) else { return ([], Self.worktree) }
        return ([candidate(entry.url, marker: marker)], nil)
    }

    private func folderCandidates(
        _ entry: (source: ProjectSource, url: URL), state: inout ScanState
    ) -> ([Candidate], String?) {
        guard let flags = mountFlags(entry.url.path) else { return ([], Self.missing) }
        guard PathGuard.isLocal(flags: flags) else { return ([], Self.onNetwork) }
        var found: [Candidate] = []
        guard collect(in: Self.followingRootLink(entry.url), levels: entry.source.depth, into: &found, state: &state) else {
            return ([], Self.unreadable)
        }
        return (found, nil)
    }

    /// Adds the suggestions under `folder`; false when it cannot be listed. A child with the
    /// marker is one; above the last level a child without it groups more one level down.
    private func collect(in folder: URL, levels: Int, into found: inout [Candidate], state: inout ScanState) -> Bool {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
        else { return false }
        for child in children.sorted(by: { $0.path < $1.path }) {
            guard state.spend() else { break }
            guard let values = try? attributes(child), Self.isRealDirectory(values), !isExcluded(child.path) else {
                continue
            }
            let marker = ProjectMarker.of(child.path)
            guard marker == .repository || (marker == .unmarked && levels > 1),
                  !ProjectMarker.isWorktreeContainer(child.path)
            else { continue }
            if marker == .repository {
                found.append(candidate(child, marker: marker))
            } else {
                // A folder that cannot be listed one level down is just skipped.
                _ = collect(in: child, levels: levels - 1, into: &found, state: &state)
            }
        }
        return true
    }

    /// Inside one of `excluded`, wherever links on the way lead.
    private func isExcluded(_ path: String) -> Bool {
        let real = Self.resolved(path)
        return excluded.contains { real == $0 || real.hasPrefix($0 + "/") }
    }

    private func candidate(_ url: URL, marker: ProjectMarker) -> Candidate {
        let hasGit = marker == .repository || FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path)
        return Candidate(url: url, identity: Self.identity(of: url.path), hasGit: hasGit)
    }

    static func sorted(_ projects: [ProjectInfo]) -> [ProjectInfo] {
        projects.sorted { ($0.name, $0.path) < ($1.name, $1.path) }
    }

    /// A source that is itself a link is listed where it leads (the user named it; links
    /// inside a source are still never followed).
    static func followingRootLink(_ url: URL) -> URL {
        guard let target = PathGuard.link(at: url.path) else { return url }
        return target.hasPrefix("/") ? URL(fileURLWithPath: target) : url.deletingLastPathComponent().appendingPathComponent(target)
    }

    static func isRealDirectory(_ values: URLResourceValues) -> Bool {
        values.isDirectory == true && values.isSymbolicLink != true
    }

    /// `path` with every link resolved, or as it is when it cannot be.
    static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    /// The directory's device and inode (one folder reached through two paths is one), or
    /// its path when it cannot be read.
    static func identity(of path: String) -> AnyHashable {
        var info = stat()
        guard stat(path, &info) == 0 else { return AnyHashable(path) }
        return AnyHashable([Int64(info.st_dev), Int64(info.st_ino)])
    }
}

private struct Candidate {
    let url: URL
    let identity: AnyHashable
    let hasGit: Bool

    /// A repository's `hasGit` stays nil: what every host before W4-ROOTS sent.
    var info: ProjectInfo {
        ProjectInfo(name: url.lastPathComponent, path: url.path, hasGit: hasGit ? nil : false)
    }
}

/// What one scan has examined and listed, and how much of its budget is left.
private struct ScanState {
    var budget: Int
    var claimed: Set<AnyHashable> = []
    /// The explicit projects' folders.
    var explicit: Set<AnyHashable> = []

    /// One more child examined, while the budget lasts.
    mutating func spend() -> Bool {
        guard budget > 0 else { return false }
        budget -= 1
        return true
    }

    /// Lists the candidate unless an earlier source did; false when it was already listed.
    mutating func claim(_ candidate: Candidate) -> Bool {
        claimed.insert(candidate.identity).inserted
    }
}
