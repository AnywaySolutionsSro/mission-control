# Supervisor Initiative Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Octopod suggests things by itself (package, CLI and macOS updates, disk pressure, environment problems, clean-up to review, project ideas) in one quiet feed the user can ignore, dismiss, snooze or act on with one click.

**Architecture:** Deterministic checks in `Sources/MCHost/Initiative/` run fixed read-only commands through `ProcessRunning` and produce `SuggestionFact`s. `SuggestionStore` remembers dismissals, snoozes and mutes by item and facts. `SupervisorService` runs the checks on its own loop at quiet moments and schedules cheap ideas runs. The feed reaches clients as `Suggestion`s; an update runs one fixed command only after the user's click.

**Tech Stack:** Swift 6, SwiftPM, Swift Testing, SwiftUI, system SQLite. No new dependencies; no network call of Octopod's own.

**Spec:** `docs/superpowers/specs/2026-11-29-supervisor-tools-v2-design.md` §17 (and §16.1 for "quiet moment", §15.2 for the environment check-up). Other plans' tasks are named by id: S… (`2026-11-29-supervisor-tools-v2.md`), H… (`2026-11-29-automatic-housekeeping.md`), F/I/U… (`2026-11-29-structured-sessions.md`).

## Global Constraints

- Checks never install, upgrade or write. Their commands are exactly those of spec §17.1, as argument arrays, from fixed candidate paths, with a 60 s timeout (`softwareupdate` 180 s) and 1 MiB of output. Nothing runs with `sudo` or through a shell.
- Every package name and version from command output passes `PackageName.parse` / `PackageVersion.parse` (spec §17.1 patterns) before it is stored, shown or placed in an argument array. What fails is dropped and counted.
- An update runs one fixed command for one package, re-checked at the click, 15-minute timeout, one at a time. Casks and macOS updates are never run.
- Only ideas use the model: scheduled ideas on `claude-haiku-5-5`, cap $0.30, at most 3 ideas, at most daily per active, changed project; all scheduled supervisor work ≤ $1.50 a day and none past the warning threshold ($160 of $200; stop at $190).
- Non-intrusive: no modal, sheet or focus change. System notifications only for `urgent` items, one per item, one per kind per 24 h, behind a setting.
- A dismissed item returns only when its facts change. Snooze is 1 day or 1 week. Mutes are per package or per kind.
- Tests use fake runners, a fake clock and a store in a temporary directory. No test runs `brew`, `npm`, `pnpm`, `pip` or `softwareupdate`, touches the real home, or calls the Anthropic API.
- 100% coverage through `scripts/check.sh`; code and security review per task; docs in the same commit (`docs/technical/supervisor.md`, `docs/manual/project-page-and-supervisor.md`, `docs/manual/settings.md`, `docs/manual/keyboard-shortcuts.md`, `docs/technical/wire-protocol.md` as each step names).
- File ownership: a task edits only the files it lists; none owned by another plan's task except where the task names the task it waits for. Commits `<type>: <description>`, local only.

## Review Focus

1. **A package named like an option or a command.** `--formula=x`, `a; rm -rf ~`, `$(x)`, a name with a newline, a 5 000-byte name, a version `1.0 && x`. Expected: dropped at parsing; never in a suggestion or an argument array. Tests in G2.
2. **A suggestion acted on after the world moved.** The package was updated or removed since the check. Expected: the click re-checks and refuses with "the versions changed". Test in G6.
3. **Nagging.** The same outdated formula on every daily check; a dismissed one; a snoozed one whose time passed; a dismissed one with a newer version. Expected: one item, gone, back, back. Tests in G1.
4. **A broken or slow tool.** `brew` prints a warning before its JSON, exits 1, hangs, or is not installed. Expected: nothing suggested, one log line, no retry storm. Tests in G2 and G5.
5. **Spending by itself.** Ten active projects, the warning threshold passed, the daily ceiling reached, a project that did not change. Expected: no run. Tests in G4.
6. **Focus theft.** A suggestion arrives while the user types in a composer. Expected: only the badge changes. Test in G7.

## Execution order

