import Foundation
import Testing
@testable import MCHost

private extension WorktreeFacts {
    func with<Value>(_ fact: WritableKeyPath<WorktreeFacts, Value>, _ value: Value) -> WorktreeFacts {
        var copy = self
        copy[keyPath: fact] = value
        return copy
    }
}

/// The classifier, pure over facts: one fact flipped at a time from the all-good case.
@Suite struct CleanupClassTests {
    let good = WorktreeFacts(
        isAppMade: true, sessionEnded: true, isLive: false, isLocked: false, inScope: true, quietForADay: true, isClean: true,
        mergedInto: "main", hasRemote: true, isOnRemote: true)

    @Test func anEndedCleanMergedPushedAppWorktreeIsAutomatic() {
        #expect(CleanupClass.worktree(good).0 == .appWorktree)
        #expect(CleanupClass.worktree(good).note == "files git ignores in it are deleted with it; clean, merged into main and pushed, its session ended")
    }

    @Test func theWarningAboutIgnoredFilesSurvivesTheLongestBranchName() {
        let long = good.with(\.mergedInto, String(repeating: "b", count: 250))
        let note = SupervisorText.line(CleanupClass.worktree(long).note, maxBytes: 200)
        #expect(note.hasPrefix("files git ignores in it are deleted with it; clean, merged into bbb"))
    }

    @Test func eachMissingFactKeepsAWorktreeOut() {
        #expect(CleanupClass.worktree(good.with(\.isLive, true)).0 == .never)
        #expect(CleanupClass.worktree(good.with(\.isClean, false)).0 == .never)
        #expect(CleanupClass.worktree(good.with(\.mergedInto, nil)).0 == .never)
        #expect(CleanupClass.worktree(good.with(\.isLocked, true)).0 == .never)
        #expect(CleanupClass.worktree(good.with(\.inScope, false)).0 == .never)
        #expect(CleanupClass.worktree(good.with(\.quietForADay, false)).0 == .never)
        #expect(CleanupClass.worktree(good.with(\.isOnRemote, false)).0 == .needsReview)      // merged locally, not pushed
        #expect(CleanupClass.worktree(good.with(\.isAppMade, false)).0 == .needsReview)       // the user's own worktree
        #expect(CleanupClass.worktree(good.with(\.sessionEnded, false)).0 == .never)
    }

    @Test func eachRefusalSaysWhy() {
        #expect(CleanupClass.worktree(good.with(\.isLive, true)).note == "a session is using it")
        #expect(CleanupClass.worktree(good.with(\.isLocked, true)).note == "git has it locked")
        #expect(CleanupClass.worktree(good.with(\.inScope, false)).note == CleanupClass.outsideNote)
        #expect(CleanupClass.worktree(good.with(\.quietForADay, false)).note == "changed in the last day")
        #expect(CleanupClass.worktree(good.with(\.isClean, false)).note == "has uncommitted or untracked changes")
        #expect(CleanupClass.worktree(good.with(\.mergedInto, nil)).note == "its commits are in no other branch")
        #expect(CleanupClass.worktree(good.with(\.sessionEnded, false)).note == "its session has not ended")
        #expect(CleanupClass.worktree(good.with(\.isOnRemote, false)).note == "clean, merged into main here, but not pushed")
        #expect(CleanupClass.worktree(good.with(\.isAppMade, false)).note == "clean, merged into main, no session uses it")
        // Work that is at risk outranks whose worktree it is: a live, dirty or unmerged one of the user's is never offered.
        let own = good.with(\.isAppMade, false).with(\.sessionEnded, false)
        #expect(CleanupClass.worktree(own).0 == .needsReview)
        #expect(CleanupClass.worktree(own.with(\.isClean, false)).0 == .never)
        #expect(CleanupClass.worktree(own.with(\.isOnRemote, false)).0 == .needsReview)
    }

