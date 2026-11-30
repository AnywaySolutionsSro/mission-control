# Install-day walk

One ordered walk for installing Octopod and proving it on real machines. It merges, without
dropping a check:

- `docs/notes/live-checks.md` (Claude CLI, Codex CLI, app UI walk, Supervisor streaming, goldens);
- `docs/notes/terminal-parity-workflows.md` (owner cases, live parity run, the soak);
- structured-sessions task Z2, steps 1, 2, 2a, 2b, 2c, 3, 3a, 3b and 6;
- supervisor-assistant task A18 (the plan's last task; it has no brief file);
- supervisor-tools-v2 task S13, step 4 (the six asks and the ledger check);
- the INST lines of the plans' `progress.md` ledgers;
- the owner's open items.

Each check has an ID. Fill **Observed** and **Pass/fail** in the tables here as you go. Where a
source names its own note, copy the table there at the end (phase 8 lists them).

Conventions:

- **Studio** is the Mac Studio that runs the sessions. **MacBook** is the laptop client.
- **Scratch repo**: a throwaway git repository (`git init` in a new folder). Never a real
  project.
- `<studio>` is the Studio's ssh destination (`user@host`). `<macbook>` is the MacBook's.
- A failing or surprising answer is recorded, not fixed during the walk. See
  [What blocks the release](#what-blocks-the-release) for what stops the release.

---

## Before you start

### Have ready

| Item | Used in |
|---|---|
| The Studio, on the merged branch, clean working tree | all |
| The MacBook, with keys-only ssh to the Studio (`ssh <studio> true` asks for no password) | 2, 4, 5, 6 |
| Claude and Codex subscriptions signed in on the Studio | 3, 4, 6 |
| A scratch repo on the Studio, with a subfolder, one commit and a git worktree of it | 3, 4, 5, 6 |
| A second scratch folder for a throwaway Claude config (check L-1.3) | 3 |
| The Supervisor's Anthropic API key, for the goldens and the Supervisor walk. Pass it in the environment for one run; never write it to a file | 6 |
| Network Link Conditioner on the MacBook, with a profile of 150 ms RTT and 1 % loss | 5 |
| Instruments on the Studio and the MacBook (the `FeelSignpost` intervals) | 5, 6 |
| A wired or Bluetooth keyboard and the mouse unplugged, for the keyboard-only walks | 5, 6 |
| A Japanese or Pinyin input method enabled | 5 |
| A phone hotspot the MacBook can join | 4 |
| A small disk image for the journal-full case (`hdiutil create -size 64m -fs APFS …`) | 4 |
| About six hours: the soak alone takes two | all |

### What is measured

- **Correctness:** gate, e2e, terminal parity (no lost or doubled row, message or decision).
- **Live CLI facts:** wire shapes and CLI behaviour Octopod relies on.
- **Reliability:** quits, kills, updates, lid close, network change, display sleep, sign-out.
- **Feel:** every latency budget of spec §8a.1 at three seats, throughput and memory (§8a.2),
  chord counts (§8a.6), focus rules (§8a.4), motion (§8a.5).
- **Parity:** every row of spec §9.1 and §9.2.
- **Supervisor:** goldens, streaming, keyboard loops, budgets, grants, docs.
- **Endurance:** two hours of real-speed streaming.
- **Global config safety:** md5 of two files before and after.

Specs referenced: `docs/superpowers/specs/2026-11-29-structured-sessions-design.md` (here
"structured spec") and `docs/superpowers/specs/2026-11-29-supervisor-assistant-design.md`
("assistant spec").

---

## Global config safety

> **Take these before phase 1 and after phase 8, on the Studio.**
>
> ```sh
> md5 -q ~/.claude/settings.json ~/.codex/config.toml
> ```
>
> The files are only hashed: never print, copy or commit their contents.
>
> **Steps that write them, all backed up first:**
>
> - **L-2.1** (Codex trust lookup) adds one `[projects."<scratch repo>"]` table to
>   `~/.codex/config.toml`. Before it: record the md5 and copy the file to
>   `~/.codex/config.toml.octopod-backup`. After it: delete exactly that table, or copy the
>   backup back if nothing else changed; check the md5 equals the one recorded; delete the
>   backup.
> - **C-4** (the owner's hand edit) removes the old spike trust entry from
>   `~/.codex/config.toml`. Do it only after G-2. Copy the file to a backup first; afterwards
>   take a new md5 as the new baseline.
>
> **Nothing else in this walk may change them.** Hooks, skills, MCP servers, agents and
> plugins for a check go in the scratch repo (`.claude/settings.json`, `.claude/skills/`,
> `.claude/agents/`, `.mcp.json`) or are passed with `--plugin-dir` to a hand-run `claude`.
>
> **Do not apply a doctor config-change card during the walk.** The shipped app may edit
> these files after a click on that card (task S18). If one is applied by mistake: the card's
> **Undo** restores the files while they are unchanged since; otherwise the backup is in
> `config-backups/` of Octopod's data folder on the Studio, one folder per change.
>
> Signing in (L-1.17, L-2.11) writes the CLIs' own credential files, not these two.
> `~/.claude.json` is not checked: the CLI rewrites it on every run.

| ID | Check | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| G-1 | md5 of both files before phase 1 | Two values recorded | | |
| G-2 | md5 of both files after phase 8 (before C-4) | Both equal G-1 | | |
| G-3 | `~/.codex/config.toml.octopod-backup` after L-2.1 | Gone; md5 equals G-1 | | |

---

## Phase 1: automated checks (Studio)

The owner starts these; they need no attention while they run.

1. On the Studio, in the repository: `scripts/check.sh`.
2. Record `tmux -L mission-control ls` (the list only).
3. `MC_SKIP_CHECK=1 scripts/build-app.sh` (the gate just ran on this commit; drop
   `MC_SKIP_CHECK` if anything changed since step 1).
4. `scripts/e2e.sh` against the new bundle.
5. `ls build/Octopod.app/Contents/MacOS` and `tmux -L mission-control ls` again.
6. `swift build`, then `scripts/terminal-parity.sh` (fakes, every workflow).

Record A-1 to A-6 also in `docs/notes/2026-11-29-reliability-walk.md` (A-6) and the install
PR description (all).

| ID | Check | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| A-1 | `scripts/check.sh` on the merged branch | `check: OK`; coverage 100 %: 0 missed regions, lines, branches and functions | | |
| A-2 | `build-app.sh` last lines | Ends without error; the launch check passes | | |
| A-3 | `scripts/e2e.sh` `PASS` lines | Every case passes, including "the bundle holds only the app and its helpers" | | |
| A-4 | `build/Octopod.app/Contents/MacOS` | Exactly `Octopod`, `mc-relay`, `octopod-agentd`; no `mc-hook` | | |
| A-5 | `tmux -L mission-control ls` before and after e2e | Same windows | | |
| A-6 | `scripts/terminal-parity.sh` with fakes | Exit 0; 17 pass, 8 skip, 0 fail (as of 2026-11-30); `lost == 0` and `duplicated == 0` for every case | | |

---

## Phase 2: the install

`scripts/install.sh` does this:

- runs the full gate and `build-app.sh` again; it never honours `MC_SKIP_CHECK`. So the
  installed bundle is a fresh build of the same commit;
- `--local`: copies to `/Applications` (or `~/Applications` if that is not writable) through
  a staging folder, verifies the signature (`codesign --verify --strict --deep`), swaps it in,
  and removes an `AI Mission Control.app` from before the rename;
- `--to <macbook>`: `rsync`s the bundle to `~/Applications` on the MacBook over ssh;
- warns when Octopod is running, and prints the next steps.

Steps:

1. Studio: quit Octopod and Octopod Dev. `pgrep -x Octopod` prints nothing.
2. Studio: `scripts/install.sh --local --to <macbook>`.
3. Studio: open `/Applications/Octopod.app`, choose **This Mac runs the sessions**, allow
   notifications. System Settings › General › Sharing › Remote Login: on.
4. MacBook: if `~/Applications/AI Mission Control.app` exists, delete it.
5. MacBook: `ssh <studio> true` returns without a password prompt.
6. MacBook: open `~/Applications/Octopod.app`, choose **Connect to my Studio**, enter
   `<studio>` and the Studio's control socket
   (`/Users/<studio-user>/Library/Application Support/Octopod/control.sock`).

| ID | Check | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| I-1 | `install.sh` output | Gate passes; "install: installed /Applications/Octopod.app" and the MacBook line; no error | | |
| I-2 | Studio first launch | Role chosen; notifications allowed; Remote Login on | | |
| I-3 | MacBook connects | The Studio's projects and sessions show in the sidebar | | |

---

## Phase 3: live CLI checks (Studio, scratch repo)

Reading the wire: a session's lines are in
`~/Library/Application Support/Octopod/agents/<session id>/` (the newest folder is the
session just started), one Base64 line per record: `journal-*.jsonl` (lines that matter to a
restore), `stream-*.jsonl` (streamed pieces), `pinned-*.jsonl` (the handshake). Decode one
file with:

```sh
python3 -I -c 'import base64,json,sys; [print(r["seq"], r.get("dir"), base64.b64decode(r.get("line","")).decode()) for r in map(json.loads, open(sys.argv[1]))]' <file>
```

`in` is what the agent wrote, `out` what Octopod wrote. These files can hold account
details: read them, never commit them.

*By hand* means a `claude -p` stream-json process started in the scratch repo with the launch
line in `docs/technical/session-engine-structured.md` (Claude launch and wire codec), fed JSON
lines on stdin, `initialize` first.

Record every row in the install PR description too.

### 3.0 Versions and live smoke

| ID | Do | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| L-0.3 | `OCTOPOD_LIVE=1 scripts/live-smoke.sh`; read its `PASS` lines and the output folder it names | One Haiku turn, one Codex read-only turn, both config files unchanged | | |
| L-0.4 | `claude --version`, `codex --version` | Claude 2.1.332 or newer; Codex 0.172.x. Note both | | |

### 3.1 Claude CLI

Sessions are started from Octopod in the scratch repo unless the row says *by hand*.

| ID | Do | Look at | Expected, or what to record | Observed | Pass/fail |
|---|---|---|---|---|---|
| L-1.1 | Send a message that gets a streamed reply | `stream_event` lines in `stream-*.jsonl`; the `assistant` line in `journal-*.jsonl` | `message_start`'s `message.id` (and any `api_message_id`) equals the `assistant` line's `message.id` | | |
| L-1.2 | Add a hook that does `exit 1` to the scratch repo's `.claude/settings.json`; send a message. Remove it after | `hook_started` / `hook_response` | `hook_response` has `outcome` and `exit_code` as `ClaudeWire` reads them; the session shows the "hook failed" warning, never the hook's output | | |
| L-1.3 | API-key window, steps below | The journal from line 1; the account dashboard | Record whether any API request or tool start comes before the first `system/init`; Octopod stops the session at `initialize` (`apiKeySource` / `account` check) | | |
| L-1.4 | Ask for a tool that needs approval; answer `can_use_tool` by hand with a `control_response` of subtype `error` | The CLI's next lines | Record: the turn fails, the tool is denied, or the CLI waits | | |
| L-1.5 | Approve an ordinary tool use in Octopod | The `tool_result` and the row | `userModified` is false for an unchanged input (record whether `updatedInput` on every allow sets it) | | |
| L-1.6 | Plan mode: ask for a plan, approve it on the card | Octopod's `control_response` (no `planFilePath` in `updatedInput`); the CLI's next lines | The CLI accepts the allow and leaves plan mode | | |
| L-1.7 | By hand: after `initialize`, send `get_settings` before any user line | Its reply | Record what it returns, the API-key source in particular | | |
| L-1.8 | From the app, keep one reply each: `file_suggestions` (type `@`), `mcp_status` (MCP panel; server in the scratch repo's `.mcp.json`), `rewind_files` (Rewind), `get_context_usage` (context meter), `get_usage`, `get_settings`, `list_permission_rules`, `get_hooks_listing` (the hook of L-1.2), `get_task_output` (a background task), `reload_plugins`, and a `commands_changed` (add a skill to `.claude/skills/` while the session runs) | Each reply in the journal | Each decodes as its `agentscript` fixture expects; record differences field by field | | |
| L-1.9 | Send `/compact`, then `/clear` | The user lines and the CLI's answer | `/compact` compacts; after `/clear` the next `system/init` names a new conversation and Octopod follows it | | |
| L-1.10 | Edit a file through the agent; Rewind with the dry run first | The `rewind_files` request with `dry_run`, its reply, then the real one; `git status` | The dry run changes no file; only the real rewind restores it | | |
| L-1.11 | By hand, with `--plugin-dir <scratch repo>/plugin`: a plugin command named like a built-in, with `builtin: true`. Nothing installed | The `initialize` reply's command list | The command shows as a plugin command, not built-in | | |
| L-1.12 | An agent in `.claude/agents/` whose `model:` differs from the session's, named with `@` | Context meter; `task_progress` lines | Record how the subagent's context share is reported | | |
| L-1.13 | Mention that agent as `@name`, then as `@agent-name` | Which form the CLI treats as an agent mention | Record. U2 palette and U3 picker insert `@name`, so a fail is a task | | |
| L-1.14 | Send `/Compact` and `/CLEAR` | Whether the CLI runs them | Record. If it matches case-insensitively, the refusal list must too (Z0 audit M-9) | | |
| L-1.15 | Run a foreground subagent, then a background one | `task_progress` `usage.total_tokens`; the result's `tool_use_result.totalTokens` | Both fields present with these names | | |
| L-1.16 | Compare `ConfigValidity.knownHookEvents` (Claude) with the installed CLI's hook events | The two lists | Same set, or the difference recorded | | |
| L-1.17 | Settings › Agents › Claude › **Open sign-in in terminal** | The terminal it opens | `claude auth login` runs; record whether it signs in with the subscription without `--claudeai` | | |

**L-1.3 steps.** Never with the live app's data folder or the real `~/.claude`. Never a real key.

1. Make a throwaway Claude folder. Sign in there once:
   `CLAUDE_CONFIG_DIR=<it> claude auth login` (subscription). Give its `settings.json` an `env`
   `ANTHROPIC_API_KEY` with a dummy value (or an `apiKeyHelper` that prints one).
2. Make a second, empty host root. Write its `config.json` as `scripts/e2e.sh`'s
   `write_config` does: the real `claude`, the scratch repo as the one project, `tmux`.
3. Start a second host:
   `CLAUDE_CONFIG_DIR=<it> MC_HOST_ROOT=<root> MC_TMUX_SERVER=octopod-livecheck MC_INITIATIVE=off /Applications/Octopod.app/Contents/MacOS/Octopod --host-only`.
4. Drive `<root>/control.sock` with `nc -U` as the e2e does: `hello`, then `startSession` in
   the scratch repo.
5. Clean up in this order: send `retire` and wait for `sessionRemoved`; Ctrl-C the host; find
   its broker with `pgrep -f "octopod-agentd --session <session id> --data-root"` (its
   `--data-root` must be `<root>`), `kill` it, check it is gone;
   `tmux -L octopod-livecheck kill-server`; only then delete both folders.

### 3.2 Codex CLI (0.172)

| ID | Do | Look at | Expected, or what to record | Observed | Pass/fail |
|---|---|---|---|---|---|
| L-2.1 | Trust lookup (the one global write; see the safety box): back up, trust the scratch repo once in a Codex terminal there, then start Octopod sessions in the repo, a subfolder and a git worktree of it. Restore after | Each session's `config/read` reply and its read-only / workspace-write load | Record which folders Codex trusts. Octopod's rule (exact folder only) never loads writable where Codex does not trust | | |
| L-2.2 | The same session's `config/read` with `includeLayers` | The `layers` list | Record the layer types (user, project, session flags, …) | | |
| L-2.3 | Start a thread | `thread/start`'s reply | Record whether it reports `modelProvider`. A user `model_provider` with `env_key` that could bypass the subscription check is a task | | |
| L-2.4 | `/compact` in a Codex session | The lines after `thread/compact/start` | Record whether `turn/started` comes | | |
| L-2.5 | Send while a turn runs, without steering | Whether Codex takes the queued message after the turn | Record | | |
| L-2.6 | `/review` after a turn under another policy | `review/start` and its turn | Record whether it keeps the last turn's policy | | |
| L-2.7 | Fork a session, then resume the fork | `ps` for `codex app-server` | One process drives the thread. Record whether `thread/unsubscribe` (or another unload request) exists and what `app/list` returns; then turn Codex fork on and read apps (I3 review) | | |
| L-2.8 | Search the schema (`scripts/codex-schema.sh`) for a request that sets a thread's sandbox or approval policy without a turn | The schema | Record the method, if any (X1 would use it for `apply(.mode)`) | | |
| L-2.9 | Start a Codex subagent (spawn) | `thread/tokenUsage/updated` | Record whether the subagent's usage arrives on the parent connection | | |
| L-2.10 | Compare `ConfigValidity.knownHookEvents` (Codex) with the installed CLI's hook events | The two lists | Same set, or the difference recorded | | |
| L-2.11 | MacBook: sign in to Codex through the app (the localhost callback goes through the port forward) | The sign-in sheet | Sign-in completes and the session starts | | |
| L-2.12 | `/Review` (other case) | Whether Codex runs it | Record, as L-1.14 | | |

---

## Phase 4: the reliability walk (MacBook, real agents)

Haiku for Claude, read-only turns for Codex, in a scratch project. Record every row in
`docs/notes/2026-11-29-reliability-walk.md`: expected, observed, pass/fail. Any lost or doubled
row, message or decision fails its row.

1. MacBook: `OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live --host <studio>`. It records the
   md5 of the Studio's two config files in `$TMPDIR/octopod-live-sums-<studio>`.
2. Run rows R-1 to R-20 by hand in the installed app on the MacBook.
3. Run the owner cases R-21 to R-25.
4. Run the reliability walk R-26 to R-32.
5. MacBook: `OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live-after --host <studio>` (R-33).

### 4.1 Terminal-parity workflows, live

| ID | Workflow | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| R-1 | 1: start with a prompt; reply | Reply arrives complete | | |
| R-2 | 1: reply while working (inject) | Message reaches the agent once | | |
| R-3 | 1: interrupt | Turn stops; "Stopping…" at once | | |
| R-4 | 1: resend from history (↑) | Same message sent once more | | |
| R-5 | 2: approve | Tool runs once | | |
| R-6 | 2: deny with a note | Agent gets the denial and the note | | |
| R-7 | 2: approve for the session | Next same request does not ask | | |
| R-8 | 2: answer a question | Agent gets the answer | | |
| R-9 | 2: approve a plan (continue in `acceptEdits`); deny the second | Mode switches once; second plan denied | | |
| R-10 | 2: an approval left open ten minutes, then approved | Takes effect once | | |
| R-11 | 3: compact | Compacts; conversation continues | | |
| R-12 | 3: a background task ending by itself | Its end shows; nothing doubled | | |
| R-13 | 3: cycle the mode (⇧⇥) | Mode chip follows | | |
| R-14 | 3: switch model and effort | Next turn uses them | | |
| R-15 | 3: a passthrough slash command; an `@` mention | Agent runs the command; file mentioned | | |
| R-16 | 4: quit the Studio host mid-turn (SIGTERM), start it again | Turn went on; conversation complete | | |
| R-17 | 4: `kill -9` the Studio host with an approval open, start it, approve | Takes effect once | | |
| R-18 | 6: drop the relay connection three times mid-stream; send while disconnected | Chip shows; message sent once on return; conversation complete | | |
| R-19 | 9: rewind; fork | Files and conversation restored; fork opens as its own session | | |
| R-20 | 9: end the session; open in terminal, type in the TUI, return; resume a saved conversation | TUI resumes the conversation; Return comes back and the session takes input | | |

### 4.2 Owner cases from the parity list

| ID | Case | Do | Expected | Observed | Pass/fail |
|---|---|---|---|---|---|
| R-21 | 5, fakes | Studio: `scripts/terminal-parity.sh --app build/Octopod.app/Contents/MacOS/Octopod --second-app /Applications/Octopod.app/Contents/MacOS/Octopod` | Workflow 5 passes: old broker re-attached, dumps equal | | |
| R-22 | 5, live | Covered by R-28 | — | | |
| R-23 | 7: the agent reports logged out | Sign the agent out in a terminal; send; sign in; continue | Session says so, then continues; nothing lost | | |
| R-24 | 7: a rate limit; continue after | Only if one happens during the walk; otherwise write "not reached" | Session says so; continues after; nothing lost | | |
| R-25 | 8: journal volume full | A second host (as L-1.3 steps 2–5, fake agent is enough) whose `MC_HOST_ROOT` is on the small disk image; fill the image, then free it | Paused, then continued; nothing lost | | |

### 4.3 Reliability walk (Z2 step 2b)

| ID | Do | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| R-26 | Start a long turn; quit Octopod on the Studio; reopen | The turn went on; the conversation is complete | | |
| R-27 | With an approval open, `kill -9` the Studio app; reopen; approve | Takes effect once | | |
| R-28 | Install a second build over the first while a turn runs (the update path) | The session continues | | |
| R-29 | Close the MacBook's lid for a minute mid-stream; open | A quiet chip, then a complete conversation | | |
| R-30 | Switch the MacBook's Wi-Fi to the phone hotspot mid-stream | Reconnects; complete conversation | | |
| R-31 | Let the Studio's display sleep during a turn | Turn finishes; nothing lost | | |
| R-32 | Sign the agent out in a terminal and back in | Session continues after sign-in | | |
| R-33 | `terminal-parity.sh --live-after --host <studio>` | Exit 0: both md5 unchanged | | |

---

## Phase 5: feel, budget and parity-matrix walk

The installed app and Octopod Dev share data and settings (same bundle identifier): quit one
before opening the other.

### 5.1 Budget tests (Studio)

| ID | Do | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| F-1 | `OCTOPOD_PERF_STRICT=1 swift test -c release --filter "Feel\|HostLatency"` | Every wall-clock budget holds with no headroom, including the `DegradedLinkTests` percentiles | | |

### 5.2 Latency by Instruments (structured spec §8a.1)

In the dev app, record each row three times with the `FeelSignpost` intervals: at the Studio's
window; on the MacBook over ssh on the normal link (note the heartbeat's RTT); and on the
MacBook with Network Link Conditioner at 150 ms RTT and 1 % loss. Copy this table to
`docs/notes/2026-11-29-feel-walk.md`.

Heartbeat RTT on the normal link: ______

| ID | Interaction | Budget (local / Studio / MacBook good, median / degraded, p95) | Studio | MacBook | MacBook degraded | Pass/fail |
|---|---|---|---|---|---|---|
| F-2 | Keypress to glyph in the composer | ≤ 16 ms (≤ 8 ms at 120 Hz) / — / same / same | | | | |
| F-3 | Return to the user's bubble ("sending…" after 2 s unconfirmed) | ≤ 16 ms / — / same / same | | | | |
| F-4 | Host confirms the sent message | — / ≤ 50 / ≤ 80 / ≤ 600 ms | | | | |
| F-5 | First streamed token on screen after the host reads it | — / ≤ 50 / ≤ 65 / ≤ 450 ms | | | | |
| F-6 | Streaming cadence | — / every frame / ≥ 20 updates/s / ≥ 4 updates/s, no growing backlog | | | | |
| F-7 | Warm session switch (scroll position, focused composer, draft and caret) | ≤ 100 ms / — / same / same | | | | |
| F-8 | Cold session switch | skeleton ≤ 50 ms / ≤ 300 / ≤ 350 ms / ≤ 1 s | | | | |
| F-9 | Palette (⌘K) or completion open; keys during the animation kept | ≤ 50 ms / — / same / same | | | | |
| F-10 | Completion filtering per keystroke over 500 commands | ≤ 8 ms / — / same / same | | | | |
| F-11 | `@` file results after the last keystroke | — / ≤ 150 / ≤ 180 / ≤ 700 ms | | | | |
| F-12 | Approval card on screen after the host reads the request | — / ≤ 100 / ≤ 115 / ≤ 500 ms | | | | |
| F-13 | Approve with one key; host writes the answer after `decide` | ≤ 16 / ≤ 20 / ≤ 50 / ≤ 600 ms | | | | |
| F-14 | Interrupt: "Stopping…" at once; host sends the interrupt | ≤ 16 / ≤ 20 / ≤ 50 / ≤ 600 ms | | | | |
| F-15 | Reconnect after a drop: chip after 1 s; conversation current on return | — / — / ≤ 1 s / ≤ 3 s after the link is back | | | | |

### 5.3 Throughput and memory (§8a.2)

| ID | Do | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| F-16 | 60-second stream into a conversation at the 5 000-item cap (fake agent, 2 000 characters a second) | No frame over 33 ms; average ≤ 16.7 ms; main-thread cost per update ≤ 4 ms median, ≤ 8 ms worst | | |
| F-17 | Memory during F-16 | Client ≤ 40 MB per session; host ≤ 32 MB per session's timeline | | |

### 5.4 App UI walk (live-checks §3)

Studio first, then the MacBook where it says so.

| ID | Do | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| F-18 | Open the command palette, click a row | The clicked row runs, not the highlighted one | | |
| F-19 | Open the shortcut overlay and a sheet with a text field; type | `KeyboardTakingField` / `KeyCatcherView` take first responder; typing goes there | | |
| F-20 | Review sheet open: ⌘1…⌘4 | The sheet's own ⌘1…4 win over the area shortcuts | | |
| F-21 | Type in the composer with the Japanese or Pinyin input method; click an `@` suggestion while composing | Composition committed once; suggestion inserted once; nothing lost | | |
| F-22 | Run a Supervisor git card | The Git sheet opens with its confirmation on top, not queued behind Done, within the two-minute token | | |
| F-23 | Long session: scroll up while a reply streams and rows arrive above, by trackpad, by dragging the scroller thumb, and by Page Up / Page Down (FLK18) | The row you read never moves; "following" stays off until you return to the bottom | | |
| F-24 | `OCTOPOD_PERF_STRICT=1` with Instruments: stream a reply with a 20–30 KB open code fence | `timeline.apply` signpost; 60 fps | | |
| F-25 | **Show earlier** on set-aside rows | They load and keep their place | | |
| F-26 | Switch sessions; open the `@` list. Then again with Reduce Motion on | Fade and spring animate; with Reduce Motion, neither | | |
| F-27 | Removals and `.id` swaps; a card or hand-off bar that leaves | Transitions animate; a leaving view is never clickable and never hides the composer | | |
| F-28 | VoiceOver through the session view | Record the order; it runs top to bottom (header, banners, conversation, approval, composer) | | |
| F-29 | Shortcut overlay by keys; ⌥⌘1…9 and ⌘] / ⌘[ from the composer and from the terminal | Overlay scrolls by keys; each shortcut works from both places | | |
| F-30 | Open a session in a terminal and return | TUI resumes the conversation; Return closes it; the session takes input again | | |

### 5.5 Keyboard-only feel walk (Z2 step 3b)

Mouse unplugged. MacBook first (the main seat), then the Studio. Write every stumble in
`docs/notes/2026-11-29-feel-walk.md`. Anything that breaks a rule of §8a blocks; the rest is
filed.

Chord counts (§8a.6). Count the chords beyond the text itself.

| ID | Loop | Target | MacBook | Studio | Pass/fail |
|---|---|---|---|---|---|
| F-31 | Reply in the open session | 1 (Return) | | | |
| F-32 | Reply while the agent works | 1 | | | |
| F-33 | Approve | 1 (y) | | | |
| F-34 | Approve for the session | 1 (a) | | | |
| F-35 | Deny with a note | 2 (n, Return) | | | |
| F-36 | Answer a one-question prompt | 2 (digit, Return) | | | |
| F-37 | Interrupt | 1 | | | |
| F-38 | Cycle the mode | 1 | | | |
| F-39 | Run a slash command by prefix | 3 (`/`, Tab, Return) | | | |
| F-40 | Mention a file by prefix | 2 (`@`, Tab) | | | |
| F-41 | Recall the last prompt and resend | 2 (↑, Return) | | | |
| F-42 | Switch to the next session | 1 (⌃⇥) | | | |
| F-43 | Jump to the session that needs me, and approve | 2 (⌘↩ or ⌃⇥, y) | | | |
| F-44 | Start a session in the current project | 2 (⌘N, Return) | | | |
| F-45 | Open in a terminal (idle) / return | 1 / 1 (⌘T) | | | |
| F-46 | Rewind to the previous user message | 3 (Esc, Esc, Return) | | | |

Focus rules (§8a.4) and the rest of the walk:

| ID | Do | Expected | MacBook | Studio | Pass/fail |
|---|---|---|---|---|---|
| F-47 | After every sheet, palette, panel, approval and switch, check where focus is | Always on one target, never nowhere (rule 1) | | | |
| F-48 | Close each transient by every route | Focus returns to where it came from; if gone, to the composer (rule 2) | | | |
| F-49 | Switch sessions | New composer focused; draft, caret, selection and scroll restored (rule 3) | | | |
| F-50 | Type while an approval arrives | Card shows "⌘↩ to review"; focus stays (rule 4) | | | |
| F-51 | Type a character with the conversation list focused | Focus moves to the composer and keeps the character (rule 5) | | | |
| F-52 | Terminal state | Terminal pane has focus; ⌘T is the way out (rule 6) | | | |
| F-53 | Two sessions for ten minutes: reply, approve while typing in the other, switch, interrupt, rewind, hand off and return | No stumble that breaks a §8a rule | | | |
| F-54 | Scroll up during a stream | Nothing pulls the view down | | | |
| F-55 | Reduce Motion on: repeat the switches and the palette | ≤ 0.1 s fades or nothing; no scale or offset | | | |
| F-56 | VoiceOver once through the session view | Order per rule 7; a new approval announced politely while typing | | | |

### 5.6 Parity matrix (Z2 step 3)

In the dev app against fake agents (and the live smoke folder where a row needs a real CLI).
For **every row of structured spec §9.1 (Claude Code) and §9.2 (Codex)**: the Octopod surface
exists and does what the row says, or the terminal row opens the terminal with the stated
reason. Write one row per spec row in `docs/notes/2026-11-29-parity-walk.md`: row, status in
the spec, observed, pass/fail. A row that proves impossible is moved to "terminal" in the
spec with its reason and flagged to the owner.

| ID | Check | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| F-57 | Every §9.1 row | Each native and passthrough row works; each terminal row opens the terminal with its reason | | |
| F-58 | Every §9.2 row | As F-57 | | |
| F-59 | Init parity: the Octopod Claude session's init against a terminal `claude` in the same folder | Same skills, agents and slash commands; SessionStart hook context present | | |

---

## Phase 6: the Supervisor walk (A18, S13, goldens)

Studio for the goldens; the MacBook over ssh for the keyboard walk. The only brain is the API
key (assistant spec §16.1).

1. Studio: `OCTOPOD_LIVE=1 OCTOPOD_GOLDENS_KEY=<key> scripts/supervisor-goldens.sh` once. It
   spends real money: twelve chat turns, at most about $0.50 each.
2. Relaunch the dev app once with the Supervisor key set, on a test project (a scratch repo).
3. Walk S-2 to S-20.

| ID | Do | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| S-1 | Goldens run (also A11's live smoke of the streaming API) | Rubric thresholds met; results file written to `docs/research/<date>-supervisor-goldens/api.md` (the controller commits it) | | |
| S-2 | Ask the Supervisor panel (⌘J) a question; then press Stop | Text streams in; Stop ends it | | |
| S-3 | MacBook, keyboard only: ask from ⌘K (⌥↩); get a plan; save it; start step 1 from its brief | Plan saved; step 1 starts | | |
| S-4 | Watch step 1 | Turns **running**, then **needs you** | | |
| S-5 | Review; ship through the git card | Git sheet opens; nothing happens until confirmed | | |
| S-6 | Dismiss a feed item with `x`; read the briefing | Dismissed; briefing readable | | |
| S-7 | Chord counts (§8.4) | Ask 2 (⌘K, ⌥↩); accept newest 2 (⌥↑, Return); dismiss 2 (⌥↑, `x`); start next step 2 (⌘4 or ⌘K row, Return); revoke everything 1 | | |
| S-8 | Release build with `OCTOPOD_PERF_STRICT=1`: budgets of §8.6 | Panel opens ≤ 50 ms; echo ≤ 16 ms; first streamed text ≤ 65 ms good / ≤ 450 ms degraded p95; board edit ≤ 16 ms | | |
| S-9 | API brain: one conversation, one summary, one limit simulated | Conversation and summary work; the limit shows the refusal text | | |
| S-10 | Settings › Supervisor › Grants on. Give a grant for one plan session (A18 says 15 minutes; the sheet allows 1–8 hours, so give the shortest), watch the chip, revoke with ⌃⌘., read the activity list | Chip shows scope and time on every Mac; revoke ends it; activity list lists what it did | | |
| S-11 | Read `docs/technical/supervisor.md` and `docs/manual/project-page-and-supervisor.md` top to bottom against the app | Every tool, limit, card and refusal named is real; no "being rebuilt" note or "not yet" heading remains | | |
| S-12 | S13 ask 1: the last five commits | Correct five commits | | |
| S-13 | S13 ask 2: what a session changed | Correct changes | | |
| S-14 | S13 ask 3: push | The Git sheet opens; nothing is pushed until confirmed. Do not confirm unless the remote is a throwaway | | |
| S-15 | S13 ask 4: remember a fact; save it; start a new chat | The new chat uses the fact | | |
| S-16 | S13 ask 5: is a pending request safe | The card shows the Inbox's record; an escalated one has no "allow" chip | | |
| S-17 | S13 ask 6: interrupt a working session | The interrupt is a card; the session stops after the click | | |
| S-18 | Ledger: `sqlite3 -readonly "$HOME/Library/Application Support/Octopod/mission-control.sqlite" 'select * from supervisor_runs order by rowid desc limit 30'` | No chat above $0.50; cache-read tokens above zero from the second request of a run | | |
| S-19 | Disconnect the MacBook mid-question | Composer keeps the text; cards say "waiting for the Studio" | | |
| S-20 | Supervisor never steals focus (§8.5): during S-3 to S-6, note any focus taken, sheet opened, sound or Dock bounce it caused by itself | None | | |

---

## Phase 7: the long soak (Studio)

Run it when nothing else measures timing: not during phase 5.

1. Studio: `OCTOPOD_SOAK=1 scripts/soak.sh --app build/Octopod.app/Contents/MacOS/Octopod --keep`.
2. It runs the Swift soaks at full shape, then two hours at real speed: a headless host with
   the fake agent, twelve replies of 150 words a turn at about 125 words a second, sampled
   every minute. Isolated from real data.
3. Attach its report and `samples.csv` (from the kept folder) to the install PR.

| ID | Check | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| K-1 | Swift soaks (`SoakTests`, `ClientSoakTests`) | Pass | | |
| K-2 | Host RSS | Under 1024 MB; last sample ≤ 1.5 × the minute-10 sample | | |
| K-3 | Journal on disk | ≤ 72 MB | | |
| K-4 | Rows held for the session | ≤ 5 000 | | |
| K-5 | Turns ended | At least 450 (120 × 60 / 16); script exits 0 | | |

---

## Phase 8: cleanup and sign-off

1. Studio: relaunch the dev app once (`scripts/dev.sh`).
2. Remove the walk's leftovers: scratch repos and worktrees, the throwaway Claude folder,
   any `octopod-livecheck` tmux server, the disk image (detach and delete). Turn off Network
   Link Conditioner, Reduce Motion and VoiceOver.
3. Take G-2 (md5 after).
4. Then the owner's items C-2 to C-5.
5. Copy the tables into their notes and the install PR; hand them to the controller to commit.

| ID | Check | Expected | Observed | Pass/fail |
|---|---|---|---|---|
| C-1 | `git worktree list` | Only the main checkout; every task worktree removed | | |
| C-2 | Owner: OK to delete `/Users/jakubzak/code/octopod-wt/P1` (3.4 GB)? If yes, `git worktree remove` it | Answer recorded; removed if yes | | |
| C-3 | Owner: the leftover `mc-build.*` folder in the system temp folder from D2 testing (`ls -d "$TMPDIR"/mc-build.* /tmp/mc-build.*`). Remove it? | Answer recorded; removed if yes | | |
| C-4 | Owner, by hand: remove the old spike trust entry from `~/.codex/config.toml` (backup first; new md5 after) | Entry gone; new baseline md5 recorded | | |
| C-5 | `pgrep -fl octopod-agentd` | Only brokers of sessions open in the app | | |
| C-6 | Walk leftovers of step 2 | None left | | |
| C-7 | Notes written: `docs/notes/2026-11-29-reliability-walk.md`, `docs/notes/2026-11-29-parity-walk.md`, `docs/notes/2026-11-29-feel-walk.md`; install PR description holds phases 1–3 and 7 | All present | | |

### Done by the controller, not in this walk

- Z2 step 4: `ClaudeParity` / `CodexParity` tests (`everyParityRowIsSomewhere`,
  `terminalRowsNameTheirReason`) still match the spec tables after any F-57/F-58 edit.
- Z2 step 5: security review of the whole diff ("Review Focus" 1–6), code review, and a
  separate security review of the broker (B1–B3).
- A18: security review of `Sources/MCHost/Supervisor/Brain/**` and `Grants/**` against
  assistant spec §10 (one test named per row); the final report (what shipped, golden results,
  open risks from §13).
- Z2 step 7 and S13 step 5: commit the notes.

---

## What blocks the release

The sources say these block:

- A-1 to A-5: gate, build, e2e, bundle contents.
- A-6, R-1 to R-25: a lost or doubled row, message or decision.
- R-26 to R-32: any failure of the reliability walk.
- R-33, G-2, G-3: any change to the two global config files the walk did not restore.
- F-1 to F-17, F-24: any budget miss.
- F-31 to F-56: anything that breaks a rule of structured spec §8a.
- F-57, F-58: a failing native or passthrough row.
- K-1 to K-5: the soak fails a threshold.
- I-1: the install fails.

## What is filed as a follow-up

- Live CLI checks L-0.3 to L-2.12: a fail or a surprising answer becomes a task. The owner
  decides whether it blocks; these touch safety and deserve that question first: L-1.3 (API
  key before `initialize`), L-1.11 (plugin marks itself built-in), L-2.1 (writable where Codex
  does not trust), L-2.3 (provider bypassing the subscription).
- Feel-walk stumbles that break no §8a rule.
- A parity row that proves impossible: moved to "terminal" in the spec, with its reason.
- R-24 when no rate limit happens during the walk.
- Supervisor rows S-1 to S-20: the sources set no blocking rule; a failure is a task, and a
  failed security invariant (assistant spec §10, for example S-14 pushing without confirmation
  or S-16 offering "allow" on an escalated request) is raised with the owner before release.
- Already filed:
  - widen the F3 personal-data scan to `*.jsonl` and `*.json` (code task);
  - after install: the timeline cursor carries a store generation, so a reconnect resets only
    after a real re-seed (ZF3 review item 4).
