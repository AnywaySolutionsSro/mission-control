import Darwin
import Foundation
import MCProtocol

/// What the scanner adds for removal: the app's own caches, and one leftover looked at again.
extension LeftoverScanner {
    /// The app's cache folders that may be deleted now (`OwnedCaches`), and the journals of
    /// ended brokers (`OwnedCaches.brokerJournals`): each a real folder in bounds under the
    /// app's data folder, of no session the host has, with nothing in it changed for the
    /// entry's age. Nothing when the sessions are not known. They are not part of a report:
    /// a client is never asked about them. `project` holds the kind's folder (the brokers'
    /// folder for a journal), the root the entry is deleted inside.
    func caches() -> [Leftover] {
        cacheEntries.compactMap(cache)
    }

    /// The one cache at `path`, if an entry of the table is there. A broker's journal or
    /// socket is judged again on its own (`OwnedCaches.brokerJournal(at:_:)`).
    func cache(at path: String) -> Leftover? {
        guard let facts = journalFacts else { return nil }
        guard (path as NSString).deletingLastPathComponent != facts.root else { return OwnedCaches.brokerJournal(at: path, facts).flatMap(cache) }
        return cacheEntries.first { $0.path == path }.flatMap(cache)
    }

    private var cacheEntries: [OwnedCaches.Entry] {
        guard let facts = journalFacts, let liveSessionIds else { return [] }
        return OwnedCaches.entries(appSupport: scope.appSupport, liveSessionIds: liveSessionIds, kinds: cacheKinds)
            + OwnedCaches.brokerJournals(facts)
    }

    /// What the brokers' folder is judged by; nil when the sessions are not known.
    private var journalFacts: JournalFacts? {
        guard sessionsKnown, let liveSessionIds else { return nil }
        let root = BrokerPaths(dataRoot: URL(fileURLWithPath: scope.appSupport, isDirectory: true)).agents.path
        return JournalFacts(root: root, liveSessions: liveSessionIds, now: now, storeCreatedAt: storeCreatedAt, deadline: deadline)
    }

    private func cache(_ entry: OwnedCaches.Entry) -> Leftover? {
        guard outOfBounds(entry.path, under: scope.appSupport) == nil,
              let age = Self.age(of: entry.path, at: now, until: deadline), age >= entry.olderThan
        else { return nil }
        let item = HousekeepingItem(
            kind: .unknown, path: entry.path, bytes: 0, isSafe: true, isAutomatic: true, note: entry.label,
            cleanupClass: entry.cleanupClass.rawValue)
        return Leftover.found(item, project: entry.root)
    }

    /// The one leftover classified again from what is on disk and in git now; nil when
    /// nothing at its path is a leftover any more.
    func current(_ leftover: Leftover) async -> Leftover? {
        let path = leftover.item.path
        switch leftover.item.kind {
        case .worktree:
            guard scope.projects.contains(leftover.project),
                  let worktree = await worktrees(of: leftover.project).first(where: { $0.path == path })
            else { return nil }
            return await self.leftover(worktree, of: leftover.project)
        case .buildFolder:
            let root = (path as NSString).deletingLastPathComponent
            guard scope.projects.contains(leftover.project) else { return nil }
            // Still at the top of the project's checkout or of one of its worktrees.
            let worktrees = await worktrees(of: leftover.project).map(\.path)
            guard ([leftover.project] + worktrees).contains(root) else { return nil }
            return await buildFolders(in: root, of: leftover.project).first { $0.item.path == path }
        case .scratchpad:
            return scratchpad(at: path)
        case .helperFolder:
            return helperFolder(at: path)
        case .unknown:
            return cache(at: path)
        }
    }
}

/// Removes one leftover, by its class. It is classified again first, from the facts as they
/// are at that moment, and is removed only when it is still in the class the scan put it
/// in and is still the same folder (device and inode):
/// - a worktree goes through git itself (`git worktree remove`, which refuses a dirty one,
///   then `git branch -d`, which refuses an unmerged one; never the forcing forms), after its
///   exports are moved to the project (`SessionExport.rescue`; it stays when they cannot be);
/// - what the app made and can make again, and an ended broker's journal and socket, is
///   deleted for good, through `SafeRemover`, inside its owning root (the app's worktrees
///   folder for a build folder, its kind's folder for a cache, the brokers' folder for a
///   journal or socket);
/// - everything else goes to the Trash, where it can be put back.
struct LeftoverCleaner: Sendable {
    enum Verdict: Equatable, Sendable {
        case removed(CleanupRecord.Outcome, trashPath: String?)
        /// Left alone, and why.
        case left(String)
    }

