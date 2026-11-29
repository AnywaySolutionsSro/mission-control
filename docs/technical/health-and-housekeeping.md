# Health, usage and housekeeping

The dashboard shows how the Studio is doing, how much of the agents' limits is used, and what AI work left on the disk.

| Area | Host code | Protocol types | Client code |
|---|---|---|---|
| Health | `Sources/MCHost/Health/` | `Sources/MCProtocol/Health.swift` | `Sources/MCUI/Model/Dashboard/` |
| Subscription usage | `Sources/MCHost/Engine/HostEngine+StatusLine.swift`, `Sources/MCHost/Health/CodexLimitsReader.swift` | `Sources/MCProtocol/SubscriptionUsage.swift` | `Sources/MCUI/Views/Dashboard/SidebarUsageMeter.swift` |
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

The probes are `/usr/bin/vm_stat`, `/usr/sbin/sysctl` (`hw.memsize`, `hw.ncpu`, `kern.boottime`, `kern.memorystatus_vm_pressure_level`), `/bin/ps`, the app's tmux server, `ProcessInfo.thermalState` and the free space of the volume that holds the home folder.

`StudioHealth` carries:

| Field | Meaning |
|---|---|
| `sampledAt` | When the sample was taken |
| `cpuPercent` | CPU in use |
| `memoryUsedBytes`, `memoryTotalBytes`, `memoryPressure` | Memory, and the kernel's pressure level |
| `diskFreeBytes`, `diskTotalBytes` | The home folder's volume |
| `thermal` | `ThermalLevel` |
| `uptimeSeconds` | Since boot |
| `tmuxSessionCount` | Sessions on the app's tmux server |
| `sessions` | One `SessionLoad` per session |
| `codex` | `CodexLimits`, see below |

- `SessionLoad` adds up what a session's pane process and everything under it uses: `cpuPercent`, `rssBytes`, `processCount`, `elapsedSeconds`. `ProcessLoadTree` builds the tree, with at most 2 048 processes per session.
- `HealthParsers` reads the probes' text. Each parser reads at most 20 000 lines, skips what it does not understand and never fails.
- `HealthBounds` clamps every number that crosses the wire, so a broken peer cannot make the dashboard draw nonsense. A sample holds at most 64 sessions.

## Subscription usage

### Claude

Claude Code's status line reports the subscription's limits. `mc-hook statusline` relays them (`StatusLine`, `Sources/MCHookKit/StatusLine.swift`).

- `HostEngine.statusLine` (`Sources/MCHost/Engine/HostEngine+StatusLine.swift`) stores the model, context used and cost per session, and the limits for the whole host.
- The limits travel as `HostEvent.usage(SubscriptionUsage)`: `fiveHourPercent`, `fiveHourResetsAt`, `sevenDayPercent`, `sevenDayResetsAt`, `observedAt`. Every limit is optional.
- The status line runs on every change and every 30 s (`WorkerSettings.statusLineRefreshSeconds`). Only real changes are stored and broadcast.
- A new subscriber gets the latest `usage` right after its snapshot.

`SessionInfo.costUSD` is a list-price estimate. On a subscription it is not a bill.

This source belongs to the tmux engine. See [session-engine-tmux.md](session-engine-tmux.md).

### Codex

`CodexLimitsReader` (`Sources/MCHost/Health/CodexLimitsReader.swift`) reads Codex's plan limits passively.

- It reads the newest rollout's last `token_count` event under `~/.codex/sessions/YYYY/MM/DD/`.
- It reads only rollouts, never Codex's login.
- The walk is bounded: 4 day folders, 512 files per folder, the last 256 KiB of a file.
- The result is `CodexLimits` in the health sample: `primary` and `secondary` `UsageWindow`s and `planType`.

A `UsageWindow` older than 15 minutes counts as stale (`UsageWindow.staleAfter`).

## Housekeeping

The host looks for what AI work left on the Studio's disk. The scan is local. It uses no model and costs nothing. Code: `Sources/MCHost/Housekeeping/HostEngine+Housekeeping.swift`.

### Requests

| Request | Answer |
|---|---|
| `scanLeftovers` | `housekeeping(HousekeepingReport)` to every client |
| `cleanUpLeftovers(ids:)` | `housekeepingResult(HousekeepingResult)`, then `housekeeping` |

A scan also runs once a day (`HostEngine.housekeepingInterval`). The first scheduled scan waits 10 minutes after the host started (`housekeepingStartDelay`).

### What is found

`LeftoverScanner` (`Sources/MCHost/Housekeeping/LeftoverScanner.swift`) finds three kinds of `HousekeepingItem`:

| Kind | What |
|---|---|
| `worktree` | A git worktree of a registered project |
| `buildFolder` | `.build`, `build`, `DerivedData`, `node_modules`, `dist`, `.next`, `target`, `.venv` |
| `scratchpad` | A Claude Code session scratchpad |

A `HousekeepingReport` holds at most 200 items. It also carries `totals`: folders whose size is only reported, such as transcripts and the app's own data. Those are never cleaned.

