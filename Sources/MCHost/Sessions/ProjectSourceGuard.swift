import Darwin
import Foundation
import MCProtocol

/// The host's checks on a path a client wants to add as a project source or project, or
/// browse (W4-ROOTS, P1). Adding a source widens what sessions and the supervisor can reach, so the
/// path must be an existing, local directory of this user, outside the system folders.
struct ProjectSourceGuard: Sendable {
    enum Refusal: Error, Equatable, Sendable {
        case notAbsolute, notPlain, hidden, wholeDisk, system, missing, link, notDirectory, notOwned, network
        case homeAsProject, duplicate, tooMany, depth, unconfirmedHome
        case outsideSources, worktree, alreadyProject, tooManyProjects

        var message: String {
            switch self {
            case .notAbsolute: "Use a full path: it starts with / or ~."
            case .notPlain: "Use a plain path, without “.” or “..”."
            case .hidden: "Hidden folders can’t be project sources."
            case .wholeDisk: "The whole disk can’t be a project source."
            case .system: "System folders can’t be project sources."
            case .missing: "There’s no folder at that path on the Studio."
            case .link: "That’s a link: add the folder it points to."
            case .notDirectory: "That’s a file, not a folder."
            case .notOwned: "That folder belongs to another user."
            case .network: "Folders on network volumes can’t be project sources."
            case .homeAsProject: "Your home folder can only be added as a folder of projects."
            case .duplicate: "That folder is already a project source."
            case .tooMany: "There are already \(ProjectSourceLimits.maxSources) project sources."
            case .depth: "Look 1 or 2 levels deep."
            case .unconfirmedHome: "Adding your whole home folder needs your confirmation."
            case .outsideSources: "Projects come from inside a project source: add the folder that holds it first."
            case .worktree: "That’s a git worktree of another project: add the project itself."
            case .alreadyProject: "That project is already in Projects."
            case .tooManyProjects: "There are already \(ProjectSourceLimits.maxProjects) projects."
            }
        }
    }

    /// A path that passed: as stored (`~/…` inside home) and expanded.
    struct Checked: Equatable, Sendable {
        let stored: String
        let expanded: String
        let isHome: Bool
    }

    /// Never sources, nor anything inside them.
    static let systemTrees = [
        "/System", "/Library", "/Applications", "/usr", "/bin", "/sbin", "/etc", "/private/etc", "/dev", "/cores",
        "/opt", "/Network",
    ]
    /// Never sources themselves (what is inside may be).
    static let systemFolders = ["/Users", "/Volumes", "/private", "/private/var", "/var", "/tmp", "/private/tmp"]
    /// Inside the home folder.
    static let homeTrees = ["Library", "Applications"]

    let home: String
    let uid: uid_t
    let mountFlags: @Sendable (String) -> UInt32?

    init(home: String, uid: uid_t = getuid(), mountFlags: @escaping @Sendable (String) -> UInt32? = PathGuard.mountFlags) {
        self.home = home
        self.uid = uid
        self.mountFlags = mountFlags
    }

