import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A real repository with worktrees in every state, build folders and scratchpads.
struct LeftoverFixture {
    let fixture: GitFixture
    let scratch: String
    let outside: URL
    let runner = GitRunner(runner: SystemProcessRunner(), tools: GitTools(git: GitFixture.git, gh: nil))

    var repo: String { fixture.repo }
    var base: String { fixture.base.path }

    init() throws {
        fixture = try GitFixture(withGh: false)
        scratch = fixture.base.appendingPathComponent("scratch").path
        outside = URL(fileURLWithPath: realTemporaryDirectory()).appendingPathComponent("mc-out-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try fixture.write(".gitignore", ".build\nnode_modules\n")
        try fixture.git(["add", "."])
        try fixture.git(["commit", "-q", "-m", "Ignore build output"])
    }

    func path(_ name: String) -> String { base + "/trees/" + name }

    /// A worktree on a new branch `name` (or detached), at main's HEAD.
    @discardableResult
    func addWorktree(_ name: String, detached: Bool = false, at path: String? = nil) throws -> String {
        let target = path ?? self.path(name)
        try fixture.git(["worktree", "add", "-q"] + (detached ? ["--detach", target] : ["-b", name, target]))
        return target
    }

    func folder(_ path: String, holding bytes: Int = 8_192) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try Data(count: bytes).write(to: URL(fileURLWithPath: path + "/blob"))
    }

    func scope() -> DiskScope {
        DiskScope(home: base, projects: [repo], appSupport: fixture.hostRoot.path, scratchRoot: scratch)
    }

    /// A scanner for which everything on disk is `age` old.
    func scanner(live: [String] = [], age: TimeInterval = 30 * 86_400, deadline: Date = .distantFuture) -> LeftoverScanner {
        LeftoverScanner(
            git: runner, scope: scope(), liveDirectories: live, now: Date().addingTimeInterval(age), deadline: deadline)
    }

    func cleanup() {
        fixture.cleanup()
        try? FileManager.default.removeItem(at: outside)
    }
}

@Suite struct LeftoverScannerTests {
    func item(_ found: [Leftover], _ path: String) -> HousekeepingItem? {
        found.first { $0.item.path == path }?.item
    }

    @Test func aWorktreeIsSafeOnlyWhenCleanMergedQuietAndUnused() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let merged = try f.addWorktree("merged")
        let detached = try f.addWorktree("detached", detached: true)
        let dirty = try f.addWorktree("dirty")
        try f.fixture.write("notes.txt", "unsaved", in: dirty)
        let unmerged = try f.addWorktree("unmerged")
        try f.fixture.commit("work", in: unmerged)
        let live = try f.addWorktree("live")
        let locked = try f.addWorktree("locked")
        try f.fixture.git(["worktree", "lock", locked])
        let far = try f.addWorktree("far", at: f.outside.appendingPathComponent("far").path)

        let (found, complete) = await f.scanner(live: [live + "/Sources"]).scan(projects: [f.repo])
        #expect(complete)
        let safe = try #require(item(found, merged))
        #expect(safe.isSafe && safe.isAutomatic && safe.kind == .worktree && safe.bytes > 0)
        #expect(safe.note == "clean, merged into main, no session uses it")
        #expect(safe.id == "worktree:" + merged)
        #expect(item(found, detached)?.isSafe == true)
        // Without a main branch among them, any other branch that holds its commits counts.
        try f.fixture.git(["branch", "-m", "main", "trunk"])
        let renamed = await f.scanner().scan(projects: [f.repo]).found
        #expect(item(renamed, merged)?.isSafe == true)
        #expect(item(renamed, merged)?.note.hasPrefix("clean, merged into ") == true)
        try f.fixture.git(["branch", "-m", "trunk", "main"])
        func refusal(_ path: String) -> String? {
            item(found, path).flatMap { $0.isSafe || $0.isAutomatic ? "safe" : $0.note }
        }
        #expect(refusal(dirty) == "has uncommitted or untracked changes")
        #expect(refusal(unmerged) == "its commits are in no other branch")
        #expect(refusal(live) == "a session is using it")
        #expect(refusal(locked) == "git has it locked")
        #expect(refusal(far) == "outside the folders housekeeping may touch")
        // The main checkout is never a leftover.
        #expect(item(found, f.repo) == nil)
        #expect(found.first { $0.item.path == merged }?.branch == "merged")
        #expect(found.first { $0.item.path == detached }?.branch == nil)

