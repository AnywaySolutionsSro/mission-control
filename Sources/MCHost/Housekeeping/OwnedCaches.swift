import Darwin
import Foundation

/// The folders under the app's data folder that housekeeping may delete for good: only
/// what the app made and makes again when it is needed (`CleanupClass.appCache`), and the
/// journals of brokers that ended for good (`CleanupClass.brokerJournal`, `brokerJournals`).
///
/// The table is empty today: nothing under the host's data folder is both the app's to
/// remake and without a sweep of its own. A session's attachments are removed by
/// `AttachmentService.sweep`, and its settings file by `HostPaths.removeOrphanSettings`.
/// Worktrees, logs, logos, the database, the config and the cleanup log are never caches.
struct OwnedCaches: Sendable {
    /// One kind of cache: `<app data>/<folder>/<session id>`, one folder per session.
    struct Kind: Equatable, Sendable {
        /// The name of the folder under the app's data folder that holds them.
        let folder: String
        /// Nothing in an entry may have changed for this long.
        let olderThan: TimeInterval
        let label: String
    }

    struct Entry: Equatable, Sendable {
        let path: String
        let olderThan: TimeInterval
        let label: String
        /// The kind's own folder: the only place the entry is ever deleted inside.
        let root: String
        var cleanupClass = CleanupClass.appCache
    }

    /// Each entry's comment names what makes the folder again.
    static let table: [Kind] = []
    /// At most this many folders are listed per kind by one scan.
    static let maxEntries = 512

    /// The cache folders that are there now and belong to no session in `liveSessionIds`:
    /// real folders, named by a session id, directly in a kind's folder. A kind whose
    /// folder is not one plain name is skipped.
    static func entries(appSupport: String, liveSessionIds: Set<String>, kinds: [Kind] = table) -> [Entry] {
        kinds.filter { SafeRemover.isPlain("/" + $0.folder) }.flatMap { kind -> [Entry] in
            let root = appSupport + "/" + kind.folder
            let names = [try? FileManager.default.contentsOfDirectory(atPath: root)].compactMap { $0 }.flatMap { $0 }
            return names.sorted().lazy
                .filter { AttachmentFiles.isSafeSessionId($0) && !liveSessionIds.contains($0) }
                .map { Entry(path: root + "/" + $0, olderThan: kind.olderThan, label: kind.label, root: root) }
                .filter { DiskMeter.type(of: $0.path) == S_IFDIR }
                .prefix(maxEntries).map { $0 }
        }
    }

    // MARK: Broker journals

    /// What an ended broker's journal is called in the cleanup log.
    static let journalLabel = "the journal of an ended session's agent, unused for a week"

    /// The session folders in `root` (the brokers' folder, `BrokerPaths.agents`) whose
    /// broker has ended for good, each with nothing in it changed for a week
    /// (`CleanupClass.weekQuiet`). One is listed only when all of this holds, and kept
    /// whenever any of it cannot be established:
    /// - `root` is a private directory of this user, not a link, and the entry is named
    ///   like a session id that is not in `liveBrokerSessions` (in any case);
    /// - its `meta.json` reads (`BrokerMeta.read`: a private folder, not a link, about that
    ///   same session);
    /// - no process holds its lock (`BrokerScanner.isLocked`), and neither the broker nor
    ///   the agent `meta.json` names still runs (`BrokerScanner.isRunning`).
    /// At most `BrokerScanner.maxFolders` names are looked at, and `maxEntries` listed.
    static func brokerJournals(root: String, liveBrokerSessions: Set<String>, now: Date) -> [Entry] {
        guard SystemJournalFiles.isPrivateDirectory(root), let names = try? FileManager.default.contentsOfDirectory(atPath: root) else {
            return []
        }
        let live = Set(liveBrokerSessions.map { $0.lowercased() })
        return names.filter { BrokerPaths.isSessionId($0) && !live.contains($0.lowercased()) }.sorted()
            .prefix(BrokerScanner.maxFolders).lazy
            .filter { hasEnded(folder: root + "/" + $0, sessionId: $0) }
            .filter { LeftoverScanner.age(of: root + "/" + $0, at: now).map { $0 >= CleanupClass.weekQuiet } == true }
            .map { Entry(path: root + "/" + $0, olderThan: CleanupClass.weekQuiet, label: journalLabel, root: root, cleanupClass: .brokerJournal) }
            .prefix(maxEntries).map { $0 }
    }

    /// Whether the broker of the session folder at `folder` has ended, and its agent with it.
    private static func hasEnded(folder: String, sessionId: String) -> Bool {
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        guard let meta = BrokerMeta.read(url.appendingPathComponent(BrokerPaths.metaName), expecting: sessionId) else { return false }
        return !BrokerScanner.isLocked(url) && !BrokerScanner.isRunning(meta.broker) && meta.agent.map(BrokerScanner.isRunning) != true
    }
}
