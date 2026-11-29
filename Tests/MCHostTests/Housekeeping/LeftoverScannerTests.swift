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
    func scanner(
        live: [String] = [], age: TimeInterval = 30 * 86_400, deadline: Date = .distantFuture, app: Set<String> = [],
        excluded: [String] = []
    ) -> LeftoverScanner {
        LeftoverScanner(
            git: runner, scope: scope(), liveDirectories: live, now: Date().addingTimeInterval(age), deadline: deadline,
            appWorktrees: app, excluded: excluded)
    }

    /// A worktree where the app makes them, `<host folder>/worktrees/<repo key>/<session>`, on branch `name`.
    @discardableResult
    func addAppWorktree(_ name: String) throws -> String {
        try addWorktree(name, at: fixture.hostRoot.path + "/worktrees/0123456789abcdef/" + name)
    }

    /// Everything committed so far is on the remote.
    func push() throws {
        try fixture.git(["push", "-q", "origin", "main"])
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
        try f.push()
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
        // The user's own worktree, with everything pushed: safe on a click, never automatic.
        #expect(safe.isSafe && !safe.isAutomatic && safe.kind == .worktree && safe.bytes > 0)
        #expect(safe.note == "clean, merged into main, no session uses it" && safe.cleanupClass == "needsReview")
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
        #expect(build.cleanupClass == "buildFolder" && dist.cleanupClass == "never")
        // A symlink is not a folder of the project: listed, and never a candidate.
        #expect(item(found, f.repo + "/node_modules")?.isSafe == false)

        // Used within the week: safe on a click, not for the automatic clean-up.
        let recent = await f.scanner(age: 2 * 86_400).scan(projects: [f.repo]).found
        #expect(item(recent, f.repo + "/.build")?.isSafe == true)
        #expect(item(recent, f.repo + "/.build")?.isAutomatic == false)
        #expect(item(recent, f.repo + "/.build")?.cleanupClass == "needsReview")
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
        #expect(found.allSatisfy { $0.item.isSafe && $0.item.kind == .scratchpad })
        // Of a project the host knows: automatic. Of any other: the user's click.
        #expect(item(found, mine + "/s-1")?.isAutomatic == true)
        #expect(item(found, f.scratch + "/-Users-me-code-other/s-2")?.isAutomatic == false)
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

    // MARK: Classes

    @Test func aLinkIsNeverACandidate() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        // `.build` is a link to a folder elsewhere, which holds something.
        try f.folder(f.outside.path + "/precious")
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/.build", withDestinationPath: f.outside.path + "/precious")
        // A link to a folder that is itself a fine candidate is still a link.
        try f.folder(f.repo + "/node_modules")
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/target", withDestinationPath: f.repo + "/node_modules")
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/dist", withDestinationPath: f.repo + "/missing")
        let mine = f.scratch + "/" + LeftoverScanner.escaped(f.repo)
        try f.folder(mine + "/s-1")
        try FileManager.default.createSymbolicLink(atPath: mine + "/s-link", withDestinationPath: f.outside.path + "/precious")
        // A whole scratch project that is a link: what is "in" it is really elsewhere.
        try f.folder(f.outside.path + "/elsewhere/s-2")
        try FileManager.default.createSymbolicLink(atPath: f.scratch + "/-linked", withDestinationPath: f.outside.path + "/elsewhere")

        let found = await f.scanner().scan(projects: [f.repo]).found
        for name in [".build", "target", "dist"] {
            let link = try #require(item(found, f.repo + "/" + name), "\(name)")
            #expect(link.cleanupClass == "never" && !link.isSafe && !link.isAutomatic)
            #expect(link.note == "a link, or reached through one: never followed")
        }
        // The link is measured, not what it leads to.
        #expect(try #require(item(found, f.repo + "/.build")).bytes < 8_192)
        #expect(item(found, f.repo + "/node_modules")?.cleanupClass == "buildFolder")
        #expect(item(found, mine + "/s-link") == nil)
        #expect(item(found, mine + "/s-1")?.cleanupClass == "scratchpad")
        let reached = try #require(item(found, f.scratch + "/-linked/s-2"))
        #expect(reached.cleanupClass == "never" && !reached.isSafe && reached.note == "a link, or reached through one: never followed")

        // And the cleaner leaves all of them alone.
        let trash = Trash(f.outside.appendingPathComponent("trash"))
        let cleaner = LeftoverCleaner(git: f.runner, trash: trash.take)
        for leftover in found where leftover.item.cleanupClass == "never" {
            #expect(await cleaner.remove(leftover) == leftover.item.note)
        }
        #expect(FileManager.default.fileExists(atPath: f.outside.path + "/precious/blob"))
        #expect(FileManager.default.fileExists(atPath: f.outside.path + "/elsewhere/s-2/blob"))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: f.repo + "/.build")) != nil)
    }

    @Test func anExcludedFolderAndEverythingUnderItIsNever() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        try f.push()
        let tree = try f.addWorktree("merged")
        try f.folder(f.repo + "/.build")
        try f.folder(tree + "/.build")
        let mine = f.scratch + "/" + LeftoverScanner.escaped(f.repo)
        try f.folder(mine + "/s-1")
        try f.folder(f.scratch + "/-somewhere-else/s-2")
        let all = [f.repo + "/.build", tree, tree + "/.build", mine + "/s-1"]

        let open = await f.scanner().scan(projects: [f.repo]).found
        #expect(all.allSatisfy { item(open, $0)?.isSafe == true })
        // The project is excluded: its build folder, its worktrees wherever they are (removing
        // one changes the repository), their build folders and its sessions' scratchpads.
        for excluded in [[f.repo], [f.repo + "//"], [f.base], ["relative/path"], [""], ["/"]] {
            let found = await f.scanner(excluded: excluded).scan(projects: [f.repo]).found
            for path in all {
                let kept = try #require(item(found, path), "\(path) with \(excluded)")
                #expect(kept.cleanupClass == "never" && !kept.isSafe && !kept.isAutomatic, "\(path) with \(excluded)")
                #expect(kept.note == "under a folder housekeeping is told never to touch")
            }
        }
        let found = await f.scanner(excluded: [f.repo]).scan(projects: [f.repo]).found
        #expect(item(found, f.scratch + "/-somewhere-else/s-2")?.cleanupClass == "needsReview")
        // Only the worktree's folder is excluded: the project's own build folder is not.
        let narrow = await f.scanner(excluded: [tree]).scan(projects: [f.repo]).found
        #expect(item(narrow, tree)?.cleanupClass == "never" && item(narrow, tree + "/.build")?.cleanupClass == "never")
        #expect(item(narrow, f.repo + "/.build")?.cleanupClass == "buildFolder")
        // A name that only starts the same is another folder.
        let other = await f.scanner(excluded: [f.repo + "/.bui"]).scan(projects: [f.repo]).found
        #expect(item(other, f.repo + "/.build")?.cleanupClass == "buildFolder")
    }

    @Test func aWorktreeMergedLocallyButNotOnItsRemoteNeedsReview() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let ended = try f.addAppWorktree("ended")
        let unlisted = try f.addAppWorktree("unlisted")
        let own = try f.addWorktree("own")
        try f.folder(ended + "/.build")
        try f.folder(f.repo + "/.build")
        // The registry names `ended` and, forged, a worktree that is not in the app's folder.
        let app: Set<String> = [ended, own]
        func scan() async -> [Leftover] { await f.scanner(age: 2 * 86_400, app: app).scan(projects: [f.repo]).found }

        // Merged into local main, which the remote does not have.
        var found = await scan()
        let unpushed = try #require(item(found, ended))
        #expect(unpushed.cleanupClass == "needsReview" && unpushed.isSafe && !unpushed.isAutomatic)
        #expect(unpushed.note == "clean, merged into main here, but not pushed")
        #expect(found.first { $0.item.path == ended }?.cleanupClass == .needsReview)

        try f.push()
        found = await scan()
        let pushed = try #require(item(found, ended))
        #expect(pushed.cleanupClass == "appWorktree" && pushed.isSafe && pushed.isAutomatic)
        #expect(pushed.note == "files git ignores in it are deleted with it; clean, merged into main and pushed, its session ended")
        // Not the app's, or not one whose session ended: the user's click.
        #expect(item(found, unlisted)?.cleanupClass == "needsReview" && item(found, own)?.cleanupClass == "needsReview")
        #expect(item(found, own)?.isAutomatic == false)
        // The app worktree's build folder goes after a day; the project's own waits a week.
        #expect(item(found, ended + "/.build")?.cleanupClass == "appBuildFolder")
        #expect(item(found, f.repo + "/.build")?.cleanupClass == "needsReview")
        let fresh = await f.scanner(age: 3_600, app: app).scan(projects: [f.repo]).found
        #expect(item(fresh, ended + "/.build")?.cleanupClass == "needsReview" && item(fresh, ended)?.cleanupClass == "never")

        // A commit the remote has not seen: unmerged, so never.
        try f.fixture.commit("more", in: ended)
        found = await scan()
        #expect(item(found, ended)?.cleanupClass == "never")

        // No remote at all: nothing can be unpushed.
        try f.fixture.git(["merge", "-q", "ended"])
        try f.fixture.git(["remote", "remove", "origin"])
        found = await scan()
        #expect(item(found, ended)?.cleanupClass == "appWorktree")
        #expect(item(found, ended)?.note == "files git ignores in it are deleted with it; clean, merged into main, its session ended")
    }

    @Test func aScratchpadOfAnEndedSessionAWeekOldIsNowAutomatic() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let mine = f.scratch + "/" + LeftoverScanner.escaped(f.repo)
        try f.folder(mine + "/s-1")
        let old = try #require(item(await f.scanner(age: 8 * 86_400).scan(projects: []).found, mine + "/s-1"))
        #expect(old.cleanupClass == "scratchpad" && old.isSafe && old.isAutomatic)
        #expect(old.note == "a scratch folder of a session that ended over a week ago")
        let young = try #require(item(await f.scanner(age: 6 * 86_400).scan(projects: []).found, mine + "/s-1"))
        #expect(young.cleanupClass == "never" && !young.isSafe && !young.isAutomatic)
        let live = try #require(item(await f.scanner(live: [f.repo], age: 8 * 86_400).scan(projects: []).found, mine + "/s-1"))
        #expect(live.cleanupClass == "never" && !live.isAutomatic)
    }

    @Test func whatIsNotTheUsersOrOnAnotherVolumeIsOutOfBounds() throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        try f.folder(f.repo + "/.build")
        func scanner(_ projects: [String], excluded: [String] = []) -> LeftoverScanner {
            LeftoverScanner(
                git: f.runner, scope: DiskScope(home: f.base, projects: projects, appSupport: f.fixture.hostRoot.path, scratchRoot: f.scratch),
                liveDirectories: [], now: Date(), deadline: .distantFuture, excluded: excluded)
        }
        let plain = scanner([f.repo])
        #expect(plain.outOfBounds(f.repo + "/.build", under: f.repo) == nil && plain.outOfBounds(f.repo) == nil)
        #expect(plain.outOfBounds(f.repo + "/missing") == "a link, or reached through one: never followed")
        #expect(plain.outOfBounds(f.outside.path) == "outside the folders housekeeping may touch")
        // System folders stand in for what a test cannot make: another volume, another owner.
        #expect(scanner(["/dev"]).outOfBounds("/dev", under: "/") == "on another volume")
        #expect(scanner(["/dev"]).outOfBounds("/dev/null", under: f.base + "/missing") == "on another volume")
        #expect(scanner(["/private/var"]).outOfBounds("/private/var/tmp", under: "/private/var") == "not owned by you")
        #expect(scanner(["/private/var"]).outOfBounds("/private/var/tmp") == "not owned by you")
        // An exclusion outranks everything, and is read forgivingly but never as "nothing".
        #expect(scanner([f.repo], excluded: [f.outside.path]).outOfBounds(f.outside.path + "/x") == LeftoverScanner.excludedNote)
        #expect(LeftoverScanner.exclusion("~", home: "/Users/me") == "/Users/me")
        #expect(LeftoverScanner.exclusion("~/code/", home: "/Users/me") == "/Users/me/code")
        #expect(LeftoverScanner.exclusion("/a/b///", home: "/Users/me") == "/a/b")
        #expect(LeftoverScanner.exclusion("/", home: "/Users/me") == "/")
        for broken in ["", "relative", "~other/x", "./x"] {
            #expect(LeftoverScanner.exclusion(broken, home: "/Users/me") == "/")
        }
        // Written through a link, an exclusion means the folder the link leads to.
        try FileManager.default.createSymbolicLink(atPath: f.base + "/alias", withDestinationPath: f.repo)
        #expect(scanner([f.repo], excluded: [f.base + "/alias"]).isExcluded(f.repo + "/.build"))
        // A scratch folder that could belong to the excluded folder or to anything under it.
        let narrow = scanner([f.repo], excluded: ["/Users/me/code/app"])
        #expect(narrow.isExcluded(scratchProject: "-Users-me-code-app") && narrow.isExcluded(scratchProject: "-Users-me-code-app-web"))
        #expect(!narrow.isExcluded(scratchProject: "-Users-me-code-apple") && !narrow.isExcluded(scratchProject: "-Users-me-code"))
        // How long a folder has been quiet: by itself and what is directly in it; unknown is "not at all".
        #expect(plain.quietTime(of: f.repo + "/missing") == 0)
        // A project that only holds an excluded folder is not itself excluded; the folder that holds it is kept.
        let inner = scanner([f.repo], excluded: [f.repo + "/.build/keep"])
        #expect(inner.isExcluded(f.repo + "/.build") && inner.isExcluded(f.repo) && !inner.isInExclusion(f.repo))
        #expect(inner.isInExclusion(f.repo + "/.build/keep/deeper") && !inner.isExcluded(f.repo + "/dist"))
        #expect(scanner([f.repo]).quietTime(of: f.repo + "/.build") < 60)
    }

    @Test func factsGitCannotGiveAndClassesThisHostDoesNotKnowReadAsUnsafe() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        try f.push()
        let ended = try f.addAppWorktree("ended")
        let head = try f.fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let tree = LeftoverScanner.Worktree(path: ended, head: head, branch: "ended")
        #expect(await f.scanner(app: [ended]).leftover(tree, of: f.repo)?.cleanupClass == .appWorktree)
        // The registry's path through a link (the data folder's old name) is the same worktree.
        try FileManager.default.createSymbolicLink(atPath: f.base + "/old-host", withDestinationPath: f.fixture.hostRoot.path)
        let aliased = f.base + "/old-host/worktrees/0123456789abcdef/ended"
        #expect(await f.scanner(app: [aliased]).leftover(tree, of: f.repo)?.cleanupClass == .appWorktree)
        // A HEAD that is not a commit hash is never handed to git: in no branch, on no remote.
        for forged in ["", "--all", "main", String(head.dropLast())] {
            let odd = LeftoverScanner.Worktree(path: ended, head: forged, branch: "ended")
            #expect(await f.scanner(app: [ended]).leftover(odd, of: f.repo)?.item.note == "its commits are in no other branch")
        }
        // Git answers nothing: not clean, and never anything better than that.
        let broken = LeftoverScanner(
            git: GitRunner(runner: FailingRunner(), tools: GitTools(git: GitFixture.git, gh: nil)), scope: f.scope(),
            liveDirectories: [], now: Date().addingTimeInterval(30 * 86_400), deadline: .distantFuture, appWorktrees: [ended])
        #expect(await broken.leftover(tree, of: f.repo)?.cleanupClass == .never)

        // An item without a class, or with one a newer host invented, is in none this host removes.
        let plain = HousekeepingItem(kind: .worktree, path: "/p", bytes: 1, isSafe: true, isAutomatic: true, note: "old")
        #expect(plain.cleanupClass == nil && Leftover(item: plain).cleanupClass == .never)
        let newer = HousekeepingItem(
            kind: .worktree, path: "/p", bytes: 1, isSafe: true, isAutomatic: true, note: "new", cleanupClass: "dockerImage")
        #expect(Leftover(item: newer).cleanupClass == .never)
        // On the wire the class is optional: an older host's item still reads, and the class survives a round trip.
        let old = Data(#"{"id":"worktree:/p","kind":"worktree","path":"/p","bytes":1,"isSafe":true,"isAutomatic":false,"note":"n"}"#.utf8)
        #expect(try JSONDecoder().decode(HousekeepingItem.self, from: old).cleanupClass == nil)
        let classed = HousekeepingItem(
            kind: .scratchpad, path: "/s", bytes: 2, isSafe: true, isAutomatic: true, note: "n", cleanupClass: CleanupClass.scratchpad.rawValue)
        #expect(try JSONDecoder().decode(HousekeepingItem.self, from: try JSONEncoder().encode(classed)) == classed)
        #expect(Leftover(item: classed).with(bytes: 9).item.cleanupClass == "scratchpad")
        #expect(!String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("cleanupClass"))
    }

    @Test func anExclusionInsideACandidateProtectsTheCandidate() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        try f.push()
        let tree = try f.addAppWorktree("ended")
        try f.folder(f.repo + "/node_modules/kept")
        try f.folder(f.repo + "/.build")
        try f.folder(tree + "/notes")
        let pad = f.scratch + "/" + LeftoverScanner.escaped(f.repo) + "/s-1"
        try f.folder(pad + "/kept")
        try f.fixture.git(["add", "."], in: tree)
        try f.fixture.git(["commit", "-q", "-m", "notes"], in: tree)
        try f.fixture.git(["merge", "-q", "ended"])
        try f.push()
        let open = await f.scanner(app: [tree]).scan(projects: [f.repo]).found
        #expect(item(open, f.repo + "/node_modules")?.cleanupClass == "buildFolder" && item(open, tree)?.cleanupClass == "appWorktree")
        #expect(item(open, pad)?.cleanupClass == "scratchpad")

        let excluded = [f.repo + "/node_modules/kept", tree + "/notes", pad + "/kept/deeper"]
        let found = await f.scanner(app: [tree], excluded: excluded).scan(projects: [f.repo]).found
        for path in [f.repo + "/node_modules", tree, pad] {
            let kept = try #require(item(found, path), "\(path)")
            #expect(kept.cleanupClass == "never" && !kept.isSafe && kept.note == "under a folder housekeeping is told never to touch")
        }
        // What neither holds nor lies in an excluded folder is as before.
        #expect(item(found, f.repo + "/.build")?.cleanupClass == "buildFolder")
    }

    @Test func onlyAScratchpadOfAFolderTheHostKnowsIsAutomatic() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let tree = try f.addAppWorktree("ended")
        // Claude Code names the folder per UTF-16 unit: an emoji is two dashes, an accent written apart its own.
        #expect(LeftoverScanner.escaped("/Users/me/code/mission_control") == "-Users-me-code-mission-control")
        #expect(LeftoverScanner.escaped("/a/🎉b") == "-a---b" && LeftoverScanner.escaped("/a/e\u{301}") == "-a-e-")
        #expect(LeftoverScanner.escaped("/a/\u{e9}Z9") == "-a--Z9" && LeftoverScanner.escaped("/a/👨‍👩‍👧") == "-a---------")
        let party = f.base + "/proj-🎉"
        let accent = f.base + "/cafe\u{301}"
        let pads = [f.repo, tree, party, accent].map { f.scratch + "/" + LeftoverScanner.escaped($0) + "/s-1" }
        // Names that only look like a known folder's: per grapheme, a longer one, a shorter one, a terminal session's.
        let strangers = [
            LeftoverScanner.escaped(f.base) + "-proj--", LeftoverScanner.escaped(f.repo) + "-sub", String(LeftoverScanner.escaped(f.repo).dropLast()),
            "-Users-me-notes",
        ].map { f.scratch + "/" + $0 + "/s-1" }
        for pad in pads + strangers { try f.folder(pad) }
        let scope = DiskScope(home: f.base, projects: [f.repo, party, accent], appSupport: f.fixture.hostRoot.path, scratchRoot: f.scratch)
        func scan(live: [String] = []) async -> [Leftover] {
            await LeftoverScanner(
                git: f.runner, scope: scope, liveDirectories: live, now: Date().addingTimeInterval(30 * 86_400), deadline: .distantFuture,
                appWorktrees: [tree]
            ).scan(projects: []).found
        }
        let found = await scan()
        for pad in pads { #expect(item(found, pad)?.cleanupClass == "scratchpad", "\(pad)") }
        for pad in strangers {
            let other = try #require(item(found, pad), "\(pad)")
            #expect(other.cleanupClass == "needsReview" && other.isSafe && !other.isAutomatic, "\(pad)")
            #expect(other.note == "a week old, of a session Octopod did not run")
        }
        // A session's folder is known too, and while it runs its scratchpads are never touched:
        // by the folder as given or where it really is.
        try FileManager.default.createSymbolicLink(atPath: f.base + "/alias", withDestinationPath: f.repo)
        let viaLink = await scan(live: [f.base + "/alias"])
        #expect(item(viaLink, pads[0])?.note == "a session runs in its project")
        #expect(f.scanner(live: [f.base + "/alias"]).isLive(f.repo))
        let sessions = await scan(live: ["/Users/me/notes"])
        #expect(item(sessions, strangers[3])?.cleanupClass == "never")

        // A path too long for a whole name: Claude Code cuts it and adds a hash. A live one is
        // still held back by how its name starts; it is never called known.
        let long = "/" + String(repeating: "long-folder/", count: 20)
        let cut = String(LeftoverScanner.escaped(long).prefix(200)) + "-1a2b3c"
        try f.folder(f.scratch + "/" + cut + "/s-1")
        #expect(LeftoverScanner.names(cut, long) && !LeftoverScanner.names(cut, long.replacingOccurrences(of: "long", with: "wide")))
        #expect(LeftoverScanner.names("-a-b", "/a/b") && !LeftoverScanner.names("-a-b-c", "/a/b"))
        #expect(item(await scan(), f.scratch + "/" + cut + "/s-1")?.cleanupClass == "needsReview")
        #expect(item(await scan(live: [long]), f.scratch + "/" + cut + "/s-1")?.cleanupClass == "never")
        // Nor is a name as long as a whole one could never be: a registered project with a
        // path that long has a cut name, so a folder with the uncut one is not its.
        let whole = LeftoverScanner.escaped(long)
        try f.folder(f.scratch + "/" + whole + "/s-1")
        let exact = String(repeating: "x", count: 199)
        try f.folder(f.scratch + "/-" + exact + "/s-1")
        func scanKnowing(_ projects: [String], excluded: [String] = []) async -> [Leftover] {
            await LeftoverScanner(
                git: f.runner, scope: DiskScope(home: f.base, projects: projects, appSupport: f.fixture.hostRoot.path, scratchRoot: f.scratch),
                liveDirectories: [], now: Date().addingTimeInterval(30 * 86_400), deadline: .distantFuture, excluded: excluded
            ).scan(projects: []).found
        }
        let longKnown = await scanKnowing([long, "/" + exact])
        #expect(item(longKnown, f.scratch + "/" + whole + "/s-1")?.cleanupClass == "needsReview")
        #expect(item(longKnown, f.scratch + "/" + cut + "/s-1")?.cleanupClass == "needsReview")
        #expect(item(longKnown, f.scratch + "/-" + exact + "/s-1")?.cleanupClass == "scratchpad")   // 200 units: a whole name
        // An excluded folder with a path that long keeps the scratch folder with its cut name.
        let longExcluded = await scanKnowing([], excluded: [long])
        #expect(item(longExcluded, f.scratch + "/" + cut + "/s-1")?.cleanupClass == "never")
        #expect(item(longExcluded, f.scratch + "/" + cut + "/s-1")?.note == "under a folder housekeeping is told never to touch")
        #expect(item(longExcluded, f.scratch + "/-" + exact + "/s-1")?.cleanupClass == "needsReview")
    }

    @Test func aScratchpadIsAWeekOldOnlyWhenNothingAnywhereInItIsNewer() async throws {
        let f = try LeftoverFixture()
        defer { f.cleanup() }
        let pad = f.scratch + "/" + LeftoverScanner.escaped(f.repo) + "/s-1"
        try f.folder(pad + "/a/b/c")
        let day: TimeInterval = 86_400
        func backdate(_ path: String, days: Double) throws {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * day)], ofItemAtPath: path)
        }
        for path in [pad + "/a/b/c/blob", pad + "/a/b/c", pad + "/a/b", pad + "/a", pad] { try backdate(path, days: 30) }
        let now = Date()
        let old = try #require(LeftoverScanner.age(of: pad, at: now))
        #expect(old > 29 * day && old < 31 * day)
        func scanned() async -> HousekeepingItem? { item(await f.scanner(age: 0).scan(projects: []).found, pad) }
        #expect(await scanned()?.cleanupClass == "scratchpad")

        // One file deep inside, written yesterday: the folder and its top entries still look old.
        try backdate(pad + "/a/b/c/blob", days: 1)
        let recent = try #require(LeftoverScanner.age(of: pad, at: now))
        #expect(recent < 2 * day)
        #expect(await scanned()?.cleanupClass == "never")
        #expect(await scanned()?.note == "used in the last week")
        // A link is dated by itself, never by what it leads to, and nothing is read through it.
        try backdate(pad + "/a/b/c/blob", days: 30)
        try f.folder(f.outside.path + "/fresh")
        try FileManager.default.createSymbolicLink(atPath: pad + "/a/link", withDestinationPath: f.outside.path + "/fresh")
        try backdate(pad + "/a", days: 30)
        #expect(try #require(LeftoverScanner.age(of: pad, at: now)) < day)   // the link itself is new
        #expect(try #require(LeftoverScanner.age(of: pad, at: now.addingTimeInterval(30 * day))) > 29 * day)

        // Out of time: unknown too.
        #expect(LeftoverScanner.age(of: pad, at: now, until: .distantPast) == nil)
        let late = try #require(item(await f.scanner(deadline: .distantPast).scan(projects: []).found, pad))
        #expect(late.cleanupClass == "never" && late.note == "too large or unreadable to check for recent changes")
        // Too deep or too many to walk, unreadable, or gone: unknown, which reads as not quiet.
        #expect(LeftoverScanner.age(of: pad, at: now, maxDepth: 2) == nil && LeftoverScanner.age(of: pad, at: now, maxDepth: 4) != nil)
        #expect(LeftoverScanner.age(of: pad, at: now, maxEntries: 3) == nil)
        #expect(LeftoverScanner.age(of: pad + "/missing", at: now) == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: pad + "/a/b")
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pad + "/a/b") }
        #expect(LeftoverScanner.age(of: pad, at: now) == nil)
        let unread = try #require(item(await f.scanner().scan(projects: []).found, pad))
        #expect(unread.cleanupClass == "never" && !unread.isSafe && unread.note == "too large or unreadable to check for recent changes")
    }

    @Test func aWalkThatDoesNotCoverTheWholeFolderGivesNoAge() {
        typealias Walked = LeftoverScanner.Walked
        func newest(_ steps: [Walked], deadline: Date = .distantFuture, clock: () -> Date = Date.init) -> Int? {
            var left = steps[...]
            return LeftoverScanner.newestChange(until: deadline, maxDepth: 4, maxEntries: 600, clock: clock) { left.popFirst() ?? .end }
        }
        func entry(_ modified: Int, device: dev_t = 7, level: Int = 1, info: Int32 = FTS_F) -> Walked {
            .entry(info: info, level: level, device: device, modified: modified)
        }
        #expect(newest([entry(10, level: 0, info: FTS_D), entry(30), entry(20), .end]) == 30)
        #expect(newest([entry(-5, level: 0, info: FTS_D), .end]) == -5)
        // Nothing at all, or an error where the end should be: no age.
        #expect(newest([.end]) == nil)
        #expect(newest([entry(10, level: 0), entry(30), .failed]) == nil)
        #expect(Walked(endedWith: 0) == .end && Walked(endedWith: EIO) == .failed && Walked(endedWith: EACCES) == .failed)
        // A volume mounted inside: its mount point is listed with another device and never
        // entered, so whatever is in it has no date here.
        #expect(newest([entry(10, level: 0, info: FTS_D), entry(20), entry(5, device: 8, info: FTS_D), entry(20), .end]) == nil)
        #expect(newest([entry(10, device: 8, level: 0), entry(20, device: 8), .end]) == 20)
        for unread in [FTS_DNR, FTS_ERR, FTS_NS] {
            #expect(newest([entry(10, level: 0), entry(20, info: unread), .end]) == nil)
        }
        #expect(newest([entry(10, level: 0), entry(20, level: 5), .end]) == nil && newest([entry(10, level: 0), entry(20, level: 4), .end]) == 20)
        let many = [entry(10, level: 0)] + Array(repeating: entry(20), count: 600)
        #expect(newest(many + [.end]) == nil && newest(Array(many.dropLast()) + [.end]) == 20)
        // The deadline is looked at on the first entry and every 256th after it.
        #expect(newest([entry(10, level: 0), .end], deadline: .distantPast) == nil)
        var asked = 0
        let start = Date()
        let slow = newest(Array(many.prefix(300)) + [.end], deadline: start) {
            asked += 1
            return asked == 1 ? start : start.addingTimeInterval(1)
        }
        #expect(slow == nil && asked == 2)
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
