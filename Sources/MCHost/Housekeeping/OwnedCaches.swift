import Darwin
import Foundation

/// The folders under the app's data folder that housekeeping may delete for good
/// (`CleanupClass.appCache`): only what the app made and makes again when it is needed.
///
/// The table holds only folders that exist in the host's data folder today. A session's
/// settings file is not here: the orphan sweep (`HostPaths.removeOrphanSettings`) removes it.
/// Worktrees, logs, logos, the database, the config and this log are never listed.
struct OwnedCaches: Sendable {
    struct Entry: Equatable, Sendable {
        let path: String
        /// Nothing in it may have changed for this long.
        let olderThan: TimeInterval
        let label: String
    }

    static let attachments = "attachments"
    /// At most this many folders are listed by one scan.
    static let maxEntries = 512
    static let attachmentsAge: TimeInterval = 86_400
    static let attachmentsLabel = "attachments of a session that was removed"

    /// The cache folders that are there now and belong to no session in `liveSessionIds`.
    ///
    /// - `attachments/<session id>`: the files a client attached to a session's messages
    ///   (`AttachmentService`). Once the session is removed nothing reads them; attaching a
    ///   file again makes the folder again. Partial uploads (`.incoming`) are not listed.
    static func entries(appSupport: String, liveSessionIds: Set<String>) -> [Entry] {
        let folder = appSupport + "/" + attachments
        let names = [try? FileManager.default.contentsOfDirectory(atPath: folder)].compactMap { $0 }.flatMap { $0 }
        return names.sorted().lazy
            .filter { AttachmentFiles.isSafeSessionId($0) && !liveSessionIds.contains($0) }
            .map { Entry(path: folder + "/" + $0, olderThan: attachmentsAge, label: attachmentsLabel) }
            .filter { DiskMeter.type(of: $0.path) == S_IFDIR }
            .prefix(maxEntries).map { $0 }
    }
}
