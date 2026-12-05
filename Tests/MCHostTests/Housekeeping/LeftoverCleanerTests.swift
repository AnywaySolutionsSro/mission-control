import Darwin
import Foundation
import MCProtocol
import Synchronization
import Testing
@testable import MCHost

/// Removal of one leftover: classified again first, then by its class.
@Suite(.realProcesses) struct LeftoverCleanerTests {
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
        for path in [f.scratch + "/nowhere/s-9", f.scratch + "/a", f.scratch + "/a/b/c", f.scratch + "/a/../" + mine, f.outside.path + "/a/b", mine + "x"] {
            #expect(await scanner.current(forged(.scratchpad, path)) == nil, "\(path)")
        }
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
        let noGit = LeftoverCleaner(git: GitRunner(runner: NoGit(), tools: GitTools(git: GitFixture.git, gh: nil, installs: GitFixture.installs)), trash: trash.take) { scanner }
        #expect(await noGit.remove(try leftover(merged)) == .left("git refused to remove the worktree"))
        #expect(FileManager.default.fileExists(atPath: merged))

        // An app worktree's build folder is deleted for good, inside that worktree; one that
        // cannot be deleted in full is reported.
        let appBuild = try leftover(ended + "/.build")
        #expect(appBuild.cleanupClass == .appBuildFolder && LeftoverCleaner.method(appBuild) == .permanent)
        #expect(LeftoverCleaner.root(of: appBuild, appSupport: f.fixture.hostRoot.path) == f.fixture.hostRoot.path + "/worktrees")
        // A project's build folder that something wrongly called the app's is not under the
        // app's worktrees: refused, whatever its class says. So is a cache outside its kind's folder.
        let wrong = forged(.buildFolder, f.repo + "/.build-old", project: f.repo, as: "appBuildFolder")
        let wrongId = try #require(wrong.identity)
        #expect(LeftoverCleaner.delete(wrong, wrongId, appSupport: f.fixture.hostRoot.path) == .left("could not be deleted (outside)"))
        for root in ["", f.fixture.hostRoot.path + "/previews", f.repo + "/.build-old"] {
            let cache = forged(.unknown, f.repo + "/.build-old", project: root, as: "appCache")
            #expect(LeftoverCleaner.delete(cache, wrongId, appSupport: f.fixture.hostRoot.path) == .left("could not be deleted (outside)"), "\(root)")
        }
        #expect(FileManager.default.fileExists(atPath: f.repo + "/.build-old/blob"))
        chflags(ended + "/.build/locked", UInt32(UF_IMMUTABLE))
        #expect(await cleaner.remove(appBuild) == .left("could not be deleted (failed(errno: 1))"))
        chflags(ended + "/.build/locked", 0)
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

