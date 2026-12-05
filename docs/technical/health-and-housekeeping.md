# Health, usage and housekeeping

The dashboard shows how the Studio is doing, how much of the agents' limits is used, and what AI work left on the disk.

| Area | Host code | Protocol types | Client code |
|---|---|---|---|
| Health | `Sources/MCHost/Health/` | `Sources/MCProtocol/Health.swift` | `Sources/MCUI/Model/Dashboard/` |
| Subscription usage | `Sources/MCHost/Engine/HostEngine+Usage.swift`, `Sources/MCHost/Usage/` | `Sources/MCProtocol/AgentUsage.swift`, `Sources/MCProtocol/SubscriptionUsage.swift` | `Sources/MCUI/Model/Dashboard/UsageMeters.swift`, `Sources/MCUI/Views/Dashboard/SidebarUsageMeter.swift` |
| Housekeeping | `Sources/MCHost/Housekeeping/` | `Sources/MCProtocol/Housekeeping.swift` | `Sources/MCUI/Model/Dashboard/HousekeepingModels.swift` |

## Health

### Watching

Health is served per connection by `ControlServer`, through `HealthWatch` (`Sources/MCHost/Engine/HealthWatch.swift`).

- `watchHealth` starts it. The client gets `health(StudioHealth)` now and every 10 s (`HealthMonitor.defaultInterval`).
- `unwatchHealth`, or the connection closing, ends it.
- `HealthMonitor` (`Sources/MCHost/Health/HealthMonitor.swift`) samples only while at least one client watches. Nothing runs otherwise.
- A host without a monitor answers that health is not available.

### A sample

`HealthSampler` (`Sources/MCHost/Health/HealthSampler.swift`) takes one `StudioHealth` sample. Every probe is a process run with an argument array, or a system call, with a bounded result. A probe that fails leaves its part of the sample out.

The probes are `/usr/bin/vm_stat`, `/usr/sbin/sysctl` (`hw.memsize`, `hw.ncpu`, `kern.boottime`, `kern.memorystatus_vm_pressure_level`), `/bin/ps`, `ProcessInfo.thermalState` and the free space of the volume that holds the home folder. The sessions come from `HostEngine.healthSessions()` (`Sources/MCHost/Health/HostEngine+Health.swift`): each with its root processes, from `HostEngine.rootPIDs(of:)` for all sessions at once (`Sources/MCHost/Engine/HostEngine+Processes.swift`). A driven session's root is its transport's process; the transports are asked together, each for at most 250 ms (`identityWait`), so a transport still attaching to its broker does not hold the sample. Every session open in a terminal gets its pane processes from one `tmux list-panes -a` call, and none is made without such a session. Any other session has no roots. At most 512 roots are taken per session.

`StudioHealth` carries:

| Field | Meaning |
|---|---|
| `sampledAt` | When the sample was taken |
| `cpuPercent` | CPU in use |
| `memoryUsedBytes`, `memoryTotalBytes`, `memoryPressure` | Memory, and the kernel's pressure level |
| `diskFreeBytes`, `diskTotalBytes` | The home folder's volume |
| `thermal` | `ThermalLevel` |
| `uptimeSeconds` | Since boot |
| `agentProcessCount` | The sessions' root processes that `ps` lists, each counted once; nil when `ps` or the store failed. A client also reads the key `tmuxSessionCount` that older hosts sent, and then sets `countsTmuxSessions` (never sent): the dashboard says "N tmux sessions" for it |
| `sessions` | One `SessionLoad` per session |
| `codex` | `CodexLimits`, see below |

- `SessionLoad` adds up what a session's root processes and everything under them use: `cpuPercent`, `rssBytes`, `processCount`, `elapsedSeconds`. `ProcessLoadTree` builds the tree, with at most 2 048 processes per session.
- `HealthParsers` reads the probes' text. Each parser reads at most 20 000 lines, skips what it does not understand and never fails.
- `HealthBounds` clamps every number that crosses the wire, so a broken peer cannot make the dashboard draw nonsense. A sample holds at most 64 sessions.

## Subscription usage

The host keeps each agent's latest windows in `HostEngine.limits` (`AgentLimits`: `windows`, `rejected`, `usingOverage`, `observedAt`). A window is a `UsageWindow`: `usedPercent`, `resetsAt`, `windowMinutes`, `observedAt`, and two optional fields:

- `model`: the model a window counts alone ("Fable" for `seven_day_fable`); nil for a window every model counts toward. Cleaned by `TextSanitizer` and at most 24 characters.
- `resetEarlyAt`: when the host saw the window reset early (see below).

An older peer ignores both. A `UsageWindow` older than 15 minutes counts as stale (`UsageWindow.staleAfter`).

### Claude

Claude names its windows: `five_hour`, `seven_day`, and `seven_day_<model>` for a per-model weekly limit. `ClaudeWindows` (`Sources/MCHost/Agents/Claude/Stream/ClaudeWindows.swift`) reads a name as its length and model:

- the model is the suffix, one lower-case word of ASCII letters and digits, at most 16 bytes, capitalised;
- `oauth`, `cowork`, `overage` and `extra` are not models, and any other name is no window;
- a map is read for at most 16 names, in sorted order;
- a reset time must be in the future and at most 31 days away. It is read as seconds since 1970 or as an ISO 8601 date.

The sources:

- **A session's stream:** `rate_limit_event`'s `rate_limit_info` (`ClaudeRateLimit`). It names one window (`rateLimitType`, `utilization` 0…1, `resetsAt`) and carries `unifiedWindows`, a map of every window by name. `ClaudeUsage.limits` reads both and keeps the windows it was not told about. `isUsingOverage` becomes `usingOverage`; `rejected` is set only when the window is used up and overage does not cover it. The recorded events (`claude/lines-live-turn.jsonl`, `lines-tasks.jsonl`) carry only `seven_day`.
- **The `get_usage` control request:** `rate_limits`, a map by name with `utilization` in percent and `resets_at` (`ClaudeUsage.limits(usageReply:at:)`). The usage probe uses it. The fixture `claude/usage.agentscript` is shaped after the control schema; no live answer was recorded.

`HostEngine.limitsArrived` merges a Claude report into the windows it holds (`ClaudeWindows.merged`). Claude's every-model five-hour and seven-day windows still go to every client as `HostEvent.usage(SubscriptionUsage)`, rounded to a tenth of a percent. Only a change is broadcast, and a new subscriber gets the latest right after its snapshot.

A session's model, context used and cost come from its driver's `metrics` (`SessionReducer`). `SessionInfo.costUSD` is a list-price estimate. On a subscription it is not a bill.

### Codex

A Codex session's driver reports its plan's windows from `account/rateLimits/read` at start and `account/rateLimits/updated` (`CodexUsage`). A Codex report replaces the one before. `HostEngine.codexLimits()` gives it as `CodexLimits` (`primary`, `secondary`) to the health sample (`HealthSampler.codexLimits`, wired by `HealthMonitor.forHost`). Nothing is read from disk.

### Usage probes

The host can read an agent's windows itself with a short-lived, read-only probe (`Sources/MCHost/Usage/HostEngine+UsageProbe.swift`):

- **Codex, by itself.** `maintain()` calls `usageProbeTick()` every 5 seconds. Codex's probe starts only when a client is subscribed, no Codex session has a live driver (`agentRuns`), its last reading and its last probe are both older than `codexProbeInterval` (300 s), and no Codex probe runs (`codexProbeDue`).
- **Either agent, on the user's click.** `ClientMessage.refreshUsage(agent:)` (`refreshUsage`) runs one probe and answers with `agentUsage`, or with an error: "Usage was checked less than a minute ago." within `usageRefreshEvery` (60 s) of the last click for that agent, "Claude is not installed or not signed in.", or "Claude's usage could not be read. The Studio's log says why.". It is answered off the connection's lanes (`answersInBackground`). While Codex's own check runs, a refresh of Codex is answered with the current report at once, and the check's result reaches every reader when it lands.
- **Claude is never probed by itself.** Starting Claude runs the user's SessionStart hooks, plugins and MCP servers (the recorded handshake shows `SessionStart:startup` at `initialize`), so it happens only on the user's click. Between clicks, Claude's windows come from its live sessions.

