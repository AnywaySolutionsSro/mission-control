import Darwin
import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Removal of one leftover: classified again first, then by its class.
@Suite struct LeftoverCleanerTests {
    func item(_ found: [Leftover], _ path: String) -> HousekeepingItem? {
        found.first { $0.item.path == path }?.item
    }

    final class Trash: @unchecked Sendable {
        let folder: URL
        var fails = false

        init(_ folder: URL) { self.folder = folder }

        var taken: [String] = []

        @Sendable func take(_ url: URL) -> URL? {
            let place = folder.appendingPathComponent(UUID().uuidString)
            guard !fails, (try? FileManager.default.moveItem(at: url, to: place)) != nil else { return nil }
            taken.append(url.path)
            return place
        }
    }

    @Test func cleaningGoesThroughGitAndTheTrashAndNeverForces() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let merged = try f.addWorktree("merged")
        let detached = try f.addWorktree("detached", detached: true)
        let dirty = try f.addWorktree("dirty")
        try f.fixture.write("notes.txt", "unsaved", in: dirty)
        try f.folder(f.repo + "/.build")
        let trash = Trash(f.outside)
        let cleaner = LeftoverCleaner(git: f.runner, trash: trash.take) { f.scanner() }
        let found = await f.scanner().scan(projects: [f.repo]).found
        func leftover(_ path: String) throws -> Leftover { try #require(found.first { $0.item.path == path }) }

        #expect(await cleaner.remove(try leftover(merged)) == .removed(.removedByGit, trashPath: nil))
        #expect(!FileManager.default.fileExists(atPath: merged))
        #expect(try !f.fixture.branches().contains("merged"))
        #expect(await cleaner.remove(try leftover(detached)) == .removed(.removedByGit, trashPath: nil))
        #expect(!FileManager.default.fileExists(atPath: detached))

        // Not safe: left alone, with the reason.
        #expect(await cleaner.remove(try leftover(dirty)) == .left("has uncommitted or untracked changes"))
        // Whatever an item claims, it is classified again from what is on disk.
        let forged = Leftover(
            item: HousekeepingItem(
                kind: .worktree, path: dirty, bytes: 1, isSafe: true, isAutomatic: true, note: "forged", cleanupClass: "needsReview"),
            project: f.repo, branch: "dirty", identity: SafeRemover.identity(of: dirty))
        #expect(await cleaner.remove(forged) == .left("has uncommitted or untracked changes"))
        #expect(FileManager.default.fileExists(atPath: dirty + "/notes.txt"))
        #expect(try f.fixture.branches().contains("dirty"))

        // A build folder goes to the Trash, or stays when that fails.
        trash.fails = true
        #expect(await cleaner.remove(try leftover(f.repo + "/.build")) == .left("could not be moved to the Trash"))
        #expect(FileManager.default.fileExists(atPath: f.repo + "/.build/blob"))
        trash.fails = false
        guard case .removed(.trashed, let place?) = await cleaner.remove(try leftover(f.repo + "/.build")) else {
            Issue.record("not trashed")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/.build"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside.path) == [(place as NSString).lastPathComponent])
        // The real Trash refuses what is not there (and nothing is trashed by this test).
        #expect(LeftoverCleaner.moveToTrash(f.outside.appendingPathComponent("missing")) == nil)
    }

    /// A git that cannot be run at all.
    struct NoGit: ProcessRunning {
        func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
            ProcessResult(status: 128, stdout: Data(), stderr: Data())
        }
    }

    @Test func anItemIsClassifiedAgainWhenItIsRemovedAndOnlyTheSameFolderGoes() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let merged = try f.addWorktree("merged")
        let ended = try f.addAppWorktree("ended")
        try f.folder(f.repo + "/.build")
        try f.folder(ended + "/.build")
        try FileManager.default.createDirectory(atPath: ended + "/.build/locked", withIntermediateDirectories: true)
        let mine = f.scratch + "/" + LeftoverScanner.escaped(f.repo) + "/s-1"
        try f.folder(mine)
        try f.folder(f.scratch + "/" + LeftoverScanner.escaped(f.repo) + "/s-2")
        let trash = Trash(f.outside)
        let scanner = f.scanner(app: [ended])
        let found = await scanner.scan(projects: [f.repo]).found
        func leftover(_ path: String) throws -> Leftover { try #require(found.first { $0.item.path == path }) }
        func forged(_ kind: HousekeepingItem.Kind, _ path: String, project: String = "", as cleanupClass: String = "needsReview") -> Leftover {
            Leftover(
                item: HousekeepingItem(kind: kind, path: path, bytes: 1, isSafe: true, isAutomatic: true, note: "forged", cleanupClass: cleanupClass),
                project: project, identity: SafeRemover.identity(of: path))
        }

        // What a scan finds is found again, one item at a time, with what is at its path.
        for item in found {
            let again = try #require(await scanner.current(item), "\(item.item.path)")
            #expect(again.item.id == item.item.id && again.cleanupClass == item.cleanupClass && again.project == item.project)
            #expect(again.identity == SafeRemover.identity(of: item.item.path) && again.identity != nil && again.identity == item.identity)
        }
        #expect(try leftover(f.repo + "/.build").project == f.repo)
        #expect(try leftover(mine).project.isEmpty)
        // A path that is no leftover of a project the host scans names nothing.
        #expect(await scanner.current(forged(.worktree, merged, project: f.base)) == nil)
        #expect(await scanner.current(forged(.worktree, f.repo, project: f.repo)) == nil)
        #expect(await scanner.current(forged(.buildFolder, f.repo + "/.build", project: f.base)) == nil)
        #expect(await scanner.current(forged(.buildFolder, f.outside.path + "/.build", project: f.repo)) == nil)
        #expect(await scanner.current(forged(.buildFolder, f.repo + "/src", project: f.repo)) == nil)
        #expect(await scanner.current(forged(.scratchpad, f.scratch + "/nowhere/s-9")) == nil)
        #expect(await scanner.current(forged(.unknown, f.repo + "/.build")) == nil)

        let cleaner = LeftoverCleaner(git: f.runner, trash: trash.take) { scanner }
        // No longer there; no longer in the class the scan gave it; no longer the same folder.
        #expect(await cleaner.remove(forged(.buildFolder, f.repo + "/dist", project: f.repo)) == .left("no longer there"))
        #expect(await cleaner.remove(forged(.buildFolder, f.repo + "/.build", project: f.repo))
            == .left("ignored by git (it can be built again), no session works here"))
        let build = try leftover(f.repo + "/.build")
        try FileManager.default.moveItem(atPath: f.repo + "/.build", toPath: f.repo + "/.build-old")
        try f.folder(f.repo + "/.build")
        #expect(await cleaner.remove(build) == .left("changed since it was scanned"))
        #expect(FileManager.default.fileExists(atPath: f.repo + "/.build/blob"))
        // A link in its place is not classified as a build folder at all.
        try FileManager.default.removeItem(atPath: f.repo + "/.build")
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/.build", withDestinationPath: f.repo + "/.build-old")
        #expect(await cleaner.remove(build) == .left("a link, or reached through one: never followed"))
        #expect(FileManager.default.fileExists(atPath: f.repo + "/.build-old/blob"))

