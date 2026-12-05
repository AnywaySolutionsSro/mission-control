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
| `control.sock` | The control socket, mode 0600 | `ControlServer` |
| `bin/mc-relay` | The host's own copy of the relay | `HostPaths+Replace.swift` |
| `tmux.conf` | The locked tmux configuration | `TmuxLockdown` |
| `logs/` | The host's rotating log files, directory 0700 | `RotatingLogFile` |
| `logos/` | One PNG per project | `ProjectLogoStore` |
| `attachments/` | Composer uploads, per session | `AttachmentService` |
| `review/` | Each session's review starting point | `ReviewStartStore` |
| `review-opened/` | When a client was last served a diff of each session's review; removed with the session | `ReviewOpenedStore` |
| `worktrees/registry.json` | Session worktrees | `WorktreeRegistry` |

`HostPaths.prepare()` creates the folder with mode 0700. If it exists, it checks that it is a real directory, owned by this user, with mode 0700. It never changes an existing directory. A failed check throws `HostPathsError.insecureDirectory` and the host does not start.

The terminal engine of earlier builds kept `settings/<session id>.json`, `hook.sock` and `bin/mc-hook` here. The host removes them at start (`HostPaths.removeOldEngineFiles`, [session-engine-tmux.md](session-engine-tmux.md#what-the-old-engine-left-in-the-data-folder)).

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
| `sessions` | One per session | `id`, `name`, `project_path`, `status`, `last_activity`, `task`, `permission_mode`, `model`, `context_used_percent`, `cost_usd`, `agent`, `drive`; host-only: `conversation_id`, `working_directory`, `effort`, `launch_model`, `launched_version`, `pid`, `pgid`, `process_started_at`, `process_executable` (see below) |
| `session_titles` | One per named session | The name the user gave it (`Store+Titles.swift`) |
| `decisions` | One per permission request | `request_id` is unique |
| `decision_cards` | One per decision that has any | What an approval card shows beyond the detail: `plan`, `form` (JSON), `offers_session_scope`, `notes` (JSON) (`Store+Drive.swift`) |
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
| `supervisor_proposal_starts` | Sessions started from proposals, dismissed proposals, session controls sent from a card (kind `control`) and messages to a session sent under a standing grant (kind `reply`) |
| `supervisor_goals` | The board's goals: title, project, status, Follow, created time, revision (`BoardStore`, `Sources/MCHost/Supervisor/Board/`). Not a numbered migration: made on first use, see [supervisor.md](supervisor.md#the-store) |
| `supervisor_steps` | The steps of each goal's plan: position, title, note, workflow, dependencies (step ids), manual status, linked session (`BoardStore`). Made on first use |
| `supervisor_notes` | The notes the user saved per project, and the global ones (`project_path` empty) (`SupervisorNotesStore`). Not a numbered migration: made on first use, see [supervisor.md](supervisor.md#notes). The memory columns `kind`, `scope`, `reason`, `source_message` and `confirmed_at` are added on first use by `ALTER TABLE … ADD COLUMN` when `PRAGMA table_info` lacks them, see [supervisor.md](supervisor.md#kinds-scopes-and-dates-in-the-store) |
| `supervisor_grants` | Standing grants the user gave (`GrantStore`, `Sources/MCHost/Supervisor/Grants/`). Not a numbered migration: made on first use. Written only by `giveGrant` from a client, by revokes and by uses, see [supervisor.md](supervisor.md#grants) |
| `supervisor_grant_uses` | The time of each use of a grant, which a message rate counts |
| `supervisor_grant_errors` | Each session a grant started that was seen ending `errored`, once per grant and session; append-only (triggers refuse update and delete). Three end the grant |
| `supervisor_proposals` | Proposal records: what a supervisor message proposed (`ThreadAction` as JSON, at most 128 KiB), its thread (a project's path or the global thread), its state (`open`, `done`, `dismissed`, `stale`) and who carried it out (`ProposalStore`, `Sources/MCHost/Supervisor/ProposalStore.swift`). Not a numbered migration: made on first use, see [supervisor.md](supervisor.md#proposal-records). Only the host writes it; a state is settled once |
| `supervisor_brief_revisions` | The briefs the user edited on the start sheet (`ProposalStore+Revisions.swift`): per proposal record and brief position, revision 1 to 16 and its JSON (at most 32 KiB, read back only within that bound). The next number is the highest kept plus one. Made at the supervisor's start; deleted when the record settles; a brief's revisions are pruned together, when its newest is 7 days old, and while 1 024 are kept in all |
| `supervisor_goal_order` | The user's order of a project's open goals (`BoardStore.order(goals:)`): a rank per goal id. A goal without a row comes after those with one, by age; removing a goal removes its row |
| `supervisor_brief_starts` | Per proposal record and brief position, the claim of its start (an empty `session_id`, made before the launch, `ProposalStore.claim`) and then the session it started (`recordStart`). The key (`proposal_id`, `brief`) allows one start per brief; a claim whose launch failed before any agent started is deleted (`release`) |
| `supervisor_audit` | The grants' audit trail: given, used (proposal id and payload hash), revoked, expired (`AuditStore`), with an index on `(grant_id, kind)`. Not a numbered migration: made on first use. It and the use counts survive a restart |
| `supervisor_initiative_runs` | When each initiative check last ran (`InitiativeRuns`, `Sources/MCHost/Initiative/InitiativeSetup.swift`). Made on first use |
| `supervisor_conversations` | Per thread, the newest message row before its current conversation (`SupervisorStore+Conversations.swift`, **New conversation**). Made on first use |
| `timeline_authors` | The user messages a standing grant sent, by session and item id, with their author (`TimelineAuthorStore`, `Sources/MCHost/Timeline/TimelineAuthorStore.swift`): a conversation read again after a restart still shows them as the Supervisor's. Made on first use; a session's newest 5 000 are read (as many items as its timeline keeps); removed with their session (`Store.removeSession`), never by age |

See [supervisor.md](supervisor.md).

### Tables made on first use

The tables the table above calls "made on first use" are not numbered migrations. Each store runs its `CREATE TABLE IF NOT EXISTS` (and its indexes and triggers, also `IF NOT EXISTS`) before it reads or writes. This is safe on an older database:

- each of these tables is new: no older shape of it exists to move from, so creating it is the whole migration;
- `IF NOT EXISTS` makes a second run change nothing, and no numbered migration names these tables, so `PRAGMA user_version` is the same with or without them;
- the one later change, the memory columns of `supervisor_notes`, is applied the same way, by `ALTER TABLE … ADD COLUMN` when `PRAGMA table_info` lacks them.

`OnFirstUseTablesTests` opens a database with every numbered migration and none of these tables, and checks that each store works from its first call and that the database version does not move.

### How long the Supervisor's history is kept

`SupervisorStore.pruneHistory(now:)` (`Sources/MCHost/Supervisor/SupervisorStore+Retention.swift`) runs when the Supervisor starts and then at most once a day from the initiative tick (`pruneHistoryIfDue`):

- a thread keeps its newest 200 messages; older ones go once they are 180 days old, with their actions and contexts;
- a project keeps its newest 16 summaries;
- a dismissed idea goes once it is 180 days old;
- an open proposal record turns `stale` once it is 30 days old, and its revisions go; a settled record goes once it is 180 days old.

Never pruned: the run ledger (its trigger forbids it), the single-use rows (brief claims and starts, proposal starts, grant uses), and the grants and their audit, which are append-only and read with a bound. At the start, `ProposalStore.sweepLeftClaims` turns the open record of each claim with no session (left by a host that stopped between the claim and the start) `stale` and deletes the claim.

## Audit rules enforced by triggers

The schema itself protects the audit trail.

- **Resolved decisions never change.** `decisions_immutable_once_resolved` aborts any update of a row whose status is not `pending`.
- **Pending decisions are never deleted.** `decisions_no_delete` aborts the delete of a pending row. It aborts the delete of any row while `maintenance.active` is 0.
- **Events are append-only.** `events_no_update` aborts every update. `events_no_delete` aborts deletes while `maintenance.active` is 0.
- **The supervisor ledger is never deleted.** `supervisor_runs_no_delete` aborts every delete.
- **The grants' audit is append-only.** `supervisor_audit_no_update` and `supervisor_audit_no_delete` abort every update and every delete. `supervisor_audit_no_replace` aborts an insert whose `seq` already exists, because `INSERT OR REPLACE` deletes the old row without firing a delete trigger.
- **A grant's uses are append-only.** `supervisor_grant_uses_no_update`, `supervisor_grant_uses_no_delete` and `supervisor_grant_uses_no_replace` (an insert whose `rowid` already exists) abort.
- **A grant keeps its terms.** `supervisor_grants_no_delete` aborts every delete. `supervisor_grants_no_replace` aborts an insert whose `id` or `rowid` already exists. `supervisor_grants_fixed_terms` aborts any update of `id`, `scope`, `project_path`, `goal_id`, `created_at` or `expires_at`. `supervisor_grants_revoke_once` aborts setting `revoked_at` back to NULL or setting it twice. `supervisor_grants_uses_step` aborts any change of `uses` other than one up.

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

### The host-only columns of `sessions`

`Store.upsert` writes the `SessionInfo` fields and `drive`. It leaves the other columns alone. They are written by their own methods and never sent to clients.

| Columns | Written by | Meaning |
|---|---|---|
| `drive` | `upsert`, `Store.setDrive` (`Store+Drive.swift`) | `structured` or `terminal`. A value this code does not know, and `NULL`, read as `structured` (`Store.swift`); the migration leaves no `NULL` |
| `conversation_id` | `Store.setConversation`, `saveLaunch` | The agent's conversation: a Claude session id or a Codex thread id. `Store.session(conversationId:)` finds its session without regard to case |
| `working_directory`, `launch_model`, `effort` | `Store.saveLaunch(LaunchRecord)` (`Sources/MCHost/Resilience/LaunchRecord.swift`) | What every launch of the session repeats. `launchRecord(sessionId:)` falls back to `project_path` for the folder |
| `launched_version` | `Store.setLaunchedVersion`, `saveLaunch(SessionLaunch)` (`Sources/MCHost/Lifecycle/Store+Launch.swift`) | The CLI version the agent reported at its last handshake |
| `pid`, `pgid`, `process_started_at`, `process_executable` | `Store.saveProcess` | The process that runs the session's agent. `process_started_at` is whole microseconds since 1970 |

`Store.saveProcess` records nothing without an executable, or for a start time that does not fit. `Store.recordedProcesses` leaves out a row whose numbers do not fit a process id. See [resilience.md](resilience.md#orphaned-agents).

A launch belongs to a stored session: `saveLaunch` for an unknown session stores nothing, and `removeSession` takes the launch with the row.

## Decisions in the store

- `Store.insert` adds a record. A rule-allowed request is inserted already `allowed`.
- `Store.resolve(id:verdict:by:reason:at:)` resolves a pending record. A record that is already resolved comes back unchanged: the first decision wins.
- `Store.expire(id:at:reason:)` marks a pending record `expired`.
- `Store.settle(id:as:by:reason:answered:at:)` (`Store+Questions.swift`) resolves a pending record as allowed or denied in one transaction, and replaces a question's stored prompt with the answered one when given. The engine's `decide` uses it. A record that is already resolved comes back unchanged; an unknown id throws, and so does a status other than allowed or denied. A secret answer is never passed to it.
- A record's `request_id` is unique. For a request of a structured session it is the decision's own id, because the agents' request ids repeat.
- `decided_by` is stored as text: `user`, `phone`, or `rule:<name>` (`Store.encode`).
- `Store.decision(id:)` reads one record (`Store+Drive.swift`).
- `decision_requests` (`Store+Durable.swift`) links a decision to the agent's own request id and digest and to the agent process that asked (`agent_pid`, `agent_pgid`, `agent_started_ms`; `DecisionRequestLink`). `HostEngine.ask` saves it with the record; a link that cannot be saved denies the request. `requestLinks(sessionId:)` reads at most `Store.maxRequestLinks`, newest decision first. `pruneDecisions` also runs `pruneRequestLinks`, which forgets links whose decision is gone, and `removeSession` deletes the session's links and policy.
- `session_policies` keeps one policy text per session (`setPolicy`, `policy(sessionId:)`), at most `Store.maxPolicyBytes`; a longer one is not kept.
- `terminal_processes` (`Store+Restarts.swift`) keeps the processes a session's terminal window ran when it opened (pid, group, start time in microseconds), at most `Store.maxTerminalProcesses` (8). `saveTerminalProcesses` replaces them in one transaction (none forgets them); a row whose numbers do not fit a process reads as none. `removeSession` deletes them; it deletes a session and everything kept beside it in one transaction.
- `set_aside_folders` keeps the sessions the user set aside with an untrusted helper folder and no recorded agent (`setAside`, `setAsideSessions`), the newest `Store.maxSetAside` (512). Housekeeping lists their folders for review.
- `sent_inputs` (`Store+Inputs.swift`) keeps each message with a `clientId` that was handed to an agent: its session, and what became of it (`queued`, `delivered`, `dropped`, or `NULL` while unknown), the newest `Store.maxSentInputs` (4 096). `recordSentInput` writes and prunes in one transaction; `sentInput` reads a state this build does not know as unknown. A `NULL` row stays `NULL` across restarts (the message may have reached the agent); only the agent's journal replay settles it to `delivered` (`HostEngine.settleReplayed`).
- `spent_presence` keeps the presence proofs already used, keyed by the SHA-256 of the signed message, with the time it was signed. `spendPresence` forgets the expired ones, then records a new one in one transaction; it answers false for one used before or when `PresenceGate.maxSpent` are kept.
- `Store.insert` keeps a decision's plan, form, session scope and notes in `decision_cards`, in the same transaction. Pruning a decision removes its card. `plan` is stored as text, `form` and `notes` as JSON. A stored `form` or `notes` that does not decode makes the record read with `detailTruncated` set and `offersSessionScope` cleared: the card would show less than was asked, so the record can only be denied.

## Migrations

`Migrations` (`Sources/MCHost/Store/Migrations.swift`) holds the schema as an ordered list of statement groups. `PRAGMA user_version` records how many were applied.

`Migrations.apply` runs at every `Store.init`:

1. It reads `user_version`.
2. It throws if the database is newer than the code (`database schema version N is newer than M`).
3. It applies each later group in its own transaction and sets `user_version` at the end of that transaction.
4. `Migrations.checkSchema` checks that `sessions` has the `drive` column, and throws `StoreError.invalid` otherwise. Two builds once numbered different steps 18 (the session reset here, a supervisor table there), so a database can say "18" without ever having had its sessions reset. The store refuses it instead of running on the terminal engine's schema.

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
| 18 | The reset for structured sessions (`Store.driveMigration`, `Store+Drive.swift`) |
| 19 | `supervisor_ideas_heads` (`SupervisorStore.ideasHeadsMigration`). It creates its table only if missing |
| 20 | `decision_requests`, `session_policies` (`Store.durableMigration`, `Store+Durable.swift`). A database that ran its first form, without the agent columns, gets them at every open (`Store.addAgentColumns`, guarded by `pragma_table_info`); its old links name no process and match nothing |
| 21 | `terminal_processes`, `spent_presence`, `set_aside_folders` (`Store.restartsMigration`, `Store+Restarts.swift`): what a host must know after a restart. It creates its tables only if missing |
| 22 | `sent_inputs` (`Store.inputsMigration`, `Store+Inputs.swift`): the messages handed to agents, by client id. It creates its table only if missing |

### What version 18 does

Version 18 is not additive. Sessions of the tmux engine have no process a driver could attach to, so they are dropped, not converted. Their conversations stay on disk and can be resumed from the Resume list, which starts a driven session on the chosen conversation (`HostEngine.resumeConversation`).

- `sessions` is dropped and created again with the columns above. `transcript_path` and `hooks_seen` are gone.
- `session_launch` is dropped. Its columns moved into `sessions`.
- `session_titles` is emptied.
- Every pending decision becomes `expired`, with the reason `sessions were reset by an update`. Resolved decisions are not touched.
- `decision_cards` is created. `decisions` itself is not altered.

Every statement of version 18 can run again on its own result.

### Why version 13 exists

Earlier builds numbered versions 9 to 12 differently for a while. Version 13 runs all four groups again. Each statement is `CREATE TABLE IF NOT EXISTS`, so a database from any of those builds ends up with all four tables.

### Rules for a new migration

These follow from the code as it is:

- Append a new group to `Migrations.all`. Never edit or reorder an applied group.
- Prefer `IF NOT EXISTS`, as every group since version 8 does. A test that builds an older database with sessions in it puts the old `sessions` table back first (`MigrationSequenceTests.beforeDrive`).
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
