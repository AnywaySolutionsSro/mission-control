# Automatic Housekeeping Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The Studio cleans up after AI work by itself: scheduled scans at quiet moments, automatic removal of what a precise classifier calls safe, a log with Restore, and settings, with no model involved.

**Architecture:** Deterministic host code in `Sources/MCHost/Housekeeping/`. A pure `HousekeepingSchedule` decides when, `LeftoverScanner` plus a new `CleanupClass` decide what, `LeftoverCleaner` and a new `SafeRemover` remove (Trash, git, or permanent for app-made things), and a `CleanupLog` records every removal. The engine's existing tick calls `housekeepIfDue()` as today.

**Tech Stack:** Swift 6, SwiftPM, Swift Testing, SwiftUI, `/usr/bin/git` through `GitRunner`, Darwin `fts` / `openat` / `unlinkat`. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-11-29-supervisor-tools-v2-design.md` §16 (read all of it). Structured-sessions tasks are named by id (F1, B2, I3, I4).

## Global Constraints

- No model, no network, no API cost anywhere in this plan. The supervisor's `propose_cleanup` is unchanged.
- Nothing is ever removed outside `DiskScope`, under an exclusion, through a symlink, on another volume, or when its real path differs from the path classified. Checked at classification and again at removal.
- Never removed: anything with uncommitted, untracked or unpushed work; anything a live session uses; transcripts.
- Permanent deletion only for classes `appBuildFolder`, `appCache`, `brokerJournal`. Everything else goes to the Trash or through `git worktree remove` / `git branch -d` (never `--force`, never `-D`).
- Defaults (spec §16.1–16.2): interval 6 h (1–24), start delay 10 min, after-session delay 5 min, quiet re-check 5 min, longest wait 12 h, load per core < 0.7, low disk = max(10 GB, 5% of the volume), build-folder age 7 days (1 day in an app worktree), scratchpad age 7 days, log 30 days and 200 entries, scan time 45 s.
- On by default: `HostConfig.housekeeping == nil` means on; a stored `cleansAutomatically: false` stays off.
- Tests use temporary directories, a fake clock, an injected trash and an injected load probe. They never touch the real home, `~/.claude`, `~/.codex`, the real Trash or the user's tmux server.
- 100% coverage through `scripts/check.sh`; code review and security review per task; files 200–400 lines; no `print` or to-do markers in `Sources/`.
- Docs in the same commit: `docs/technical/health-and-housekeeping.md` and `docs/manual/health-and-housekeeping.md` (and `settings.md` for H3).
- File ownership: a task edits only the files it lists. No task edits `HostEngine.swift`, `HostEngine+Cleanup.swift`, `HostEngine+Sessions.swift`, `HostRuntime.swift`, `AppModel.swift` or any file a structured-plan task lists, except H5 as named.
- Commits `<type>: <description>`, local only. Remove each worktree after its merge.

## Review Focus

1. **A path that escapes.** A build folder that is a symlink to `~/Documents`; a worktree path swapped for a link between classification and removal; `..` in a registry record. Expected: never a candidate, or refused at removal. Tests in H1 (`aLinkIsNeverACandidate`) and H2 (`aFolderSwappedAfterClassificationIsNotRemoved`).
2. **Hard links and other volumes.** A file inside a build folder hard-linked from outside; a mounted volume inside it. Expected: the outside name keeps its content; the mount is not entered. Tests in H2.
3. **Work that is not pushed.** A clean worktree merged into local `main` that the remote does not have. Expected: not automatic. Test in H1.
4. **A session that starts mid-run.** Expected: every item is re-classified immediately before its removal; a now-live checkout is skipped. Test in H2.
5. **A busy Studio.** A turn running at the due time, for 13 hours. Expected: deferred, then one background-priority run; the low-disk path runs at once. Tests in H1 (schedule).
6. **Restore onto something.** The original path exists again, or the Trash item is gone. Expected: refused with the reason; nothing overwritten. Test in H4/H5.

## Execution order

| Task | Depends on | Can start |
|---|---|---|
| H1 schedule and classifier | — | **now** |
| H2 removal, log, engine wiring | H1 | **now** |
| H3 settings, exclusions, default on | H2 | **now** |
| H4 "Recent cleanups" and the summary in the UI (read-only log) | H2 | **now** (parallel with H3) |
| H5 Restore and "Delete permanently" from the log | H4; structured F1, I3, I4 | after those merge |
| H6 broker journals | H2; structured B2 | after B2 |

H1 → H2 are sequential; H3 and H4 run in parallel worktrees. Nothing here overlaps the supervisor-tools plan.

---

### Task H1: Schedule and classifier — now

**Files:**
- Create: `Sources/MCHost/Housekeeping/HousekeepingSchedule.swift`, `CleanupClass.swift`
- Modify: `Sources/MCHost/Housekeeping/LeftoverScanner.swift` (uses `CleanupClass`; `isAutomatic` becomes `class.isAutomatic`), `Sources/MCProtocol/Housekeeping.swift` (`HousekeepingItem.cleanupClass: String?`, absent from older hosts)
- Test: `Tests/MCHostTests/Housekeeping/HousekeepingScheduleTests.swift`, `CleanupClassTests.swift`, `LeftoverScannerTests.swift` (extended)

**Interfaces — Produces:**

```swift
struct HousekeepingSchedule: Equatable, Sendable {
    struct Settings: Equatable, Sendable { var interval: TimeInterval = 6 * 3600; var startDelay: TimeInterval = 600
        var afterSession: TimeInterval = 300; var recheck: TimeInterval = 300; var longestWait: TimeInterval = 12 * 3600 }
    struct Conditions: Equatable, Sendable { var anySessionWorking: Bool; var loadPerCore: Double; var thermalIsCalm: Bool; var freeBytes: Int64?; var totalBytes: Int64? }
    enum Decision: Equatable, Sendable { case wait(until: Date), run(Mode) }
    enum Mode: Equatable, Sendable { case normal, background, lowDisk }
    init(startedAt: Date, settings: Settings = Settings())
    mutating func sessionsChanged(from old: Int, to new: Int, at now: Date)       // a smaller count makes a run due in 5 minutes
    mutating func decide(at now: Date, _ conditions: Conditions, lowDiskBytes: Int64) -> Decision
    mutating func finished(at now: Date)
    static func lowDiskThreshold(totalBytes: Int64?) -> Int64                     // max(10 GB, 5%)
}
enum CleanupClass: String, Sendable, CaseIterable {
    case appWorktree, appBuildFolder, buildFolder, scratchpad, appCache, brokerJournal, needsReview, never
    enum Removal: Equatable, Sendable { case git, trash, permanent, none }
    var removal: Removal { get }; var isAutomatic: Bool { get }                    // all but needsReview and never
}
struct WorktreeFacts: Equatable, Sendable {      // what git and the registry said; classification is pure over this
    var isAppMade, sessionEnded, isLive, isLocked, inScope, quietForADay, isClean: Bool
    var mergedInto: String?; var hasRemote: Bool; var isOnRemote: Bool
}
extension CleanupClass {
    static func worktree(_ facts: WorktreeFacts) -> (CleanupClass, note: String)
    static func buildFolder(inAppWorktree: Bool, ignoredByGit: Bool, isLive: Bool, inScope: Bool, quiet: TimeInterval) -> (CleanupClass, note: String)
    static func scratchpad(projectIsLive: Bool, age: TimeInterval, ownedByUser: Bool) -> (CleanupClass, note: String)
}
```

`LeftoverScanner` gains `appWorktrees: Set<String>` (paths from `WorktreeRegistry` whose record is `ended`), `excluded: [String]`, and asks git `branch -r --contains <head>` and `remote` for the two remote facts.

- [ ] **Step 1: failing tests**

```swift
@Test func theFirstRunIsTenMinutesAfterStartThenEverySixHours() {
    var s = HousekeepingSchedule(startedAt: t0)
    #expect(s.decide(at: t0 + 599, calm, lowDiskBytes: low) == .wait(until: t0 + 600))
    #expect(s.decide(at: t0 + 600, calm, lowDiskBytes: low) == .run(.normal))
    s.finished(at: t0 + 640); #expect(s.decide(at: t0 + 641, calm, lowDiskBytes: low) == .wait(until: t0 + 640 + 6 * 3600))
}
@Test func aWorkingSessionOrALoadedOrHotStudioDefersByFiveMinutes() {
    #expect(due.decide(at: t, busy, lowDiskBytes: low) == .wait(until: t + 300))        // busy: anySessionWorking, or loadPerCore 0.7, or !thermalIsCalm
}
@Test func afterTwelveHoursOfWaitingItRunsInTheBackground() { #expect(due.decide(at: dueAt + 12 * 3600, busy, lowDiskBytes: low) == .run(.background)) }
@Test func lowDiskRunsAtOnceEvenWhenBusyButNotTwiceInARow() {
    #expect(fresh.decide(at: t0 + 1, busy.with(free: low - 1), lowDiskBytes: low) == .run(.lowDisk))
    s.finished(at: t); #expect(s.decide(at: t + 1, busy.with(free: low - 1), lowDiskBytes: low) == .wait(until: t + 3600))   // at most hourly
}
@Test func aSessionEndingMakesARunDueInFiveMinutesAndAStartDoesNot()
@Test func theLowDiskThresholdIsTheLargerOfTenGigabytesAndFivePercent() {
    #expect(HousekeepingSchedule.lowDiskThreshold(totalBytes: 100_000_000_000) == 10_000_000_000)
    #expect(HousekeepingSchedule.lowDiskThreshold(totalBytes: 2_000_000_000_000) == 100_000_000_000)
    #expect(HousekeepingSchedule.lowDiskThreshold(totalBytes: nil) == 10_000_000_000)
}
// CleanupClassTests: one fact flipped at a time from the all-good case
@Test func anEndedCleanMergedPushedAppWorktreeIsAutomatic() { #expect(CleanupClass.worktree(good).0 == .appWorktree) }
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
@Test func aRepositoryWithoutARemoteNeedsNoRemoteBranch() { #expect(CleanupClass.worktree(good.with(\.hasRemote, false).with(\.isOnRemote, false)).0 == .appWorktree) }
@Test func buildFoldersAreClassedByWhoseCheckoutAndHowQuiet() {
    #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: true, isLive: false, inScope: true, quiet: 86_400).0 == .appBuildFolder)
    #expect(CleanupClass.buildFolder(inAppWorktree: false, ignoredByGit: true, isLive: false, inScope: true, quiet: 7 * 86_400).0 == .buildFolder)
    #expect(CleanupClass.buildFolder(inAppWorktree: false, ignoredByGit: true, isLive: false, inScope: true, quiet: 86_400).0 == .needsReview)
    #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: false, isLive: false, inScope: true, quiet: 9e9).0 == .never)
    #expect(CleanupClass.buildFolder(inAppWorktree: true, ignoredByGit: true, isLive: true, inScope: true, quiet: 9e9).0 == .never)
}
@Test func removalFollowsTheClass() {
    #expect(CleanupClass.appBuildFolder.removal == .permanent); #expect(CleanupClass.buildFolder.removal == .trash)
    #expect(CleanupClass.appWorktree.removal == .git); #expect(CleanupClass.scratchpad.removal == .trash); #expect(CleanupClass.never.removal == .none)
}
// LeftoverScannerTests, on temporary repositories and folders
@Test func aLinkIsNeverACandidate() async          // .build → symlink to another folder: classed never; a scratchpad that is a link: skipped
@Test func anExcludedFolderAndEverythingUnderItIsNever() async
@Test func aWorktreeMergedLocallyButNotOnItsRemoteNeedsReview() async
@Test func aScratchpadOfAnEndedSessionAWeekOldIsNowAutomatic() async
```

- [ ] **Step 2–4:** fail, implement, pass. `HousekeepingItem.isAutomatic` and `isSafe` keep their meaning for older clients (`isSafe` = class is not `never`).
- [ ] **Step 5:** docs: technical "Schedule" and "Classes" (the two tables of spec §16); manual: nothing changes for the user yet; say so in the report.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: housekeeping schedule and cleanup classes`.

---

### Task H2: Removal, log and engine wiring — after H1

**Files:**
- Create: `Sources/MCHost/Housekeeping/SafeRemover.swift`, `CleanupLog.swift`, `OwnedCaches.swift`, `LoadProbe.swift`
- Modify: `Sources/MCHost/Housekeeping/LeftoverScanner.swift` (`LeftoverCleaner.remove` by class), `HostEngine+Housekeeping.swift` (`HousekeepingState` holds the schedule, probe and log; `housekeepIfDue`), `Sources/MCProtocol/Housekeeping.swift` (`CleanupRecord`; `HousekeepingReport.recentCleanups`, `needsReviewBytes`; `HousekeepingResult.trashedBytes`)
- Test: `Tests/MCHostTests/Housekeeping/SafeRemoverTests.swift`, `CleanupLogTests.swift`, `OwnedCachesTests.swift`, `AutomaticHousekeepingEngineTests.swift`

**Interfaces — Produces:**

```swift
enum SafeRemover {
    struct Identity: Equatable, Sendable { let device: dev_t; let inode: ino_t }
    enum Failure: Error, Equatable { case notADirectory, changed, outside, failed(errno: Int32) }
    static func identity(of path: String) -> Identity?                              // lstat; nil for a link or a missing path
    /// Deletes the folder at `path` for good, only if it is still `expected` and lies inside `root`.
    static func removeTree(at path: String, expected: Identity, inside root: String) throws(Failure)
}
public struct CleanupRecord: Codable, Sendable, Hashable, Identifiable {
    public enum Outcome: String, Codable, Sendable { case trashed, deleted, removedByGit, restored, unknown }
    public let id: UUID; public let at: Date; public let path: String; public let bytes: Int64
    public let cleanupClass: String; public let outcome: Outcome
    public let trashPath: String?                    // set when trashed: what Restore moves back
    public let note: String                          // e.g. "its commits are in main"
    public let automatic: Bool
}
struct CleanupLog: Sendable {
    static let maxRecords = 200, keptFor: TimeInterval = 30 * 86_400
    init(file: URL)                                  // JSON, mode 600, in the app's data folder; unreadable → empty, logged
    func all(now: Date) -> [CleanupRecord]           // newest first, expired dropped
    func append(_ records: [CleanupRecord], now: Date) throws
    func replace(_ record: CleanupRecord, now: Date) throws
}
struct OwnedCaches: Sendable {                       // the app-data folders the app can recreate
    struct Entry: Equatable, Sendable { let path: String; let olderThan: TimeInterval; let label: String }
    static func entries(appSupport: String, liveSessionIds: Set<String>) -> [Entry]
}
struct LoadProbe: Sendable { var loadPerCore: @Sendable () -> Double; var thermalIsCalm: @Sendable () -> Bool; static let system: LoadProbe }
```

`LeftoverCleaner.remove(_:)` re-classifies the one item first, then: `.git` as today; `.trash` through `trashItem(at:resultingItemURL:)`, keeping the resulting URL; `.permanent` through `SafeRemover` with the identity captured at classification and the owning root (the worktree for `appBuildFolder`, the app's data folder for `appCache`). `housekeepIfDue()` builds `Conditions` from the stored sessions, `LoadProbe` and `DiskMeter.volume`, asks the schedule, runs at `Task.detached(priority: .utility)` (`.background` for that mode), appends to the log and broadcasts one `housekeepingResult` when anything was removed.

- [ ] **Step 1: failing tests**

```swift
@Test func aTreeIsRemovedWithoutFollowingLinks() throws {
    // root/.build/{a.o, link → ../../outside/keep.txt, sub/b.o}; outside/keep.txt
    try SafeRemover.removeTree(at: build, expected: id, inside: root)
    #expect(!exists(build)); #expect(read(outside + "/keep.txt") == "keep")
}
@Test func aHardLinkedFileKeepsItsOtherName() throws { #expect(read(outside + "/twin.txt") == "twin") }
@Test func aFolderSwappedAfterClassificationIsNotRemoved() throws {
    let id = try #require(SafeRemover.identity(of: build)); try swapForSymlink(build, to: documents)
    #expect(throws: SafeRemover.Failure.changed) { try SafeRemover.removeTree(at: build, expected: id, inside: root) }
    #expect(exists(documents + "/thesis.txt"))
}
@Test func aPathOutsideItsRootIsRefused() { #expect(throws: SafeRemover.Failure.outside) { try SafeRemover.removeTree(at: other, expected: otherId, inside: root) } }
@Test func aLinkHasNoIdentity() { #expect(SafeRemover.identity(of: linkToFolder) == nil) }
@Test func aMountedVolumeInsideIsNotEntered() throws        // FTS_XDEV: simulated with an injected device check
@Test func theLogKeepsTwoHundredRecordsForThirtyDaysNewestFirst() throws
@Test func anUnreadableLogReadsAsEmptyAndIsNotOverwrittenBlindly() throws
@Test func ownedCachesListOnlyFoldersUnderTheAppsDataAndSkipLiveSessions() {
    #expect(OwnedCaches.entries(appSupport: app, liveSessionIds: ["live"]).allSatisfy { $0.path.hasPrefix(app + "/") && !$0.path.contains("/live") })
}
// engine, on EngineHarness-style fakes with a fake clock, fake trash and calm probe
@Test func aDueRunRemovesEachClassItsOwnWayAndLogsIt() async throws {
    await engine.housekeepIfDue()
    #expect(trashed == [scratchpad, userBuild]); #expect(!exists(appBuild)); #expect(!exists(appWorktree))
    #expect(await engine.cleanups().map(\.outcome) == [.removedByGit, .deleted, .trashed, .trashed])
    #expect(exists(reviewOnlyWorktree))                         // needsReview is left and counted
    #expect(await engine.lastReport()?.needsReviewBytes == 4096)
}
@Test func aSessionThatStartedMidRunSavesItsCheckout() async throws      // the session row appears between scan and removal: that item is skipped
@Test func nothingRunsWhileASessionWorksUntilTwelveHoursPass() async
@Test func lowDiskRunsWhileBusyAndReportsWhatWentToTheTrash() async { #expect(result.trashedBytes > 0) }
@Test func withTheSwitchOffItScansAndRemovesNothing() async
@Test func aRunThatRemovedNothingSendsNoToast() async
@Test func aGitRefusalIsLoggedAsAFailureAndTheWorktreeStays() async
```

- [ ] **Step 2–4:** fail, implement, pass. `OwnedCaches` lists only folders that exist in `HostPaths` today and that the existing orphan sweep (`HostPaths+Orphans`) does not already remove; each entry's comment names what recreates it.
- [ ] **Step 5:** docs: technical "Removal" (Trash, git, permanent; `SafeRemover`'s checks; the log's file and limits); manual "Automatic clean-up" (what is removed by itself, what goes to the Trash, what is deleted for good, what is never touched).
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: housekeeping removes safe leftovers at quiet moments and logs every removal`.

---

### Task H3: Settings, exclusions, on by default — after H2

**Files:**
- Modify: `Sources/MCHost/Housekeeping/HostEngine+Housekeeping.swift` (`HousekeepingConfig`), `Sources/MCUI/App/HostSettings.swift`, `Sources/MCUI/Views/SettingsHostPages.swift`
- Test: `Tests/MCHostTests/Housekeeping/HousekeepingConfigTests.swift`, `Tests/MCUITests/HousekeepingSettingsTests.swift`

**Interfaces — Produces:**

```swift
public struct HousekeepingConfig: Codable, Sendable, Equatable {
    public var cleansAutomatically: Bool          // default true
    public var intervalHours: Int                 // 6; clamped to 1...24
    public var lowDiskGB: Int?                    // nil = automatic (max of 10 GB and 5%)
    public var scratchpadDays: Int                // 7; 1...90
    public var buildFolderDays: Int               // 7; 1...90
    public var exclusions: [String]               // absolute paths; at most 50; each must resolve inside DiskScope or it is dropped
    public static let standard: HousekeepingConfig
    public var problem: String? { get }
}
extension HostConfig { var effectiveHousekeeping: HousekeepingConfig { get } }    // nil → .standard
```

- [ ] **Step 1: failing tests**

```swift
@Test func noStoredConfigMeansOn() { #expect(HostConfig().effectiveHousekeeping.cleansAutomatically) }
@Test func aStoredOffStaysOff() throws { #expect(try decode(#"{"cleansAutomatically":false}"#).cleansAutomatically == false) }
@Test func anOlderFileGetsTheStandardValuesForNewFields() throws { #expect(try decode(#"{"cleansAutomatically":true}"#).intervalHours == 6) }
@Test func valuesAreClampedAndBadExclusionsDropped() { #expect(config(interval: 0).intervalHours == 1); #expect(config(exclusions: ["relative", "/etc"]).exclusions.isEmpty) }
@Test func anExclusionCoversItsSubtree() async           // a build folder under an excluded project is never
@Test func theSettingsPageShowsTheSwitchOnForAFreshInstall()      // snapshot
@Test func savingWritesTheWholeConfigAndReschedules() async
```

- [ ] **Step 2–4:** fail, implement, pass.
- [ ] **Step 5:** docs: technical "Settings"; manual `settings.md` › Housekeeping and the "Never touch" list.
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: automatic housekeeping is on by default, with thresholds and exclusions`.

---

### Task H4: Recent cleanups and the quiet summary — after H2 (parallel with H3)

**Files:**
- Create: `Sources/MCUI/Views/Dashboard/RecentCleanupsView.swift`
- Modify: `Sources/MCUI/Model/Dashboard/HousekeepingModels.swift`, `Views/Dashboard/HousekeepingCard.swift`, `Sources/MCUI/App/NotificationRouter.swift` (the toast text)
- Test: `Tests/MCUITests/RecentCleanupsTests.swift`, `HousekeepingUITests.swift` (extended)

**Interfaces:** consumes `HousekeepingReport.recentCleanups`, `needsReviewBytes`, `HousekeepingResult.trashedBytes` (H2). Produces `struct CleanupRowModel { title, detail, size, outcomeLabel, canRestore: Bool }` and `static func summary(_ result: HousekeepingResult) -> String?`.

- [ ] **Step 1: failing tests**

```swift
@Test func theSummaryIsOneQuietLine() { #expect(HousekeepingSummary.summary(result(freed: 3_200_000_000, classes: ["buildFolder": 4, "scratchpad": 2])) == "Freed 3.2 GB: 4 build folders, 2 scratchpads") }
@Test func nothingRemovedMeansNoSummary() { #expect(HousekeepingSummary.summary(emptyResult) == nil) }
@Test func aLowDiskRunSaysWhatIsStillInTheTrash() { #expect(text.hasSuffix("1.1 GB is in the Trash until you empty it.")) }
@Test func rowsSayHowEachItemWentAndWhetherItCanComeBack() {
    #expect(row(trashed).outcomeLabel == "In the Trash"); #expect(row(deleted).outcomeLabel == "Deleted (can be rebuilt)")
    #expect(row(byGit).outcomeLabel == "Worktree removed · its commits are in main")
}
@Test func theWorthALookEntryAppearsOncePerDayWithItsSize()
@Test func theSummaryIsAToastNeverAModal()            // NotificationRouter routes it as a transient notice
@Test func pathsAreSanitizedAndHomeIsShownAsATilde()
```

- [ ] **Step 2–4:** fail, implement, pass. No Restore button yet (`canRestore` is computed, the button arrives in H5); the row says "Restore it from the Trash in Finder".
- [ ] **Step 5:** docs: manual "Recent cleanups"; technical "What clients receive".
- [ ] **Step 6:** `scripts/check.sh`. Commit: `feat: recent cleanups and a quiet summary of automatic housekeeping`.

---

### Task H5: Restore and delete from the log — after H4; after F1, I3, I4

**Files:**
- Modify: `Sources/MCProtocol/Messages.swift` (F1 merged), `Sources/MCHost/Engine/HostEngine+Messages.swift` (the two cases join the housekeeping dispatch line; I3, I4 merged), `Housekeeping/HostEngine+Housekeeping.swift`, `Sources/MCUI/Views/Dashboard/RecentCleanupsView.swift`, `Model/Dashboard/AppModel+Housekeeping.swift`
- Test: `Tests/MCProtocolTests/HousekeepingProtocolTests.swift` (extended), `Tests/MCHostTests/Housekeeping/CleanupRestoreTests.swift`, `Tests/MCUITests/RecentCleanupsTests.swift` (extended)

**Interfaces — Produces:** `ClientMessage.restoreCleanup(id: UUID)`, `ClientMessage.purgeCleanup(id: UUID)`; `extension HostEngine { func restoreCleanup(_ id: UUID) async -> [ServerMessage]; func purgeCleanup(_ id: UUID) async -> [ServerMessage] }`.

- [ ] **Step 1: failing tests**

```swift
@Test func restoreMovesTheTrashItemBackAndMarksTheRecord() async throws { #expect(exists(original)); #expect(await record(id).outcome == .restored) }
@Test func restoreNeverOverwrites() async { #expect(await engine.restoreCleanup(id) == [.error("something is already at that path")]) }
@Test func restoreOfAnEmptiedTrashSaysSo() async { #expect(await engine.restoreCleanup(id) == [.error("it is no longer in the Trash")]) }
@Test func onlyATrashedRecordOfThisLogCanBeRestoredOrPurged() async     // unknown id, a deleted record, a record whose trashPath is outside ~/.Trash → refused
@Test func purgeDeletesOnlyTheTrashItemTheLogNames() async throws        // through SafeRemover with the Trash as root
@Test func theButtonsSendTheirRequestOnce()
```

- [ ] **Step 2–4:** fail, implement, pass. **Step 5:** docs: manual "Restoring"; technical wire page. **Step 6:** `scripts/check.sh`. Commit: `feat: restore or permanently delete an automatic cleanup from its log`.

---

### Task H6: Broker journals — after H2; after B2

**Files:**
- Modify: `Sources/MCHost/Housekeeping/OwnedCaches.swift`, `HostEngine+Housekeeping.swift`
- Test: `Tests/MCHostTests/Housekeeping/BrokerJournalCleanupTests.swift`

**Interfaces:** consumes the journal folder layout and `BrokerMeta` of structured tasks B1/B2. Produces `OwnedCaches.brokerJournals(root: String, liveBrokerSessions: Set<String>, now: Date) -> [Entry]`.

- [ ] **Step 1: failing tests:** a journal whose broker is alive is never listed; one whose `BrokerMeta` cannot be read is never listed; an ended broker's journal younger than 7 days is not listed; an older one is, with class `brokerJournal`, and a run deletes it permanently and logs it; a journal folder that is a symlink is never listed.
- [ ] **Step 2–4:** fail, implement, pass. **Step 5:** docs: both housekeeping pages. **Step 6:** `scripts/check.sh`. Commit: `feat: housekeeping removes journals of ended brokers`.