| Task | Depends on | Can start |
|---|---|---|
| G1 suggestion model, store, check schedule | — | **now** |
| G2 package checks | G1 | **now** (parallel with G3) |
| G3 macOS, disk and clean-up checks | G1; clean-up facts need H2 | **now** (the clean-up check after H2) |
| G4 scheduled ideas | S0, S14 (both edit `SupervisorRunKind.swift`) | after S14 |
| G5 the service loop, feeds and `list_suggestions` | G2, G3; S0; S4 merged (it edits `SupervisorAppAccess` next) | after S4 |
| G6 wire and actions (dismiss, snooze, mute, update, open Software Update) | G5; F1, I3, I4 | after those merge |
| G7 the feed UI, keys, badge, notifications, settings | G6; U1 (one property in `AppModel.swift`) | after U1 |
| G8 environment and agent-CLI checks | G5; S15, S16; I3 | after those merge |

G1 first; then G2 and G3 in parallel worktrees. G4 is independent of G1–G3.

---

### Task G1: Suggestion model, store and check schedule — now

**Files:**
- Create: `Sources/MCProtocol/Suggestions.swift`, `Sources/MCHost/Initiative/SuggestionStore.swift`, `SuggestionFact.swift`, `CheckSchedule.swift`
- Test: `Tests/MCProtocolTests/SuggestionWireTests.swift`, `Tests/MCHostTests/Initiative/SuggestionStoreTests.swift`, `CheckScheduleTests.swift`

**Interfaces — Produces:**

```swift
// MCProtocol/Suggestions.swift
public struct Suggestion: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case brewFormula, brewCask, npmGlobal, pnpmGlobal, pipUser, agentUpdate, agentUnsupported, macOSUpdate, diskPressure, environment, cleanupReview, idea, unknown }
    public enum Urgency: String, Codable, Sendable, Comparable { case info, soon, urgent }
    public enum Action: Codable, Sendable, Hashable { case runUpdate(command: [String]), copyCommand([String]), updateAgent(AgentKind), openSoftwareUpdate, reviewCleanup, openDoctor(prompt: String), openIdea(UUID), none }
    public let id: String                 // "<kind>:<subject>", e.g. "brewFormula:ripgrep"
    public let kind: Kind; public let subject: String; public let projectPath: String?
    public let title: String; public let detail: String; public let urgency: Urgency
    public let facts: String              // what a dismissal is tied to, e.g. "14.1.0->14.1.1"
    public let action: Action; public let firstSeen: Date
}
// MCHost/Initiative
struct SuggestionFact: Equatable, Sendable { let kind: Suggestion.Kind; let subject: String; let projectPath: String?; let title: String; let detail: String; let urgency: Suggestion.Urgency; let facts: String; let action: Suggestion.Action }
struct SuggestionStore: Sendable {
    static let schema: [String]           // CREATE TABLE IF NOT EXISTS supervisor_suggestions(...), supervisor_suggestion_mutes(...); run by every method, as SupervisorNotesStore does
    static let maxShown = 50
    init(store: Store)
    func replace(kind: Suggestion.Kind, with facts: [SuggestionFact], now: Date) throws     // a check's whole result; items no longer reported are removed
    func visible(now: Date, projectPath: String?) throws -> (items: [Suggestion], more: Int) // not dismissed for these facts, not snoozed, not muted; urgent first, then soon, then oldest
    func dismiss(_ id: String) throws -> Bool
    func snooze(_ id: String, until: Date) throws -> Bool
    func mute(kind: Suggestion.Kind, subject: String?) throws
    func unmute(kind: Suggestion.Kind, subject: String?) throws
    func mutes() throws -> [(kind: Suggestion.Kind, subject: String?)]
}
struct CheckSchedule: Equatable, Sendable {
    init(intervals: [String: TimeInterval], startedAt: Date)          // check id → interval
    func due(at now: Date) -> [String]                                // ids, oldest first
    mutating func ran(_ id: String, at now: Date, failed: Bool)       // a failure retries after max(interval, 6 h)
}
```

- [ ] **Step 1: failing tests**

