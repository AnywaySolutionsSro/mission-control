import Darwin
import Foundation
import MCProtocol

/// The explicit projects, the folders' suggestions, and what each source contributed.
public struct ProjectScanReport: Sendable, Equatable {
    /// The projects the user added (P1): the only ones sessions and the supervisor may use.
    public let projects: [ProjectInfo]
    /// Folders in the folder sources that are not projects yet, sorted, at most
    /// `ProjectSourceLimits.maxSuggestions`.
    public let suggestions: [ProjectInfo]
    /// One per source, in order.
    public let statuses: [ProjectSourceStatus]
}

/// Lists projects and suggests more (W4-ROOTS, P1). An explicit project (a `.project`
/// source) is a project while it is a real folder that is not a linked worktree. A folder
/// source only suggests: its non-hidden, non-link child folders that carry the project
/// marker (`ProjectMarker.repository`), and (PRJ1) those without it that hold no repository
/// within the depth; with depth 2 a child without the marker that holds repositories yields
/// them instead of itself. Never suggested nor looked inside: linked worktrees, folders of
/// mostly worktrees, `toolFolders`, and anything inside `excluded` (Octopod's own session
/// worktrees). Projects already listed are not suggested. A folder two sources reach
/// (the same path, or the same directory through a linked root) is listed once, under the
/// first; explicit projects claim theirs before any folder.
public struct ProjectScanner: Sendable {
    public static let maxProjects = 1000
    /// Children examined across all sources before the scan stops.
    static let maxScanned = 5000
    /// Build output, dependency and tool folders (PRJ1): never suggested, nor looked inside.
    /// Housekeeping's build folders (`LeftoverScanner.buildFolders`) plus the ones only a
    /// suggestion needs to skip. Names match exactly.
    static let toolFolders = Set(LeftoverScanner.buildFolders).union(["Pods", "__pycache__", "venv"])

    static let missing = "Can’t be found on the Studio."
    static let unreadable = "Can’t be read."
    static let onNetwork = "On a network volume: not scanned."
    static let notFolder = "No longer a folder."
    static let worktree = "A git worktree of another project: not listed."

    private let entries: [(source: ProjectSource, url: URL)]
    private let excluded: [String]
    /// Real paths never suggested themselves, though looked inside (PRJ1).
    private let unsuggested: Set<String>
    private let attributes: @Sendable (URL) throws -> URLResourceValues
    private let mountFlags: @Sendable (String) -> UInt32?
    private let worktreeContainer: @Sendable (String) -> Bool
    private let budget: Int

    /// `excluded` are folders nothing inside of which is ever suggested; `unsuggested` are
    /// folders never suggested themselves, though what is inside them may be.
    public init(sources: [(source: ProjectSource, url: URL)], excluded: [String] = [], unsuggested: [String] = []) {
        self.init(sources: sources, excluded: excluded, unsuggested: unsuggested, attributes: Self.readAttributes)
    }

    init(
        sources: [(source: ProjectSource, url: URL)],
        excluded: [String] = [],
        unsuggested: [String] = [],
        attributes: @escaping @Sendable (URL) throws -> URLResourceValues,
        mountFlags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags,
        worktreeContainer: @escaping @Sendable (String) -> Bool = ProjectScanner.isWorktreeContainer,
        budget: Int = maxScanned
    ) {
        self.entries = sources
        self.excluded = excluded.map(Self.resolved)
        self.unsuggested = Set(unsuggested.map(Self.resolved))
        self.attributes = attributes
        self.mountFlags = mountFlags
        self.worktreeContainer = worktreeContainer
        self.budget = budget
    }

    /// A folder of mostly linked worktrees, build and tool folders aside (PRJ1): a folder
    /// of checkouts with a `node_modules` beside them is still one.
    @Sendable static func isWorktreeContainer(_ path: String) -> Bool {
        ProjectMarker.isWorktreeContainer(path, ignoring: toolFolders)
    }

    /// Whether `folder` holds a repository within `levels`, looked for as inside a source's
    /// plain folder (Detect, PRJ1); nil when it can't be listed or the budget ran out first.
    func holdsRepository(_ folder: URL, levels: Int) -> Bool? {
        var state = ScanState(budget: budget)
        var found: [Candidate] = []
        guard collectRepositories(in: folder, levels: levels, into: &found, state: &state) else { return nil }
        if !found.isEmpty { return true }
        return state.exhausted ? nil : false
    }

