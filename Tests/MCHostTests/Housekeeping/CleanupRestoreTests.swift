import Darwin
import Foundation
import MCProtocol
import MCSocket
import Testing
@testable import MCHost

/// Restoring a removal of the cleanup log from the Trash, and deleting it from the Trash for
/// good: only what the log put in the user's Trash, never over anything, never through a
/// link, never into a checkout a session works in.
@Suite struct CleanupRestoreTests {
    /// An engine whose home is a temporary folder, with its own `.Trash`, and a project
    /// folder `code/app` in it.
    struct Rig {
        let h: EngineHarness
        let home: String
        let trash: String
        let project: String

        init(configured: Bool = true) async throws {
            h = try EngineHarness()
            home = h.base.appendingPathComponent("home").path
            trash = home + "/.Trash"
            project = home + "/code/app"
            for folder in [trash, project] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            if configured {
                await h.engine.useHousekeeping(home: home, scratchRoot: h.base.appendingPathComponent("scratch").path) { _ in nil }
            }
        }

        /// A folder in the Trash with a file in it, and the record of the log that put it there.
        @discardableResult
        func trashed(
            _ name: String, from original: String, cleanupClass: String = "buildFolder", outcome: CleanupRecord.Outcome = .trashed,
            restorable: Bool? = true, trashPath: String? = nil, identified: Bool = true
        ) async throws -> CleanupRecord {
            let inTrash = trash + "/" + name
            try FileManager.default.createDirectory(atPath: inTrash, withIntermediateDirectories: true)
            try Data("kept".utf8).write(to: URL(fileURLWithPath: inTrash + "/file"))
            // What the cleaner logs: the folder's identity, which the move to the Trash keeps.
            let identity = identified ? SafeRemover.identity(of: inTrash).map(HostEngine.trashIdentity) : nil
            let record = CleanupRecord(
                at: h.clock.now, path: original, bytes: 4, cleanupClass: cleanupClass, outcome: outcome,
                trashPath: trashPath ?? inTrash, note: "ignored by git", automatic: true, restorable: restorable,
                trashIdentity: identity)
            try await h.engine.cleanupLog.append([record], now: h.clock.now)
            return record
        }

        func record(_ id: UUID) async -> CleanupRecord? {
            await h.engine.cleanups().first { $0.id == id }
        }

        func session(_ id: String, in path: String) throws {
            try h.store.upsert(SessionInfo(
                id: id, name: id, projectPath: path, status: .working, lastActivity: h.clock.now, task: nil, agent: .claude))
        }
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    // MARK: Restore