```swift
@Test func aRepeatedFactIsOneItemWithItsFirstSeenDate() throws { try s.replace(kind: .brewFormula, with: [rg], now: t0); try s.replace(kind: .brewFormula, with: [rg], now: t1); #expect(try s.visible(now: t1, projectPath: nil).items.map(\.firstSeen) == [t0]) }
@Test func aDismissedItemStaysGoneUntilItsFactsChange() throws {
    _ = try s.dismiss("brewFormula:ripgrep"); try s.replace(kind: .brewFormula, with: [rg], now: t1)
    #expect(try s.visible(now: t1, projectPath: nil).items.isEmpty)
    try s.replace(kind: .brewFormula, with: [rg.with(facts: "14.1.0->14.2.0")], now: t2)
    #expect(try s.visible(now: t2, projectPath: nil).items.map(\.id) == ["brewFormula:ripgrep"])
}
@Test func aSnoozedItemReturnsWhenItsTimePasses() throws
@Test func aMuteHidesAPackageOrAWholeKindAndCanBeUndone() throws
@Test func anItemNoLongerReportedDisappears() throws
@Test func urgentComesFirstAndFiftyAreShownWithACountOfTheRest() throws { #expect(v.items.count == 50); #expect(v.more == 12); #expect(v.items.first?.urgency == .urgent) }
@Test func aProjectFeedHoldsOnlyThatProjectsItems() throws
@Test func unknownKindsAndActionsDecodeToUnknownAndNone() throws
@Test func checksComeDueByTheirOwnIntervalAndAFailureWaitsSixHours() { /* brew 24 h, disk 1 h */ }
```

- [ ] **Step 2–4:** fail, implement, pass. **Step 5:** docs: technical "Suggestions" (model, store, why the tables are created in place: the migration list belongs to structured task I1). **Step 6:** `scripts/check.sh`. Commit: `feat: suggestion model, store and check schedule`.

---

### Task G2: Package checks — after G1 (parallel with G3)

**Files:**
- Create: `Sources/MCHost/Initiative/PackageIdentifiers.swift`, `ToolLocator.swift`, `Checks/{BrewCheck,NpmCheck,PnpmCheck,PipCheck}.swift`, `InitiativeCheck.swift`
- Test: `Tests/MCHostTests/Initiative/PackageIdentifierTests.swift`, `PackageCheckTests.swift`, fixtures `Tests/MCHostTests/Fixtures/initiative/*.json`

**Interfaces — Produces:**

```swift
enum PackageName { static func parse(_ text: String, allowsTap: Bool = false) -> String? }
enum PackageVersion { static func parse(_ text: String) -> String? }
struct ToolLocator: Sendable { static let candidates: [String: [String]]      // "brew": ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"], "npm", "pnpm", "python3"
    var isExecutable: @Sendable (String) -> Bool; func locate(_ tool: String) -> URL? }
protocol InitiativeCheck: Sendable { var id: String { get }; var kinds: [Suggestion.Kind] { get }; var interval: TimeInterval { get }
    func run(_ runner: any ProcessRunning, tools: ToolLocator) async -> CheckResult }
enum CheckResult: Equatable, Sendable { case facts([SuggestionFact], skipped: Int), notInstalled, failed(String) }
extension BrewCheck { static let arguments = ["outdated", "--json=v2"]; static func upgrade(_ name: String) -> [String] }       // ["upgrade", "--formula", name]
extension NpmCheck { static let arguments = ["outdated", "-g", "--json"]; static func install(_ name: String, _ version: String) -> [String] }   // ["install", "-g", "name@version"]
extension PnpmCheck { static let arguments = ["outdated", "-g", "--format", "json"]; static func add(_ name: String, _ version: String) -> [String] }
extension PipCheck { static let arguments = ["-m", "pip", "list", "--user", "--outdated", "--format=json"]; static func upgrade(_ name: String, _ version: String) -> [String] }
```

- [ ] **Step 1: failing tests**