    @Sendable static func readAttributes(_ url: URL) throws -> URLResourceValues {
        try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    }

    /// Scans every source; one that cannot be scanned yields nothing and says why.
    public func report() -> ProjectScanReport {
        var state = ScanState(budget: budget)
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

    /// Adds the suggestions under a source's `folder`; false when it cannot be listed. A
    /// repository is one. A plain folder yields the repositories inside it within the
    /// remaining `levels`, or, when it holds none, is one itself (PRJ1): only once it was
    /// listed and looked through to the last level before the budget ran out.
    private func collect(in folder: URL, levels: Int, into found: inout [Candidate], state: inout ScanState) -> Bool {
        guard let children = children(of: folder) else { return false }
        for child in children {
            guard state.spend() else { break }
            guard let marker = folderMarker(child), !worktreeContainer(child.path) else { continue }
            let offered = !unsuggested.contains(Self.resolved(child.path))
            guard marker == .unmarked else {
                if offered { found.append(candidate(child, marker: marker)) }
                continue
            }
            var repositories: [Candidate] = []
            let listed = levels == 1 || collectRepositories(in: child, levels: levels - 1, into: &repositories, state: &state)
            if !repositories.isEmpty {
                found += repositories
            } else if offered && listed && !state.exhausted {
                found.append(candidate(child, marker: marker))
            }
        }
        return true
    }

    /// Adds the repositories under `folder` (a plain folder inside a source); false when it
    /// cannot be listed. Above the last level a plain child groups more one level down.
    private func collectRepositories(in folder: URL, levels: Int, into found: inout [Candidate], state: inout ScanState) -> Bool {
        guard let children = children(of: folder) else { return false }
        for child in children {
            guard state.spend() else { break }
            // A last-level plain folder is neither suggested nor looked inside: no container check.
            guard let marker = folderMarker(child), marker == .repository || levels > 1,
                  !worktreeContainer(child.path)
            else { continue }
            if marker == .repository {
                found.append(candidate(child, marker: marker))
            } else if levels > 1 {
                // A folder that cannot be listed one level down is just skipped.
                _ = collectRepositories(in: child, levels: levels - 1, into: &found, state: &state)
            }
        }
        return true
    }

    /// The visible entries of `folder`, sorted, or nil when it cannot be listed.
    private func children(of folder: URL) -> [URL]? {
        try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        ).sorted { $0.path < $1.path }
    }

    /// The marker of `child` (from a listing that skips hidden entries) when it may be
    /// suggested or looked inside: a real folder, not a build or tool folder, not excluded,
    /// not a linked worktree, and not a folder whose `.git` is no marker (a link, a FIFO, an
    /// unreadable, oversized or foreign file: fails closed). Nil otherwise. The caller
    /// checks for a folder of worktrees where the answer matters.
    private func folderMarker(_ child: URL) -> ProjectMarker? {
        guard !Self.toolFolders.contains(child.lastPathComponent), let values = try? attributes(child),
              Self.isRealDirectory(values), !isExcluded(child.path)
        else { return nil }
        switch ProjectMarker.of(child.path) {
        case .repository: return .repository
        case .unmarked where !ProjectMarker.hasDotGit(child.path): return .unmarked
        case .unmarked, .linkedWorktree: return nil
        }
    }

    /// Inside one of `excluded`, wherever links on the way lead.
    private func isExcluded(_ path: String) -> Bool {
        let real = Self.resolved(path)
        return excluded.contains { real == $0 || real.hasPrefix($0 + "/") }
    }

    /// `hasGit` is the marker's: a `.git` that isn't git's own is no repository.
    private func candidate(_ url: URL, marker: ProjectMarker) -> Candidate {
        Candidate(url: url, identity: Self.identity(of: url.path), hasGit: marker == .repository)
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
    /// A child went unexamined because the budget ran out.
    var exhausted = false
    var claimed: Set<AnyHashable> = []
    /// The explicit projects' folders.
    var explicit: Set<AnyHashable> = []

    /// One more child examined, while the budget lasts.
    mutating func spend() -> Bool {
        guard budget > 0 else {
            exhausted = true
            return false
        }
        budget -= 1
        return true
    }

    /// Lists the candidate unless an earlier source did; false when it was already listed.
    mutating func claim(_ candidate: Candidate) -> Bool {
        claimed.insert(candidate.identity).inserted
    }
}