        // Made a moment ago: something the host does not run may be using it.
        let fresh = await f.scanner(age: 0).scan(projects: [f.repo]).found
        #expect(item(fresh, merged)?.note == "changed in the last day")
        #expect(item(fresh, merged)?.isSafe == false)
    }

    @Test func buildFoldersCountOnlyWhenGitIgnoresThemAndNoSessionWorksThere() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let dirty = try f.addWorktree("dirty")
        try f.fixture.write("notes.txt", "unsaved", in: dirty)
        try f.folder(f.repo + "/.build")
        try f.folder(f.repo + "/dist")
        try f.folder(dirty + "/.build")
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/node_modules", withDestinationPath: f.outside.path)

        let found = await f.scanner().scan(projects: [f.repo]).found
        let build = try #require(item(found, f.repo + "/.build"))
        #expect(build.isSafe && build.isAutomatic && build.kind == .buildFolder && build.bytes >= 8_192)
        #expect(build.note == "ignored by git (it can be built again), no session works here")
        let dist = try #require(item(found, f.repo + "/dist"))
        #expect(!dist.isSafe && !dist.isAutomatic && dist.note == "git does not ignore it: it may hold source")
        // A worktree with unsaved work stays, but its build output can go.
        #expect(item(found, dirty + "/.build")?.isSafe == true)
        #expect(item(found, dirty)?.isSafe == false)
        // A symlink is not a folder of the project.
        #expect(item(found, f.repo + "/node_modules") == nil)

        // Used within the week: safe on a click, not for the automatic clean-up.
        let recent = await f.scanner(age: 2 * 86_400).scan(projects: [f.repo]).found
        #expect(item(recent, f.repo + "/.build")?.isSafe == true)
        #expect(item(recent, f.repo + "/.build")?.isAutomatic == false)
        // A session in the checkout: nothing of it is offered.
        let busy = await f.scanner(live: [f.repo]).scan(projects: [f.repo]).found
        #expect(item(busy, f.repo + "/.build") == nil)
        #expect(item(busy, dirty + "/.build")?.isSafe == true)
    }

    @Test func scratchpadsCountWhenOldAndTheirProjectHasNoSession() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let mine = f.scratch + "/" + LeftoverScanner.escaped(f.repo)
        try f.folder(mine + "/s-1")
        try f.folder(f.scratch + "/-Users-me-code-other/s-2")
        try FileManager.default.createSymbolicLink(atPath: mine + "/s-link", withDestinationPath: f.outside.path)
        try Data().write(to: URL(fileURLWithPath: mine + "/note.txt"))
        #expect(LeftoverScanner.escaped("/Users/me/code/mission_control") == "-Users-me-code-mission-control")

        let found = await f.scanner().scan(projects: []).found
        #expect(found.map(\.item.path).sorted() == [f.scratch + "/-Users-me-code-other/s-2", mine + "/s-1"])
        #expect(found.allSatisfy { $0.item.isSafe && !$0.item.isAutomatic && $0.item.kind == .scratchpad })
        let young = await f.scanner(age: 86_400).scan(projects: []).found
        #expect(young.allSatisfy { !$0.item.isSafe && $0.item.note == "used in the last week" })
        let busy = await f.scanner(live: [f.repo]).scan(projects: []).found
        #expect(item(busy, mine + "/s-1")?.note == "a session runs in its project")
        #expect(item(busy, f.scratch + "/-Users-me-code-other/s-2")?.isSafe == true)
    }

    @Test func whatGitCannotAnswerIsNotSafe() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let merged = try f.addWorktree("merged")
        try f.folder(f.repo + "/.build")
        let broken = LeftoverScanner(
            git: GitRunner(runner: FailingRunner(), tools: GitTools(git: GitFixture.git, gh: nil)), scope: f.scope(),
            liveDirectories: [], now: Date().addingTimeInterval(30 * 86_400), deadline: .distantFuture)
        // No worktree list at all; the build folder is found, and not called ignored.
        let found = await broken.scan(projects: [f.repo]).found
        #expect(item(found, merged) == nil)
        #expect(item(found, f.repo + "/.build")?.isSafe == false)
        // A worktree whose folder is gone is not listed; one without a HEAD is in no branch; a
        // build folder of a checkout outside the scope is never offered.
        try FileManager.default.removeItem(atPath: merged)
        #expect(await f.scanner().scan(projects: [f.repo]).found.allSatisfy { $0.item.path != merged })
        let headless = await f.scanner().leftover(LeftoverScanner.Worktree(path: f.repo), of: f.repo)
        #expect(headless?.item.note == "its commits are in no other branch")
        try f.folder(f.outside.path + "/.build")
        let strange = await f.scanner().scan(projects: [f.outside.path]).found
        #expect(item(strange, f.outside.path + "/.build")?.note == "outside the folders housekeeping may touch")
        // A folder that is no repository has no worktrees.
        #expect(await f.scanner().worktrees(of: f.outside.path).isEmpty)
        // Out of time: sizes are lower bounds and the scan says so.
        let late = await f.scanner(deadline: .distantPast).scan(projects: [f.repo])
        #expect(!late.complete && late.found.allSatisfy { $0.item.bytes == 0 })
        // Git's listing, read defensively.
        let parsed = LeftoverScanner.parseWorktrees("HEAD stray\nworktree /a\nHEAD abc\nbranch refs/heads/x\n\nworktree /b\nHEAD def\ndetached\nlocked why\n")
        #expect(parsed == [
            LeftoverScanner.Worktree(path: "/a", head: "abc", branch: "x"),
            LeftoverScanner.Worktree(path: "/b", head: "def", branch: nil, isLocked: true),
        ])
        // A worktree git lists without a HEAD is in no branch.
        #expect(LeftoverScanner.parseWorktrees("worktree /a\n")[0].head.isEmpty)
    }

    // MARK: Cleaning

    final class Trash: @unchecked Sendable {
        let folder: URL
        var fails = false

        init(_ folder: URL) { self.folder = folder }

        @Sendable func take(_ url: URL) -> Bool {
            !fails && (try? FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(UUID().uuidString))) != nil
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
        let cleaner = LeftoverCleaner(git: f.runner, trash: trash.take)
        let found = await f.scanner().scan(projects: [f.repo]).found
        func leftover(_ path: String) throws -> Leftover { try #require(found.first { $0.item.path == path }) }

        #expect(await cleaner.remove(try leftover(merged)) == nil)
        #expect(!FileManager.default.fileExists(atPath: merged))
        #expect(try !f.fixture.branches().contains("merged"))
        #expect(await cleaner.remove(try leftover(detached)) == nil)
        #expect(!FileManager.default.fileExists(atPath: detached))

        // Not safe: left alone, with the reason.
        #expect(await cleaner.remove(try leftover(dirty)) == "has uncommitted or untracked changes")
        // Even if something called it safe, git itself refuses a worktree with unsaved work.
        let forged = Leftover(
            item: HousekeepingItem(kind: .worktree, path: dirty, bytes: 1, isSafe: true, isAutomatic: true, note: "forged"),
            project: f.repo, branch: "dirty")
        #expect(await cleaner.remove(forged) == "git refused to remove the worktree")
        #expect(FileManager.default.fileExists(atPath: dirty + "/notes.txt"))
        #expect(try f.fixture.branches().contains("dirty"))

        // A build folder goes to the Trash, or stays when that fails.
        trash.fails = true
        #expect(await cleaner.remove(try leftover(f.repo + "/.build")) == "could not be moved to the Trash")
        #expect(FileManager.default.fileExists(atPath: f.repo + "/.build/blob"))
        trash.fails = false
        #expect(await cleaner.remove(try leftover(f.repo + "/.build")) == nil)
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/.build"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.outside.path).count == 1)
        // The real Trash refuses what is not there (and nothing is trashed by this test).
        #expect(!LeftoverCleaner.moveToTrash(f.outside.appendingPathComponent("missing")))
    }
}