### Classes

The host decides. A model never does, and a client never does. `LeftoverScanner` gathers facts; `CleanupClass` (`Sources/MCHost/Housekeeping/CleanupClass.swift`) puts each item in one class with pure functions over those facts (`CleanupClass.worktree(_:)` over `WorktreeFacts`, `buildFolder(...)`, `scratchpad(...)`). Every fact has to hold; a fact git could not give is passed as the unsafe value.

| Class | An item is in it only when all of this holds | Removed how (`CleanupClass.removal`) |
|---|---|---|
| `appWorktree` | a worktree in `WorktreeRegistry` whose session ended, really under the app's `worktrees` folder; not locked; no session uses it; quiet for a day; `git status --porcelain` empty and no index entry marked assume-unchanged or skip-worktree (`GitRunner.hidesNothing`); its HEAD is contained in another local branch **and**, when the repository has a remote, in a remote-tracking branch | `git`: `git worktree remove`, then `git branch -d`, never the forcing forms. Files git ignores in the worktree are deleted with it; the item's note starts by saying so (`CleanupClass.appWorktreeLoss`) |
| `appBuildFolder` | one of `LeftoverScanner.buildFolders` at the top of an app worktree; git ignores it; no session works in that checkout; quiet for a day | `permanent` |
| `buildFolder` | the same in a project's own checkout or a worktree the user made; the checkout quiet for 7 days | `trash` |
| `scratchpad` | `<scratch root>/<project>/<session>`, the user's; `<project>` is exactly the name of a folder the host knows (a registered project, a session's folder, an app worktree); nothing anywhere in it changed for a week; no live session in its project | `trash` |
| `appCache` | a folder under the app's data folder that the app can recreate (found by a later task) | `permanent` |
| `brokerJournal` | the journal folder of a broker that has ended (found by a later task) | `permanent` |
| `needsReview` | safe by the rules, but not the app's to take: a clean, merged worktree the user made; a worktree merged locally whose commits are not on the remote; a build folder in a checkout used this week (this day, in an app worktree); a week-old scratchpad of a session the host did not run, such as `claude` in a terminal | never by itself: the user's click |
| `never` | uncommitted, untracked or unmerged work; a live session uses it; an app worktree whose session has not ended; locked; changed in the last day; out of bounds (below) | not removed |

Out of bounds (`LeftoverScanner.outOfBounds`) means, checked in this order:

1. under an exclusion (`LeftoverScanner.excluded`, the "never touch" folders), or holding one: an excluded folder inside a build folder, a worktree or a scratchpad keeps that whole item. A worktree or build folder of an excluded project counts wherever it is, and so does a scratch folder whose name could belong to an excluded folder. An entry that is not an absolute path (after `~`) excludes everything, so a broken list never excludes nothing;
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

The engine does not yet tell the scanner which worktrees are the app's or what is excluded, so today no worktree is `appWorktree` and nothing is excluded. `LeftoverCleaner` still sends every folder to the Trash; removal by class comes with the next housekeeping task.

### Schedule

`HousekeepingSchedule` (`Sources/MCHost/Housekeeping/HousekeepingSchedule.swift`) decides when an automatic run happens. It is pure: `decide(at:_:lowDiskBytes:)` is given the time and the Studio's `Conditions` and answers `.wait(until:)` or `.run(Mode)`. It is not wired into the engine yet: until then the scan below still runs once a day.

| Trigger | Due |
|---|---|
| App start | 10 minutes after (`Settings.startDelay`) |
| Regular | every 6 hours (`Settings.interval`, kept within 1–24 hours) |
| A session ended | 5 minutes after `sessionsChanged(from:to:at:)` saw a smaller count (`Settings.afterSession`); a larger count changes nothing |
| Low disk | at once when free space is under `lowDiskThreshold(totalBytes:)`: the larger of 10 GB and 5% of the volume |

| Mode | When |
|---|---|
| `normal` | due, and quiet: no session working, 1-minute load per core under 0.7, thermal state calm |
| `background` | due for 12 hours (`Settings.longestWait`) without a quiet moment |
| `lowDisk` | free space under the threshold; does not wait for quiet, and not within an hour of the last run's end |

A due run that is not quiet asks again in 5 minutes (`Settings.recheck`, never under a minute; nor is `longestWait`). A delay that is negative, not a number or over a week is replaced by its standard value. After `.run`, nothing else starts until `finished(at:)`; a session that ended during the run makes the next one due 5 minutes after it.

### Where it may look

`DiskScope` (`Sources/MCHost/Housekeeping/DiskScope.swift`) lists the folders housekeeping may look at. They are the only ones it may remove anything from:

- the user's home folders, with hidden ones only when listed: `.cache`, `.npm`, `.claude`, `.codex`;
- `~/Library/Caches` and `~/Library/Developer`;
- the registered projects;
- Claude Code's scratch folder;
- the app's own folder.