Every probe needs an `AgentLifecycle` whose inventory found the agent usable and not signed out (`AgentProbe.usable`, `loggedIn != false`); otherwise it reads nothing (`UsageProbeFailure.unavailable`). It runs the inventory's executable (the configured path) in its agent's folder, `claude` or `codex` under `HostPaths.usageProbeDir` (`usage-probe` in the data folder, checked with `HostPaths.secureDirectory`: a directory of the user's, mode 0700, never a link). `newProbeFolder(for:in:)` removes whatever is at that name first (a folder, a file, or a link, which is removed and not followed), makes it again empty with mode 0700, and sweeps the `probe-*` folders earlier builds made per run; the probe removes it when it ends. The name is the same every time, so an agent that records the folders it runs in (Claude's `~/.claude.json` and `~/.claude/projects/`) records one, not one per click. No project's settings or MCP servers are found there, nothing planted beside it is ever a probe's working folder, and nothing of one probe is seen by the next. A `usage-probe` that is not Octopod's own stops the check (`UsageProbeFailure.spawn`). Its environment is the sessions' environment with API keys scrubbed: Codex's is the sign-in's (`codexLoginEnvironment`, no `CODEX_HOME`, `OPENAI_API_KEY` or `CODEX_API_KEY`); Claude's drops every `CLAUDE*` and `ANTHROPIC*` variable except `CLAUDE_CONFIG_DIR`, as `ClaudeLaunch` does. `BROWSER`, `GH_BROWSER`, `GIT_EDITOR`, `EDITOR`, `VISUAL` and `PAGER` are `/usr/bin/true` (`noLaunchEnvironment`).

- `CodexUsageProbe` runs `codex app-server --disable hooks -c check_for_update_on_startup=false` (`codexProbeArguments`) and writes `initialize`, `initialized` and `account/rateLimits/read`. It starts no thread. The recorded handshake (`codex/handshake.agentscript`) shows MCP servers starting only after `thread/start`, and hook notifications name a thread; `--disable hooks` turns the user's hooks off for the process whatever Codex does (research 7b). The config form `-c features.hooks=false` is not added: the repository shows `features.hooks` only in a thread's `config` map, never as a process override (live check 2.13). The `userAgent` must pass `CodexVersionGate`.
- `ClaudeUsageProbe` runs `claude -p --input-format stream-json --output-format stream-json --verbose` and sends the `initialize` and `get_usage` control requests, then closes its input. No user message is sent, so no model turn runs. No flag turns session persistence off: none is recorded for this CLI (live check 1.19). The login must be `firstParty` with a `subscriptionType`, and the version at least `ClaudeLaunch.minimumVersion`.

Both read through `UsageProbeLines` (at most 64 lines; a line over 64 KiB is skipped unread) within a time limit (Codex 20 s, Claude 30 s, `BoundedWork` on awake time). The process is stopped whatever happened. A failure (`UsageProbeFailure`) is logged and reads nothing; Codex's next probe waits for the interval. A reading older than the one held is dropped (`limitsProbed`).

### Every agent's windows on the wire

A host that announces `HostFeature.agentUsage` sends `ServerMessage.agentUsage([AgentUsage])` to each client whose `hello` announced `ClientFeature.agentUsage` (`UsageState.readers`, passed by `ControlServer` to `subscribe(from:remote:features:)`). An older client is never sent it.

- `AgentUsage`: `agent`, `windows` (shortest first, every-model before per-model, one per length and model, at most 8), `limitReached`, `usingExtraUsage`, `observedAt`. A window that does not decode is left out. A client keeps one report per known agent (`AgentUsage.bounded`).
- `agentUsageReport()` builds the full set, Claude then Codex, rounded to a tenth of a percent. A reader gets it right after it subscribes, and again whenever it says something new (`worthAnnouncing`): a changed window or flag, or a reading at least 60 seconds newer (`usageReannounceAfter`), so the client's "as of" stays true.

### When readings are dropped

- **A sign-in change.** `forgetUsage(of:)` drops an agent's windows, their sources and early resets, and readers hear it has none: when the inventory finds its sign-in changed (`refreshInventory`), and when a sign-in completes (`finishLogin`), since it may be another account's. Claude's `usage` goes too; an older client keeps the last `HostEvent.usage`, which has no form for "none".
- **A probe that outlived a sign-in change.** `forgetUsage` bumps the agent's generation (`UsageState.generations`). A probe records the generation it started in, and `limitsProbed` drops a result from an older one: it may be the old account's.
- **Not caught: an account switched outside Octopod.** The inventory records only whether an agent is signed in, not which account (no email or id is kept). Signing in to another account in a terminal (`claude auth login`, `codex login`) while the agent stays signed in throughout changes nothing Octopod sees, so the old account's windows stay until a new reading replaces them, and a lower figure from the new account can show as an early reset.
- **Claude's two sources, per window.** `UsageState.probedWindows` records, for each window, whether its last reading came from a live session or from `get_usage`. A Claude window is compared for an early reset only with its own last reading from the same source: the two figures need not agree, and a live event that names one window says nothing of the others.

### Early resets

`noteEarlyResets` compares each reported window with the one held before it, by agent, length and model (and, for Claude, only when both readings came from the same source). When the share fell by 20 points or more (`earlyResetDrop`) while the old reading's reset time was more than 60 seconds ahead (`resetMargin`), the window was reset early. The host logs it once ("claude's 10080-minute window reset early: 66% → 3%") and marks the window's `resetEarlyAt` in the reports for 12 hours (`UsageWindow.earlyResetShownFor`). Usage inside a window only grows, so ordinary readings never fall that far.

What the agents expose about one-off resets, credits and extra usage:

- Claude's `rate_limit_info` has `isUsingOverage` (shown), `overageStatus`, `overageDisabledReason` (for example `out_of_credits`), `overageEnabled` and `surpassedThreshold`. Nothing in the fixtures or the control schema announces a reset, credit or promotion, and no control request claims one.
- Codex's `account/rateLimits/read` answer has `rateLimitResetCredits`, `rateLimitUpsell` and `rateLimitsByLimitId` beside `rateLimits`. They are `null` in the only recording, so their shape is unknown, and no `CodexMethod` claims a credit. Octopod reads none of them. `docs/notes/live-checks.md` lists what to confirm.

### The client

`UsageMeters.make` (`Sources/MCUI/Model/Dashboard/UsageMeters.swift`) builds the Usage card's agent rows and the sidebar's meters from the same windows, so they always agree:

- An agent's windows come from `DashboardData.agentUsage` when the host sent them; else, from an older host, Claude's from `HostEvent.usage` (`DashboardData.claude`) and Codex's from the health sample.
- Only installed agents are shown (`AgentStore.inventory`). Before the inventory is known, the card shows Claude and any agent with a reading, and the sidebar only agents with a reading.
- One row per window: "Claude 5-hour", "Claude weekly", "Fable weekly", "Codex weekly". Its caption is "Reset early, now N %" (for 12 hours), "using extra usage" (on the agent's headline row), the reset countdown, and "as of 3m ago", joined by " · ".
- An agent with no reading has one row, "Claude weekly", "—", "not known yet", with no bar.
- A window whose `resetsAt` has passed was emptied since it was read: its row reads "—", "not known yet · reset 3m ago", with no bar, until a new reading arrives. The sidebar shows "not known yet".
- From a host that announces `HostFeature.agentUsage`, the card has a **Refresh** button (`UsageRefreshButton`) and the sidebar meters a **Refresh Usage** context-menu item (`UsageRefreshMenu`). Both call `AppModel.refreshUsage`, which sends `refreshUsage` for each shown agent (`UsageMeters.shownAgents`) and is disabled for 60 seconds after a click (`usageRefreshWaits`). Their help (`AppModel.usageRefreshHelp`) says that it starts each agent briefly in an empty folder of Octopod's and that starting Claude runs the user's SessionStart hooks, plugins and user MCP servers.
- `DashboardModel.sidebar` holds each agent's headline row: the every-model weekly window, else the first every-model window, else the first. `SidebarUsageMeter` draws them stacked, with a stale reading's caption under its bar; the rail shows each value and bar, with no bar for an unknown one.
- The last row is the Supervisor's spending on its own API key against its monthly cap (`SupervisorBudget`), titled "Supervisor API budget".

## Housekeeping

The host looks for what AI work left on the Studio's disk. The scan is local. It uses no model and costs nothing. Code: `Sources/MCHost/Housekeeping/HostEngine+Housekeeping.swift`.

### Requests

| Request | Answer |
|---|---|
| `scanLeftovers` | `housekeeping(HousekeepingReport)` to every client |
| `cleanUpLeftovers(ids:)` | `housekeepingResult(HousekeepingResult)`, then `housekeeping` |
| `restoreCleanup(id:)` | nothing, then `housekeeping` to every client (the requester too); or `error` (see Restoring and deleting from the log) |
| `purgeCleanup(id:proof:)` | the same |

All four go on the slow lane (`ClientMessage.isSlowRequest`). `purgeCleanup` from a laptop needs a presence proof (`PresenceStatement.purgeCleanup(id:)`), because a deletion from the Trash cannot be undone; see [presence-and-phone.md](presence-and-phone.md). The others need none.

A scan also runs by itself when `HousekeepingSchedule` says so (see Schedule and Scheduled runs).

### What is found

`LeftoverScanner` (`Sources/MCHost/Housekeeping/LeftoverScanner.swift`) finds three kinds of `HousekeepingItem`:

| Kind | What |
|---|---|
| `worktree` | A git worktree of a registered project |
| `buildFolder` | `.build`, `build`, `DerivedData`, `node_modules`, `dist`, `.next`, `target`, `.venv` |
| `scratchpad` | A Claude Code session scratchpad |
| `helperFolder` | The broker folder (`<app data>/agents/<session id>`) of a session the user set aside because the folder could not be checked and no agent was recorded (`Store.setAsideSessions`, `LeftoverScanner.helperFolders`). Always `needsReview` (a link or anything but a folder: `never`); a session the host has again is not listed. Removed on the user's click, to the Trash |

A `HousekeepingReport` holds at most 200 items. It also carries `totals`: folders whose size is only reported, such as transcripts and the app's own data. Those are never cleaned.

### Classes

The host decides. A model never does, and a client never does. `LeftoverScanner` gathers facts; `CleanupClass` (`Sources/MCHost/Housekeeping/CleanupClass.swift`) puts each item in one class with pure functions over those facts (`CleanupClass.worktree(_:)` over `WorktreeFacts`, `buildFolder(...)`, `scratchpad(...)`). Every fact has to hold; a fact git could not give is passed as the unsafe value.

| Class | An item is in it only when all of this holds | Removed how (`CleanupClass.removal`) |
|---|---|---|
| `appWorktree` | a worktree in `WorktreeRegistry` whose record is marked ended and whose session the store no longer has, really under the app's `worktrees` folder; not locked; no session uses it; quiet for a day; clean (below); its HEAD is contained in another local branch **and**, when the repository has a remote, in a remote-tracking branch | `git`: `SessionExport.rescue` moves the worktree's `.octopod/exports` files into the project's first (`LeftoverCleaner` leaves the worktree with "its exports could not be moved to the project" when it fails), then `git worktree remove`, then `git branch -d`, never the forcing forms. Other files git ignores in the worktree are deleted with it; the item's note starts by saying so (`CleanupClass.appWorktreeLoss`) |
| `appBuildFolder` | one of `LeftoverScanner.buildFolders` at the top of an app worktree; git ignores it; no session works in that checkout; quiet for a day | `permanent` |
| `buildFolder` | the same in a project's own checkout or a worktree the user made; the checkout quiet for `HousekeepingConfig.buildFolderDays` (standard 7); **and** the checkout is one where Octopod ran a session in the last 90 days (`SessionCheckouts`) or one under a folder of `HousekeepingConfig.buildFolderProjects` (`LeftoverScanner.isWorkedOn`) | `trash` |
| `scratchpad` | `<scratch root>/<project>/<session>`, the user's; `<project>` is exactly the name of a folder the host knows (a registered project, a session's folder, an app worktree); nothing anywhere in it changed for `HousekeepingConfig.scratchpadDays` (standard 7); no live session in its project | `trash` |
| `appCache` | an entry of `OwnedCaches` (below): a real folder in bounds under the app's data folder, of no session the store has, with nothing in it changed for the entry's age. The table is empty today, so nothing is in this class | `permanent` |
| `brokerJournal` | a session folder or a socket under `<app data>/agents` (`OwnedCaches.brokerJournals`, below): of no session the store has, made after the store's file, its `meta.json` readable, no process holds its lock, its broker and agent certainly gone, nothing in it changed for a week; a socket with such a folder, or with no folder, of no stored session, and nobody listening | `permanent` |
| `needsReview` | safe by the rules, but not the app's to take: a clean, merged worktree the user made; a worktree merged locally whose commits are not on the remote; a build folder in a checkout changed within `buildFolderDays` (within a day, in an app worktree); a quiet build folder in a checkout Octopod ran no session in for 90 days and the user did not list (`CleanupClass.notWorkedOnNote`: a checkout that is only run keeps its `node_modules` and `.venv` until the click); a scratchpad of a session the host did not run, older than `scratchpadDays`, such as `claude` in a terminal | never by itself: the user's click |
| `never` | uncommitted, untracked or unmerged work; a live session uses it; an app worktree whose session has not ended; locked; changed in the last day; out of bounds (below) | not removed |

Out of bounds (`LeftoverScanner.outOfBounds`) means, checked in this order:

1. under an exclusion (`LeftoverScanner.excluded`, the "never touch" folders of `HousekeepingConfig.exclusions`, see Settings), or holding one: an excluded folder inside a build folder, a worktree or a scratchpad keeps that whole item. A worktree or build folder of an excluded project counts wherever it is, and so does a scratch folder whose name could belong to an excluded folder. A stored "Never touch" list holding a row that is not a full path after `~` is opened (or over 50 rows) reaches the scanner as `/`, which excludes everything (see Settings), so a damaged list never excludes less than meant. Inside the scanner, an entry that is not an absolute path (after `~`) also excludes everything;
2. a link, or reached through one: its real path differs from its path. A build folder that is a symlink is listed as `never`; a scratchpad that is a symlink is skipped;
3. outside `DiskScope`;
4. on another volume: not a local mount, or a different device than what it is in (the checkout for a build folder, the scratch root for a scratchpad, the app's data folder for an app worktree). A worktree the user made may be on any local disk;
5. not owned by the user.

A HEAD that is not a commit hash is never handed to git: it is in no branch.

A worktree merged into a local branch whose commits are not on the remote is `needsReview`, not `never`: the commits stay in the local branch, so removing the worktree loses nothing, but it is the user's call.

Scratchpads:

- **The name.** Claude Code names a scratch folder after the session's folder with every UTF-16 unit that is not an ASCII letter or digit replaced by `-`, and cuts a name over 200 units and adds a hash (`LeftoverScanner.escaped`, checked against Claude Code 2.1.332). The name cannot be turned back into a path, so "known" needs an exact match, and a cut name is never known (nor is the uncut name of a path that long). The name is lossy: `my_app` and `my-app` share one, so a scratch folder "of a known folder" may belong to a folder whose path differs only in such characters. An excluded folder with a long path keeps the scratch folder whose cut name starts as its own does.
- **Live.** A live session holds its project's scratchpads back by the exact name or, for a long path, by how the name starts (`LeftoverScanner.names`). Live folders are compared both as given and resolved.
- **A week old.** `LeftoverScanner.age` (`Sources/MCHost/Housekeeping/ScratchAge.swift`) walks the whole folder, links not followed, for the newest modification time. It reads as "not quiet" when the walk does not cover everything: deeper than 16 levels, more than 50 000 entries, past the scan's deadline, anything unreadable, an error from the walk, or a volume mounted inside (it is not entered, so what it holds has no date). Only a scratchpad that is in bounds is walked.

On the wire, `HousekeepingItem.cleanupClass` carries the class as text (absent from older hosts; shown only). `isSafe` is true for every class but `never`, and `isAutomatic` is `CleanupClass.isAutomatic`: every class but `needsReview` and `never`. `Leftover.cleanupClass` reads it back and answers `never` for a missing or unknown one.

**Clean** (`LeftoverScanner.isClean`) means all of:

- `git status --porcelain --untracked-files=all` prints nothing. Every git the host runs overrides what could hide work from it (`GitHardening.overrides`: `status.showUntrackedFiles=all`, `core.untrackedCache=false`, `core.trustctime=true`, `core.checkStat=default`), whatever the repository's or the user's config says;
- no file is marked assume-unchanged or skip-worktree: edits in such a file show in no status. `HiddenChangeScan` (`Sources/MCHost/Housekeeping/HiddenChangeScan.swift`) runs the hardened, sandboxed `git ls-files -v -z` that `HardenedGit.invocation` prepares (through `GitRunner.hidesNothing`) and reads it as a stream, so a repository of any size is checked (git is started with `Spawn.process` on a thread of its own, as the leader of its own process group, with the host's environment; stderr is read and dropped; the 60 s deadline fires on its own serial queue, `scanDeadlines`; the group is signalled only until git is seen to exit, before git is collected, through `GroupKiller` in `Sources/MCHost/Doctor/HookProcess.swift`, so no signal reaches a process that reused the id): one 64 KiB chunk is held at a time, and each is released before the next is read. It looks only at the first byte of each NUL-terminated record: `S` or any byte outside `A`…`Z` is a hit, and git is killed at the first one;
- git answered both. The listing counts as clean only when it ended without a hit and git exited with 0. A timeout (60 s), a read that fails, more than 256 MiB of output, or a git that cannot be started reads as not clean.

`isClean` is asked last of a worktree's facts, so the least time passes between that answer and a removal. Git compares change times by the second: an edit made in the same second as the last index refresh, with its size and modification time kept, is not seen.

The engine builds the scanner from what it knows at that moment (`HostEngine.currentScanner`): where every stored session works, the registry's ended worktrees (`appWorktrees`), its other worktrees (`openWorktrees`: the app's, `never`, "its session has not ended") and the stored session ids. When the store cannot be read, the scanner is told the sessions are unknown (`sessionsKnown`), and every item is `never` ("the sessions could not be read"). Exclusions are not passed yet (a later task adds the setting).

`OwnedCaches` (`Sources/MCHost/Housekeeping/OwnedCaches.swift`) is the table of app caches: kinds of `<app data>/<folder>/<session id>` folders that the app remakes. **The table is empty.** Nothing under the host's data folder qualifies today: a session's attachments are removed by `AttachmentService.sweep`, and no session has a settings file any more (the old ones go at start, `HostPaths.removeOldEngineFiles`). The mechanism is in place and tested with a fixture kind: `LeftoverScanner.caches()` turns entries into leftovers of no stored session, found only on an automatic run and only when the session ids are known; they are never in a report.

`OwnedCaches.brokerJournals(_:)` (`Sources/MCHost/Housekeeping/BrokerJournals.swift`) lists what brokers that certainly ended left in the brokers' folder (`BrokerPaths.agents`, `<app data>/agents`): a session's folder (its journal and `meta.json`) and its socket (`<12 hex>.sock`). It judges by a `JournalFacts`: the folder, the stored session ids (lower case), the time, when the store's file was made, and the scan's deadline. `LeftoverScanner.caches()` adds the entries to the cache entries, with class `brokerJournal` (`OwnedCaches.Entry.cleanupClass`) and the brokers' folder as the root they are deleted inside. The engine reads the store file's birth time (`OwnedCaches.birthTime` of `HostPaths.database`) into `LeftoverScanner.storeCreatedAt` (`HostEngine.currentScanner`).

A session folder is listed (`OwnedCaches.journal(named:_:)`) only when every check holds. Whatever cannot be established keeps it:

- the brokers' folder is a private directory of this user and not a link (`SystemJournalFiles.isPrivateDirectory`);
- the entry is named like a session id (`BrokerPaths.isSessionId`) and is not a stored session, compared in any case;
- its `meta.json` reads (`BrokerMeta.read`: the folder is private and not a link, the file is about that same session and valid);
- no process holds its `broker.lock` (`BrokerScanner.isLocked`, which counts a lock it cannot try as held);
- the broker that `meta.json` names is certainly gone, and so is its agent (`OwnedCaches.isCertainlyGone`: `kill(pid, 0)` says `ESRCH`, or the process with that pid has a readable start time that differs from the recorded one; a process that is there with an unreadable start time, or an identity recorded without a start time, is not gone);
- a `meta.json` without an agent (written before the agent started) counts only when the broker recorded an exit: `final`, or an exit in the journal (`JournalReader.read`);
- the folder was made at or after the store's file. A store made again (and empty) does not make the journals of older sessions look removed. When the store file's birth time cannot be read, no journal is listed;
- nothing in it changed for a week (`OwnedCaches.journalQuiet`, by the walk `LeftoverScanner.age`, bounded by the scan's deadline).

A socket is listed when it is a socket file of this user, unchanged for a week, and either every session folder it belongs to (`OwnedCaches.socketName(of:)`) is listed, or neither a folder nor a stored session belongs to it, its path's lock is free (`SocketPathLock.isFree`), and connecting is refused (`OwnedCaches.nobodyListens`: only `ECONNREFUSED` counts). The lock is asked first because a live broker whose listen backlog is full also refuses a connect with `ECONNREFUSED`; a broker holds its path's lock for as long as it listens.

At most `BrokerScanner.maxFolders` names are looked at, and `OwnedCaches.maxEntries` of each kind listed. Dot-files are dropped before that cut (`OwnedCaches.judged`): they sort first, and many of them would otherwise crowd out every journal and socket.

**Socket path locks.** A broker holds `agents/.<12 hex>.sock.lock` from before it binds until its socket is gone (`SocketPathLock`, `Sources/MCHost/Broker/SocketPathLock.swift`). Each look at the folder removes the lock files that nothing uses, at most `BrokerScanner.maxFolders` of them (`SocketPathLock.removeUnused`). A lock file goes only while housekeeping holds its lock itself, no socket is at its path, and the path still names the file it locked. A lock that a broker holds stays, and so does anything that is not a regular file of this user. A socket's lock file goes with the socket, while `SafeRemover.removeSocket` still holds it (`SocketPathLock.removeFileIfUnused`); a removal that fails also removes a lock file when no socket is at its path, so the claim leaves none behind. Lock files are not listed and never logged. Like the other caches, these are found only on an automatic run and never shown in a report. At removal, `LeftoverScanner.cache(at:)` judges the one path again on its own (`OwnedCaches.brokerJournal(at:_:)`), with the facts as they are then. A folder goes through `SafeRemover.removeTree`. A socket goes through `SafeRemover.removeSocket`: a socket of this user, still the same device and inode, directly in the real path of the brokers' folder, unlinked relative to that folder without following a link, and only while removal holds the socket's path lock (tried 5 times, `SafeRemover.socketLockAttempts`; a lock held elsewhere fails with `EBUSY` and the socket stays). A broker that started after the scan holds that lock, and its new socket has another inode, so it is never removed. A folder sorts before its socket, so the socket is judged again after its folder went, as one with no folder.

### Schedule

`HousekeepingSchedule` (`Sources/MCHost/Housekeeping/HousekeepingSchedule.swift`) decides when an automatic run happens. It is pure: `decide(at:_:lowDiskBytes:)` is given the time and the Studio's `Conditions` and answers `.wait(until:)` or `.run(Mode)`. The engine asks it on its tick (see Scheduled runs).

| Trigger | Due |
|---|---|
| App start | 10 minutes after (`Settings.startDelay`) |
| Regular | every 6 hours (`Settings.interval`, kept within 1–24 hours; the engine passes `HousekeepingConfig.intervalHours`) |
| A session ended | 5 minutes after `sessionsChanged(from:to:at:)` saw a smaller count (`Settings.afterSession`); a larger count changes nothing |
| Low disk | at once when free space is under the threshold the engine passes: `HousekeepingConfig.lowDiskBytes(totalBytes:)`, which is `lowDiskGB` × 10^9 bytes when set, otherwise `lowDiskThreshold(totalBytes:)`, the larger of 10 GB and 5% of the volume |

| Mode | When |
|---|---|
| `normal` | due, and quiet: no session working, 1-minute load per core under 0.7, thermal state calm |
| `background` | due for 12 hours (`Settings.longestWait`) without a quiet moment |
| `lowDisk` | free space under the threshold; does not wait for quiet, and not within an hour of the last run's end |

A due run that is not quiet asks again in 5 minutes (`Settings.recheck`, never under a minute; nor is `longestWait`). A delay that is negative, not a number or over a week is replaced by its standard value. After `.run`, nothing else starts until `finished(at:)`; a session that ended during the run makes the next one due 5 minutes after it.

### Settings

`HousekeepingConfig` (`Sources/MCHost/Housekeeping/HousekeepingConfig.swift`) is stored as `HostConfig.housekeeping` in `config.json`. The engine reads `HostConfig.effectiveHousekeeping`: the stored value with every field put back in range, or `HousekeepingConfig.standard` when the file has none. So housekeeping is **on by default**, and a stored `cleansAutomatically: false` stays off.

| Field | Standard | Kept within | Used by |
|---|---|---|---|
| `cleansAutomatically` | `true` | | `runHousekeeping`: removes the automatic classes, or only scans |
| `intervalHours` | 6 | 1–24 (`intervalHoursRange`) | the schedule's `Settings.interval` |
| `lowDiskGB` | `nil` (automatic) | 1–1000 (`lowDiskGBRange`) | `lowDiskBytes(totalBytes:)`, passed to `decide(at:_:lowDiskBytes:)` |
| `scratchpadDays` | 7 | 1–90 (`daysRange`) | `LeftoverScanner.scratchpadDays` → `CleanupClass.scratchpad(..., days:)` |
| `buildFolderDays` | 7 | 1–90 | `LeftoverScanner.buildFolderDays` → `CleanupClass.buildFolder(..., days:)` (an app worktree's build folder stays at a day) |
| `exclusions` | `[]` | at most 50 (`maxExclusions`) | `LeftoverScanner.excluded` |
| `buildFolderProjects` | `[]` | at most 50 | `LeftoverScanner.buildFolderProjects`: checkouts under these may lose build folders by themselves without a recent session |

- **Ranges.** `init` and decoding move a number out of range to the nearest end. A field missing from an older file gets its standard value; a field of the wrong type fails the whole config load. `problem` names an out-of-range value for Settings, which disables Save; Settings' steppers keep values in range anyway.
- **Folder rows** (`Sources/MCHost/Housekeeping/HousekeepingRows.swift`). `HousekeepingRows.isRow` accepts a row only when it starts with `/`, has no `.` or `..` component and no control character, and is at most 1,024 bytes. **Reading a file** opens `~` and `~/…` into the home folder (`HousekeepingConfig.homeKey` in the decoder's `userInfo`, else the process's home) and drops duplicates (`HousekeepingRows.read`). Any other invalid row, and rows past the 50th, are kept as stored and never dropped silently: `HousekeepingConfig.damage` names the first. The failure is scoped to housekeeping. The config loads and the host starts; sessions, the link and everything else run as usual. The settings in force (`HostConfig.effectiveHousekeeping` → `inForce`) then have `cleansAutomatically` off, and a damaged `exclusions` list becomes `["/"]`, so scans still run and report but nothing is removed, not even by `cleanUpLeftovers`. A damaged `buildFolderProjects` list only loses its invalid rows. Settings shows the row (`HostSettings.invalidFile(_:)`, on the card), and the draft holds the stored rows, so Save stays disabled until the row is removed. `init` (code) drops invalid rows. A field of the wrong type still fails the whole load (`HostSettings.unreadableFile`). Settings refuses such a row where it is typed (`exclusionProblem`: "Type a folder first." or "A folder here is a full path that starts with “/”.").
- **Exclusions against the scope.** Each scan builds the scanner with `within(_:)`. A row is first tidied (doubled and trailing slashes dropped). It is kept when, as written or by its real path (`DiskScope.canonical`), it is inside or holds one of the scope's roots (home, scratch root, app data, projects), or is `/`. A row that cannot lead into the scope, such as `/etc`, is dropped for that scan. A row whose folder does not exist yet is kept, so it holds the moment the folder is made.
- **Mount rule.** A row on a mounted disk (`/Volumes/<name>/…` or `/Network/…`) is never resolved, because this runs on the engine and a disk may not answer. It is kept whenever a scope root lies on the same mount (`/Volumes/<name>`, or anywhere under `/Network`), compared without regard to case. A `/Volumes` entry that is a link (the startup disk's name links to `/`) is followed by reading the `/Volumes` listing's entry types and the link itself (`HousekeepingRows.aliasTarget`), never the mounted disk; the row is then compared again from the link's target. Keeping is the safe direction for an exclusion.
- **Where exclusions apply.** Every scan: scheduled runs, `cleanUpLeftovers` (the user's click) and the supervisor's tools.
- **Checkouts Octopod worked in.** On every tick the engine notes the real path of each stored session's checkout (`HostEngine.noteCheckouts`, `checkoutRoot(of:)`) in `housekeeping-checkouts.json` in the app's data folder (`SessionCheckouts`, `Sources/MCHost/Housekeeping/SessionCheckouts.swift`: mode 600, read without following a link and only when it is the user's regular file, at most 512 entries, entries older than 90 days or in the future dropped, written only for a new checkout or one last seen over an hour ago). A file that cannot be read reads as empty and one that cannot be written is said in the host's log: build folders then wait for the click. `buildFolderProjects` rows match a checkout under them as written (tidied) or by their real path; a row on a mounted disk only as written.
- **Notes.** The scratchpad notes name the age: "used in the last week" at 7 days, "… day" at 1, "… N days" otherwise (`CleanupClass.recentScratchNote(days:)`).
- **Applying.** `HostEngine.reconfigure` copies `housekeeping` into the running config. The next tick (`followIntervalSetting`) sees a changed `intervalHours` and calls `HousekeepingSchedule.changeInterval(to:at:)`: the next regular run is one new interval from that tick, unless the first run or a run for a session that ended was due sooner. A run in progress, a run queued for after it and the low-disk pause are kept; a run in progress ends with the new interval. The other fields take effect on the next scan.
- **Settings UI.** `HostSettingsDraft.housekeeping` (`Sources/MCUI/App/HostSettings.swift`) holds the card's values; `applied(to:)` writes the whole `HousekeepingConfig` once it differs from `standard` or one was stored before, so an untouched file stays as it was. `addRow(_:to:)` and `removeRow(_:from:)` edit either list; `exclusionPath` turns a picked folder into its absolute path. The card is `HousekeepingSettingsCard` (`Sources/MCUI/Views/SettingsHousekeeping.swift`), shown by `ProjectSettingsPage`. Its "Low disk below" stepper goes from **Automatic** (0) in steps that land on multiples of 5 GB from any stored value (`lowDiskStepped`), up to the disk's size from the last scan (`HousekeepingStore.volumeTotalBytes`) and at most 1000 GB (`lowDiskCap`).

### Where it may look

`DiskScope` (`Sources/MCHost/Housekeeping/DiskScope.swift`) lists the folders housekeeping may look at. They are the only ones it may remove anything from:

- the user's home folders, with hidden ones only when listed: `.cache`, `.npm`, `.claude`, `.codex`;
- `~/Library/Caches` and `~/Library/Developer`;
- the registered projects;
- Claude Code's scratch folder;
- the app's own folder.

A path counts by where it really is. Symlinks are resolved first. `DiskMeter` measures folders without following symlinks or leaving the volume, until a deadline.

### Scheduled runs

`HostEngine.housekeepIfDue()` (`Sources/MCHost/Housekeeping/HostEngine+Housekeeping.swift`) is called on every engine tick. It never waits for a run.

- It reads the stored sessions. When the store cannot be read, nothing happens on that tick.
- It tells the schedule how many sessions ended since the last tick, by comparing the sets of session ids (`sessionsChanged`). A session that ends while another starts still counts.
- It asks the schedule when the schedule said to (`.wait(until:)`), but at least once a minute, because free space is only seen by asking (`HostEngine.nextCheck`); and on the tick that saw a session end. A time that is not ahead reads as a minute from now, so the tick never asks on every pass. The `Conditions` come from the stored sessions (any `working`), `LoadProbe` (`Sources/MCHost/Housekeeping/LoadProbe.swift`: 1-minute load per core, thermal state; an unknown load reads as busy) and `DiskMeter.volume`.
- On `.run` it starts the run as a task of its own (`HousekeepingState.running`) at `.utility` priority (`.background` for that mode), and returns. While that run goes on, the schedule answers "wait", so no second run starts. `configureHousekeeping` keeps the schedule of a run in progress.
- The run scans. With `HousekeepingConfig.cleansAutomatically` on it then removes every item whose class is automatic. With it off it only scans. It is on unless the user turns it off in Settings (`HostConfig.effectiveHousekeeping`).
- The run ends with `finished(at:)`.
- A run that removed something scans again and broadcasts one `housekeepingResult`. A run that removed nothing broadcasts none, and does not replace `HousekeepingReport.lastCleanup`.

### Removal

`HostEngine.cleanUp` serves both a client's `cleanUpLeftovers` (the named items) and a scheduled run. It scans, then hands each chosen item to `LeftoverCleaner` (`Sources/MCHost/Housekeeping/LeftoverCleaner.swift`).

**What is chosen** (`HostEngine.inOrder`). An item that lies inside another chosen item is dropped: git takes a worktree whole, and deleting a build folder in it first would change the worktree's date and make it fail its own check. Its size is counted once, in the item that holds it. Items go in this order: Trash, permanent, git.

**The log comes first.** Before anything is removed, the engine proves that `CleanupLog` can be written (an append of nothing). If it cannot, nothing is removed: a scheduled run has only scanned, and a click gets each item back with "the cleanup log cannot be written". Each removal is appended to the log as it completes. If an append fails, that removal is the last of the run, and the host's log names it: its class, its outcome, a short hash of its path (`HousekeepingWire.pathHash`) and the path. The host's log keeps paths readable (see [resilience.md](resilience.md#logging)).

**Classified again.** `LeftoverCleaner.remove` trusts nothing from the scan. For each item, at its turn:

1. It asks the engine for a scanner over the facts as they are now (`HostEngine.currentScanner`).
2. `LeftoverScanner.current(_:)` classifies that one item again from disk and git, looking only at that path. Its project must be one the host scans; a worktree must be in git's list; a build folder must be at the top of the project's checkout or of one of its worktrees; a scratchpad must be `<scratch root>/<project>/<session>`.
3. The item is removed only when its class is the same as in the scan and is not `never`, and when what is at its path has the device and inode the scan saw (`Leftover.identity`, from `SafeRemover.identity(of:)`, `lstat`; a link has none).

A session that started between the scan and the removal therefore keeps its checkout, its project's build folder and its scratchpads. When the store cannot be read at that moment, the item is left.

**By class** (`LeftoverCleaner.method`):

| `CleanupClass.removal` | How |
|---|---|
| `git` | `git worktree remove`, then `git branch -d`, through `GitRunner` (so sandboxed, with `GitHardening`'s overrides, also for the status git runs inside the worktree); never the forcing forms. A refusal leaves the worktree and is reported. `WorktreeRegistry` then forgets the record of the worktree that was removed |
| `trash` | the identity is checked once more, then `FileManager.trashItem(at:resultingItemURL:)`; the resulting URL is kept as the record's `trashPath` |
| `permanent` | `SafeRemover.removeTree` (`SafeRemover.removeSocket` for a broker's socket), inside the class's root (`LeftoverCleaner.root`): the app's `worktrees` folder for `appBuildFolder`, the kind's own folder for `appCache`, the brokers' folder for `brokerJournal`. A folder anywhere else is refused, even if a classifier wrongly called it the app's |

A `needsReview` item, which only a click removes, goes through git when it is a worktree and to the Trash otherwise.

**`SafeRemover`** (`Sources/MCHost/Housekeeping/SafeRemover.swift`) is the only code that deletes a folder for good. `removeTree(at:expected:inside:)`:

- refuses (`outside`) a path that is not absolute and plain (no `.`, `..` or empty component), or not strictly inside the real path of its root;
- opens the folder with `O_DIRECTORY | O_NOFOLLOW` and refuses (`changed`) when it is now a link, a file or gone, when its device and inode are not the ones classified, or when its real path (`F_GETPATH`) is not the path classified, which also covers a parent swapped for a link;
- removes what is in it relative to open descriptors (`openat` with `O_NOFOLLOW`, `unlinkat`), so a name swapped during the walk leads nowhere else. It does not use `fts`, which walks by path;
- unlinks a link and never follows it; a hard-linked file loses only the name inside the tree;
- does not enter a folder on another device (a volume mounted inside): the walk stops with `EXDEV`;
- gives the user's own rights back to a folder in the tree that the user owns but may not read or change, as a read-only module cache needs. It does so on the open descriptor (`fchmod`), after the device check. Only a folder that cannot be opened at all is opened up by name first (`fchmodat` with `AT_SYMLINK_NOFOLLOW`), and only when it is on the tree's device. A folder outside the tree is never changed;
- goes at most 64 folders deep. One descriptor is open per level, and a process may hold 256 by default;
- stops at the first thing it cannot remove. What it removed before stays removed, and the failure is reported.

**The log.** `CleanupLog` (`Sources/MCHost/Housekeeping/CleanupLog.swift`) holds every removal, by a click or automatic, as a `CleanupRecord`: `id`, `at`, `path`, `bytes`, `cleanupClass`, `outcome` (`trashed`, `deleted`, `removedByGit`, `restored`), `trashPath`, `note`, `automatic`. The note is the item's note; for an app worktree it starts with "files git ignores in it are deleted with it" and names the branch that holds its commits.

- File: `cleanup-log.json` in the host folder, mode 600, written atomically, and only into a private folder of the user's (`HostPaths.secureDirectory`).
- Limits: 200 records, 30 days. Expired records are dropped when read and leave the file at the next write.
- Text limits: 1 024 bytes for a path, 400 for a note, 64 for a class. Longer text is cut when the record is written; the record is kept. A Trash path over the limit is left out, because a cut one would name something else.
- The file is opened with `O_NOFOLLOW` and read only when it is the user's own regular file of at most 4 MiB, which a full log of the longest records fits. A file that cannot be read reads as empty, and the host's log says so. A damaged file is moved to `cleanup-log.json.damaged` before the next write; a link, a folder or someone else's file there is never written over (the write fails).
- A stored record whose path is not absolute, or whose text is over the limits, is not read back.

A failure to remove is not a record: it is in `HousekeepingResult.failed` and in the host's log.

### Restoring and deleting from the log

`HostEngine.restoreCleanup(_:)` and `purgeCleanup(_:)` (`Sources/MCHost/Housekeeping/HostEngine+CleanupRestore.swift`) act on one record of the log, named by its `id`. The file work is in `TrashMove` (`Sources/MCHost/Housekeeping/TrashMove.swift`).

Both refuse, with an `error` and without changing anything:

- without a home folder: "housekeeping is not available";
- while another restore or deletion of the same record runs (`HousekeepingState.busyCleanups`): "that cleanup is already being changed";
- a record that is not in the log (or expired): "that cleanup is not in the log";
- a record whose `outcome` is not `trashed`, with no `trashPath`, or whose `trashPath` is not a plain path (`SafeRemover.isPlain`) directly inside `<home>/.Trash` (`HostEngine.nameInTrash`): "the log does not have it in the Trash". A Trash on another volume (`.Trashes`) is refused the same way;
- a record without `trashIdentity` (an older record or host): "the log does not say which folder it was: use the Trash in Finder";
- while another change works on the same name in the Trash (`HousekeepingState.busyTrashNames`; two records can name one folder): "that cleanup is already being changed";
- when the log cannot be written: "the cleanup log cannot be written: nothing is changed".

**Which folder.** When `HostEngine` logs a removal that went to the Trash, it stores the folder's device and inode as `CleanupRecord.trashIdentity` (`HostEngine.trashIdentity`, from `Leftover.identity`, which `LeftoverCleaner` checked just before the move). A move to the Trash on the same volume keeps both. `restorable` also needs it. Restore and deletion act only on a folder in the Trash that still has that identity: a folder that later took the same name ("node_modules", ".build", …) is refused with "another folder has that name in the Trash now: use the Trash in Finder". `CleanupLog.fitted` drops the identity with a Trash path too long to keep.

A restore also needs `restorable == true`, a class that goes to the Trash (`buildFolder`, `scratchpad`, `needsReview`: `HostEngine.restorableClasses`) and a plain `path` ("it cannot be put back from here: use the Trash in Finder"). It reads the sessions ("the sessions could not be read: nothing is put back") and refuses while a session's project path or checkout is the path, is inside it, or holds it ("a session works there: put it back when the session ends"). The comparison ignores case, as the Studio's disk usually does, so a near match refuses too.

`TrashMove.restore`:

1. opens the Trash with `O_NOFOLLOW` and checks that its real path (`F_GETPATH`) is `<home>/.Trash` itself, so no component is a link. Missing: "it is no longer in the Trash". A link or a mismatch: "what is in the Trash there is not the folder that went there";
2. looks at the item in the open Trash (`fstatat`, `AT_SYMLINK_NOFOLLOW`). It must be a folder of the user's with the record's identity. Missing: "it is no longer in the Trash"; a link, a file or someone else's: the same "not the folder" error; another identity: "another folder has that name in the Trash now";
3. opens the folder the item goes back into the same way; its real path must be exactly the one the record names. Missing, a link, or reached through a link: "the folder it came from is gone, or is a link now". The move then goes into that open folder: it follows the folder, not the path;
4. refuses when anything is at the path, a dangling link included: "something is already at that path";
5. moves the item with `renameatx_np(…, RENAME_EXCL)` between the two open folders. The system refuses the move when anything appeared at that name meanwhile (same error). Any other failure: "it could not be moved back (<reason>)".

`TrashMove.purge` checks the Trash and the item the same way, then deletes the folder through `SafeRemover.removeTree` with the Trash as its root and the record's identity, which `SafeRemover` checks again on the folder it opened. A folder that changed meanwhile reads as "another folder has that name in the Trash now". Any other failure: "it could not be deleted (<reason>)"; what was removed before the failure stays removed. The deletion runs off the engine (`Task.detached`).

After the change, `CleanupLog.replace` writes the record with `outcome` `restored` (or `deleted`), no `trashPath`, no `trashIdentity` and `restorable` false. A failure to write it is said in the host's log. Then a fresh scan (`scanLeftovers`) goes to every client; the answer itself is empty, so the requester gets the report once.

**What was put back stays.** `currentScanner` gives the scanner the paths of the log's `restored` records (`LeftoverScanner.restoredPaths`). An item at such a path that would be in an automatic class is `needsReview` instead, with the note "you put it back from the Trash: it is left for you to decide" (`LeftoverScanner.restoredNote`), so no scheduled run takes it again; the user's click still can. The rule lasts as long as the record, 30 days.

### What clients receive

- `HousekeepingReport.recentCleanups`: the newest 50 records of the log. `needsReviewBytes`: the size of every `needsReview` item found, listed or not. Both are absent from older hosts and read as empty and 0. `cleanupCount`: how many records the log holds, however many the report carries (`HousekeepingWire.fitted` keeps it); absent from older hosts, and read as absent when malformed.
- `HousekeepingResult.mode`: what started the clean-up, `scheduled`, `lowDisk` or `click` (`HousekeepingSchedule.Mode.lowDisk` is `lowDisk`; `normal` and `background` are `scheduled`); a newer mode reads as `unknown`. `classCounts`: how many items of each `CleanupClass` (by raw value) were removed, over every item, listed or not (`HousekeepingWire.result`, from the classes `HostEngine.summary` collects). Both are absent from older hosts and read as nil, and a malformed one reads as nil without losing the result.
- `CleanupRecord.restorable`: the host sets it when it logs a removal (`outcome == .trashed` with a Trash path); `CleanupLog.fitted` keeps it true only while the path and Trash path are whole. `CleanupRecord.mergedInto`: for `removedByGit`, the branch that holds the worktree's commits (`Leftover.mergedInto`, from the scan); a name over 256 bytes (`CleanupLog.maxBranchBytes`) is dropped, never cut. Both are stored in the log and absent from older hosts.
- A log record's path over 1 024 bytes is cut keeping its last component (`HousekeepingWire.cutKeepingLeaf`): `<start>…/<leaf>`.
- `CleanupRecord.displayPath`: the record's path with the host's home shortened to `~` (`CleanupRecord.shown(home:)`, only that folder, not one that starts alike). `scanLeftovers` sets it on the records a report carries; the log file never stores it. Absent from older hosts.
- `HousekeepingResult.trashedBytes`: the part of `freedBytes` that went to the Trash, which frees nothing until the Trash is emptied. 0 from older hosts.
- `HousekeepingResult.cleanedCount` and `failedCount`: how many items were removed and left. `cleaned` and `failed` list at most 100 each. From an older host the counts are the lists' lengths; a count is never read as less than its list.
- `CleanupRecord.Outcome` reads an outcome it does not know as `unknown`.

**What the client shows** (`Sources/MCUI/Model/Dashboard/RecentCleanupsModels.swift`, `Sources/MCUI/Views/Dashboard/RecentCleanupsView.swift`):

- `HousekeepingCardModel` builds `RecentCleanupsModel` from at most 200 records of a report (`RecentCleanupsModel.maxRecords`): `allRows`, `rows` (the first 8, `shownRows`), `total` and a `WorthALookModel` when `needsReviewBytes` is over 0. Each report replaces it, so there is one "Worth a look" entry at most; it shows how long ago its scan was (`day`).
- `total` is the host's `cleanupCount` only when the report is complete and the count lies between the rows received and 200; otherwise nil. `more(shown:)` says "and N more in the last 30 days" from `total`, or "and at least N more" from the rows received. `emptyNote` says "Nothing was removed in the last 30 days." only when `total` is 0, else "The Studio sent no recent cleanups."
- `CleanupRowModel` has `title`, `detail` (class and who removed it), `size`, `outcomeLabel`, `canRestore`, `canDelete` and `hint`. `title` is `displayPath` only when it is "~" followed by the end of `path` (it can shorten the path, never rename it), else `path`, through `CardText.plain` with `AppModel.Limits.path`; the client never works out the Studio's home itself.
- `outcomeLabel`: "Moved to the Trash on the Studio"; for `deleted`, "Deleted (can be rebuilt)" for `appBuildFolder` and `appCache` and "Deleted for good" for any other class (`brokerJournal` included); for `removedByGit`, "Worktree removed · its commits are in <mergedInto>", or "another branch" without the field.
- `canDelete` is true only for `trashed`, with a Trash class (`buildFolder`, `scratchpad`, `needsReview`: `CleanupClassName.trashClasses`), an absolute `trashPath` and a `trashIdentity`. `canRestore` also needs `restorable == true` and an absolute path. Any `trashed` row of a Trash class that cannot be restored says "Restore it from the Trash in Finder" (`hint`, on a line of its own); without a `trashIdentity` it has no button at all.
- **Buttons** (`CleanupRowActions`): Restore when `canRestore`, and "Delete for good…" when `canDelete`. Restore calls `AppModel.restoreCleanup(_:)`, which sends `restoreCleanup(id:)`. "Delete for good…" calls `beginPurge(_:)`, which opens an inline confirmation (`HousekeepingStore.confirmingPurge`); its "Delete for good" calls `confirmPurge()`, which signs and sends `purgeCleanup(id:proof:)` (`sendProven`; a declined prompt sends nothing and frees the row), and Cancel calls `cancelPurge()`. Each sends only while connected, for a row of the current report that allows it, and only once: the id goes into `HousekeepingStore.changing`, and the row shows "Working on it on the Studio…" until the next report, which empties the set. A report closes a confirmation whose row no longer allows deletion. A dropped link empties both. An error from the host is a toast, and `applyLegacyError` calls `housekeepingRequestFailed()`, which empties `changing`, so the row's buttons come back.
- Class names (`CleanupClassName`): `brokerJournal` reads "old session log"; a class this version does not know reads as "item".
- The card draws `rows`; Settings › Projects draws `allRows` (`RecentCleanupsSettingsCard`, after the Housekeeping card in `ProjectSettingsPage`, `Sources/MCUI/Views/SettingsHostPages.swift`).

**The summary** (`HousekeepingSummary`). `summary(_:)` is nil when `cleanedCount` is 0. Otherwise it reads "Freed <freedBytes>: <counts by class>", or "Removed …" when `trashedBytes` is over 0. In parentheses it adds "<failedCount> left alone" and, on any run but a low-disk one, "<trashedBytes> in the Trash on the Studio". Counts over 99,999 read "over 99,999" (`HousekeepingSummary.number`). The classes are the host's `classCounts`, used only when every count is positive, there are at most 64 classes and they add up exactly to `cleanedCount`; otherwise (an older host included) it says the total only: "Freed 1.2 GB: 3 items". When `mode` is `lowDisk` and `trashedBytes` is over 0 it adds ". <trashedBytes> is in the Trash until you empty it." instead. `sentence(_:)` is the summary with a full stop; `toast(_:)` is the sentence, or `HousekeepingCardModel.describe` when nothing was removed. `AppModel.applyHousekeeping` shows it as a toast (an error only when nothing was removed and something was left). `NotificationRouter.postAutomaticCleanup` posts it only for an automatic result with a summary, as a passive notification: `interruptionLevel = .passive`, no sound, no category.

**Always one wire line.** A folder name can be long and made of characters JSON writes as six bytes each. `HousekeepingWire` (`Sources/MCHost/Housekeeping/HousekeepingWire.swift`) keeps what is sent under the 1 MiB line (`LineCodec.maxLineBytes`):

- an item whose path is over 1 024 bytes is sent with a cut path (`HousekeepingWire.cutPath`): `…<12 hex digits of the SHA-256 of the whole path> <the start of the path>…`. It starts with "…", so it equals no real path, and two long paths that start alike differ by the hash. Its `id` is built from it, so it names no leftover and a click cannot pick it. It is sent as not safe; `isAutomatic` stays what it is, and the note says "its path is too long to pick here; an automatic run may still remove it" or, when it is not automatic, "its path is too long to act on from here". The host's own runs use the whole path;
- a result's cleaned paths are cut to 256 bytes and its "path: why not" lines to 384;
- the host measures the report's wire line, encoded as the wire encodes it (`LineCodec`, envelope included), and cuts it down until it is at most 512 KiB: first the log's records, then the items, halved each time. A report that lost anything has `isComplete` false.

### The supervisor's view

The supervisor's housekeeping tools read the same scan and may propose a clean-up. The user confirms it, and the host checks every item again. See [supervisor.md](supervisor.md#housekeeping-tools).

## Project sources and projects

Projects come from the configured sources (`HostConfig.projectRoots`, `projectSourceDetails`).

- `ProjectScanner` (`Sources/MCHost/Sessions/ProjectScanner.swift`) lists the projects. A session can only start in a scanned project, matched exactly.
- `ProjectSourceGuard` (`Sources/MCHost/Sessions/ProjectSourceGuard.swift`) checks every change to the sources.
- `HostEngine+ProjectSources.swift` serves `listProjectSources`, `previewProjectSource`, `browseDirectory`, `addProjectSource` and `removeProjectSource`. A change is written into `config.json`, read fresh so nothing else in it is lost, and announced to every client as `projectSources` and `projects`.
- From a laptop, adding or removing a source needs a presence proof.
- The client removes a source with Undo (`Sources/MCUI/Model/Project/AppModel+ProjectSources.swift`, `AppModel+Undo.swift`). After Touch ID, the source is hidden (`ProjectSourcesModel.hiddenPaths`) and the message is held by an Undo toast. It is sent when the toast goes: its model-owned deadline (8 s, paused while hovered, 30 s at most), closing it, another toast, or closing the window that shows it (`flushHeldAction(toastId:)`). Quitting: `AppDelegate.applicationShouldTerminate` (`Sources/Octopod/OctopodApp.swift`) answers `.terminateLater` and runs `AppShell.prepareToQuit`, which commits the held action and then `AppCoordinator.settle` waits, at most 2 s (`AppShell.quitFlushLimit`), until every queued message is written to the connection and the host has answered the removal (`AppModel.awaitsHostAnswer`: `ProjectSourcesModel.removalsInFlight` and `ProjectPageStore.dismissing` are empty). Only then does the app reach `willTerminate`, where `prepareForTermination` stops the host and the ssh master. A removal the host has not answered after 2 s may or may not have been applied. The wait ends at once when the coordinator is stopped (`unsent` is reset) or the model is not connected, since nothing can be written or answered then. Undo sends nothing. ⌘Z is the toast's Undo through one local key monitor (`Sources/MCUI/App/UndoKeyMonitor.swift`, installed by `AppShell` through `AppEnvironment.installUndoKey`, and removed through `removeUndoKey` in `prepareForTermination`; the default environment installs nothing). It decides when the key is pressed (`AppModel.shouldHandleUndoKey`): ⌘Z with no other modifier, matched by the Z key position (`kVK_ANSI_Z`) or by the character, so non-Latin layouts and Caps Lock work; a toast with Undo; no tracked field; not the New session panel; and the key window's first responder is not an `NSText`, not a text input client with marked text (an input method composing, e.g. in the live terminal), and not inside a `WKWebView` (`responderTakesText`). Any other ⌘Z passes on untouched to the field or the Edit menu. If the connection is gone after Touch ID or when the toast goes, or the write throws (`AppModel.sendFailed`), the source comes back with the offline message. A host `error` while a removal is in flight (`removalsInFlight`) puts the source back with the error, which still shows as a toast; a `projectSources` list without the source clears it from both sets (a list that still has it, sent for another reason, does not).
- Settings › Housekeeping holds the housekeeping settings (see Settings above) and says what each removal does: build folders and scratchpads go to the Trash (`LeftoverCleaner.moveToTrash`), worktrees are removed through git.

### Project logos

`HostEngine+Logos.swift`. A logo is set only by `setProjectLogo`, the user's click.

- It comes from an image inside the project's repository, or from bytes the user picked.
- `LogoFinder` (`Sources/MCHost/Logos/LogoFinder.swift`) searches the repository for candidates. It sets nothing.
- `LogoRasterizer` validates and rasterises the image before anything is stored.
- `ProjectLogoStore` keeps one PNG per project under `logos/` in the host folder. `ProjectInfo.logoHash` tells clients when to fetch it again.
