import Darwin
import Foundation
import MCProtocol

/// A leftover the scan found, with what removing it needs.
struct Leftover: Sendable, Equatable {
    let item: HousekeepingItem
    /// The repository a worktree belongs to, and its branch.
    var project: String?
    var branch: String?

    /// The class the scanner put it in; `never` for an item that names none it knows.
    var cleanupClass: CleanupClass {
        item.cleanupClass.flatMap(CleanupClass.init(rawValue:)) ?? .never
    }

    func with(bytes: Int64) -> Leftover {
        let sized = HousekeepingItem(
            kind: item.kind, path: item.path, bytes: bytes, isSafe: item.isSafe, isAutomatic: item.isAutomatic, note: item.note,
            cleanupClass: item.cleanupClass)
        return Leftover(item: sized, project: project, branch: branch)
    }
}

/// Finds what AI work left on the Studio and gathers the facts `CleanupClass` decides on (on
/// the host: never a model, never a client): git worktrees of the listed projects, the
/// build folders at the top of each checkout, and Claude Code's scratchpads.
///
/// An item is in the `never` class, whatever else holds, when it is under an exclusion, is a
/// link or reached through one (its real path differs from its path), lies outside
/// `DiskScope`, is on another volume or is not the user's (`outOfBounds`). Whatever git
/// cannot answer reads as the unsafe value.
struct LeftoverScanner: Sendable {
    static let buildFolders = [".build", "build", "DerivedData", "node_modules", "dist", ".next", "target", ".venv"]
    /// A worktree touched more recently than this may be in use by something the host does not run.
    static let quietTime = CleanupClass.dayQuiet
    static let excludedNote = "under a folder housekeeping is told never to touch"
    static let linkNote = "a link, or reached through one: never followed"

    let git: GitRunner
    let scope: DiskScope
    /// Where every session the host knows works: its project and its worktree, as given and resolved.
    let liveDirectories: [String]
    let now: Date
    /// Sizes measured after this are cut short.
    let deadline: Date
    /// The real paths of the worktrees in the app's registry whose session ended.
    let appWorktrees: Set<String>
    /// The folders the user said never to touch, resolved; "/" when an entry cannot be
    /// read as a folder, so that a broken list excludes everything instead of nothing.
    let excluded: [String]

    init(
        git: GitRunner, scope: DiskScope, liveDirectories: [String], now: Date, deadline: Date,
        appWorktrees: Set<String> = [], excluded: [String] = []
    ) {
        self.git = git
        self.scope = scope
        // A session's folder as it was given and where it really is: either may be what a path is compared with.
        self.liveDirectories = Array(Set(liveDirectories + liveDirectories.map(DiskScope.canonical))).sorted()
        self.now = now
        self.deadline = deadline
        self.appWorktrees = Set(appWorktrees.map(DiskScope.canonical))
        self.excluded = excluded.map { Self.exclusion($0, home: scope.home) }
    }

    struct Worktree: Equatable {
        let path: String
        var head = ""
        var branch: String?
        var isLocked = false
    }

    /// Every leftover of the listed projects and of the scratch folder, largest first, and
    /// whether every size was measured in full.
    func scan(projects: [String]) async -> (found: [Leftover], complete: Bool) {
        var found: [Leftover] = []
        for project in projects {
            let worktrees = await worktrees(of: project)
            for worktree in worktrees {
                if let leftover = await leftover(worktree, of: project) { found.append(leftover) }
            }
            for root in [project] + worktrees.map(\.path) {
                found += await buildFolders(in: root, of: project)
            }
        }
        found += scratchpads()
        var complete = true
        let measured = found.map { leftover in
            let size = DiskMeter.size(of: leftover.item.path, until: deadline)
            complete = complete && size.complete
            return leftover.with(bytes: size.bytes)
        }
        return (measured.sorted { ($1.item.bytes, $0.item.path) < ($0.item.bytes, $1.item.path) }, complete)
    }

    private static func leftover(
        _ kind: HousekeepingItem.Kind, _ path: String, _ classed: (CleanupClass, note: String), outside: String?
    ) -> HousekeepingItem {
        // The classifier knows only "out of scope"; the scanner knows which rule it was.
        let note = outside.flatMap { classed.note == CleanupClass.outsideNote ? $0 : nil } ?? classed.note
        return HousekeepingItem(
            kind: kind, path: path, bytes: 0, isSafe: classed.0 != .never, isAutomatic: classed.0.isAutomatic,
            note: SupervisorText.line(note, maxBytes: 200), cleanupClass: classed.0.rawValue)
    }