    static let unknownFacts = "the sessions could not be read: nothing is removed"
    static let goneNote = "no longer there"
    static let changedNote = "changed since it was scanned"
    static let trashFailed = "could not be moved to the Trash"
    static let gitRefused = "git refused to remove the worktree"
    static let deleteFailed = "could not be deleted"
    static let exportsKept = "its exports could not be moved to the project"

    let git: GitRunner
    /// Moves a folder away and says where it is now; nil when it could not.
    let trash: @Sendable (URL) -> URL?
    /// A scanner over the facts as they are now; nil when they cannot be read.
    let scanner: @Sendable () async -> LeftoverScanner?

    /// Moves a folder to the user's Trash, where it can still be put back.
    @Sendable static func moveToTrash(_ url: URL) -> URL? {
        var moved: NSURL?
        // (A failed move leaves no resulting URL.)
        _ = try? FileManager.default.trashItem(at: url, resultingItemURL: &moved)
        return moved as URL?
    }

    /// How a leftover in a removable class goes. What waits for the user's click
    /// (`needsReview`) goes as a click always did: a worktree through git, a folder to the Trash.
    static func method(_ leftover: Leftover) -> CleanupClass.Removal {
        let removal = leftover.cleanupClass.removal
        guard removal == .none else { return removal }
        return leftover.item.kind == .worktree ? .git : .trash
    }

    func remove(_ leftover: Leftover) async -> Verdict {
        guard let scanner = await scanner() else { return .left(Self.unknownFacts) }
        guard let now = await scanner.current(leftover) else { return .left(Self.goneNote) }
        guard now.cleanupClass != .never, now.cleanupClass == leftover.cleanupClass else { return .left(now.item.note) }
        guard let identity = now.identity, identity == leftover.identity else { return .left(Self.changedNote) }
        let path = now.item.path
        switch Self.method(now) {
        case .git:
            return await removeWorktree(now)
        case .permanent:
            return Self.delete(now, identity, appSupport: scanner.scope.appSupport)
        case .trash, .none:
            // (Still the folder that was just classified: the Trash takes a name, not a descriptor.)
            guard SafeRemover.identity(of: path) == identity, let moved = trash(URL(fileURLWithPath: path)) else {
                return .left(Self.trashFailed)
            }
            return .removed(.trashed, trashPath: moved.path)
        }
    }

    /// The folder a permanent removal must lie inside, whatever its class says: the app's
    /// own worktrees folder for a build folder, and for a cache or a journal its kind's
    /// folder (which the scanner put in `project`).
    static func root(of leftover: Leftover, appSupport: String) -> String {
        leftover.cleanupClass == .appBuildFolder ? appSupport + "/worktrees" : leftover.project
    }

    /// Deletes for good, inside the class's root. A folder anywhere else is refused, even
    /// one a classifier wrongly put in a permanent class.
    static func delete(_ leftover: Leftover, _ identity: SafeRemover.Identity, appSupport: String) -> Verdict {
        let (path, root) = (leftover.item.path, root(of: leftover, appSupport: appSupport))
        do {
            // (A broker's socket is the one file deleted for good.)
            if leftover.cleanupClass == .brokerJournal, path.hasSuffix(OwnedCaches.socketSuffix) {
                // (Under its path's lock, which goes with it: `SafeRemover.removeSocket`.)
                try SafeRemover.removeSocket(at: path, expected: identity, inside: root)
            } else {
                try SafeRemover.removeTree(at: path, expected: identity, inside: root)
            }
            return .removed(.deleted, trashPath: nil)
        } catch {
            return .left(deleteFailed + " (\(error))")
        }
    }

    /// Git decides once more, with the same overrides the clean check ran with
    /// (`GitHardening.overrides`), also for the status it runs inside the worktree.
    private func removeWorktree(_ leftover: Leftover) async -> Verdict {
        let path = leftover.item.path
        // git would delete them with the worktree: they go to the project first.
        guard SessionExport.rescue(from: path, into: leftover.project) != nil else { return .left(Self.exportsKept) }
        let removed = try? await git.git(GitCommands.worktreeRemove(path: path), in: leftover.project, touching: [path])
        guard removed?.status == 0 else { return .left(Self.gitRefused) }
        if let branch = leftover.branch {
            _ = try? await git.git(GitCommands.deleteMergedBranch(branch), in: leftover.project)
        }
        return .removed(.removedByGit, trashPath: nil)
    }
}