```swift
@Test func ordinaryNamesAndVersionsParse() { for n in ["ripgrep", "python@3.12", "@anthropic-ai/claude-code", "node-gyp"] { #expect(PackageName.parse(n) == n) }; #expect(PackageName.parse("hashicorp/tap/terraform", allowsTap: true) != nil); #expect(PackageVersion.parse("14.1.0_1") == "14.1.0_1") }
@Test func hostileNamesAndVersionsAreDropped() {
    for bad in ["", "-g", "--formula=x", "a; rm -rf ~", "$(x)", "a b", "a\nb", "../x", "A", String(repeating: "a", count: 200), "hashicorp/tap/terraform"] { #expect(PackageName.parse(bad) == nil) }
    for bad in ["", "-1", "1.0 && x", "1\n2", String(repeating: "1", count: 65)] { #expect(PackageVersion.parse(bad) == nil) }
}
@Test func brewFormulaeBecomeUpdateSuggestionsAndCasksCopyOnly() async {
    let facts = await facts(BrewCheck(), stdout: fixture("brew-outdated"))
    #expect(facts.first == SuggestionFact(kind: .brewFormula, subject: "ripgrep", projectPath: nil, title: "Update ripgrep", detail: "14.1.0 → 14.1.1 (Homebrew)", urgency: .info, facts: "14.1.0->14.1.1", action: .runUpdate(command: ["/opt/homebrew/bin/brew", "upgrade", "--formula", "ripgrep"])))
    #expect(facts.last?.action == .copyCommand(["brew", "upgrade", "--cask", "docker"]))
}
@Test func theCheckRunsExactlyItsReadOnlyCommand() async { #expect(runner.calls.map(\.args) == [["outdated", "--json=v2"]]) }
@Test func aHostileEntryIsSkippedAndCountedAndTheRestKept() async { #expect(result == .facts([rg], skipped: 1)) }
@Test func textBeforeTheJSONANonZeroExitATimeoutAndGarbageAllFailQuietly() async     // four cases → .failed, no facts
@Test func aMissingToolIsNotInstalled() async { #expect(await BrewCheck().run(runner, tools: none) == .notInstalled); #expect(runner.calls.isEmpty) }
@Test func npmPnpmAndPipParseTheirOwnShapes() async            // one fixture each; npm exits 1 when something is outdated: that is success
@Test func noCheckCommandContainsInstallUpgradeOrSudo() { for c in allCheckArguments { #expect(!c.contains { ["install", "upgrade", "add", "sudo"].contains($0) }) } }
```

- [ ] **Step 2–4:** fail, implement, pass. **Step 5:** docs: technical "Checks" (commands, patterns, what is never run). **Step 6:** `scripts/check.sh`. Commit: `feat: read-only checks for outdated Homebrew, npm, pnpm and pip packages`.

---

### Task G3: macOS, disk and clean-up checks — after G1 (clean-up part after H2)

**Files:**
- Create: `Sources/MCHost/Initiative/Checks/{MacOSUpdateCheck,DiskPressureCheck,CleanupReviewCheck}.swift`
- Test: `Tests/MCHostTests/Initiative/SystemCheckTests.swift`, fixture `softwareupdate-list.txt`

**Interfaces — Produces:** `MacOSUpdateCheck.arguments = ["--list"]` on `/usr/sbin/softwareupdate`; `static func parse(_ output: String) -> [SuggestionFact]`; `DiskPressureCheck.fact(free: Int64, total: Int64?, threshold: Int64) -> SuggestionFact?`; `CleanupReviewCheck.fact(_ report: HousekeepingReport) -> SuggestionFact?`.

- [ ] **Step 1: failing tests**