    // MARK: - Worktrees

    /// The repository's linked worktrees (not its main checkout), as git lists them.
    func worktrees(of project: String) async -> [Worktree] {
        guard let listed = try? await git.git(["worktree", "list", "--porcelain"], in: project), listed.status == 0 else { return [] }
        return Array(Self.parseWorktrees(listed.stdoutText).dropFirst())
    }

    static func parseWorktrees(_ text: String) -> [Worktree] {
        var worktrees: [Worktree] = []
        for line in text.split(separator: "\n") {
            let (key, value) = (line.prefix { $0 != " " }, String(line.drop { $0 != " " }.dropFirst()))
            switch key {
            case "worktree": worktrees.append(Worktree(path: value))
            case _ where worktrees.isEmpty: continue
            case "HEAD": worktrees[worktrees.count - 1].head = value
            case "branch": worktrees[worktrees.count - 1].branch = value.replacingOccurrences(of: "refs/heads/", with: "")
            case "locked": worktrees[worktrees.count - 1].isLocked = true
            default: continue
            }
        }
        return worktrees
    }

    func leftover(_ worktree: Worktree, of project: String) async -> Leftover? {
        guard DiskMeter.type(of: worktree.path) == S_IFDIR else { return nil }
        // Removing a worktree also changes its repository: an excluded project keeps its worktrees.
        let isAppMade = isAppWorktree(worktree.path)
        // An app worktree is on the app folder's volume; the user's own may be on any disk of this Mac.
        let outside = outOfBounds(worktree.path, under: isAppMade ? scope.appSupport : nil)
            ?? (isInExclusion(project) ? Self.excludedNote : nil)
        let remote = await remote(of: worktree, in: project)
        let facts = WorktreeFacts(
            isAppMade: isAppMade, sessionEnded: isAppMade, isLive: isLive(worktree.path), isLocked: worktree.isLocked,
            inScope: outside == nil, quietForADay: quietTime(of: worktree.path) >= Self.quietTime,
            isClean: await isClean(worktree.path), mergedInto: await mergedInto(worktree, in: project),
            hasRemote: remote.exists, isOnRemote: remote.hasHead)
        let item = Self.leftover(.worktree, worktree.path, CleanupClass.worktree(facts), outside: outside)
        return Leftover(item: item, project: project, branch: worktree.branch)
    }

    /// Made by the app for a session that ended: in the registry's list, and really under
    /// the app's own worktrees folder (a record cannot name a folder anywhere else).
    func isAppWorktree(_ path: String) -> Bool {
        appWorktrees.contains(path) && DiskScope.isInside(path, scope.appSupport + "/worktrees")
    }

    /// No uncommitted change and no untracked file that git does not ignore.
    private func isClean(_ path: String) async -> Bool {
        let status = try? await git.git(["status", "--porcelain"], in: path)
        return status?.status == 0 && status?.stdout.isEmpty == true
    }

    static let mainBranches = ["main", "master", "develop"]

    /// A branch other than the worktree's own that contains its HEAD, if any exists (the
    /// main one when it is among them).
    private func mergedInto(_ worktree: Worktree, in project: String) async -> String? {
        // (Git's listing is text: a HEAD that is not a commit hash is in no branch.)
        guard CommitHash.isValid(worktree.head) else { return nil }
        let listed = try? await git.git(["branch", "--format=%(refname:short)", "--contains", worktree.head], in: project)
        guard listed?.status == 0, let text = listed?.stdoutText else { return nil }
        let others = text.split(separator: "\n").map(String.init).filter { $0 != worktree.branch && !$0.hasPrefix("(") }
        return (Self.mainBranches + others).first(where: others.contains)
    }

    /// Whether the repository has a remote, and whether a remote-tracking branch contains
    /// the worktree's HEAD (so nothing in it is unpushed). When git cannot say, it reads as
    /// a remote that does not have the commits.
    private func remote(of worktree: Worktree, in project: String) async -> (exists: Bool, hasHead: Bool) {
        guard let remotes = try? await git.git(["remote"], in: project), remotes.status == 0 else { return (true, false) }
        let exists = remotes.stdoutText.contains { !$0.isWhitespace }
        guard exists, CommitHash.isValid(worktree.head) else { return (exists, false) }
        let listed = try? await git.git(["branch", "-r", "--format=%(refname:short)", "--contains", worktree.head], in: project)
        return (true, listed?.status == 0 && listed?.stdoutText.contains { !$0.isWhitespace } == true)
    }