        // Without the facts nothing is removed; a git that fails removes nothing either.
        let blind = LeftoverCleaner(git: f.runner, trash: trash.take) { nil }
        #expect(await blind.remove(try leftover(mine)) == .left("the sessions could not be read: nothing is removed"))
        let noGit = LeftoverCleaner(git: GitRunner(runner: NoGit(), tools: GitTools(git: GitFixture.git, gh: nil)), trash: trash.take) { scanner }
        #expect(await noGit.remove(try leftover(merged)) == .left("git refused to remove the worktree"))
        #expect(FileManager.default.fileExists(atPath: merged))

        // An app worktree's build folder is deleted for good, inside that worktree; one that
        // cannot be deleted in full is reported.
        let appBuild = try leftover(ended + "/.build")
        #expect(appBuild.cleanupClass == .appBuildFolder && LeftoverCleaner.method(appBuild) == .permanent)
        chmod(ended + "/.build/locked", 0o000)
        #expect(await cleaner.remove(appBuild) == .left("could not be deleted (failed(errno: 13))"))
        chmod(ended + "/.build/locked", 0o700)
        #expect(await cleaner.remove(appBuild) == .removed(.deleted, trashPath: nil))
        #expect(!FileManager.default.fileExists(atPath: ended + "/.build") && FileManager.default.fileExists(atPath: ended))
        #expect(trash.taken.isEmpty)
        // A scratchpad goes to the Trash, and the record says where it is now.
        guard case .removed(.trashed, let place?) = await cleaner.remove(try leftover(mine)) else {
            Issue.record("not trashed")
            return
        }
        #expect(trash.taken == [mine] && FileManager.default.fileExists(atPath: place + "/blob"))
        #expect(LeftoverCleaner.method(try leftover(merged)) == .git)
        #expect(LeftoverCleaner.method(try leftover(ended)) == .git)
    }

    @Test func aWorktreeWhoseSessionHasNotEndedIsNeverAndCachesNeedTheSessions() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let open = try f.addAppWorktree("open")
        let elsewhere = try f.addWorktree("claimed")
        // The registry names both as open; only the one in the app's folder is the app's.
        let scanner = f.scanner(open: [open, elsewhere])
        let found = await scanner.scan(projects: [f.repo]).found
        #expect(item(found, open)?.cleanupClass == "never" && item(found, open)?.note == "its session has not ended")
        #expect(item(found, elsewhere)?.cleanupClass == "needsReview")
        #expect(scanner.isOpenAppWorktree(open) && !scanner.isOpenAppWorktree(elsewhere) && !scanner.isAppWorktree(open))

        // App caches: none while the sessions are not known; then only old folders of no session.
        let attachments = f.fixture.hostRoot.path + "/attachments"
        for name in ["gone", "here"] { try f.folder(attachments + "/" + name) }
        #expect(scanner.caches().isEmpty)
        let knowing = f.scanner(sessions: ["here"])
        let caches = knowing.caches()
        #expect(caches.map(\.item.path) == [attachments + "/gone"])
        #expect(caches.first?.cleanupClass == .appCache && caches.first?.identity == SafeRemover.identity(of: attachments + "/gone"))
        #expect(caches.first.map(LeftoverCleaner.method) == .permanent)
        #expect(await knowing.current(try #require(caches.first)) == caches.first)
        // Too recent, or under an exclusion: not a candidate.
        #expect(f.scanner(age: 3_600, sessions: ["here"]).caches().isEmpty)
        #expect(f.scanner(excluded: [f.fixture.hostRoot.path], sessions: ["here"]).caches().isEmpty)
    }
}