```swift
@Test func eachListedUpdateIsOneSuggestionThatOpensSoftwareUpdate() { #expect(facts.map(\.title) == ["macOS Sequoia 15.7.2 is available", "Safari 18.6 is available"]); #expect(facts.allSatisfy { $0.action == .openSoftwareUpdate }) }
@Test func aSecurityOrRapidResponseUpdateIsUrgent() { #expect(parse(securityFixture).first?.urgency == .urgent) }
@Test func noNewSoftwareMeansNoFacts() { #expect(MacOSUpdateCheck.parse("No new software available.\n").isEmpty) }
@Test func labelsAreCleanedAndBoundedAndStrangeLinesIgnored()
@Test func diskIsSoonUnderTheThresholdAndUrgentUnderHalfOfIt() { #expect(fact(free: 9.gb, threshold: 10.gb)?.urgency == .soon); #expect(fact(free: 4.gb, threshold: 10.gb)?.urgency == .urgent); #expect(fact(free: 11.gb, threshold: 10.gb) == nil) }
@Test func diskFactsChangeOnlyByWholeGigabytes()                 // so a dismissal is not undone by every byte
@Test func cleanupToReviewIsOneItemWithItsTotalOrNothing() { #expect(CleanupReviewCheck.fact(report(needsReview: 0)) == nil); #expect(CleanupReviewCheck.fact(report(needsReview: 2_000_000_000))?.title == "2 GB of leftovers are worth a look") }
```

- [ ] **Step 2–4:** fail, implement, pass. **Step 5:** docs: technical "Checks". **Step 6:** `scripts/check.sh`. Commit: `feat: checks for macOS updates, disk pressure and clean-up to review`.

---

### Task G4: Scheduled ideas — after S0 and S14

**Files:**
- Create: `Sources/MCHost/Supervisor/SupervisorService+Scheduled.swift`, `ScheduledIdeasPolicy.swift`
- Modify: `Sources/MCHost/Supervisor/SupervisorRunKind.swift` (model and cap by origin), `SupervisorAgent.swift` (uses them), `IdeaSchema.swift` (a limit parameter), `SupervisorStore.swift` (`scheduledSpend(since:)`, `lastIdeasHead(projectPath:)`; one idempotent `ALTER`-free side table created in place)
- Test: `Tests/MCHostTests/Supervisor/ScheduledIdeasTests.swift`

**Interfaces — Produces:**

```swift
extension SupervisorRunKind { func model(_ origin: SupervisorRunOrigin) -> String; func runCapUSD(_ origin: SupervisorRunOrigin) -> Double }   // ideas+scheduled: "claude-haiku-5-5", 0.30
enum ScheduledIdeasPolicy {
    static let dailyCeilingUSD = 1.50, maxIdeas = 3, minInterval: TimeInterval = 86_400, activeWithin: TimeInterval = 7 * 86_400
    struct Project: Equatable, Sendable { let path: String; let head: String?; let lastIdeasHead: String?; let lastIdeasAt: Date?; let lastActivity: Date? }
    static func due(_ projects: [Project], spentTodayUSD: Double, now: Date) -> [String]          // paths, least recently run first
}
extension SupervisorService { func runScheduledIdeasIfDue() async -> [String] }                  // the projects it started
```

- [ ] **Step 1: failing tests**

```swift
@Test func onlyActiveChangedProjectsNotRunTodayAreDue() {
    #expect(ScheduledIdeasPolicy.due([p("a", head: "2", last: "1", ranAgo: 25.h, activeAgo: 1.d), p("b", head: "1", last: "1", ranAgo: 30.h, activeAgo: 1.d),
                                      p("c", head: "2", last: "1", ranAgo: 2.h, activeAgo: 1.d), p("d", head: "2", last: "1", ranAgo: 30.h, activeAgo: 9.d)], spentTodayUSD: 0, now: now) == ["a"])
}
@Test func nothingIsDueAtTheDailyCeiling() { #expect(ScheduledIdeasPolicy.due([dueProject], spentTodayUSD: 1.50, now: now).isEmpty) }
@Test func aScheduledIdeasRunUsesHaikuAtThirtyCentsAndKeepsThreeIdeas() async throws { #expect(http.requests[0].json["model"] == .string("claude-haiku-5-5")); #expect(storedIdeas.count == 3) }
@Test func anOnDemandIdeasRunIsUnchanged() async throws { #expect(http.requests[0].json["model"] == .string("claude-sonnet-5-5")) }
@Test func pastTheWarningThresholdNothingScheduledStarts() async { #expect(await service.runScheduledIdeasIfDue().isEmpty) }
@Test func withoutAKeyOrWithTheSupervisorOffNothingStarts() async
@Test func oneProjectAtATimeAndABusyProjectIsSkipped() async
```