    // MARK: - Build folders

    /// The regenerable folders at the top of a checkout no session works in. One that is a
    /// link is listed and never a candidate.
    private func buildFolders(in root: String, of project: String) async -> [Leftover] {
        guard !isLive(root) else { return [] }
        var found: [Leftover] = []
        for name in Self.buildFolders {
            let path = root + "/" + name
            guard [S_IFDIR, S_IFLNK].contains(DiskMeter.type(of: path)) else { continue }
            let outside = outOfBounds(path, under: root) ?? (isInExclusion(project) ? Self.excludedNote : nil)
            let ignored = (try? await git.git(["check-ignore", "-q", name], in: root))?.status == 0
            let classed = CleanupClass.buildFolder(
                inAppWorktree: isAppWorktree(root), ignoredByGit: ignored, isLive: false, inScope: outside == nil,
                quiet: quietTime(of: root))
            found.append(Leftover(item: Self.leftover(.buildFolder, path, classed, outside: outside)))
        }
        return found
    }

    // MARK: - Scratchpads

    /// `<scratch root>/<escaped project path>/<session id>`: a session's scratch folder. A
    /// link in that place is skipped. Only a scratch folder whose name is exactly that of a
    /// folder the host knows (a project, a session's folder, an app worktree) can be
    /// automatic: any other, such as one of a `claude` run in a terminal, waits for a click.
    private func scratchpads() -> [Leftover] {
        let known = Set((scope.projects + liveDirectories + appWorktrees).map(Self.escaped))
        var found: [Leftover] = []
        for project in Self.children(of: scope.scratchRoot) {
            let isLive = liveDirectories.contains { Self.names(project, $0) }
            for session in Self.children(of: scope.scratchRoot + "/" + project) {
                let path = scope.scratchRoot + "/" + project + "/" + session
                guard DiskMeter.type(of: path) == S_IFDIR else { continue }
                let outside = outOfBounds(path, under: scope.scratchRoot) ?? (isExcluded(scratchProject: project) ? Self.excludedNote : nil)
                let age = Self.age(of: path, at: now)
                // (Whose it is was checked with the bounds.)
                var classed = outside.map { (CleanupClass.never, note: $0) } ?? CleanupClass.scratchpad(
                    projectIsLive: isLive, projectIsKnown: known.contains(project), age: age ?? 0, ownedByUser: true)
                if age == nil, classed.note == CleanupClass.recentScratchNote { classed.note = Self.unreadNote }
                found.append(Leftover(item: Self.leftover(.scratchpad, path, classed, outside: outside)))
            }
        }
        return found
    }

    /// The longest name Claude Code gives a scratch folder before it cuts it and adds a hash.
    static let maxEscapedLength = 200

