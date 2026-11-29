import Darwin
import Foundation

/// The folders under the app's data folder that housekeeping may delete for good: only
/// what the app made and makes again when it is needed (`CleanupClass.appCache`), and what
/// brokers that certainly ended left (`CleanupClass.brokerJournal`, `BrokerJournals.swift`).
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
}
