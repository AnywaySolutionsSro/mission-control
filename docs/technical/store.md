# Store and migrations

The host keeps its durable state in one SQLite database and a few files beside it. All of it lives in the host folder.

## The host folder

`HostPaths` (`Sources/MCHost/Engine/HostPaths.swift`) names every path. `HostPaths.standard()` is `Octopod` in the user's Application Support folder.

| Path under the folder | What | Owner |
|---|---|---|
| `mission-control.sqlite` | The database (WAL mode, so `-wal` and `-shm` files sit beside it) | `Store` |
| `config.json` | Host settings, mode 0600 | `HostConfig` |
| `resilience.json` | Keep-awake, auto-resume and relaunch switches | `ResilienceConfig` |
| `run-state.json` | Whether the last run ended cleanly | `RunMarker` |
| `host.lock` | An exclusive `flock` held by the running host | `HostLock` |
| `control.sock`, `hook.sock` | The two sockets, mode 0600 | `ControlServer`, `HookIntake` |
| `settings/<session id>.json` | Per-session agent settings, mode 0600 | `HostPaths`, `WorkerSettings` |
| `bin/mc-hook`, `bin/mc-relay` | The host's own copies of the helpers | `HostPaths+Replace.swift` |
| `tmux.conf` | The locked tmux configuration | `TmuxLockdown` |
| `logs/` | The host's rotating log files, directory 0700 | `RotatingLogFile` |
| `logos/` | One PNG per project | `ProjectLogoStore` |
| `attachments/` | Composer uploads, per session | `AttachmentService` |
| `review/` | Each session's review starting point | `ReviewStartStore` |
| `worktrees/registry.json` | Session worktrees | `WorktreeRegistry` |

`HostPaths.prepare()` creates the folder and `settings/` with mode 0700. If they exist, it checks that each is a real directory, owned by this user, with mode 0700. It never changes an existing directory. A failed check throws `HostPathsError.insecureDirectory` and the host does not start.

Session settings files are written with `O_CREAT | O_EXCL | O_NOFOLLOW`. A session id may only hold ASCII letters, digits and `-`, at most 128 bytes (`HostPaths.settingsURL`).

### The renamed folder

The app was called *AI Mission Control*. `DataFolderMigration` (`Sources/MCHost/Engine/DataFolderMigration.swift`) moves the old `MissionControl` folder to `Octopod` once, at launch, before anything opens it.

- The folder is renamed in place, never copied, so the database moves with its WAL and SHM files.
- The old path becomes a relative symbolic link to the new folder. Sessions that ran across the update, and the Studio's `authorized_keys` line, still name the old path.
- Where the volume supports it, the move is one atomic swap (`renamex_np` with `RENAME_SWAP`).
- Anything unexpected leaves the old folder in use and logs why.

`Sources/Octopod/OctopodApp.swift` runs the move through `LaunchOptions.withStandardFolder` before the app's scenes exist.

## The database

`Store` (`Sources/MCHost/Store/Store.swift`) is the only owner of the database connection.

- `SQLiteDatabase` (`Sources/MCHost/Store/SQLiteDatabase.swift`) wraps one connection. It uses prepared statements only. Values are bound as `SQLValue`, never spliced into SQL text.
- The connection is not thread-safe. `Store` serialises every call on one dispatch queue (`octopod.store`).
- The file is opened with `SQLITE_OPEN_NOFOLLOW`. The busy timeout is 2 000 ms.
- `Store.prepareFile` creates the file with mode 0600, or opens the existing one without following a link. It checks that the file is a regular file owned by this user, sets mode 0600, and opens the resolved path.
- The journal mode must be WAL. `Store.init` throws `StoreError.invalid` otherwise.
- Every failure surfaces as a `StoreError`.

`SupervisorStore` (`Sources/MCHost/Supervisor/SupervisorStore.swift`) uses the same `Store` and the same database for the supervisor's tables.

## Tables

### Core

| Table | Rows | Notes |
|---|---|---|
| `sessions` | One per session | `id`, `name`, `project_path`, `status`, `last_activity`, `task`, `permission_mode`, `model`, `context_used_percent`, `cost_usd`, `agent`, `transcript_path`, `hooks_seen` |
| `session_titles` | One per named session | The name the user gave it (`Store+Titles.swift`) |
| `session_launch` | One per session | `conversation_id`, `model`, `effort`, `launched_version`, `working_directory`, `extra_arguments` (`Sources/MCHost/Lifecycle/Store+Launch.swift`) |
| `decisions` | One per permission request | `request_id` is unique |
| `decision_questions` | One per question decision | The parsed `QuestionPrompt` as JSON (`Store+Questions.swift`) |
| `events` | The event log | `seq` is `INTEGER PRIMARY KEY AUTOINCREMENT` |
| `clients` | One per (address, key fingerprint) | Devices seen through `mc-relay` (`Store+Clients.swift`); a missing fingerprint is stored as `''` |
| `maintenance` | Exactly one | `active` gates deletes, see below |