    /// How Claude Code names a project's scratch folder: every UTF-16 unit that is not an
    /// ASCII letter or digit becomes "-" (so an emoji is two, and an accent its own).
    static func escaped(_ path: String) -> String {
        String(decoding: path.utf16.map { unit -> UInt8 in
            let isKept = (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
            return isKept ? UInt8(unit) : UInt8(ascii: "-")
        }, as: UTF8.self)
    }

    /// Whether the scratch folder `name` may be `path`'s: its escaped name, or, for a path
    /// too long to be a name in full, a name that starts as it does. Used only to hold
    /// things back (a live session), never to call a folder known.
    static func names(_ name: String, _ path: String) -> Bool {
        let whole = escaped(path)
        return whole.utf8.count <= maxEscapedLength ? name == whole : name.hasPrefix(whole.prefix(maxEscapedLength))
    }

    static let maxAgeDepth = 16
    static let maxAgeEntries = 50_000
    static let unreadNote = "too large or unreadable to check for recent changes"

    /// How long nothing anywhere in the folder has changed: `now` less the newest
    /// modification time of the folder and everything in it, links not followed, other
    /// volumes not entered. Nil (to be read as "not quiet") when the walk is deeper than
    /// `maxDepth`, longer than `maxEntries`, or meets something it cannot read.
    static func age(of path: String, at now: Date, maxDepth: Int = maxAgeDepth, maxEntries: Int = maxAgeEntries) -> TimeInterval? {
        var paths: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
        defer { free(paths[0]) }
        let stream = fts_open(&paths, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil)!
        defer { fts_close(stream) }
        var newest: Int?
        var seen = 0
        while let entry = fts_read(stream) {
            seen += 1
            let unread = [FTS_DNR, FTS_ERR, FTS_NS].contains(Int32(entry.pointee.fts_info))
            guard !unread, seen <= maxEntries, Int(entry.pointee.fts_level) <= maxDepth else { return nil }
            newest = max(newest ?? .min, entry.pointee.fts_statp.pointee.st_mtimespec.tv_sec)
        }
        return newest.map { now.timeIntervalSince(Date(timeIntervalSince1970: TimeInterval($0))) }
    }

    private static func children(of directory: String) -> [String] {
        [try? FileManager.default.contentsOfDirectory(atPath: directory)].compactMap { $0 }.flatMap { $0 }.sorted()
    }

    // MARK: - Rules

    func isLive(_ path: String) -> Bool {
        liveDirectories.contains { DiskScope.isInside($0, path) }
    }

    /// Why housekeeping must never touch `path`, nil when it may: it is under no exclusion,
    /// is its own real path (no link on the way), lies in the scope, is on a volume of this
    /// Mac (the one `root` is on, for a folder inside a checkout) and belongs to the user.
    func outOfBounds(_ path: String, under root: String? = nil) -> String? {
        if isExcluded(path) { return Self.excludedNote }
        guard DiskScope.realPath(path) == path else { return Self.linkNote }
        guard scope.isAllowed(path) else { return CleanupClass.outsideNote }
        let (here, above) = (Self.status(of: path), root.flatMap(Self.status))
        guard PathGuard.isLocal(flags: PathGuard.mountFlags(of: path)), root == nil || here?.st_dev == above?.st_dev else {
            return "on another volume"
        }
        guard here?.st_uid == getuid() else { return "not owned by you" }
        return nil
    }

    private static func status(of path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    /// An exclusion as the scanner compares it: `~` opened, trailing slashes dropped,
    /// symlinks resolved. Anything that is not then an absolute path excludes everything.
    static func exclusion(_ raw: String, home: String) -> String {
        var path = raw == "~" || raw.hasPrefix("~/") ? home + raw.dropFirst() : raw
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path.hasPrefix("/") ? DiskScope.canonical(path) : "/"
    }

    /// Under an excluded folder, or holding one: removing `path` would take the excluded folder with it.
    func isExcluded(_ path: String) -> Bool {
        excluded.contains { $0 == "/" || DiskScope.isInside(path, $0) || DiskScope.isInside($0, path) }
    }

    /// A project that is itself excluded or under an excluded folder (one that merely
    /// holds an excluded folder is not: only that folder and what is around it are kept).
    func isInExclusion(_ project: String) -> Bool {
        excluded.contains { $0 == "/" || DiskScope.isInside(project, $0) }
    }

    /// A scratch folder is named by its project's escaped path, which cannot be turned
    /// back: one that could belong to an excluded folder, or to anything under it, counts.
    func isExcluded(scratchProject name: String) -> Bool {
        excluded.contains { $0 == "/" || name == Self.escaped($0) || name.hasPrefix(Self.escaped($0) + "-") }
    }

    /// How long neither the folder nor anything directly in it has changed; 0 when it cannot be read.
    func quietTime(of path: String) -> TimeInterval {
        let entries = [path] + Self.children(of: path).map { path + "/" + $0 }
        return entries.compactMap(DiskMeter.modified).map { now.timeIntervalSince($0) }.min() ?? 0
    }
}

/// Removes leftovers the scan just found safe. A worktree goes through git itself
/// (`git worktree remove`, which refuses a dirty one, then `git branch -d`, which refuses an
/// unmerged one; never the forcing forms); a folder goes to the Trash.
struct LeftoverCleaner: Sendable {
    let git: GitRunner
    /// Moves a folder away; false when it could not.
    let trash: @Sendable (URL) -> Bool

    /// Moves a folder to the user's Trash, where it can still be put back.
    @Sendable static func moveToTrash(_ url: URL) -> Bool {
        (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil
    }

    /// Nil when the leftover is gone, else why it was left alone.
    func remove(_ leftover: Leftover) async -> String? {
        let item = leftover.item
        guard item.isSafe else { return item.note }
        guard item.kind == .worktree, let project = leftover.project else {
            return trash(URL(fileURLWithPath: item.path)) ? nil : "could not be moved to the Trash"
        }
        guard let removed = try? await git.git(["worktree", "remove", item.path], in: project), removed.status == 0 else {
            return "git refused to remove the worktree"
        }
        if let branch = leftover.branch {
            _ = try? await git.git(["branch", "-d", branch], in: project)
        }
        return nil
    }
}