    /// The checks every use shares: shape, place, and what is on disk.
    func check(_ raw: String) -> Result<Checked, Refusal> {
        let path = Self.trimmed(raw)
        guard HostConfig.isStorablePath(path) else { return .failure(.notAbsolute) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !parts.contains(where: { $0 == "." || $0 == ".." || ($0.isEmpty && path != "/") }) else {
            return .failure(.notPlain)
        }
        guard !parts.contains(where: { $0.hasPrefix(".") }) else { return .failure(.hidden) }
        let expanded = HostConfig.expand(path, home: home)
        if let refusal = placeRefusal(expanded) { return .failure(refusal) }
        var info = stat()
        guard lstat(expanded, &info) == 0 else { return .failure(.missing) }
        guard info.st_mode & S_IFMT != S_IFLNK else { return .failure(.link) }
        guard info.st_mode & S_IFMT == S_IFDIR else { return .failure(.notDirectory) }
        guard info.st_uid == uid else { return .failure(.notOwned) }
        guard PathGuard.isLocal(flags: mountFlags(expanded)) else { return .failure(.network) }
        // A linked folder on the way may lead into a system folder.
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
        if let refusal = placeRefusal(resolved) { return .failure(refusal) }
        return .success(Checked(stored: stored(expanded), expanded: expanded, isHome: expanded == home))
    }

    /// The source `raw` would be added as, and whether it needs the user's confirmation
    /// (the home folder itself); `existing` are the sources configured now. A project
    /// (P1: an explicit one) must lie inside a folder source and not be a linked worktree.
    func checkSource(
        _ raw: String, kind: ProjectSourceKind?, depth: Int?, existing: [ProjectSource]
    ) -> Result<(source: ProjectSource, needsConfirmation: Bool), Refusal> {
        let depth = depth ?? ProjectSourceLimits.depths.lowerBound
        guard ProjectSourceLimits.depths.contains(depth) else { return .failure(.depth) }
        let checked: Checked
        switch check(raw) {
        case .success(let value): checked = value
        case .failure(let refusal): return .failure(refusal)
        }
        if let same = existing.first(where: { HostConfig.expand($0.path, home: home) == checked.expanded }) {
            return .failure(same.kind == .project ? .alreadyProject : .duplicate)
        }
        let kind = kind ?? detectedKind(checked)
        if let refusal = kind == .project ? projectRefusal(checked, existing: existing) : folderRefusal(existing) {
            return .failure(refusal)
        }
        let source = ProjectSource(path: checked.stored, kind: kind, depth: kind == .project ? 1 : depth)
        return .success((source, checked.isHome))
    }

    /// Detect (PRJ1): a repository is one project, and so is a folder without git that holds
    /// no repository within 2 levels (`ProjectSourceLimits.depths.upperBound`, whatever depth
    /// is chosen, so `~/code/<org>` is a folder of projects), probed as a folder source's plain
    /// folder is. A linked worktree is taken for a project, so the add says why it can't be.
    /// Anything else is a folder of projects: the home folder, a folder whose `.git` is no
    /// marker (fails closed, as in the scanner), or one that can't be looked through.
    private func detectedKind(_ checked: Checked) -> ProjectSourceKind {
        guard !checked.isHome else { return .folder }
        switch ProjectMarker.of(checked.expanded) {
        case .repository, .linkedWorktree: return .project
        case .unmarked where ProjectMarker.hasDotGit(checked.expanded): return .folder
        case .unmarked: break
        }
        let probe = ProjectScanner(sources: [], excluded: refusedTrees)
        let levels = ProjectSourceLimits.depths.upperBound
        return probe.holdsRepository(URL(fileURLWithPath: checked.expanded), levels: levels) == false ? .project : .folder
    }

    private func folderRefusal(_ existing: [ProjectSource]) -> Refusal? {
        existing.filter { $0.kind != .project }.count < ProjectSourceLimits.maxSources ? nil : .tooMany
    }

    /// Why `checked` cannot be an explicit project, or nil.
    private func projectRefusal(_ checked: Checked, existing: [ProjectSource]) -> Refusal? {
        guard !checked.isHome else { return .homeAsProject }
        guard existing.filter({ $0.kind == .project }).count < ProjectSourceLimits.maxProjects else {
            return .tooManyProjects
        }
        let real = ProjectScanner.resolved(checked.expanded)
        let inside = existing.contains { source in
            source.kind != .project && real.hasPrefix(ProjectScanner.resolved(HostConfig.expand(source.path, home: home)) + "/")
        }
        guard inside else { return .outsideSources }
        return ProjectMarker.of(checked.expanded) == .linkedWorktree ? .worktree : nil
    }

    /// The directory names `raw` holds: no hidden ones, no links, none a source could not
    /// be, at most `ProjectSourceLimits.maxListed`, sorted.
    func browse(_ raw: String) -> DirectoryListing {
        let checked: Checked
        switch check(raw) {
        case .success(let value): checked = value
        case .failure(let refusal): return DirectoryListing(path: raw, names: [], refusal: refusal.message)
        }
        let names = childFolders(of: checked.expanded)
        return DirectoryListing(
            path: raw, names: Array(names.prefix(ProjectSourceLimits.maxListed)),
            truncated: names.count > ProjectSourceLimits.maxListed)
    }

    /// The visible, real child folders of `path` (never "/", which `check` refuses) a
    /// source could be, sorted.
    private func childFolders(of path: String) -> [String] {
        let base = path
        return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [])
            .filter { name in
                !name.hasPrefix(".") && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
                    && placeRefusal(base + "/" + name) == nil && isRealDirectory(base + "/" + name)
            }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The folders no source or project may be in: the system's and the home's own.
    var refusedTrees: [String] { Self.systemTrees + Self.homeTrees.map { home + "/" + $0 } }

    /// macOS's standard home folders (PRJ1): never suggested themselves, so a home source
    /// doesn't offer Desktop or Documents as projects. Unlike `refusedTrees`, what is inside
    /// them may be suggested, and they can still be added by path.
    static let standardHomeFolders = ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Public"]

    /// `standardHomeFolders` in this home.
    var unsuggestedFolders: [String] { Self.standardHomeFolders.map { home + "/" + $0 } }

    /// Why `path` (expanded) is no place for a source, by name alone.
    func placeRefusal(_ path: String) -> Refusal? {
        if path == "/" { return .wholeDisk }
        let trees = refusedTrees
        if Self.systemFolders.contains(path) || trees.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            return .system
        }
        return nil
    }

    private func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// `~/…` inside home, otherwise the absolute path.
    func stored(_ expanded: String) -> String {
        if expanded == home { return "~" }
        return expanded.hasPrefix(home + "/") ? "~" + expanded.dropFirst(home.count) : expanded
    }

    /// Without surrounding whitespace or a trailing slash.
    static func trimmed(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