All tables are `STRICT`.

### Supervisor

| Table | Rows |
|---|---|
| `supervisor_runs` | The ledger: one row per model request, with reserved and charged dollars and token counts |
| `supervisor_summaries` | Project summaries |
| `supervisor_ideas` | Ideas, with status and dismiss reason |
| `supervisor_messages` | Thread messages, per project and for the global thread |
| `supervisor_message_actions` | What a message proposes (`ThreadAction` as JSON) |
| `supervisor_suggestions` | The suggestions feed: one row per item, with its dismissal and snooze (`SuggestionStore`, `Sources/MCHost/Initiative/`) |
| `supervisor_suggestion_mutes` | Mutes per kind and subject; an empty subject mutes the whole kind |
| `supervisor_ideas_heads` | Per project, the HEAD its last successful ideas run saw (`SupervisorStore.recordIdeasHead`) |
| `supervisor_message_contexts` | The context a global-thread message was sent with |
| `supervisor_proposal_starts` | Sessions started from proposals, and dismissed proposals |
| `supervisor_notes` | The notes the user saved per project (`SupervisorNotesStore`). Not a numbered migration: made on first use, see [supervisor.md](supervisor.md#notes) |
| `supervisor_grants` | Standing grants the user gave (`GrantStore`, `Sources/MCHost/Supervisor/Grants/`). Not a numbered migration: made on first use. Nothing writes it yet, see [supervisor.md](supervisor.md#grants) |
| `supervisor_grant_uses` | The time of each use of a grant, which a message rate counts |
| `supervisor_audit` | The grants' audit trail: given, used (proposal id and payload hash), revoked, expired (`AuditStore`). Not a numbered migration: made on first use |

See [supervisor.md](supervisor.md).

## Audit rules enforced by triggers

The schema itself protects the audit trail.

- **Resolved decisions never change.** `decisions_immutable_once_resolved` aborts any update of a row whose status is not `pending`.
- **Pending decisions are never deleted.** `decisions_no_delete` aborts the delete of a pending row. It aborts the delete of any row while `maintenance.active` is 0.
- **Events are append-only.** `events_no_update` aborts every update. `events_no_delete` aborts deletes while `maintenance.active` is 0.
- **The supervisor ledger is never deleted.** `supervisor_runs_no_delete` aborts every delete.
- **The grants' audit is append-only.** `supervisor_audit_no_update` and `supervisor_audit_no_delete` abort every update and every delete. `supervisor_audit_no_replace` aborts an insert whose `seq` already exists, because `INSERT OR REPLACE` deletes the old row without firing a delete trigger.
- **A grant's uses are append-only.** `supervisor_grant_uses_no_update`, `supervisor_grant_uses_no_delete` and `supervisor_grant_uses_no_replace` (an insert whose `rowid` already exists) abort.
- **A grant keeps its terms.** `supervisor_grants_no_delete` aborts every delete. `supervisor_grants_no_replace` aborts an insert whose `id` already exists. `supervisor_grants_fixed_terms` aborts any update of `id`, `scope`, `project_path`, `goal_id`, `created_at` or `expires_at`. `supervisor_grants_revoke_once` aborts setting `revoked_at` back to NULL or setting it twice. `supervisor_grants_uses_step` aborts any change of `uses` other than one up.

These grant and audit triggers do not look at `maintenance.active`: no prune can lift them.

Only two functions set `maintenance.active` to 1. Each does so inside its own transaction and sets it back to 0 before the commit:

- `Store.pruneEvents(keepLast:)` keeps the newest `n` events, plus everything from the newest snapshot at or before that cut.
- `Store.pruneDecisions(resolvedBefore:)` deletes resolved decisions older than the cutoff, then the question rows they leave behind.

## Retention

| What | Kept | Where |
|---|---|---|
| Events | The newest 10 000 (`HostEngine.defaultEventsKept`), pruned when a snapshot is stored | `HostEngine+Events.swift` |
| Resolved decisions | 30 days after they were decided (`HostEngine.decisionRetention`), pruned at start and once a day | `HostEngine+Cleanup.swift` |
| Pending decisions | Until resolved or expired | |
| Client devices | At most 500 (`Store.maxClients`) | `Store+Clients.swift` |
| Supervisor thread | The newest 200 messages are read (`SupervisorStore.threadLimit`) | `SupervisorStore.swift` |

## Decisions in the store

- `Store.insert` adds a record. A rule-allowed request is inserted already `allowed`.
- `Store.resolve(id:verdict:by:reason:at:)` resolves a pending record. A record that is already resolved comes back unchanged: the first decision wins.
- `Store.expire(id:at:reason:)` marks a pending record `expired`.
- `Store.answer(id:question:at:)` allows a pending question with the user's answers in one transaction.
- `decided_by` is stored as text: `user`, `phone`, or `rule:<name>` (`Store.encode`).

## Migrations

`Migrations` (`Sources/MCHost/Store/Migrations.swift`) holds the schema as an ordered list of statement groups. `PRAGMA user_version` records how many were applied.

`Migrations.apply` runs at every `Store.init`:

1. It reads `user_version`.
2. It throws if the database is newer than the code (`database schema version N is newer than M`).
3. It applies each later group in its own transaction and sets `user_version` at the end of that transaction.

| Version | Adds |
|---|---|
| 1 | `sessions`, `decisions`, `events`, `maintenance` and their triggers |
| 2 | `decisions.rule_reason`, `decisions.detail_truncated` |
| 3 | `decisions_no_delete` rewritten so maintenance may prune resolved rows |
| 4 | `sessions.permission_mode` |
| 5 | `sessions.model`, `context_used_percent`, `cost_usd` |
| 6 | `sessions.agent` |
| 7 | `sessions.transcript_path`, `sessions.hooks_seen` |
| 8 | The supervisor's ledger, summaries, ideas and messages (`SupervisorStore.migration`) |
| 9 | `supervisor_message_actions` (`SupervisorStore.actionMigration`) |
| 10 | `supervisor_message_contexts` (`SupervisorStore.globalThreadMigration`) |
| 11 | `session_launch` |
| 12 | `clients` |
| 13 | A catch-up: versions 9 to 12 once more |
| 14 | `decision_questions` (`Store.questionsMigration`) |
| 15 | `supervisor_proposal_starts` (`SupervisorStore.startsMigration`) |
| 16 | `session_titles` (`Store.titlesMigration`) |
| 17 | `supervisor_suggestions`, `supervisor_suggestion_mutes` (`SuggestionStore.schema`) |
| 18 | `supervisor_ideas_heads` (`SupervisorStore.ideasHeadsMigration`). When the structured-sessions migration (`Store.driveMigration`) is merged it takes 18 and this one becomes 19; it creates its table only if missing, so either order is safe |

### Why version 13 exists

Earlier builds numbered versions 9 to 12 differently for a while. Version 13 runs all four groups again. Each statement is `CREATE TABLE IF NOT EXISTS`, so a database from any of those builds ends up with all four tables.

### Rules for a new migration

These follow from the code as it is:

- Append a new group to `Migrations.all`. Never edit or reorder an applied group.
- Prefer `IF NOT EXISTS`, as every group since version 8 does.
- A migration must respect the triggers. Resolved decisions cannot be updated.
- `Tests/MCHostTests/MigrationSequenceTests.swift` checks the sequence.

## Configuration files

`HostConfig` (`Sources/MCHost/Engine/HostConfig.swift`) is `config.json`. `HostConfig.loadOrCreate` creates it on first run. The file is at most 65 536 bytes.

| Field | Meaning |
|---|---|
| `projectRoots` | The project sources' paths, folders and explicit projects, in order. Default `["~/code"]` |
| `explicitProjects` | `true` once the projects are the explicit entries (P1). Absent in an older file, which the host migrates once |
| `projectSourceDetails` | Kind and depth of the sources that are not a folder one level deep: every explicit project (`kind: project`) |
| `ntfy` | `NtfyConfig`: `server`, `topic`, `enabled`, `kinds` |
| `claudePath`, `tmuxPath` | Absolute paths, resolved at first run |
| `codexPath` | Optional. Filled in once a `codex` executable exists |
| `supervisor` | `SupervisorConfig`: `enabled`, `monthlyCapUSD`, `warnUSD`, `hardStopUSD`, `billingDay`, `brain` (`apiOnly` when absent or unknown; nothing reads it yet) |
| `defaultAgent`, `claudeDefaults`, `codexDefaults` | What New Session preselects |
| `phone` | `PhoneApprovalsConfig`: `enabled`, `replyTopic`, `delaySeconds` |
| `housekeeping` | `HousekeepingConfig`: `cleansAutomatically` |

`HostRuntime.reloadConfig` re-reads the file and calls `HostEngine.reconfigure`. That applies project sources, ntfy, the supervisor limits, housekeeping and the agent defaults. The `claude`, `codex` and `tmux` paths stay as they were at start.

`ResilienceConfig` (`Sources/MCHost/Resilience/ResilienceConfig.swift`) is `resilience.json`: `keepAwake`, `autoResume`, `relaunchAfterCrash`. See [resilience.md](resilience.md).

The supervisor's API key and the phone-approval signing secret are not in these files. They are Keychain items. The ntfy topics are in `config.json`: whoever knows a topic can read its pushes, so the file is mode 0600. See [security.md](security.md).