    @Test func aRepositoryWithoutARemoteNeedsNoRemoteBranch() {
        #expect(CleanupClass.worktree(good.with(\.hasRemote, false).with(\.isOnRemote, false)).0 == .appWorktree)
        #expect(CleanupClass.worktree(good.with(\.hasRemote, false).with(\.isOnRemote, false)).note
            == "files git ignores in it are deleted with it; clean, merged into main, its session ended")
    }

    @Test func buildFoldersAreClassedByWhoseCheckoutAndHowQuiet() {
        #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: true, isLive: false, inScope: true, quiet: 86_400).0 == .appBuildFolder)
        #expect(CleanupClass.buildFolder(inAppWorktree: false, ignoredByGit: true, isLive: false, inScope: true, quiet: 7 * 86_400, isWorkedOn: true).0 == .buildFolder)
        // A checkout Octopod did not work in lately (only run, say) waits for the click.
        #expect(CleanupClass.buildFolder(inAppWorktree: false, ignoredByGit: true, isLive: false, inScope: true, quiet: 9e9)
            == (.needsReview, CleanupClass.notWorkedOnNote))
        // An app worktree's build folder needs no session record: the worktree is the app's.
        #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: true, isLive: false, inScope: true, quiet: 9e9, isWorkedOn: false).0 == .appBuildFolder)
        #expect(CleanupClass.buildFolder(inAppWorktree: false, ignoredByGit: true, isLive: false, inScope: true, quiet: 86_400).0 == .needsReview)
        #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: false, isLive: false, inScope: true, quiet: 9e9).0 == .never)
        #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: true, isLive: true, inScope: true, quiet: 9e9).0 == .never)
        #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: true, isLive: false, inScope: false, quiet: 9e9).0 == .never)
        #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: true, isLive: false, inScope: true, quiet: 86_399).0 == .needsReview)
        #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: true, isLive: false, inScope: true, quiet: .nan).0 == .needsReview)
        #expect(CleanupClass.buildFolder(inAppWorktree: false, ignoredByGit: true, isLive: false, inScope: true, quiet: .nan).0 == .needsReview)
        #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: true, isLive: true, inScope: true, quiet: 9e9).note
            == "a session works in this checkout")
        #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: false, isLive: false, inScope: true, quiet: 9e9).note
            == "git does not ignore it: it may hold source")
    }

    @Test func aScratchpadCountsWhenAWeekOldOwnedKnownAndItsProjectIsQuiet() {
        let week: TimeInterval = 7 * 86_400
        func classed(live: Bool = false, known: Bool = true, age: TimeInterval = week, owned: Bool = true) -> (CleanupClass, note: String) {
            CleanupClass.scratchpad(projectIsLive: live, projectIsKnown: known, age: age, ownedByUser: owned)
        }
        #expect(classed().0 == .scratchpad)
        #expect(classed(live: true) == (.never, "a session runs in its project"))
        #expect(classed(age: week - 1) == (.never, "used in the last week"))
        #expect(classed(age: .nan).0 == .never)
        #expect(classed(owned: false) == (.never, "not owned by you"))
        // A session the host did not run (a `claude` in a terminal): a click, never automatic.
        #expect(classed(known: false) == (.needsReview, "a week old, of a session Octopod did not run"))
        #expect(classed(live: true, known: false).0 == .never && classed(known: false, age: week - 1).0 == .never)
        #expect(classed(known: false, owned: false).0 == .never)
    }

    @Test func removalFollowsTheClass() {
        #expect(CleanupClass.appBuildFolder.removal == .permanent); #expect(CleanupClass.buildFolder.removal == .trash)
        #expect(CleanupClass.appWorktree.removal == .git); #expect(CleanupClass.scratchpad.removal == .trash); #expect(CleanupClass.never.removal == .none)
        #expect(CleanupClass.appCache.removal == .permanent && CleanupClass.brokerJournal.removal == .permanent)
        #expect(CleanupClass.needsReview.removal == .none)
        // Permanent deletion is for exactly three classes, and nothing automatic is left without a way to remove it.
        #expect(CleanupClass.allCases.filter { $0.removal == .permanent } == [.appBuildFolder, .appCache, .brokerJournal])
        #expect(CleanupClass.allCases.filter { !$0.isAutomatic } == [.needsReview, .never])
        #expect(CleanupClass.allCases.allSatisfy { $0.isAutomatic == ($0.removal != .none) })
    }
}