@Suite struct DiskScopeTests {
    @Test func onlyTheListedFoldersAreInScope() throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let home = f.base
        for folder in ["code/app", "Library/Caches/x", "Library/Developer", "Library/Keychains", ".ssh", ".claude/projects", ".config"] {
            try f.folder(home + "/" + folder)
        }
        try FileManager.default.createSymbolicLink(atPath: home + "/code/escape", withDestinationPath: "/etc")
        // A link out of the folder it is written under is refused before anything resolves
        // it (`PathGuard`): even one to an allowed project, as it could lead to a network mount.
        try FileManager.default.createSymbolicLink(atPath: home + "/code/elsewhere", withDestinationPath: f.outside.path)
        let scope = DiskScope(home: home, projects: [f.outside.path], appSupport: f.fixture.hostRoot.path, scratchRoot: f.scratch)
        #expect(scope.resolve("~") == home)
        #expect(scope.resolve("~/code/app") == home + "/code/app")
        #expect(scope.resolve(home + "/Library/Caches/x") != nil && scope.resolve("~/Library/Developer") != nil)
        #expect(scope.resolve("~/.claude/projects") != nil)
        #expect(scope.resolve(f.outside.path) != nil && scope.resolve(f.fixture.hostRoot.path) != nil)
        // Not listed, not there, relative, or really somewhere else.
        #expect(scope.resolve("~/Library") == nil && scope.resolve("~/Library/Keychains") == nil)
        #expect(scope.resolve("~/.ssh") == nil && scope.resolve("~/.config") == nil)
        #expect(scope.resolve("/etc") == nil && scope.resolve("/") == nil)
        #expect(scope.resolve("~/code/escape") == nil)
        #expect(scope.resolve("~/code/elsewhere") == nil && scope.resolve("~/code/../..") == nil)
        #expect(scope.resolve("~/missing") == nil && scope.resolve("code/app") == nil)
        #expect(scope.resolve(home + "x") == nil)
        // The scratch folder does not exist yet: kept as given.
        #expect(scope.scratchRoot == f.scratch)
    }

    @Test func sizesAreMeasuredWithoutFollowingLinksAndListedLargestFirst() throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let home = f.base + "/home"
        try f.folder(home + "/big/inner", holding: 300_000)
        try f.folder(home + "/small", holding: 40_000)
        try f.folder(f.outside.path + "/huge", holding: 1_000_000)
        try f.folder(home + "/.ssh")
        try f.folder(home + "/.config")
        try f.folder(home + "/secrets")
        // Outside the allowed set without a secret-looking name: skipped by the scope itself.
        try f.folder(home + "/.private-notes")
        try f.folder(home + "/Library/Mail")
        try FileManager.default.createSymbolicLink(atPath: home + "/link", withDestinationPath: f.outside.path)
        try Data(count: 10).write(to: URL(fileURLWithPath: home + "/note.txt"))
        let scope = DiskScope(home: home, projects: [], appSupport: home + "/app", scratchRoot: home + "/scratch")

        let big = DiskMeter.size(of: home + "/big", until: .distantFuture)
        #expect(big.complete && big.bytes >= 300_000)
        // The link's target (a megabyte elsewhere) is not counted.
        #expect(DiskMeter.size(of: home, until: .distantFuture).bytes < 900_000)
        #expect(DiskMeter.size(of: home, until: .distantPast) == (0, false))
        #expect(DiskMeter.size(of: home + "/missing", until: .distantFuture) == (0, true))
        #expect(DiskMeter.volume(of: home) != nil && DiskMeter.volume(of: "/nonexistent-\(UUID().uuidString)") == nil)
        #expect(DiskMeter.modified(home) != nil && DiskMeter.modified(home + "/missing") == nil)

        let flat = DiskListing.lines(of: home, depth: 1, scope: scope, deadline: .distantFuture)
        #expect(flat.count == 4, "\(flat)")
        #expect(flat[0].hasSuffix("  big/") && flat[1].hasSuffix("  small/") && flat[2].hasSuffix("  note.txt"))
        #expect(flat.contains("0 KB  link@"))
        // ~/Library itself and what in it is not allowed (Mail) are never listed.
        #expect(!flat.contains { $0.contains(".private-notes") })
        let library = DiskListing.lines(of: home + "/Library", depth: 1, scope: scope, deadline: .distantFuture)
        #expect(!library.contains { $0.contains("Mail") })
        // Hidden folders that are not listed and secret-looking names are not shown.
        #expect(!flat.contains { $0.contains(".ssh") || $0.contains("secrets") || $0.contains(".config") })
        let deep = DiskListing.lines(of: home, depth: 2, scope: scope, deadline: .distantFuture)
        #expect(deep.contains { $0.hasPrefix("    ") && $0.hasSuffix("  inner/") })
        #expect(DiskListing.lines(of: home, depth: 1, scope: scope, deadline: .distantPast)[0].contains("+  "))
        #expect(DiskListing.lines(of: home + "/missing", depth: 1, scope: scope, deadline: .distantFuture).isEmpty)
    }
}