    @Test(.timeLimit(.minutes(1))) func restoreMovesTheTrashItemBackAndMarksTheRecord() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let original = r.project + "/node_modules"
        let record = try await r.trashed("node_modules", from: original)
        let stream = await r.h.subscribe()
        defer { stream.cancel() }
        let replies = await r.h.engine.restoreCleanup(record.id)
        #expect(Self.exists(original) && Self.exists(original + "/file") && !Self.exists(r.trash + "/node_modules"))
        let restored = try #require(await r.record(record.id))
        #expect(restored.outcome == .restored && restored.trashPath == nil && restored.restorable == false)
        #expect(restored.trashIdentity == nil)
        #expect(restored.path == original && restored.at == record.at && restored.cleanupClass == "buildFolder")
        // Every client, the requester too, gets a fresh report whose log says so; the answer adds no copy.
        #expect(replies == [])
        #expect(await eventually {
            stream.messages.contains { message in
                guard case .housekeeping(let report) = message else { return false }
                return report.recentCleanups.first { $0.id == record.id }?.outcome == .restored
            }
        })
        // Through the client's message too; a second time it is no longer in the Trash.
        #expect(await r.h.engine.handle(.restoreCleanup(id: record.id)) == [.error(HostEngine.cleanupNotInTrash)])
    }

    @Test(.timeLimit(.minutes(1))) func whatWasPutBackIsNeverRemovedAutomaticallyAgain() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let original = r.project + "/node_modules"
        let record = try await r.trashed("node_modules", from: original)
        #expect(await r.h.engine.restoreCleanup(record.id) == [])
        // The next scans (and the check made again before any removal) see the log's word.
        let scanner = await r.h.engine.currentScanner()
        #expect(scanner.restoredPaths == [original])
        let again = scanner.leftover(.buildFolder, original, (.buildFolder, note: "ignored by git"), outside: nil)
        #expect(again.cleanupClass == "needsReview" && !again.isAutomatic && again.isSafe && again.note == LeftoverScanner.restoredNote)
        // Only the user's click may take it; what is never touched stays so, and other paths are as they were.
        let never = scanner.leftover(.buildFolder, original, (.never, note: "a session works here"), outside: nil)
        #expect(never.cleanupClass == "never")
        let other = scanner.leftover(.buildFolder, r.project + "/.build", (.buildFolder, note: "x"), outside: nil)
        #expect(other.cleanupClass == "buildFolder" && other.isAutomatic)
    }

    @Test(.timeLimit(.minutes(1))) func restoreNeverOverwrites() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let original = r.project + "/.build"
        let record = try await r.trashed("build", from: original)
        // An empty folder, a file, and a link that points nowhere: each is something.
        for occupant in ["folder", "file", "link"] {
            switch occupant {
            case "folder": try FileManager.default.createDirectory(atPath: original, withIntermediateDirectories: false)
            case "file": try Data("new".utf8).write(to: URL(fileURLWithPath: original))
            default: try FileManager.default.createSymbolicLink(atPath: original, withDestinationPath: r.home + "/nowhere")
            }
            #expect(await r.h.engine.restoreCleanup(record.id) == [.error("something is already at that path")])
            #expect(Self.exists(r.trash + "/build/file"))
            try FileManager.default.removeItem(atPath: original)
        }
        #expect(await r.record(record.id)?.outcome == .trashed)
    }

    @Test(.timeLimit(.minutes(1))) func restoreOfAnEmptiedTrashSaysSo() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("scratch", from: r.project + "/scratch", cleanupClass: "scratchpad")
        try FileManager.default.removeItem(atPath: r.trash + "/scratch")
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error("it is no longer in the Trash")])
        #expect(await r.h.engine.purgeCleanup(record.id) == [.error("it is no longer in the Trash")])
        // A link put where the item was is not the item.
        try FileManager.default.createSymbolicLink(atPath: r.trash + "/scratch", withDestinationPath: r.project)
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupNotAFolder)])
        #expect(await r.h.engine.purgeCleanup(record.id) == [.error(HostEngine.cleanupNotAFolder)])
        #expect(!Self.exists(r.project + "/scratch") && Self.exists(r.project))
        #expect(await r.record(record.id)?.outcome == .trashed)
    }

    @Test(.timeLimit(.minutes(1))) func onlyATrashedRecordOfThisLogCanBeRestoredOrPurged() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let actions: [(UUID) async -> [ServerMessage]] = [
            { await r.h.engine.restoreCleanup($0) }, { await r.h.engine.purgeCleanup($0) },
        ]
        let deleted = try await r.trashed("a", from: r.project + "/a", outcome: .deleted)
        let byGit = try await r.trashed("b", from: r.project + "/b", outcome: .removedByGit)
        let outside = try await r.trashed("c", from: r.project + "/c", trashPath: r.home + "/c")
        let nested = try await r.trashed("d", from: r.project + "/d", trashPath: r.trash + "/d/file")
        let climbing = try await r.trashed("e", from: r.project + "/e", trashPath: r.trash + "/../code/app")
        let otherTrash = try await r.trashed("f", from: r.project + "/f", trashPath: r.h.base.path + "/.Trash/f")
        for action in actions {
            #expect(await action(UUID()) == [.error(HostEngine.cleanupUnknown)])
            for record in [deleted, byGit, outside, nested, climbing, otherTrash] {
                #expect(await action(record.id) == [.error(HostEngine.cleanupNotInTrash)])
            }
        }
        #expect(Self.exists(r.project) && Self.exists(r.trash + "/d/file") && Self.exists(r.home + "/c") == false)
        // Restoring needs the host's word that it can come back, and a class that goes to the Trash.
        let cut = try await r.trashed("g", from: r.project + "/g", restorable: false)
        let old = try await r.trashed("h", from: r.project + "/h", restorable: nil)
        let cache = try await r.trashed("i", from: r.project + "/i", cleanupClass: "appCache")
        for record in [cut, old, cache] {
            #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupNotRestorable)])
        }
        // Not a plain path to go back to.
        let relative = try await r.trashed("j", from: r.project + "/x/../j")
        #expect(await r.h.engine.restoreCleanup(relative.id) == [.error(HostEngine.cleanupNotRestorable)])
        #expect(!Self.exists(r.project + "/g") && !Self.exists(r.project + "/j"))
        // Without a home there is no housekeeping, and no Trash.
        let unconfigured = try await Rig(configured: false)
        defer { unconfigured.h.cleanup() }
        #expect(await unconfigured.h.engine.handle(.restoreCleanup(id: cut.id)) == [.error("housekeeping is not available")])
        #expect(await unconfigured.h.engine.handle(.purgeCleanup(id: cut.id)) == [.error("housekeeping is not available")])
        // The change itself checks again, whoever calls it.
        #expect(await unconfigured.h.engine.restoreCleanup(cut.id) == [.error(HostEngine.housekeepingUnavailable)])
        #expect(await unconfigured.h.engine.purgeCleanup(cut.id) == [.error(HostEngine.housekeepingUnavailable)])
    }

    @Test(.timeLimit(.minutes(1))) func restoreNeverGoesThroughALinkOrIntoAFolderThatIsGone() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        // The folder it came from is gone.
        let gone = try await r.trashed("k", from: r.home + "/old/k")
        #expect(await r.h.engine.restoreCleanup(gone.id) == [.error(HostEngine.cleanupFolderGone)])
        // The folder it came from is now a link elsewhere: nothing goes through it.
        let elsewhere = r.h.base.appendingPathComponent("elsewhere").path
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: r.home + "/linked", withDestinationPath: elsewhere)
        let linked = try await r.trashed("l", from: r.home + "/linked/l")
        #expect(await r.h.engine.restoreCleanup(linked.id) == [.error(HostEngine.cleanupFolderGone)])
        // A link higher up is refused too.
        try FileManager.default.createDirectory(atPath: elsewhere + "/deeper", withIntermediateDirectories: true)
        let deep = try await r.trashed("m", from: r.home + "/linked/deeper/m")
        #expect(await r.h.engine.restoreCleanup(deep.id) == [.error(HostEngine.cleanupFolderGone)])
        #expect(!Self.exists(elsewhere + "/l") && !Self.exists(elsewhere + "/deeper/m"))
        // The Trash itself a link: refused.
        try FileManager.default.moveItem(atPath: r.trash, toPath: r.home + "/realTrash")
        try FileManager.default.createSymbolicLink(atPath: r.trash, withDestinationPath: r.home + "/realTrash")
        let viaLink = try await r.trashed("n", from: r.project + "/n")
        #expect(await r.h.engine.restoreCleanup(viaLink.id) == [.error(HostEngine.cleanupNotAFolder)])
        #expect(await r.h.engine.purgeCleanup(viaLink.id) == [.error(HostEngine.cleanupNotAFolder)])
        #expect(Self.exists(r.home + "/realTrash/n/file") && !Self.exists(r.project + "/n"))
        // No Trash at all: nothing is in it.
        try FileManager.default.removeItem(atPath: r.trash)
        #expect(await r.h.engine.restoreCleanup(viaLink.id) == [.error("it is no longer in the Trash")])
    }

    @Test(.timeLimit(.minutes(1))) func restoreIsRefusedWhileASessionUsesTheTarget() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("node_modules", from: r.project + "/node_modules")
        // A session in the checkout it goes back into, in it, or in a folder that holds it.
        for (n, place) in [r.project, r.project + "/node_modules", r.project + "/node_modules/pkg"].enumerated() {
            try r.session("s-\(n)", in: place)
            #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupInUse)])
            try r.h.store.removeSession(id: "s-\(n)")
        }
        // One working in a folder whose name only starts the same does not count.
        try r.session("s-9", in: r.project + "/node_modules2")
        #expect(await r.h.engine.restoreCleanup(record.id) == [])
        #expect(Self.exists(r.project + "/node_modules/file"))
    }

    @Test(.timeLimit(.minutes(1))) func nothingIsChangedWhileTheLogCannotBeWritten() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("x", from: r.project + "/x")
        // The log is replaced by someone else's kind of file: a link.
        let log = r.h.paths.root.appendingPathComponent("cleanup-log.json").path
        let kept = log + ".kept"
        try FileManager.default.moveItem(atPath: log, toPath: kept)
        try FileManager.default.createSymbolicLink(atPath: log, withDestinationPath: kept)
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupUnknown)])
        // The record readable, the log not writable: refused before anything moves.
        try FileManager.default.removeItem(atPath: log)
        try FileManager.default.moveItem(atPath: kept, toPath: log)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: r.h.paths.root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: r.h.paths.root.path) }
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupLogUnwritable)])
        #expect(await r.h.engine.purgeCleanup(record.id) == [.error(HostEngine.cleanupLogUnwritable)])
        #expect(Self.exists(r.trash + "/x/file") && !Self.exists(r.project + "/x"))
    }

    @Test(.timeLimit(.minutes(1))) func aRecordThatCannotBeUpdatedAfterTheMoveIsSaidInTheHostsLog() async throws {
        let logs = GitLog()
        let h = try EngineHarness(log: logs.append)
        defer { h.cleanup() }
        let home = h.base.appendingPathComponent("home").path
        try FileManager.default.createDirectory(atPath: home + "/.Trash/z", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: home + "/code", withIntermediateDirectories: true)
        await h.engine.useHousekeeping(home: home, scratchRoot: h.base.appendingPathComponent("scratch").path) { _ in nil }
        let record = CleanupRecord(
            at: h.clock.now, path: home + "/code/z", bytes: 1, cleanupClass: "scratchpad", outcome: .trashed,
            trashPath: home + "/.Trash/z", note: "", automatic: true, restorable: true,
            trashIdentity: SafeRemover.identity(of: home + "/.Trash/z").map(HostEngine.trashIdentity))
        try await h.engine.cleanupLog.append([record], now: h.clock.now)
        let root = h.paths.root.path
        await h.engine.useHousekeeping { _ = chmod(root, 0o500) }
        defer { chmod(root, 0o700) }
        let replies = await h.engine.restoreCleanup(record.id)
        chmod(root, 0o700)
        #expect(Self.exists(home + "/code/z") && replies == [])
        #expect(logs.lines.contains { $0.hasPrefix("host: the cleanup log could not note a change to \(record.id)") })
        #expect(await h.engine.cleanups().first?.outcome == .trashed)
    }

    // MARK: Purge

    @Test(.timeLimit(.minutes(1))) func purgeDeletesOnlyTheTrashItemTheLogNames() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("scratch", from: r.project + "/scratch", cleanupClass: "scratchpad", restorable: false)
        // Beside it in the Trash: something else of the user's. Inside it: a link out.
        try FileManager.default.createDirectory(atPath: r.trash + "/keep", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: r.trash + "/scratch/out", withDestinationPath: r.project)
        try Data("mine".utf8).write(to: URL(fileURLWithPath: r.project + "/mine"))
        #expect(await r.h.engine.purgeCleanup(record.id) == [])
        #expect(!Self.exists(r.trash + "/scratch"))
        #expect(Self.exists(r.trash + "/keep") && Self.exists(r.project + "/mine"))
        let purged = try #require(await r.record(record.id))
        #expect(purged.outcome == .deleted && purged.trashPath == nil && purged.restorable == false)
        #expect(await r.h.engine.lastReport()?.recentCleanups.first { $0.id == record.id }?.outcome == .deleted)
        // Through the client's message; and once deleted it is no longer in the Trash.
        #expect(await r.h.engine.handle(.purgeCleanup(id: record.id)) == [.error(HostEngine.cleanupNotInTrash)])
    }

    @Test(.timeLimit(.minutes(1))) func aPurgeThatCannotDeleteSaysSoAndKeepsTheRecord() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("locked", from: r.project + "/locked")
        // A file in the Trash, not a folder: housekeeping never put one there.
        let file = try await r.trashed("f", from: r.project + "/f", trashPath: r.trash + "/plain")
        try Data("x".utf8).write(to: URL(fileURLWithPath: r.trash + "/plain"))
        #expect(await r.h.engine.purgeCleanup(file.id) == [.error(HostEngine.cleanupNotAFolder)])
        #expect(await r.h.engine.restoreCleanup(file.id) == [.error(HostEngine.cleanupNotAFolder)])
        // The Trash that may not be changed: the folder stays, and so does its record.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: r.trash)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: r.trash) }
        guard case .error(let problem)? = await r.h.engine.purgeCleanup(record.id).first else { Issue.record("not refused"); return }
        #expect(problem.hasPrefix(HostEngine.cleanupDeleteFailed))
        guard case .error(let stuck)? = await r.h.engine.restoreCleanup(record.id).first else { Issue.record("not refused"); return }
        #expect(stuck == HostEngine.cleanupMoveFailed + " (Permission denied)")
        #expect(await r.record(record.id)?.outcome == .trashed && Self.exists(r.trash + "/locked"))
    }

    @Test(.timeLimit(.minutes(1))) func oneChangeAtATimePerRecord() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("busy", from: r.project + "/busy")
        await r.h.engine.markCleanupBusy(record.id)
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupBusy)])
        #expect(await r.h.engine.purgeCleanup(record.id) == [.error(HostEngine.cleanupBusy)])
        #expect(Self.exists(r.trash + "/busy"))
    }

    @Test(.timeLimit(.minutes(1))) func unreadableSessionsRefuseARestore() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("y", from: r.project + "/y")
        try r.h.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupSessionsUnknown)])
        #expect(Self.exists(r.trash + "/y"))
    }

    @Test func aRemoverFailureReadsAsWhatItMeansHere() {
        #expect(TrashMove.failure(.changed) == .another)
        #expect(TrashMove.failure(.notADirectory) == .notAFolder && TrashMove.failure(.outside) == .notAFolder)
        #expect(TrashMove.failure(.failed(errno: EACCES)) == .failed(errno: EACCES))
    }

    // MARK: Which folder

    @Test(.timeLimit(.minutes(1))) func aNameInTheTrashTakenByAnotherFolderIsNeverTouched() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let original = r.project + "/node_modules"
        let record = try await r.trashed("node_modules", from: original)
        // The Trash was emptied, and another node_modules went to the Trash under the same name.
        try FileManager.default.removeItem(atPath: r.trash + "/node_modules")
        try FileManager.default.createDirectory(atPath: r.trash + "/node_modules", withIntermediateDirectories: true)
        try Data("other".utf8).write(to: URL(fileURLWithPath: r.trash + "/node_modules/other"))
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupAnother)])
        #expect(await r.h.engine.purgeCleanup(record.id) == [.error(HostEngine.cleanupAnother)])
        #expect(Self.exists(r.trash + "/node_modules/other") && !Self.exists(original))
        #expect(await r.record(record.id)?.outcome == .trashed)
    }

    @Test(.timeLimit(.minutes(1))) func aRecordThatDoesNotSayWhichFolderItWasIsRefused() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("old", from: r.project + "/old", identified: false)
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupUnidentified)])
        #expect(await r.h.engine.purgeCleanup(record.id) == [.error(HostEngine.cleanupUnidentified)])
        // A device the system cannot have is no identity either.
        #expect(HostEngine.identity(CleanupRecord.TrashIdentity(device: Int64.max, inode: 1)) == nil)
        #expect(Self.exists(r.trash + "/old/file") && !Self.exists(r.project + "/old"))
    }

    @Test(.timeLimit(.minutes(1))) func twoRecordsThatNameOneFolderInTheTrashNeverRunTogether() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("shared", from: r.project + "/shared")
        await r.h.engine.markTrashNameBusy("shared")
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupBusy)])
        #expect(await r.h.engine.purgeCleanup(record.id) == [.error(HostEngine.cleanupBusy)])
        #expect(Self.exists(r.trash + "/shared/file"))
    }

    @Test(.timeLimit(.minutes(1))) func aSessionPathThatDiffersOnlyInCaseCountsAsTheSame() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let record = try await r.trashed("build", from: r.project + "/build")
        try r.session("s-1", in: r.project.uppercased())
        #expect(await r.h.engine.restoreCleanup(record.id) == [.error(HostEngine.cleanupInUse)])
    }

    @Test(.timeLimit(.minutes(1))) func aDeletionFromALaptopNeedsPresenceAndARestoreDoesNot() async throws {
        let r = try await Rig()
        defer { r.h.cleanup() }
        let laptop = LaptopKey()
        let client = ClientOutbox()
        client.setFeatures(ClientFeature.current)
        client.setPresence(.remote(key: laptop.raw))
        let purged = try await r.trashed("p", from: r.project + "/p")
        // No proof, or a proof for another record: refused, nothing deleted.
        #expect(await r.h.engine.handle(.purgeCleanup(id: purged.id), client: client) == [.error(PresenceGate.Refusal.missing.message)])
        let other = try laptop.proof(.purgeCleanup(id: UUID()), at: r.h.clock.now)
        #expect(await r.h.engine.handle(.purgeCleanup(id: purged.id, proof: other), client: client)
            == [.error(PresenceGate.Refusal.invalid.message)])
        #expect(Self.exists(r.trash + "/p/file"))
        // With a fresh proof for this record, it goes.
        let proof = try laptop.proof(.purgeCleanup(id: purged.id), at: r.h.clock.now)
        #expect(await r.h.engine.handle(.purgeCleanup(id: purged.id, proof: proof), client: client) == [])
        #expect(!Self.exists(r.trash + "/p"))
        // A restore needs none.
        let restored = try await r.trashed("q", from: r.project + "/q")
        #expect(await r.h.engine.handle(.restoreCleanup(id: restored.id), client: client) == [])
        #expect(Self.exists(r.project + "/q/file"))
        // The statement is bound to the record.
        let signed = PresenceStatement.purgeCleanup(id: purged.id).message(signedAt: Date(timeIntervalSince1970: 5))
        #expect(String(decoding: signed, as: UTF8.self) == "mc-presence-1|cleanup-purge|\(purged.id.uuidString.lowercased())|5")
    }

    @Test func theRequestsGoOnTheSlowLane() {
        #expect(ClientMessage.restoreCleanup(id: UUID()).isSlowRequest && ClientMessage.purgeCleanup(id: UUID()).isSlowRequest)
    }
}