        // App caches: none as shipped, none while the sessions are not known; then only old
        // folders of no session, each with its kind's folder as the root it is deleted inside.
        let kind = OwnedCaches.Kind(folder: "previews", olderThan: 86_400, label: "previews of a session that was removed")
        let previews = f.fixture.hostRoot.path + "/previews"
        for name in ["gone", "here"] { try f.folder(previews + "/" + name) }
        #expect(f.scanner(sessions: ["here"]).caches().isEmpty)
        #expect(f.scanner(kinds: [kind]).caches().isEmpty)
        #expect(f.scanner(sessions: ["here"], known: false, kinds: [kind]).caches().isEmpty)
        let knowing = f.scanner(sessions: ["here"], kinds: [kind])
        let caches = knowing.caches()
        #expect(caches.map(\.item.path) == [previews + "/gone"] && caches.first?.project == previews)
        #expect(caches.first?.cleanupClass == .appCache && caches.first?.identity == SafeRemover.identity(of: previews + "/gone"))
        #expect(caches.first.map(LeftoverCleaner.method) == .permanent)
        #expect(await knowing.current(try #require(caches.first)) == caches.first)
        #expect(knowing.cache(at: previews + "/here") == nil && knowing.cache(at: previews) == nil)
        // Too recent, or under an exclusion: not a candidate.
        #expect(f.scanner(age: 3_600, sessions: ["here"], kinds: [kind]).caches().isEmpty)
        #expect(f.scanner(excluded: [f.fixture.hostRoot.path], sessions: ["here"], kinds: [kind]).caches().isEmpty)
        // Deleted for good, inside the kind's folder.
        let cleaner = LeftoverCleaner(git: f.runner, trash: { _ in nil }) { knowing }
        #expect(await cleaner.remove(try #require(caches.first)) == .removed(.deleted, trashPath: nil))
        #expect(try FileManager.default.contentsOfDirectory(atPath: previews) == ["here"])
    }

    /// Records what git is asked, and answers that it worked.
    final class RecordingGit: ProcessRunning, @unchecked Sendable {
        let calls = Mutex<[[String]]>([])

        func run(_ executable: URL, _ args: [String], stdin: Data?) async throws -> ProcessResult {
            // What `HardenedGit` asks first is answered as for any fake, and not recorded.
            if let answer = GitPreflight.answer(args) { return answer }
            calls.withLock { $0.append(args) }
            return ProcessResult(status: 0, stdout: Data(), stderr: Data())
        }
    }

    @Test func untrackedAndHiddenWorkIsNeverCleanWhateverTheConfigSays() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let untracked = try f.addWorktree("untracked")
        let assumed = try f.addWorktree("assumed")
        let skipped = try f.addWorktree("skipped")
        let clean = try f.addWorktree("clean")
        // The repository tells git not to show untracked files: status and `worktree remove` would both call this clean.
        try f.fixture.git(["config", "status.showUntrackedFiles", "no"])
        try f.fixture.write("notes.txt", "unsaved", in: untracked)
        #expect(try f.fixture.git(["status", "--porcelain"], in: untracked).isEmpty)
        // Edits in files git was told not to look at show in no status at all.
        try f.fixture.git(["update-index", "--assume-unchanged", "README.md"], in: assumed)
        try f.fixture.write("README.md", "rewritten", in: assumed)
        try f.fixture.git(["update-index", "--skip-worktree", "README.md"], in: skipped)
        try f.fixture.write("README.md", "rewritten too", in: skipped)
        for path in [assumed, skipped] {
            #expect(try f.fixture.git(["-c", "status.showUntrackedFiles=all", "status", "--porcelain"], in: path).isEmpty)
        }

        let scanner = f.scanner()
        let found = await scanner.scan(projects: [f.repo]).found
        for path in [untracked, assumed, skipped] {
            let kept = try #require(item(found, path), "\(path)")
            #expect(kept.cleanupClass == "never" && !kept.isSafe && kept.note == "has uncommitted or untracked changes", "\(path)")
        }
        #expect(item(found, clean)?.cleanupClass == "needsReview")
        // Git itself, asked the way the cleaner asks, refuses the worktree with the untracked file.
        let asked = try await f.runner.git(GitCommands.worktreeRemove(path: untracked), in: f.repo, touching: [untracked])
        #expect(asked.status != 0 && FileManager.default.fileExists(atPath: untracked + "/notes.txt"))
        // And that is how the cleaner asks.
        let recorder = RecordingGit()
        let cleaner = LeftoverCleaner(git: GitRunner(runner: recorder, tools: GitTools(git: GitFixture.git, gh: nil, installs: GitFixture.installs)), trash: { _ in nil }) { scanner }
        #expect(await cleaner.remove(try #require(found.first { $0.item.path == clean })) == .removed(.removedByGit, trashPath: nil))
        let removal = try #require(recorder.calls.withLock { $0 }.first { $0.contains("remove") })
        // GH1: the overrides are those of every git the host runs, in the sandbox.
        #expect(removal.suffix(3) == ["worktree", "remove", clean] && removal.first == "-p")
        for override in ["status.showUntrackedFiles=all", "core.trustctime=true", "core.checkStat=default"] {
            #expect(removal.contains(override), "\(override)")
        }

        // A listing that does not come back clean leaves the worktree not clean, and it is
        // asked for with the hardened git, in that worktree.
        let listed = Mutex<[[String]]>([])
        var unlisted = f.scanner()
        unlisted.showsNoHiddenChange = { executable, arguments in
            listed.withLock { $0.append([executable.path] + arguments) }
            return false
        }
        let blind = await unlisted.scan(projects: [f.repo]).found
        #expect(item(blind, clean)?.cleanupClass == "never" && item(blind, clean)?.note == "has uncommitted or untracked changes")
        let listing = try #require(listed.withLock { $0 }.first { $0.contains(clean) })
        #expect(listing.prefix(2) == ["/usr/bin/sandbox-exec", "-p"] && listing[3...5] == ["/usr/bin/env", "-C", clean])
        #expect(listing.suffix(3) == ["ls-files", "-v", "-z"])
        #expect(listing.contains("core.hooksPath=/dev/null") && listing.contains("GIT_OPTIONAL_LOCKS=0"))
    }

    @Test func anEditOfTheSameSizeWithItsDateRestoredIsNotClean() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let tree = try f.addWorktree("retimed")
        // The repository tells git not to trust change times.
        try f.fixture.git(["config", "core.trustctime", "false"])
        let file = tree + "/README.md"
        let old = Date().addingTimeInterval(-3_600)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file)
        try f.fixture.git(["update-index", "--refresh"], in: tree)
        // (Git compares change times by the second: the edit is made in a later one.)
        let second = Int(Date().timeIntervalSince1970)
        while Int(Date().timeIntervalSince1970) == second { try await Task.sleep(for: .milliseconds(20)) }
        // Same size, modification time put back: only the change time tells.
        let before = try Data(contentsOf: URL(fileURLWithPath: file))
        try Data(String(repeating: "x", count: before.count).utf8).write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file)
        #expect(try f.fixture.git(["status", "--porcelain"], in: tree).isEmpty)
        let found = await f.scanner().scan(projects: [f.repo]).found
        #expect(item(found, tree)?.cleanupClass == "never" && item(found, tree)?.note == "has uncommitted or untracked changes")
        // Git, asked the way the cleaner asks, refuses to remove it.
        let asked = try await f.runner.git(GitCommands.worktreeRemove(path: tree), in: f.repo, touching: [tree])
        #expect(asked.status != 0 && FileManager.default.fileExists(atPath: file))
    }

    @Test func withoutKnowingTheSessionsNothingIsRemovable() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let merged = try f.addWorktree("merged")
        try f.folder(f.repo + "/.build")
        let mine = f.scratch + "/" + LeftoverScanner.escaped(f.repo) + "/s-1"
        try f.folder(mine)
        let found = await f.scanner(known: false).scan(projects: [f.repo]).found
        #expect(Set(found.map(\.item.path)) == [merged, f.repo + "/.build", mine])
        #expect(found.allSatisfy { $0.cleanupClass == .never && !$0.item.isSafe && !$0.item.isAutomatic })
        #expect(found.allSatisfy { $0.item.note == "the sessions could not be read: nothing is removed" })
        let cleaner = LeftoverCleaner(git: f.runner, trash: { _ in nil }) { f.scanner(known: false) }
        let known = await f.scanner().scan(projects: [f.repo]).found
        for leftover in known {
            #expect(await cleaner.remove(leftover) == .left("the sessions could not be read: nothing is removed"))
        }
        #expect(FileManager.default.fileExists(atPath: merged) && FileManager.default.fileExists(atPath: mine))
    }
}