A path counts by where it really is. Symlinks are resolved first. `DiskMeter` measures folders without following symlinks or leaving the volume, until a deadline.

### Cleaning

`HostEngine.cleanUp` scans again and removes only the named items that are safe right now. `LeftoverCleaner`:

- removes a worktree through git, after checking again that its index hides no file from git: `git worktree remove`, which refuses a dirty one, then `git branch -d`, which refuses an unmerged one. It never uses the forcing forms;
- moves a folder to the Trash.

`HousekeepingResult` lists what was `cleaned`, what `failed`, and `freedBytes`.

### Automatic cleaning

`HousekeepingConfig.cleansAutomatically` is off unless the user turns it on in Settings. With it on, the daily scan removes the items marked `isAutomatic`, which today are:

- a build folder of a checkout quiet for a week (`buildFolder`);
- a scratchpad a week old of a folder the host knows (`scratchpad`).

A worktree is automatic only as `appWorktree`, which needs the engine to name the app's worktrees (see Classes). A result that cleaned something is broadcast as `housekeepingResult`.

### The supervisor's view

The supervisor's housekeeping tools read the same scan and may propose a clean-up. The user confirms it, and the host checks every item again. See [supervisor.md](supervisor.md#housekeeping-tools).

## Project sources and projects

Projects come from the configured sources (`HostConfig.projectRoots`, `projectSourceDetails`).

- `ProjectScanner` (`Sources/MCHost/Sessions/ProjectScanner.swift`) lists the projects. A session can only start in a scanned project, matched exactly.
- `ProjectSourceGuard` (`Sources/MCHost/Sessions/ProjectSourceGuard.swift`) checks every change to the sources.
- `HostEngine+ProjectSources.swift` serves `listProjectSources`, `previewProjectSource`, `browseDirectory`, `addProjectSource` and `removeProjectSource`. A change is written into `config.json`, read fresh so nothing else in it is lost, and announced to every client as `projectSources` and `projects`.
- From a laptop, adding or removing a source needs a presence proof.
- The client removes a source with Undo (`Sources/MCUI/Model/Project/AppModel+ProjectSources.swift`, `AppModel+Undo.swift`). After Touch ID, the source is hidden (`ProjectSourcesModel.hiddenPaths`) and the message is held by an Undo toast. It is sent when the toast goes: its model-owned deadline (8 s, paused while hovered, 30 s at most), closing it, another toast, or closing the window that shows it (`flushHeldAction(toastId:)`). Quitting: `AppDelegate.applicationShouldTerminate` (`Sources/Octopod/OctopodApp.swift`) answers `.terminateLater` and runs `AppShell.prepareToQuit`, which commits the held action and then `AppCoordinator.settle` waits, at most 2 s (`AppShell.quitFlushLimit`), until every queued message is written to the connection and the host has answered the removal (`AppModel.awaitsHostAnswer`: `ProjectSourcesModel.removalsInFlight` and `ProjectPageStore.dismissing` are empty). Only then does the app reach `willTerminate`, where `prepareForTermination` stops the host and the ssh master. A removal the host has not answered after 2 s may or may not have been applied. The wait ends at once when the coordinator is stopped (`unsent` is reset) or the model is not connected, since nothing can be written or answered then. Undo sends nothing. ⌘Z is the toast's Undo through one local key monitor (`Sources/MCUI/App/UndoKeyMonitor.swift`, installed by `AppShell` through `AppEnvironment.installUndoKey`, and removed through `removeUndoKey` in `prepareForTermination`; the default environment installs nothing). It decides when the key is pressed (`AppModel.shouldHandleUndoKey`): ⌘Z with no other modifier, matched by the Z key position (`kVK_ANSI_Z`) or by the character, so non-Latin layouts and Caps Lock work; a toast with Undo; no tracked field; not the New session panel; and the key window's first responder is not an `NSText`, not a text input client with marked text (an input method composing, e.g. in the live terminal), and not inside a `WKWebView` (`responderTakesText`). Any other ⌘Z passes on untouched to the field or the Edit menu. If the connection is gone after Touch ID or when the toast goes, or the write throws (`AppModel.sendFailed`), the source comes back with the offline message. A host `error` while a removal is in flight (`removalsInFlight`) puts the source back with the error, which still shows as a toast; a `projectSources` list without the source clears it from both sets (a list that still has it, sent for another reason, does not).
- Settings › Housekeeping says what each removal does: build folders and scratchpads go to the Trash (`LeftoverCleaner.moveToTrash`), worktrees are removed through git.

### Project logos

`HostEngine+Logos.swift`. A logo is set only by `setProjectLogo`, the user's click.

- It comes from an image inside the project's repository, or from bytes the user picked.
- `LogoFinder` (`Sources/MCHost/Logos/LogoFinder.swift`) searches the repository for candidates. It sets nothing.
- `LogoRasterizer` validates and rasterises the image before anything is stored.
- `ProjectLogoStore` keeps one PNG per project under `logos/` in the host folder. `ProjectInfo.logoHash` tells clients when to fetch it again.