- [ ] **Step 2–4:** fail, implement, pass. **Step 5:** docs: technical "Scheduled ideas"; manual "Ideas the supervisor has by itself" (when, what it costs, how to turn it off). **Step 6:** `scripts/check.sh`. Commit: `feat: the supervisor proposes ideas for active projects on a daily, capped schedule`.

---

### Task G5: The service loop, the feeds and `list_suggestions` — after G2, G3; after S4

**Files:**
- Create: `Sources/MCHost/Supervisor/SupervisorService+Initiative.swift`, `Sources/MCHost/Initiative/InitiativeRunner.swift`, `Sources/MCHost/Supervisor/Tools/SuggestionTools.swift`
- Modify: `Sources/MCHost/Supervisor/SupervisorService.swift` (one stored `initiative` state; the loop starts in `init`), `Tools/SupervisorTool.swift` and `Engine/HostEngine+SupervisorTools.swift` (`SupervisorAppAccess.quiet`, `housekeepingReport`: read closures; not while S9 or S12 is open), `Tools/SupervisorToolGroup.swift` (the new group joins `groups`), `Sources/MCProtocol/Supervisor.swift` (`ProjectSupervisorState.suggestions`, absent → [])
- Test: `Tests/MCHostTests/Initiative/InitiativeRunnerTests.swift`, `Tests/MCHostTests/Supervisor/SupervisorInitiativeTests.swift`, `SuggestionToolTests.swift`

**Interfaces — Produces:**

```swift
struct InitiativeRunner: Sendable {
    init(checks: [any InitiativeCheck], runner: any ProcessRunning, tools: ToolLocator, store: SuggestionStore, log: @escaping @Sendable (String) -> Void)
    func runDue(_ schedule: inout CheckSchedule, now: Date, isQuiet: Bool) async -> Bool      // true when the feed changed; one check per call; nothing when not quiet (disk pressure excepted)
}
extension SupervisorService {
    func initiativeTick() async                                  // checks, then runScheduledIdeasIfDue (G4), then pushes feeds that changed
    func suggestions(projectPath: String?) -> (items: [Suggestion], more: Int)
}
// SuggestionTools.group: list_suggestions (C, panel)
```

The loop sleeps through an injected `sleep` (5 minutes in the app), so tests drive `initiativeTick()` directly. Ideas with status `new` appear in a project's feed as `kind: .idea`, `action: .openIdea(id)`.

- [ ] **Step 1: failing tests**

```swift
@Test func oneDueCheckRunsPerTickAndOnlyWhenQuiet() async
@Test func diskPressureIsCheckedEvenWhenBusy() async
@Test func aFailedCheckKeepsTheOldItemsAndLogsOnce() async
@Test func checksNeedNoAPIKeyAndSpendNothing() async { #expect(http.requests.isEmpty) }
@Test func subscribersOfAProjectGetItsFeedWhenItChanges() async
@Test func newIdeasShowInTheProjectFeed() async
@Test func listSuggestionsIsBoundedAndCleaned() async { #expect(text == "urgent · macOSUpdate · macOS Sequoia 15.7.2 Security Response is available\ninfo · brewFormula · Update ripgrep") }
@Test func theChecksNeverRunConcurrently() async
```

- [ ] **Step 2–4:** fail, implement, pass. **Step 5:** docs: technical "Initiative loop". **Step 6:** `scripts/check.sh`. Commit: `feat: the supervisor runs its checks at quiet moments and keeps a suggestions feed`.

---

### Task G6: Wire and actions — after G5; after F1, I3, I4

**Files:**
- Create: `Sources/MCHost/Initiative/UpdateRunner.swift`
- Modify: `Sources/MCProtocol/Messages.swift` (F1 merged), `Sources/MCHost/Engine/HostEngine+Messages.swift` (the new cases join the supervisor dispatch line; I3, I4 merged), `Engine/HostEngine+Presence.swift` (`runSuggestedUpdate`, `openSoftwareUpdate` need a proof from a laptop; I3 merged), `Supervisor/SupervisorService.swift` (`handle`), `SupervisorService+Initiative.swift`
- Test: `Tests/MCProtocolTests/SuggestionMessageTests.swift`, `Tests/MCHostTests/Initiative/UpdateRunnerTests.swift`, `Tests/MCHostTests/Engine/SuggestionEngineTests.swift`

