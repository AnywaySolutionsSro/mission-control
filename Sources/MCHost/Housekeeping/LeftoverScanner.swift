import Darwin
import Foundation
import MCProtocol

/// A leftover the scan found, with what removing it needs.
struct Leftover: Sendable, Equatable {
    let item: HousekeepingItem
    /// The repository a worktree belongs to, and its branch.
    var project: String?
    var branch: String?
}

/// Finds what AI work left on the Studio, and decides on the host (never by a model, never
/// by a client) what may be removed:
///
/// - a git worktree only when no session uses it, it is not locked, nothing in it changed
///   in the last day, it has no uncommitted or untracked changes, and its HEAD is contained
///   in another branch that still exists;
/// - a build folder only when git ignores it (so it holds nothing tracked: it can be made
///   again) and no session works in its checkout;
/// - a Claude scratchpad only when it is a week old and no session runs in its project.
///
/// Everything must really lie inside `DiskScope`, and nothing reached through a symlink
/// counts. Whatever git cannot answer reads as "not safe".
struct LeftoverScanner: Sendable {
    static let buildFolders = [".build", "build", "DerivedData", "node_modules", "dist", ".next", "target", ".venv"]
    /// A worktree touched more recently than this may be in use by something the host does not run.
    static let quietTime: TimeInterval = 86_400
    /// How long a project is idle, or a scratchpad old, before it counts.
    static let idleTime: TimeInterval = 7 * 86_400

    let git: GitRunner
    let scope: DiskScope
    /// Where every session the host knows works: its project and its worktree.
    let liveDirectories: [String]
    let now: Date
    /// Sizes measured after this are cut short.
    let deadline: Date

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
                found += await buildFolders(in: root)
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
        let isClean = await isClean(worktree.path)
        let merged = await mergedInto(worktree, in: project)
        let blocker: String? =
            if isLive(worktree.path) { "a session is using it" }
            else if worktree.isLocked { "git has it locked" }
            else if !isInScope(worktree.path) { "outside the folders housekeeping may touch" }
            else if !isQuiet(worktree.path, for: Self.quietTime) { "changed in the last day" }
            else if !isClean { "has uncommitted or untracked changes" }
            else if merged == nil { "its commits are in no other branch" }
            else { nil }
        let note = blocker ?? "clean, merged into \([merged].compactMap { $0 }.joined()), no session uses it"
        let item = HousekeepingItem(
            kind: .worktree, path: worktree.path, bytes: 0, isSafe: blocker == nil, isAutomatic: blocker == nil,
            note: SupervisorText.line(note, maxBytes: 200))
        return Leftover(item: item, project: project, branch: worktree.branch)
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
        let arguments = ["branch", "--format=%(refname:short)", "--contains", worktree.head]
        // (Without a HEAD git answers with an error: in no branch.)
        let listed = try? await git.git(arguments, in: project)
        guard listed?.status == 0, let text = listed?.stdoutText else { return nil }
        let others = text.split(separator: "\n").map(String.init).filter { $0 != worktree.branch && !$0.hasPrefix("(") }
        return (Self.mainBranches + others).first(where: others.contains)
    }

    // MARK: - Build folders

    /// The regenerable folders at the top of a checkout no session works in.
    private func buildFolders(in root: String) async -> [Leftover] {
        guard !isLive(root) else { return [] }
        var found: [Leftover] = []
        for name in Self.buildFolders {
            let path = root + "/" + name
            guard DiskMeter.type(of: path) == S_IFDIR else { continue }
            let ignored = (try? await git.git(["check-ignore", "-q", name], in: root))?.status == 0
            let blocker: String? =
                if !isInScope(path) { "outside the folders housekeeping may touch" }
                else if !ignored { "git does not ignore it: it may hold source" }
                else { nil }
            let item = HousekeepingItem(
                kind: .buildFolder, path: path, bytes: 0, isSafe: blocker == nil,
                isAutomatic: blocker == nil && isQuiet(root, for: Self.idleTime),
                note: blocker ?? "ignored by git (it can be built again), no session works here")
            found.append(Leftover(item: item))
        }
        return found
    }

    // MARK: - Scratchpads

    /// `<scratch root>/<escaped project path>/<session id>`: a session's scratch folder.
    private func scratchpads() -> [Leftover] {
        let live = Set(liveDirectories.map(Self.escaped))
        var found: [Leftover] = []
        for project in Self.children(of: scope.scratchRoot) {
            for session in Self.children(of: scope.scratchRoot + "/" + project) {
                let path = scope.scratchRoot + "/" + project + "/" + session
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { continue }
                let blocker: String? =
                    if live.contains(project) { "a session runs in its project" }
                    else if !isQuiet(path, for: Self.idleTime) { "used in the last week" }
                    else { nil }
                found.append(Leftover(item: HousekeepingItem(
                    kind: .scratchpad, path: path, bytes: 0, isSafe: blocker == nil, isAutomatic: false,
                    note: blocker ?? "a scratch folder of a session that ended over a week ago")))
            }
        }
        return found
    }

    /// How Claude Code names a project's scratch folder: every other character becomes "-".
    static func escaped(_ path: String) -> String {
        String(path.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
    }

    private static func children(of directory: String) -> [String] {
        [try? FileManager.default.contentsOfDirectory(atPath: directory)].compactMap { $0 }.flatMap { $0 }.sorted()
    }

    // MARK: - Rules

    func isLive(_ path: String) -> Bool {
        liveDirectories.contains { DiskScope.isInside($0, path) }
    }

    /// The path, with symlinks resolved, is itself and lies in the scope.
    func isInScope(_ path: String) -> Bool {
        DiskScope.realPath(path).map { $0 == path && scope.isAllowed($0) } == true
    }

    /// Neither the folder nor anything directly in it changed within `interval`.
    func isQuiet(_ path: String, for interval: TimeInterval) -> Bool {
        let entries = [path] + Self.children(of: path).map { path + "/" + $0 }
        return !entries.compactMap(DiskMeter.modified).contains { now.timeIntervalSince($0) < interval }
    }
}

extension Leftover {
    func with(bytes: Int64) -> Leftover {
        let sized = HousekeepingItem(
            kind: item.kind, path: item.path, bytes: bytes, isSafe: item.isSafe, isAutomatic: item.isAutomatic, note: item.note)
        return Leftover(item: sized, project: project, branch: branch)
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
        guard let removed = try? await git.git(["worktree", "remove", item.path], in: project, touching: [item.path]),
              removed.status == 0 else {
            return "git refused to remove the worktree"
        }
        if let branch = leftover.branch {
            _ = try? await git.git(["branch", "-d", branch], in: project)
        }
        return nil
    }
}
