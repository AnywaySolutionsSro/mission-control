# The host engine

`HostEngine` (`Sources/MCHost/Engine/HostEngine.swift`) is the host's one actor. It turns client messages and the events of each session's agent driver into sessions, decisions and events. Everything that needs a consistent view of sessions and decisions runs on it.

It is split over many extension files. Each file owns one responsibility. This page maps them.

## What the engine owns

| State | Meaning |
|---|---|
| `store` | The SQLite `Store`. See [store.md](store.md) |
| `rules` | The `RuleEngine` |
| `tmux` | The `TmuxController` of the app's tmux server. No session's agent runs in it any more |
| `registry` | `SessionRegistry`: the live agent drivers, one per session |
| `runtime` | `AgentRuntime`: makes transports and drivers |
| `pending` | `PendingApprovals`: the requests live agents wait on |
| `limits` | Each agent's subscription windows as a session last reported them |
| `drive` | `DriveState`: launches under way, each session's `LiveTimeline`, pending flushes, restrictions |
| `handoffs` | `HandoffState`: terminal hand-offs under way and the processes of each open terminal window ([session-engine-structured.md](session-engine-structured.md#terminal-hand-off)) |
| `lingering` | `LingeringState`: terminal sessions from before the update and agents the engine cannot take over ([session-engine-structured.md](session-engine-structured.md#lingering-sessions)) |
| `subscribers`, `lastSeq` | The event stream |
| `remoteSubscribers` | Subscribers that came through `mc-relay` |
| `config` | The `HostConfig` in use |
| `usage` | Claude's subscription limits as a session last reported them (`HostEngine+Usage`) |
| `compose` | `ComposeState`: tracked messages, catalogs, MCP servers, searches, added folders, forks |
| `backgroundTasks` | Each session's background work as its agent last reported it |
| `presence` | `PresenceGate` |
| `newDevices` | `NewDeviceLimiter` |
| `pushGate` | Coalesces phone pushes that are not approvals |
| `housekeeping`, `lifecycleRuntime` | State of those features |

The engine also holds the services it delegates to. Each is its own actor or value: `timeline` (`TimelineService`), `supervisor` (`SupervisorService`), `lifecycle` (`AgentLifecycle`), `git` (`GitService`), `review` (`ChangeReview`), `artifacts` (`ArtifactService`), `attachments` (`AttachmentService`), `notifier` (`NtfyNotifier`), `phone` (`PhoneApprovals`) and `logos` (`ProjectLogoStore`).

`timeline`, `supervisor` and `lifecycle` are optional. Tests build an engine without them, and the requests they serve are then answered with an error.

## Limits the engine sets

| Constant | Value | Meaning |
|---|---|---|
| `defaultEventsKept` | 10 000 | Events kept in the log |
| `maxSnapshotPending` | 200 | Pending decisions in a snapshot |
| `maxSnapshotResolved` | 50 | Resolved decisions in a snapshot |
| `subscriberBuffer` | 1 024 | Messages buffered per subscriber |
| `snapshotInterval` | 60 s | How often a snapshot is stored |
| `maxTextBytes` | 10 240 | A prompt, or text sent to a session |
| `maxMessageLength` | 500 | A user's message on a decision |
| `maxTaskLength` | 200 | `SessionInfo.task` |
| `reconcileInterval` | 5 s | The maintenance tick |
| `decisionRetention` | 30 days | Resolved decisions kept |
| `pruneInterval` | 24 h | How often decisions are pruned |
| `worktreeSweepInterval` | 10 min | How often ended sessions' worktrees are settled |

## Entry points

Three things call into the engine.

| Caller | Method | Purpose |
|---|---|---|
| `ControlServer` | `subscribe(from:remote:)` | A client's event stream, a snapshot first |
| `ControlServer` | `handle(_:client:)` | Every other `ClientMessage`. Returns the replies for that client |
| A session's pump (`HostEngine+Drive.swift`) | `handle(_:from:)` | One `AgentEvent` of a session's driver |
| `HostRuntime` | `start(after:)`, `maintain()`, `reconfigure(_:notifier:)`, `setPhone(_:)` | Lifecycle of the host itself |

`handle` checks presence first (`presenceRefusal`), then switches over the message. `Sources/MCHost/Engine/HostEngine+Messages.swift` holds that one `switch`. It is the index of what each message does.

## Extensions by responsibility

### Core

| File | Responsibility |
|---|---|
| `Engine/HostEngine.swift` | State, constants, `start(after:)`, `reconfigure` |
| `Engine/HostEngine+Messages.swift` | Dispatch of every `ClientMessage`; `decide` and `announceResolution` |
| `Engine/HostEngine+Events.swift` | `subscribe`, the snapshot, `emit`, `broadcast` |
| `Engine/HostEngine+Cleanup.swift` | `maintain`, `reconcileSessions`, `expirePending`, pruning, the old engine's files (`removeOldEngineFiles`) |
| `Engine/HostPaths+OldEngine.swift` | Removing what the terminal engine left in the data folder ([session-engine-tmux.md](session-engine-tmux.md#what-the-old-engine-left-in-the-data-folder)) |
| `Logging/HostEngine+Logging.swift` | What the host log records of subscribers |

### Sessions

| File | Responsibility |
|---|---|
| `Engine/HostEngine+Sessions.swift` | `startSession`, `retire`, `remove`, status changes |
| `Engine/HostEngine+Drive.swift` | `ensureRunning`, `launchSpec`, conversations, `stopAgent` |
| `Engine/HostEngine+DriveEvents.swift` | `handle(_:from:)`: the event pump, the timeline feed, background work |
| `Engine/HostEngine+Shutdown.swift` | `agentExited`, `lostContact`, `shutdownSessions` |
| `Engine/HostEngine+Lingering.swift`, `LingeringTerminals.swift` | Old terminal sessions and agents that cannot be taken over: listed, held, ended on the user's click |
| `Engine/SessionRegistry.swift` | The live drivers and their conversations |
| `Engine/OrphanReaper.swift` | Killing the agents a dead host left behind |
| `Engine/HostEngine+Compose.swift`, `ComposeState.swift`, `RecentInputs.swift` | `sendText`, `cancelInput`, `interrupt`, input states |
| `Engine/HostEngine+Commands.swift`, `SessionExport.swift` | `runCommand`, `searchFiles`, export, added folders, Codex forks |
| `Engine/HostEngine+Modes.swift` | `setSessionMode` |
| `Engine/HostEngine+Catalog.swift` | Each session's `sessionCatalog` |
| `Engine/HostEngine+Usage.swift` | Subscription windows: `usage`, `codexLimits()` |
| `Engine/HostEngine+Text.swift` | Checks on prompts and typed text |
| `Engine/HostEngine+Titles.swift` | `renameSession` |
| `Engine/HostEngine+Timeline.swift` | `watchTimeline`, `unwatchTimeline`, excerpts for the supervisor |
| `Engine/HostEngine+ProjectSources.swift` | Project sources and explicit projects: list, browse, preview, add, remove |
| `Engine/HostEngine+ProjectMigration.swift` | The one-time move to explicit projects (P1) |
| `Engine/HostEngine+Logos.swift` | Projects and their logos |

Text a client sends is checked in `HostEngine+Text.swift`:

- `\r\n` and a lone `\r` become `\n`.
- Control characters other than newline and tab are refused.
- A prompt may not start with `-`, and it must be more than one word. Claude dispatches a lone subcommand name even after `--`.

A session name is checked by `SessionTitle.check`: at most 60 characters, no control characters, at least one visible character.

### Decisions

| File | Responsibility |
|---|---|
| `Engine/HostEngine+Approvals.swift` | An agent's request to a rule's answer or a pending decision (`approvalArrived`), denials of what cannot be held or recorded, and notices in the conversation (`note`) |
| `Engine/HostEngine+Deciding.swift` | `decide`, `answerQuestion`, delivery, expiry, `interruptTurn`; what a client that does not draw notes may approve (`notesRefusal`) |
| `Engine/HostEngine+Notify.swift` | Phone pushes that carry no buttons (`notify`, `notifyAlways`) |
| `Engine/HostEngine+Presence.swift` | Which messages need a presence proof |
| `Engine/HostEngine+Phone.swift` | When the phone is asked, and `decideFromPhone` |
| `Engine/HostEngine+Clients.swift` | Devices that connect through `mc-relay` |
| `Engine/HostEngine+Proposals.swift` | Sessions started from supervisor proposals |

See [rules-and-decisions.md](rules-and-decisions.md) and [presence-and-phone.md](presence-and-phone.md).

### Features

| File | Responsibility | Page |
|---|---|---|
| `Engine/HostEngine+Git.swift` | Git panel requests, worktree lifecycle | [git-and-review.md](git-and-review.md) |
| `Review/HostEngine+Review.swift` | `listChanges`, `fileDiff`, `readFile` | [git-and-review.md](git-and-review.md) |
| `Artifacts/HostEngine+Artifacts.swift` | Artifact requests | [artifacts-attachments-ports.md](artifacts-attachments-ports.md) |
| `Attachments/HostEngine+Attachments.swift` | Attachment uploads | [artifacts-attachments-ports.md](artifacts-attachments-ports.md) |
| `Ports/HostEngine+Ports.swift`, `Ports/HostEngine+SignIn.swift` | The port watcher's view of sessions; sign-in links | [artifacts-attachments-ports.md](artifacts-attachments-ports.md) |
| `Health/HostEngine+Health.swift` | The sessions the health sampler measures | [health-and-housekeeping.md](health-and-housekeeping.md) |
| `Housekeeping/HostEngine+Housekeeping.swift` | Leftover scans and clean-up | [health-and-housekeeping.md](health-and-housekeeping.md) |
| `Engine/HostEngine+SupervisorTools.swift` | What the supervisor's read tools may ask | [supervisor.md](supervisor.md) |
| `Lifecycle/HostEngine+AgentLifecycle.swift`, `+Relaunch`, `+Login`, `+Update` | Agents, restart, sign-in, update | [agents-and-lifecycle.md](agents-and-lifecycle.md) |
| `Resilience/HostEngine+Recovery.swift` | Interrupted sessions and resume | [resilience.md](resilience.md) |

## Projects: explicit and suggested

Since P1 a project exists only because the user added it. The pieces:

- **Config.** `HostConfig.projectSources` (`Sources/MCHost/Engine/HostConfig+Sources.swift`) holds both kinds of entry: `.folder` sources and `.project` entries, the explicit projects. Limits: 32 folders, 200 projects (`ProjectSourceLimits` in `Sources/MCProtocol/ProjectSources.swift`). `HostConfig.save` refuses a file larger than `load` accepts (64 KiB).
- **Scanner.** `ProjectScanner` (`Sources/MCHost/Sessions/ProjectScanner.swift`) returns `projects` (the explicit entries that are still real folders and not linked worktrees) and `suggestions` (from the folders). Explicit projects claim their folder first, so a folder never suggests one. Suggestions are capped at 200 in all and travel per folder in `ProjectSourceStatus.suggestions`.
- **Marker.** `ProjectMarker` (`Sources/MCHost/Sessions/ProjectMarker.swift`) keeps the scanner's old marker, `.git`, and reads it without following links:
  - a `.git` folder is a repository;
  - a `.git` file whose `gitdir:` names `<repo>/worktrees/<name>` is a linked worktree;
  - any other `gitdir:` file (submodule, separate git dir) is a repository;
  - a `.git` link, FIFO, unreadable or oversized (over 4 KiB) file, or no `.git`, is no marker.

- **Suggestion rule (PRJ1).** A child folder of a folder source is suggested when it is a repository, or when it is a plain (unmarked) folder that holds no repository within the source's depth. `collect` decides for the source's children; `collectRepositories` looks inside a plain child for repositories only, down to the last level. A plain child that holds repositories yields them and is not suggested itself; its plain subfolders are not suggested either. With depth 1 a plain child is never looked inside, so it is suggested even when repositories sit deeper. A plain child is suggested only when it could be listed and was looked through before the budget ran out (`ScanState.exhausted`); otherwise it is left out. A suggestion's `hasGit` comes from its marker alone (`candidate`): only `.repository` has git, and that holds for explicit projects too.
- **Never suggested nor looked inside** (`folderMarker`, then the container check): hidden entries (the listing skips them), links, anything that is not a folder, linked worktrees, a folder whose `.git` exists (`ProjectMarker.hasDotGit`, by lstat) but is no marker (a link, a FIFO, or an unreadable, oversized or foreign file: fails closed), the build and tool folders in `ProjectScanner.toolFolders` (housekeeping's `LeftoverScanner.buildFolders`, that is `.build`, `build`, `DerivedData`, `node_modules`, `dist`, `.next`, `target`, `.venv`, plus `Pods`, `__pycache__` and `venv`; exact names), a folder whose visible child folders are mostly linked worktrees (`ProjectScanner.isWorktreeContainer`, which calls `ProjectMarker.isWorktreeContainer` ignoring `toolFolders`: the first 64 child *folders*, picked from at most 4,096 names, so files never hide one; injectable as `worktreeContainer`), and anything that resolves into `excluded`. The engine's `scanner` passes Octopod's session worktrees (`<host folder>/worktrees`) and `ProjectSourceGuard.refusedTrees` (the system trees, `~/Library` and `~/Applications`), so a home source never offers `~/Library`. It also passes `ProjectSourceGuard.unsuggestedFolders` as `unsuggested`: the standard home folders in `ProjectSourceGuard.standardHomeFolders` (Desktop, Documents, Downloads, Movies, Music, Pictures, Public). The scanner never suggests those paths themselves (resolved through links), but at depth 2 it still looks inside them for repositories. They can still be added by path. The container check lists a folder, so `collectRepositories` runs it only where the answer matters: on a repository, or on a plain folder above the last level. A plain folder at the last level is neither suggested nor looked inside, so it is not checked.
- **Bounds.** Every child examined, at any level, spends one of the scan's 5,000 (`maxScanned`); the budget is shared by all sources. Mount checks (missing, network) apply per source as before.
- **The boundary.** `scanProjects()` (`HostEngine+Logos.swift`) returns only explicit projects, through `scanExplicitProjects()`: the `.project` entries alone, without walking any folder (the full scan is only for listing suggestions). Every gate that lets something *new* into a project goes through it: `startSession` (`HostEngine+Sessions.swift`), listing and resuming a past conversation as a new session (`listConversations`, `resumeConversation` in `Lifecycle/`), the Git panel (`HostEngine+Git.swift`), logos, housekeeping's scope, and the supervisor through `knownProjects()`. A suggestion is refused as "unknown project" at all of them.
  Sessions that already exist are the user's: they keep running in a project that is no longer listed, and they can still be restarted (`restartSession`, a model change) and resumed after a restart or crash (session recovery). None of those paths checks the project list.
- **Detect.** When no kind is given, `ProjectSourceGuard.detectedKind` reads `ProjectMarker.of` on the path. `.repository` is one project. `.linkedWorktree` is taken for a project too, so `projectRefusal` answers with the worktree refusal. An unmarked folder that still has a `.git` (`hasDotGit`: a link, a FIFO, an unreadable, oversized or foreign file) is a folder of projects (fails closed, as in the scanner). Otherwise `ProjectScanner.holdsRepository(_:levels:)` probes it at `ProjectSourceLimits.depths.upperBound` (2 levels), whatever depth is chosen. The probe is the plain-folder probe (`collectRepositories`), with `refusedTrees` excluded and its own 5,000 budget. `false` is one project. `true`, or nil (the folder can't be listed, or the budget ran out first), is a folder of projects. The home folder is always a folder and is never probed. In Settings the level chips show unless **Project** is picked (`ProjectSourceKindPicker.showsDepths`), so under Detect the user can still change the answer.
- **Adding.** `ProjectSourceGuard.checkSource` (`Sources/MCHost/Sessions/ProjectSourceGuard.swift`) accepts a `.project` entry only strictly inside a folder source (both sides resolved through links), never a linked worktree, never the home folder, never a duplicate (`alreadyProject`), and within the limit. Adds and removals go through the existing `addProjectSource` / `removeProjectSource` messages, with a presence proof from a laptop. `removeSource` matches the stored path or its expansion (the `ProjectInfo.path` the client has). Removing never touches files.
- **Migration.** `HostEngine+ProjectMigration.swift` runs on the first scan (and at the top of every preview, add and remove) of a config whose `explicitProjects` is nil. Paths with sessions (`store.sessions()`), supervisor ideas or thread messages become explicit through the same guard. Existing `.project` entries stay, except linked worktrees. The flag is set by the writers, not by `setProjectSources`: `writeSources` writes it into the file, and `useProjectSources` sets it in memory, so the migration runs once. When the file can't be written, the result still applies for that run. `reconfigure` takes the file's flag, so a reload of the unwritten (still old) file migrates again rather than dropping the migrated projects.
- **Saving.** `writeSources` reports a file that would exceed 64 KiB (`HostConfigError.tooLarge`) as "The Studio's settings file is full…", and any other failure as "The Studio couldn't save its settings."
- **Client.** Each connection sends `AppModel.connectRequests` (`listAgents`, `listProjects`, `listProjectSources`). `ProjectSourcesModel+Projects.swift` splits the sources list into explicit projects, folders and deduplicated suggestions. `AppModel+Projects.swift` adds (`addProject`), removes with an undo (`removeProject`, `undoProjectRemoval`) and handles the suggestions list's keys (`handleSuggestionKey`: ↓/j, ↑/k, Return/a). An add or removal is marked in flight only inside `sendProven`'s message builder, so a declined Touch ID leaves nothing pending and the next error is not taken for it. The undo is offered only once the Studio's list no longer holds the project, and only for a project inside a folder source; one outside every source asks for a second press instead. An undo pressed while another add is in flight is queued (`queuedAdd`) and sent once that add is answered. The undo bar's ⌘Z is off while a text field has the keyboard. A suggestion with `hasGit: false` shows `NoGitTag` ("no git", with `NoGitCard.reason` as its tooltip) in `ProjectSuggestionRow`. The views are `Sources/MCUI/Views/SettingsProjectList.swift` and the sidebar's `ProjectSuggestionsButton` (`AddProjectSourceButton.swift`).

## Session status

`SessionStatus` is `working`, `waitingOnMe`, `idle`, `done`, `errored` or `interrupted`.

The status follows the driver's events through `SessionReducer`. See [session-engine-structured.md](session-engine-structured.md#engine-integration).

- A new session starts as `working`. Started without a prompt, it is `idle` once its agent runs.
- `turnStarted` sets `working`, or `waitingOnMe` while a decision is pending. `turnEnded` sets `idle`.
- When a session's last pending decision is resolved, `settle(sessionId:)` puts the status back.
- An agent that crashes sets `errored`. An agent that ends by itself sets `interrupted`.
- A session that was mid-turn when the host went away is `interrupted` at the next start.

`flagged(_:)` (`HostEngine+Events.swift`) adds the in-memory facts to a session before clients see it: `backgroundTasks` and `restriction`. `emit` applies it to every `sessionUpdated`, and the snapshot applies it to every session. A session stored without a `drive` reads as structured ([session-engine-tmux.md](session-engine-tmux.md#sessions-without-a-drive)).

## Starting a session

`startSession` (`Engine/HostEngine+Sessions.swift`) checks, in order:

1. The agent is known, and Codex has an executable.
2. The model and effort are in the agent's list (`launchChoice`).
3. The prompt passes `checkPrompt`.
4. The title passes `SessionTitle.check`.
5. The project is a scanned project, matched exactly. An arbitrary path is refused with `unknown project`.
6. A worktree is asked for only in a git repository.
7. The proposal it starts, if any, has not started a session before.

Then it stores the session with `drive: structured`, emits `sessionUpdated`, makes the worktree if asked, saves the `LaunchRecord`, starts the agent (`ensureRunning`) and sends the prompt as the agent's first message. The session id is a lowercase UUID; a new Claude conversation gets the same id.

If anything fails after the session was stored, `rollBack` stops the agent, discards the worktree, removes the session and emits `sessionRemoved`.

Errors come back as `error("could not start session")`. A reason is appended in three cases: a worktree failure, an agent that would bill an API key, and an agent version Octopod does not support. The appended text is Octopod's own (`AgentFailure.message`), never the agent's.

## Removing a session

`retire` from a client ends in `remove(_:)`: `stopAgent` stops the session's agent and waits for its last event, the session's pending decisions expire, then it is removed. Only a session open in a terminal has a tmux window to kill. A start that fails is rolled back the same way (`rollBack`). Nothing removes a session because tmux does not list it: a driven session's driver says when its agent is gone.

`remove` clears the in-memory facts (`forgetDrive` among them), deletes the session's row, timeline, review start and attachments, and emits `sessionRemoved`. `GitService.sessionEnded` then settles its worktree.

## The maintenance loop

`maintain(every:)` runs until its task is cancelled. Every 5 s it:

1. lists tmux's sessions and reconciles the terminal hand-offs with them (a terminal whose window is gone returns), then lists the terminal sessions from before the update again while any are listed (`refreshLingering`);
2. runs the lifecycle tick (agent inventory);
3. sweeps attachments if due;
4. runs housekeeping if due;
5. sweeps worktrees every 10 minutes;
6. prunes decisions once a day.

Background work is not polled: the agent reports it (`AgentEvent.background`).

A failure is logged and retried on the next tick.

## Concurrency rules

- The engine is an actor. Its state is only touched on it.
- Nothing slow runs on it. File reads for the review go through `BlockingReads`. Packing an artifact is answered in a background task. Image conversion has its own queue.
- A waiting permission request is a suspended continuation, not a blocked thread.
- Slow clients cannot hold the engine. `broadcast` yields into bounded buffers and drops a subscriber whose buffer is full.
- `Store` is synchronous and serialises on its own queue.

## How the engine is built

`HostRuntime.makeEngine` (`Sources/MCUI/App/HostRuntime.swift`) wires the engine from what the runtime was given. The real values come from `Sources/Octopod/OctopodApp.swift` (see [testing.md](testing.md#no-live-defaults-in-the-host)). It passes: the store at `mission-control.sqlite`, `RuleEngine()` with the default policy, the tmux controller with the locked configuration, the ntfy notifier, the timeline service, the supervisor, the lifecycle, the agent runtime (in the app `AgentRuntime.live`, `Sources/MCHost/Drive/AgentRuntime+Live.swift`), the process probe (in the app `OrphanReaper.Probe.live`) and the home. An engine built without a runtime gets `AgentRuntime.unavailable`, which has no driver, so nothing built that way can start a real agent.

Tests build engines with fakes through `Tests/MCHostTests/Support/EngineHarness.swift`: a scripted agent runtime, a fake tmux and an in-memory store. See [testing.md](testing.md).
