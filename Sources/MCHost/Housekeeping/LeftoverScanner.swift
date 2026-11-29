import Darwin
import Foundation
import MCProtocol

/// A leftover the scan found, with what removing it needs.
struct Leftover: Sendable, Equatable {
    let item: HousekeepingItem
    /// The repository a worktree or a build folder belongs to ("" for anything else), and
    /// a worktree's branch.
    var project = ""
    var branch: String?
    /// For a worktree: another local branch that contains its HEAD (where its commits stay).
    var mergedInto: String?
    /// What was at the path when it was classified (`lstat`); nil for a link. A removal
    /// takes only what still has this identity.
    var identity: SafeRemover.Identity?

    /// The class the scanner put it in; `never` for an item that names none it knows.
    var cleanupClass: CleanupClass {
        item.cleanupClass.flatMap(CleanupClass.init(rawValue:)) ?? .never
    }

    func with(bytes: Int64) -> Leftover {
        let sized = HousekeepingItem(
            kind: item.kind, path: item.path, bytes: bytes, isSafe: item.isSafe, isAutomatic: item.isAutomatic, note: item.note,
            cleanupClass: item.cleanupClass)
        return Leftover(item: sized, project: project, branch: branch, mergedInto: mergedInto, identity: identity)
    }

    /// The item as found now, with what is at its path.
    static func found(_ item: HousekeepingItem, project: String = "", branch: String? = nil, mergedInto: String? = nil) -> Leftover {
        Leftover(item: item, project: project, branch: branch, mergedInto: mergedInto, identity: SafeRemover.identity(of: item.path))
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
    static let unknownSessionsNote = "the sessions could not be read: nothing is removed"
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
    /// The real paths of the registry's worktrees whose session has not ended: the app's,
    /// and never a candidate.
    let openWorktrees: Set<String>
    /// The ids of the sessions the host has; nil when they are not known, and then no
    /// app cache is a candidate (`caches()`).
    let liveSessionIds: Set<String>?
    /// False when the host could not read its sessions: what is live is then unknown, and
    /// every item is `never`.
    let sessionsKnown: Bool
    /// The kinds of app cache looked for (`OwnedCaches.table`; replaced in tests).
    let cacheKinds: [OwnedCaches.Kind]
    /// How long a project's checkout is quiet before its build folders are automatic, and how
    /// old a scratchpad is before it is (`HousekeepingConfig`).
    let buildFolderDays: Int
    let scratchpadDays: Int
    /// The real paths of the checkouts where Octopod ran a session lately (`SessionCheckouts`),
    /// and the folders the user listed: only there is a project's build folder automatic.
    let workedOn: Set<String>
    let buildFolderProjects: [String]
    /// When the store's file was made (`OwnedCaches.journal(named:_:)`); nil keeps every broker journal.
    var storeCreatedAt: Date?
    /// Paths the user put back from the Trash (a `restored` record of the cleanup log): they
    /// are never removed automatically again, only on the user's click (`needsReview`).
    var restoredPaths: Set<String> = []
    static let restoredNote = "you put it back from the Trash: it is left for you to decide"
    /// Sessions the user set aside with their helper folder unchecked (`Store.setAsideSessions`).
    var setAside: [String] = []
    static let setAsideNote = "the helper folder of a session you set aside: Octopod could not check it, so it is left for you to decide"
    static let setAsideLinkNote = "the helper folder of a session you set aside is a link or not a folder: it is not touched"
    static let setAsideInUseNote = "the helper folder of a session you set aside is in use: a process holds it or listens on its socket"
    /// Whether a listing shows no file git does not check (`HiddenChangeScan`; replaced in tests).
    var showsNoHiddenChange: @Sendable (URL, [String]) async -> Bool = { await HiddenChangeScan().showsNone($0, $1) }

    init(
        git: GitRunner, scope: DiskScope, liveDirectories: [String], now: Date, deadline: Date,
        appWorktrees: Set<String> = [], excluded: [String] = [], openWorktrees: Set<String> = [],
        liveSessionIds: Set<String>? = nil, sessionsKnown: Bool = true, cacheKinds: [OwnedCaches.Kind] = OwnedCaches.table,
        buildFolderDays: Int = 7, scratchpadDays: Int = 7, workedOn: Set<String> = [], buildFolderProjects: [String] = []
    ) {
        self.buildFolderDays = buildFolderDays
        self.scratchpadDays = scratchpadDays
        self.workedOn = workedOn
        self.buildFolderProjects = buildFolderProjects
        self.sessionsKnown = sessionsKnown
        self.cacheKinds = cacheKinds
        self.git = git
        self.scope = scope
        // A session's folder as it was given and where it really is: either may be what a path is compared with.
        self.liveDirectories = Array(Set(liveDirectories + liveDirectories.map(DiskScope.canonical))).sorted()
        self.now = now
        self.deadline = deadline
        self.appWorktrees = Set(appWorktrees.map(DiskScope.canonical))
        self.excluded = excluded.map { Self.exclusion($0, home: scope.home) }
        self.openWorktrees = Set(openWorktrees.map(DiskScope.canonical))
        self.liveSessionIds = liveSessionIds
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
        found += helperFolders()
        var complete = true
        let measured = found.map { leftover in
            let size = DiskMeter.size(of: leftover.item.path, until: deadline)
            complete = complete && size.complete
            return leftover.with(bytes: size.bytes)
        }
        return (measured.sorted { ($1.item.bytes, $0.item.path) < ($0.item.bytes, $1.item.path) }, complete)
    }

    func leftover(
        _ kind: HousekeepingItem.Kind, _ path: String, _ decided: (CleanupClass, note: String), outside: String?
    ) -> HousekeepingItem {
        var classed = sessionsKnown ? decided : (.never, note: Self.unknownSessionsNote)
        if classed.0.isAutomatic, restoredPaths.contains(path) { classed = (.needsReview, note: Self.restoredNote) }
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
        let sessionEnded = isAppWorktree(worktree.path)
        let isAppMade = sessionEnded || isOpenAppWorktree(worktree.path)
        // An app worktree is on the app folder's volume; the user's own may be on any disk of this Mac.
        let outside = outOfBounds(worktree.path, under: isAppMade ? scope.appSupport : nil)
            ?? (isInExclusion(project) ? Self.excludedNote : nil)
        let remote = await remote(of: worktree, in: project)
        let merged = await mergedInto(worktree, in: project)
        // (Asked last: the less time between this answer and a removal, the less can change.)
        let isClean = await isClean(worktree.path)
        let facts = WorktreeFacts(
            isAppMade: isAppMade, sessionEnded: sessionEnded, isLive: isLive(worktree.path), isLocked: worktree.isLocked,
            inScope: outside == nil, quietForADay: quietTime(of: worktree.path) >= Self.quietTime,
            isClean: isClean, mergedInto: merged, hasRemote: remote.exists, isOnRemote: remote.hasHead)
        let item = self.leftover(.worktree, worktree.path, CleanupClass.worktree(facts), outside: outside)
        return Leftover.found(item, project: project, branch: worktree.branch, mergedInto: merged)
    }

    /// Made by the app for a session that ended: in the registry's list, and really under
    /// the app's own worktrees folder (a record cannot name a folder anywhere else).
    func isAppWorktree(_ path: String) -> Bool {
        appWorktrees.contains(path) && DiskScope.isInside(path, scope.appSupport + "/worktrees")
    }

    /// In the registry for a session that has not ended (the same place counts): the
    /// app's, and its session may come back to it.
    func isOpenAppWorktree(_ path: String) -> Bool {
        openWorktrees.contains(path) && DiskScope.isInside(path, scope.appSupport + "/worktrees")
    }

    /// No uncommitted change, no untracked file that git does not ignore, and no file whose
    /// changes git was told not to look at.
    ///
    /// - A config could hide untracked files or same-size edits from `git status`: every git
    ///   the host runs overrides it (`GitHardening.overrides`).
    /// - A file marked assume-unchanged or skip-worktree can hold edits no status shows:
    ///   any such file makes the worktree not clean (`GitRunner.hidesNothing`: a streamed
    ///   `git ls-files -v -z`, read by `HiddenChangeScan`).
    /// - Whatever git cannot answer reads as not clean.
    private func isClean(_ path: String) async -> Bool {
        let status = try? await git.git(["status", "--porcelain", "--untracked-files=all"], in: path)
        guard status?.status == 0, status?.stdout.isEmpty == true else { return false }
        return await git.hidesNothing(in: path, scan: showsNoHiddenChange)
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
    func buildFolders(in root: String, of project: String) async -> [Leftover] {
        guard !isLive(root) else { return [] }
        var found: [Leftover] = []
        for name in Self.buildFolders {
            let path = root + "/" + name
            guard [S_IFDIR, S_IFLNK].contains(DiskMeter.type(of: path)) else { continue }
            let outside = outOfBounds(path, under: root) ?? (isInExclusion(project) ? Self.excludedNote : nil)
            let ignored = (try? await git.git(["check-ignore", "-q", name], in: root))?.status == 0
            let classed = CleanupClass.buildFolder(
                inAppWorktree: isAppWorktree(root), ignoredByGit: ignored, isLive: false, inScope: outside == nil,
                quiet: quietTime(of: root), days: buildFolderDays, isWorkedOn: isWorkedOn(root))
            found.append(Leftover.found(self.leftover(.buildFolder, path, classed, outside: outside), project: project))
        }
        return found
    }

    // MARK: - Scratchpads

    /// `<scratch root>/<escaped project path>/<session id>`: a session's scratch folder. A
    /// link in that place is skipped. Only a scratch folder whose name is exactly that of a
    /// folder the host knows (a project, a session's folder, an app worktree) can be
    /// automatic: any other, such as one of a `claude` run in a terminal, waits for a click.
    func scratchpads() -> [Leftover] {
        let known = knownScratchNames
        return Self.children(of: scope.scratchRoot).flatMap { project in
            Self.children(of: scope.scratchRoot + "/" + project).compactMap { scratchpad(project: project, session: $0, known: known) }
        }
    }

    // MARK: - Helper folders set aside

    /// The brokers' folder.
    private var agentsRoot: String {
        BrokerPaths(dataRoot: URL(fileURLWithPath: scope.appSupport, isDirectory: true)).agents.path
    }

    /// The helper folders of the sessions set aside, looked at afresh each time (at a scan and
    /// again at a removal), when they are still there, no session the host has is theirs, and
    /// they still cannot be checked: `needsReview`, never automatic. A folder that is a link
    /// or not a folder, or that is in use (a process holds its lock, or its socket is there),
    /// is `never`. One a broker scan could judge again (a private folder whose `meta.json` is
    /// missing or reads for its session) is the engine's, not housekeeping's: not listed.
    func helperFolders() -> [Leftover] {
        guard let liveSessionIds else { return [] }
        let live = Set(liveSessionIds.map { $0.lowercased() })
        return setAside.filter { BrokerPaths.isSessionId($0) && !live.contains($0.lowercased()) }.compactMap { helperFolder(id: $0) }
    }

    /// The set-aside helper folder at `path`, if that is where one is.
    func helperFolder(at path: String) -> Leftover? {
        helperFolders().first { $0.item.path == path }
    }

    private func helperFolder(id: String) -> Leftover? {
        let paths = BrokerPaths(dataRoot: URL(fileURLWithPath: scope.appSupport, isDirectory: true))
        let path = agentsRoot + "/" + id
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let plain = info.st_mode & S_IFMT == S_IFDIR
        if plain, Self.isJudgeable(path, sessionId: id) { return nil }
        let outside = outOfBounds(path, under: scope.appSupport)
        let decided: (CleanupClass, note: String) = outside.map { (.never, note: $0) }
            ?? (!plain ? (.never, note: Self.setAsideLinkNote)
                : Self.isInUse(path, socket: (try? paths.socket(id))?.path) ? (.never, note: Self.setAsideInUseNote)
                : (.needsReview, note: Self.setAsideNote))
        return Leftover.found(leftover(.helperFolder, path, decided, outside: outside))
    }

    /// A private folder of this user whose `meta.json` is missing or names its session: a
    /// broker scan judges it (`live`, `dead`, …), so it is the engine's.
    static func isJudgeable(_ path: String, sessionId: String) -> Bool {
        guard SystemJournalFiles.isPrivateDirectory(path) else { return false }
        let meta = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(BrokerPaths.metaName)
        var info = stat()
        guard lstat(meta.path, &info) == 0 else { return true }
        return BrokerMeta.read(meta, expecting: sessionId) != nil
    }

    /// A process holds the folder's lock, or something is at its socket's path (or the path
    /// cannot be named).
    static func isInUse(_ path: String, socket: String?) -> Bool {
        guard let socket else { return true }
        var info = stat()
        return BrokerScanner.isLocked(URL(fileURLWithPath: path, isDirectory: true)) || lstat(socket, &info) == 0
    }

    /// The one scratchpad at `path`, if that is where a scratchpad is.
    func scratchpad(at path: String) -> Leftover? {
        let names = path.dropFirst(scope.scratchRoot.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard path.hasPrefix(scope.scratchRoot + "/"), names.count == 3, SafeRemover.isPlain(path) else { return nil }
        return scratchpad(project: names[1], session: names[2], known: knownScratchNames)
    }

    /// The scratch names of the folders the host knows.
    private var knownScratchNames: Set<String> {
        // (A path too long for a whole name gets a cut one with a hash, which is never known.)
        Set((scope.projects + liveDirectories + appWorktrees).map(Self.escaped).filter { $0.utf8.count <= Self.maxEscapedLength })
    }

    private func scratchpad(project: String, session: String, known: Set<String>) -> Leftover? {
        let path = scope.scratchRoot + "/" + project + "/" + session
        guard DiskMeter.type(of: path) == S_IFDIR else { return nil }
        let isLive = liveDirectories.contains { Self.names(project, $0) }
        let outside = outOfBounds(path, under: scope.scratchRoot) ?? (isExcluded(scratchProject: project) ? Self.excludedNote : nil)
        return Leftover.found(leftover(
            .scratchpad, path, outside.map { (.never, note: $0) } ?? scratchpad(path, isLive: isLive, isKnown: known.contains(project)),
            outside: outside))
    }

    /// The class of a scratchpad that is in bounds (whose it is was checked with them): only
    /// then is the folder walked for its age.
    private func scratchpad(_ path: String, isLive: Bool, isKnown: Bool) -> (CleanupClass, note: String) {
        let age = Self.age(of: path, at: now, until: deadline)
        let classed = CleanupClass.scratchpad(
            projectIsLive: isLive, projectIsKnown: isKnown, age: age ?? 0, ownedByUser: true, days: scratchpadDays)
        return age == nil && classed.note == CleanupClass.recentScratchNote(days: scratchpadDays) ? (classed.0, note: Self.unreadNote) : classed
    }

    /// The longest name Claude Code gives a scratch folder before it cuts it and adds a hash.
    static let maxEscapedLength = 200

    /// How Claude Code names a project's scratch folder: every UTF-16 unit that is not an
    /// ASCII letter or digit becomes "-" (so an emoji is two, and an accent its own). The
    /// name loses what the character was: `my_app` and `my-app` share one, so a scratch
    /// folder "of a known folder" may be that of a folder whose path differs only there.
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
    /// back: one that could belong to an excluded folder (by its whole name, or by how a
    /// name cut for length starts), or to anything under it, counts.
    func isExcluded(scratchProject name: String) -> Bool {
        excluded.contains { $0 == "/" || Self.names(name, $0) || name.hasPrefix(Self.escaped($0) + "-") }
    }

    /// Octopod ran a session in this checkout lately, or the user listed it.
    func isWorkedOn(_ checkout: String) -> Bool {
        let real = DiskScope.canonical(checkout)
        return workedOn.contains(real) || HousekeepingRows.covers(buildFolderProjects, real)
    }

    /// How long neither the folder nor anything directly in it has changed; 0 when it cannot be read.
    func quietTime(of path: String) -> TimeInterval {
        let entries = [path] + Self.children(of: path).map { path + "/" + $0 }
        return entries.compactMap(DiskMeter.modified).map { now.timeIntervalSince($0) }.min() ?? 0
    }
}
