import Darwin
import Foundation
import MCProtocol

public enum ProjectScannerError: Error, Equatable, Sendable {
    case unreadableRoot(String)
}

/// Every project the sources yield, each listed once, and what each source contributed.
public struct ProjectScanReport: Sendable, Equatable {
    public let projects: [ProjectInfo]
    /// One per source, in order.
    public let statuses: [ProjectSourceStatus]
    /// The folder sources that could not be listed.
    let unreadable: [String]
}

/// Finds projects (W4-ROOTS). A folder source yields its non-hidden, non-symlink child
/// folders, git repositories or not; with depth 2 a child that is not a repository groups
/// projects instead, and its own child folders are the projects. A single-project source
/// is one project itself. A project two sources reach (the same path,
/// or the same directory through a linked root) is listed once, under the first.
public struct ProjectScanner: Sendable {
    public static let maxProjects = 1000
    /// Children examined across all sources before the scan stops.
    static let maxScanned = 5000

    static let missing = "Can’t be found on the Studio."
    static let unreadable = "Can’t be read."
    static let onNetwork = "On a network volume: not scanned."
    static let notFolder = "No longer a folder."

    private let entries: [(source: ProjectSource, url: URL)]
    private let attributes: @Sendable (URL) throws -> URLResourceValues
    private let mountFlags: @Sendable (String) -> UInt32?

    /// Folders of repositories, one level deep.
    public init(roots: [URL]) {
        self.init(sources: roots.map { (ProjectSource(path: $0.path), $0) })
    }

    public init(sources: [(source: ProjectSource, url: URL)]) {
        self.init(sources: sources, attributes: Self.readAttributes)
    }

    init(roots: [URL], attributes: @escaping @Sendable (URL) throws -> URLResourceValues) {
        self.init(sources: roots.map { (ProjectSource(path: $0.path), $0) }, attributes: attributes)
    }

    init(
        sources: [(source: ProjectSource, url: URL)],
        attributes: @escaping @Sendable (URL) throws -> URLResourceValues,
        mountFlags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags
    ) {
        self.entries = sources
        self.attributes = attributes
        self.mountFlags = mountFlags
    }

    @Sendable static func readAttributes(_ url: URL) throws -> URLResourceValues {
        try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    }

    /// The projects; throws when a folder source cannot be listed.
    public func scan() throws -> [ProjectInfo] {
        let report = report()
        if let root = report.unreadable.first { throw ProjectScannerError.unreadableRoot(root) }
        return report.projects
    }

    /// Scans every source; one that cannot be scanned yields nothing and says why.
    public func report() -> ProjectScanReport {
        var state = ScanState(budget: Self.maxScanned)
        var statuses: [ProjectSourceStatus] = []
        var unreadable: [String] = []
        for entry in entries {
            let (found, problem) = candidates(of: entry, state: &state)
            if problem == Self.unreadable || problem == Self.missing { unreadable.append(entry.url.path) }
            let shared = found.filter { !state.claim($0) }.count
            statuses.append(ProjectSourceStatus(
                source: entry.source, projectCount: found.count, sharedCount: shared, problem: problem))
        }
        let sorted = state.found.sorted { ($0.name, $0.path) < ($1.name, $1.path) }
        return ProjectScanReport(projects: Array(sorted.prefix(Self.maxProjects)), statuses: statuses, unreadable: unreadable)
    }

    private func candidates(
        of entry: (source: ProjectSource, url: URL), state: inout ScanState
    ) -> ([Candidate], String?) {
        guard let flags = mountFlags(entry.url.path) else { return ([], Self.missing) }
        guard PathGuard.isLocal(flags: flags) else { return ([], Self.onNetwork) }
        switch entry.source.kind {
        case .project:
            guard let values = try? attributes(entry.url), Self.isRealDirectory(values) else {
                return ([], Self.notFolder)
            }
            return ([candidate(entry.url)], nil)
        case .folder:
            var found: [Candidate] = []
            guard collect(in: Self.followingRootLink(entry.url), levels: entry.source.depth, into: &found, state: &state) else {
                return ([], Self.unreadable)
            }
            return (found, nil)
        }
    }

    /// Adds the projects under `folder`; false when it cannot be listed. On the last level
    /// every folder is a project, git or not; above it a repository is one and any other
    /// folder groups projects one level down.
    private func collect(in folder: URL, levels: Int, into found: inout [Candidate], state: inout ScanState) -> Bool {
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
        else { return false }
        for child in children.sorted(by: { $0.path < $1.path }) {
            guard state.spend() else { break }
            guard let values = try? attributes(child), Self.isRealDirectory(values) else { continue }
            let project = candidate(child)
            if levels > 1 && !project.hasGit {
                // A folder that cannot be listed one level down is just skipped.
                _ = collect(in: child, levels: levels - 1, into: &found, state: &state)
            } else {
                found.append(project)
            }
        }
        return true
    }

    private func candidate(_ url: URL) -> Candidate {
        Candidate(
            url: url, identity: Self.identity(of: url.path),
            hasGit: FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path))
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
}

/// What one scan has found and how much of its budget is left.
private struct ScanState {
    var budget: Int
    var found: [ProjectInfo] = []
    var claimed: Set<AnyHashable> = []

    /// One more child examined, while the budget lasts.
    mutating func spend() -> Bool {
        guard budget > 0 else { return false }
        budget -= 1
        return true
    }

    /// Lists the candidate unless an earlier source did; false when it was already listed.
    mutating func claim(_ candidate: Candidate) -> Bool {
        guard claimed.insert(candidate.identity).inserted else { return false }
        // A repository's `hasGit` stays nil: what every host before W4-ROOTS sent.
        found.append(ProjectInfo(
            name: candidate.url.lastPathComponent, path: candidate.url.path, hasGit: candidate.hasGit ? nil : false))
        return true
    }
}
