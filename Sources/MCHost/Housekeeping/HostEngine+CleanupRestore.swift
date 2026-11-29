import Foundation
import MCProtocol

/// Restoring and deleting from the cleanup log (`restoreCleanup`, `purgeCleanup`): the
/// user's click on a row of Recent cleanups. Only a record of this host's log that says its
/// item is in the user's Trash (`<home>/.Trash/<name>`) is acted on, and only that item:
/// - a restore moves it back to the record's path and nowhere else: a plain path whose
///   folder is still there and reached through no link, with nothing at the path itself
///   (`TrashMove.restore`), and no session working in, under or around it;
/// - a deletion removes that one folder of the Trash for good (`TrashMove.purge`).
/// Nothing changes unless the log can be written, one change at a time per record, and the
/// record then says what happened (`restored`, or `deleted`), with no Trash path.
extension HostEngine {
    static let cleanupUnknown = "that cleanup is not in the log"
    static let cleanupNotInTrash = "the log does not have it in the Trash"
    static let cleanupNotRestorable = "it cannot be put back from here: use the Trash in Finder"
    static let cleanupGone = "it is no longer in the Trash"
    static let cleanupOccupied = "something is already at that path"
    static let cleanupNotAFolder = "what is in the Trash there is not the folder that went there"
    static let cleanupFolderGone = "the folder it came from is gone, or is a link now"
    static let cleanupInUse = "a session works there: put it back when the session ends"
    static let cleanupBusy = "that cleanup is already being changed"
    static let cleanupMoveFailed = "it could not be moved back"
    static let cleanupDeleteFailed = "it could not be deleted"
    static let cleanupSessionsUnknown = "the sessions could not be read: nothing is put back"
    static let cleanupLogUnwritable = "the cleanup log cannot be written: nothing is changed"
    /// The classes whose removal went to the Trash (a clicked `needsReview` folder too).
    static let restorableClasses = Set([CleanupClass.buildFolder, .scratchpad, .needsReview].map(\.rawValue))

    /// Puts the item of the log's record `id` back where it was; answered with a fresh report.
    func restoreCleanup(_ id: UUID) async -> [ServerMessage] {
        await changeCleanup(id) { record, name, trash in
            guard record.restorable == true, Self.restorableClasses.contains(record.cleanupClass),
                  SafeRemover.isPlain(record.path)
            else { return Self.cleanupNotRestorable }
            guard let sessions = try? store.sessions() else { return Self.cleanupSessionsUnknown }
            guard !sessionWorks(around: record.path, sessions) else { return Self.cleanupInUse }
            return Self.problem(failing: Self.cleanupMoveFailed) { () throws(TrashMove.Failure) in
                try TrashMove.restore(name, trash: trash, to: record.path)
            }
        } settled: { .restored }
    }

    /// Deletes the item of the log's record `id` from the Trash for good; answered with a fresh report.
    func purgeCleanup(_ id: UUID) async -> [ServerMessage] {
        await changeCleanup(id) { _, name, trash in
            // (A folder in the Trash can be large: it is deleted off the engine.)
            await Task.detached {
                Self.problem(failing: Self.cleanupDeleteFailed) { () throws(TrashMove.Failure) in try TrashMove.purge(name, trash: trash) }
            }.value
        } settled: { .deleted }
    }

    /// Looks the record up, checks it is in the Trash and that the log can be written, runs
    /// `change` (which says what went wrong, or nil), and writes the record's new outcome.
    private func changeCleanup(
        _ id: UUID, _ change: (CleanupRecord, _ name: String, _ trash: String) async -> String?,
        settled: () -> CleanupRecord.Outcome
    ) async -> [ServerMessage] {
        guard !housekeeping.home.isEmpty else { return [.error(Self.housekeepingUnavailable)] }
        guard housekeeping.busyCleanups.insert(id).inserted else { return [.error(Self.cleanupBusy)] }
        let problem = await changing(id, change, settled: settled)
        housekeeping.busyCleanups.remove(id)
        if let problem { return [.error(problem)] }
        return [.housekeeping(await scanLeftovers().report)]
    }

    private func changing(
        _ id: UUID, _ change: (CleanupRecord, String, String) async -> String?, settled: () -> CleanupRecord.Outcome
    ) async -> String? {
        guard let record = cleanups().first(where: { $0.id == id }) else { return Self.cleanupUnknown }
        let trash = housekeeping.home + "/.Trash"
        guard let name = Self.nameInTrash(record, trash: trash) else { return Self.cleanupNotInTrash }
        guard (try? cleanupLog.append([], now: clock())) != nil else { return Self.cleanupLogUnwritable }
        if let problem = await change(record, name, trash) { return problem }
        housekeeping.afterCleanupChange()
        do {
            try cleanupLog.replace(Self.settled(record, as: settled()), now: clock())
        } catch {
            log("host: the cleanup log could not note a change to \(record.id): \(error)")
        }
        return nil
    }

    /// The item's name in the Trash, when the record says it is there: a plain path right
    /// inside `trash`, nowhere deeper.
    static func nameInTrash(_ record: CleanupRecord, trash: String) -> String? {
        guard record.outcome == .trashed, let path = record.trashPath, SafeRemover.isPlain(path),
              (path as NSString).deletingLastPathComponent == trash
        else { return nil }
        return (path as NSString).lastPathComponent
    }

    /// Whether a session the host has works at `path`, inside it, or in a folder that holds it.
    private func sessionWorks(around path: String, _ sessions: [SessionInfo]) -> Bool {
        sessions.flatMap { [$0.projectPath, checkoutRoot(of: $0).path] }.map(DiskScope.canonical).contains { place in
            place == path || place.hasPrefix(path + "/") || path.hasPrefix(place + "/")
        }
    }

    /// What the user reads when a move or deletion failed; nil when it went through.
    static func problem(failing: String, _ action: () throws(TrashMove.Failure) -> Void) -> String? {
        do {
            try action()
            return nil
        } catch {
            switch error {
            case .gone: return cleanupGone
            case .notAFolder: return cleanupNotAFolder
            case .occupied: return cleanupOccupied
            case .folderGone: return cleanupFolderGone
            case .failed(let code): return failing + " (" + String(cString: strerror(code)) + ")"
            }
        }
    }

    /// The record after the change: its new outcome, no Trash path, nothing more to restore.
    static func settled(_ record: CleanupRecord, as outcome: CleanupRecord.Outcome) -> CleanupRecord {
        CleanupRecord(
            id: record.id, at: record.at, path: record.path, bytes: record.bytes, cleanupClass: record.cleanupClass, outcome: outcome,
            trashPath: nil, note: record.note, automatic: record.automatic, restorable: false, mergedInto: record.mergedInto)
    }

    // MARK: - Test hooks

    /// As if a change to record `id` were in progress.
    func markCleanupBusy(_ id: UUID) {
        housekeeping.busyCleanups.insert(id)
    }

    func useHousekeeping(afterCleanupChange: @escaping @Sendable () -> Void) {
        housekeeping.afterCleanupChange = afterCleanupChange
    }
}
