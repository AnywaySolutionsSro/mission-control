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

### What may be removed

The host decides. A model never does, and a client never does. `isSafe` is true only when:

- **A worktree:** no session uses it, it is not locked, nothing in it changed in the last day, it has no uncommitted or untracked changes, and its HEAD is contained in another branch that still exists.
- **A build folder:** git ignores it, so it holds nothing tracked, and no session works in its checkout.
- **A scratchpad:** it is a week old and no session runs in its project.

Whatever git cannot answer reads as not safe. Nothing reached through a symlink counts.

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

- removes a worktree through git: `git worktree remove`, which refuses a dirty one, then `git branch -d`, which refuses an unmerged one. It never uses the forcing forms;
- moves a folder to the Trash.

`HousekeepingResult` lists what was `cleaned`, what `failed`, and `freedBytes`.

### Automatic cleaning

`HousekeepingConfig.cleansAutomatically` is off unless the user turns it on in Settings. With it on, the daily scan removes the items marked `isAutomatic`:

- a worktree that is safe;
- a build folder that is safe and has been quiet for a week.

A scratchpad is never removed automatically. A result that cleaned something is broadcast as `housekeepingResult`.

### The supervisor's view

The supervisor's housekeeping tools read the same scan and may propose a clean-up. The user confirms it, and the host checks every item again. See [supervisor.md](supervisor.md#housekeeping-tools).

## Project sources and projects

Projects come from the configured sources (`HostConfig.projectRoots`, `projectSourceDetails`).

- `ProjectScanner` (`Sources/MCHost/Sessions/ProjectScanner.swift`) lists the projects. A session can only start in a scanned project, matched exactly.
- `ProjectSourceGuard` (`Sources/MCHost/Sessions/ProjectSourceGuard.swift`) checks every change to the sources.
- `HostEngine+ProjectSources.swift` serves `listProjectSources`, `previewProjectSource`, `browseDirectory`, `addProjectSource` and `removeProjectSource`. A change is written into `config.json`, read fresh so nothing else in it is lost, and announced to every client as `projectSources` and `projects`.
- From a laptop, adding or removing a source needs a presence proof.
- The client removes a source with Undo (`Sources/MCUI/Model/Project/AppModel+ProjectSources.swift`, `AppModel+Undo.swift`). After Touch ID, the source is hidden (`ProjectSourcesModel.hiddenPaths`) and the message is held by an Undo toast. It is sent when the toast goes: its model-owned deadline (8 s, paused while hovered, 30 s at most), closing it, another toast, or closing the window that shows it (`flushHeldAction(toastId:)`). Quitting: `AppDelegate.applicationShouldTerminate` (`Sources/Octopod/OctopodApp.swift`) answers `.terminateLater` and runs `AppShell.prepareToQuit`, which commits the held action and then `AppCoordinator.settle` waits, at most 2 s (`AppShell.quitFlushLimit`), until every queued message is written to the connection and the host has answered the removal (`AppModel.awaitsHostAnswer`: `ProjectSourcesModel.removalsInFlight` and `ProjectPageStore.dismissing` are empty). Only then does the app reach `willTerminate`, where `prepareForTermination` stops the host and the ssh master. A removal the host has not answered after 2 s may or may not have been applied. The wait ends at once when the coordinator is stopped (`unsent` is reset) or the model is not connected, since nothing can be written or answered then. Undo sends nothing. ⌘Z is the toast's Undo through one local key monitor (`Sources/MCUI/App/UndoKeyMonitor.swift`, installed by `AppShell` through `AppEnvironment.installUndoKey`, and removed through `removeUndoKey` in `prepareForTermination`; the default environment installs nothing). It decides when the key is pressed (`AppModel.shouldHandleUndoKey`): ⌘Z with no other modifier, matched by the Z key position (`kVK_ANSI_Z`) or by the character, so non-Latin layouts and Caps Lock work; a toast with Undo; no tracked field; not the New session panel; and the key window's first responder is not an `NSText`, not a text input client with marked text (an input method composing, e.g. in the live terminal), and not inside a `WKWebView` (`responderTakesText`). Any other ⌘Z passes on untouched to the field or the Edit menu. If the connection is gone after Touch ID or when the toast goes, or the write throws (`AppModel.sendFailed`), the source comes back with the offline message. A host `error` while a removal is in flight (`removalsInFlight`) puts the source back with the error, which still shows as a toast; the next `projectSources` list clears both sets.
- Settings › Housekeeping says what each removal does: build folders and scratchpads go to the Trash (`LeftoverCleaner.moveToTrash`), worktrees are removed through git.

### Project logos

`HostEngine+Logos.swift`. A logo is set only by `setProjectLogo`, the user's click.

- It comes from an image inside the project's repository, or from bytes the user picked.
- `LogoFinder` (`Sources/MCHost/Logos/LogoFinder.swift`) searches the repository for candidates. It sets nothing.
- `LogoRasterizer` validates and rasterises the image before anything is stored.
- `ProjectLogoStore` keeps one PNG per project under `logos/` in the host folder. `ProjectInfo.logoHash` tells clients when to fetch it again.