**Interfaces — Produces:**

```swift
// ClientMessage
case openSuggestions, closeSuggestions
case dismissSuggestion(id: String), snoozeSuggestion(id: String, days: Int)              // days must be 1 or 7
case muteSuggestions(kind: Suggestion.Kind, subject: String?, muted: Bool)
case runSuggestedUpdate(id: String, proof: PresenceProof? = nil), openSoftwareUpdate(proof: PresenceProof? = nil)
// ServerMessage
case suggestions(items: [Suggestion], more: Int, mutes: [SuggestionMute])
case updateProgress(id: String, state: UpdateState, logTail: String)                     // UpdateState: running, succeeded, failed(status: Int32), refused(String)
struct UpdateRunner: Sendable {
    static let timeout: Duration = .seconds(900), maxLogBytes = 64 << 10
    static let softwareUpdateURL = "x-apple.systempreferences:com.apple.Software-Update-Settings.extension"
    func run(_ suggestion: Suggestion, recheck: any InitiativeCheck, onLog: @escaping @Sendable (String) -> Void) async -> UpdateState
}
```

- [ ] **Step 1: failing tests**

```swift
@Test func anUpdateIsRecheckedAndRunsExactlyItsOneCommand() async { #expect(runner.calls.map(\.args) == [["outdated", "--json=v2"], ["upgrade", "--formula", "ripgrep"]]); #expect(state == .succeeded) }
@Test func ifTheVersionsChangedNothingRuns() async { #expect(state == .refused("the versions changed; the list was refreshed")); #expect(runner.calls.count == 1) }
@Test func aCaskAMacOSUpdateOrAnUnknownIdCannotBeRun() async
@Test func onlyOneUpdateRunsAtATime() async { #expect(second == .refused("another update is running")) }
@Test func theLogIsSanitizedAndKeepsItsLast64KiB() async
@Test func aTimeoutKillsTheGroupAndFails() async
@Test func theCommandComesFromTheHostsOwnTableNotFromTheStoredSuggestion() async     // a tampered stored command is ignored
@Test func aLaptopNeedsPresenceToRunAnUpdateOrOpenSoftwareUpdate() async
@Test func openSoftwareUpdateRunsOpenWithTheFixedURL() async { #expect(runner.calls.last?.args == [UpdateRunner.softwareUpdateURL]) }
@Test func dismissSnoozeAndMuteUpdateTheFeedForEveryClient() async
@Test func snoozeAcceptsOnlyOneOrSevenDays() async { #expect(await handle(.snoozeSuggestion(id: x, days: 365)) == [.error("snooze is 1 day or 1 week")]) }
```

- [ ] **Step 2–4:** fail, implement, pass. **Step 5:** docs: `wire-protocol.md`; technical "Acting on a suggestion"; `security.md` (what can run, with which arguments). **Step 6:** `scripts/check.sh`. Commit: `feat: dismiss, snooze, mute and act on suggestions`.

---

### Task G7: The feed in the UI — after G6; after U1

**Files:**
- Create: `Sources/MCUI/Model/Suggestions/SuggestionsStore.swift`, `AppModel+Suggestions.swift`, `Views/Suggestions/{SuggestionsFeed,SuggestionRow,UpdateLogView}.swift`
- Modify: `Sources/MCUI/Model/AppModel.swift` (one `suggestions` property and its message route; U1 merged), `Views/Home/HomeView.swift`, `Views/Project/ProjectSupervisorColumn.swift`, `Views/Sidebar.swift` (the badge), `App/NotificationRouter.swift`, `Views/SettingsSupervisorPage.swift`
- Test: `Tests/MCUITests/SuggestionsStoreTests.swift`, `SuggestionsFeedTests.swift` (snapshots), `SuggestionNotificationTests.swift`

**Interfaces — Produces:** `@Observable final class SuggestionsStore { var items: [Suggestion]; var more: Int; var selection: String?; func move(_ delta: Int); func key(_ key: SuggestionKey) -> ClientMessage? }`; `enum SuggestionKey { case down, up, act, dismiss, snoozeDay, snoozeWeek }` (`j`, `k`, Return, `d`, `s`, `S`).

- [ ] **Step 1: failing tests**

```swift
@Test func keysMoveActDismissAndSnooze() { #expect(store.key(.dismiss) == .dismissSuggestion(id: "brewFormula:ripgrep")); #expect(store.key(.snoozeWeek) == .snoozeSuggestion(id: "brewFormula:ripgrep", days: 7)) }
@Test func afterADismissalTheNextRowIsSelected()
@Test func actShowsTheExactCommandBeforeAnythingIsSent()         // Return on an update row expands it; a second Return sends runSuggestedUpdate
@Test func aNewSuggestionChangesOnlyTheBadge() { model.receive(.suggestions(items: [rg], more: 0, mutes: [])); #expect(model.focus == composerFocus); #expect(model.presentedSheet == nil); #expect(sidebar.badge == 1) }
@Test func onlyUrgentItemsNotifyOncePerItemAndOncePerKindPerDay()
@Test func notificationsCanBeTurnedOff()
@Test func aCaskRowOffersCopyAndAMacOSRowOpensSoftwareUpdate()
@Test func theLogStreamsIntoItsRowAndEndsInAResultChip()
@Test func theFeedIsEmptyStateQuietAndShowsNMore()               // snapshots
@Test func mutesAreListedAndUndoableInSettings()
```

- [ ] **Step 2–4:** fail, implement, pass. Key handling is view-local (no `ShortcutCatalog` edit) and does no work on the main actor beyond updating the selection (structured spec §8a). **Step 5:** docs: manual "Suggestions" (the feed, keys, dismiss, snooze, mute, what an update does, notifications), `keyboard-shortcuts.md`, `settings.md`. **Step 6:** `scripts/check.sh`. Commit: `feat: a quiet suggestions feed with keyboard dismissal`.

---

### Task G8: Environment and agent-CLI checks — after G5; after S15, S16, I3

**Files:**
- Create: `Sources/MCHost/Initiative/Checks/{EnvironmentCheck,AgentCliCheck}.swift`
- Modify: `Sources/MCHost/Supervisor/SupervisorService+Initiative.swift` (adds the two checks)
- Test: `Tests/MCHostTests/Initiative/EnvironmentCheckTests.swift`, `AgentCliCheckTests.swift`

**Interfaces:** consumes `AgentSetupReport.problems` (S15), `SupervisorAppAccess.agents` and MCP states (S9/S16), `AgentStatus.usable` and the supported Codex minor (I3). Produces `EnvironmentCheck.facts(_ report: AgentSetupReport, mcp: [McpServerInfo]) -> [SuggestionFact]`, `AgentCliCheck.facts(_ agents: [AgentStatus], supportedCodexMinor: String) -> [SuggestionFact]`.

- [ ] **Step 1: failing tests:** each host-detected problem is one `.environment` item whose action is `.openDoctor(prompt:)` with a host-written prompt (never text from the config); an MCP server in `needsAuth` is one item, `failed` another; a Claude update is `.agentUpdate` with `.updateAgent(.claude)`; a Codex update inside the supported minor likewise; a Codex version beyond it is `.agentUnsupported`, urgency `.soon`, action `.none`, title "Codex 0.180 is not supported by this Octopod"; an available Codex update beyond the minor produces the same warning and no update action; names and versions pass `PackageVersion.parse` or the item is dropped.
- [ ] **Step 2–4:** fail, implement, pass. **Step 5:** docs: technical "Checks"; manual "Suggestions". **Step 6:** `scripts/check.sh`. Commit: `feat: suggestions for environment problems and agent CLI updates`.

**Note (G8 review):** the inventory has no latest Claude Code version, so G8 ships no Claude update item. If a later task gives the inventory a Claude `latestVersion` (a read-only source, no install), add the Claude branch back to `AgentCliCheck` with its own facts-bound `updateAgent` and its docs.
