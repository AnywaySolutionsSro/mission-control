# Terminal-parity workflows

The acceptance list for spec §7a: what a user does in a terminal session, done through
Octopod from the MacBook. `scripts/terminal-parity.sh` runs it with fake agents; the owner
runs the live part at install time. How the scripts work is in
[docs/technical/testing.md](../technical/testing.md#soak-and-terminal-parity).

Each case runs twice on a fresh temporary root: a control run and a run with the case's
disruption. Every client line goes through the installed `mc-relay`, as the MacBook's does.
A case passes when both runs complete, their final timeline dumps are the same byte for
byte, and no row, sent message or decision is lost or doubled.

## The workflows

Status is the last local run with fakes against `swift build` products (2026-11-30,
`PARITY_APPROVAL_WAIT=5`), with logging `claude` and `codex` shims first on the invoking
`PATH`: neither was called. Result: 17 passed, 8 skipped, 0 failed; the script exited 0.

| # | Workflow | Case in the script | Status |
|---|---|---|---|
| 1 | Start with a prompt; reply | `turn.agentscript` | passes |
| 1 | Reply while working (inject) | `inject.agentscript` (first message "first") | passes |
| 1 | Interrupt | `interrupt.agentscript`, asking | passes |
| 1 | Resend from history | `turn.agentscript`, its turn twice | passes |
| 2 | Approve | `permission-allow.agentscript`, asking | passes |
| 2 | Deny with a note | `permission-deny.agentscript`, asking | passes |
| 2 | Approve for the session | `permission-allow.agentscript`, asking, scope `session` | passes |
| 2 | Answer a question | `question.agentscript` | passes |
| 2 | Approve a plan (continue in `acceptEdits`); deny the second | `plan.agentscript` with a reply before its result | passes |
| 2 | An approval that waits ten minutes | `permission-allow.agentscript`, asking, `PARITY_APPROVAL_WAIT` (600 s; the local run used 5) | passes |
| 3 | Compact | `compact.agentscript` | passes |
| 3 | A background task ending by itself | none | skipped: `codex/background.agentscript` is a driver-level fragment (Swift suites) |
| 3 | Cycle the mode; switch model and effort; a passthrough slash command; an `@` mention | `turn.agentscript` plus the settings steps (`settings_script`) | passes |
| 4 | Quit the host mid-turn (SIGTERM) and start it again | `turn.agentscript`, slowed | passes |
| 4 | `kill -9` the host with an approval open, start it, approve | `permission-allow.agentscript`, asking | passes |
| 5 | Replace the app bundle while a turn runs; the old broker is re-attached | `turn.agentscript`, slowed | skipped without `--second-app`; needs the owner at install (two builds) |
| 6 | Drop the relay connection three times mid-stream; send while disconnected | `inject.agentscript`, slowed | passes |
| 7 | The agent crashes; resume | `turn.agentscript`, the agent killed after the message | passes |
| 7 | The agent reports logged out; sign in (fake); continue | none | skipped: `codex/login.agentscript` is a driver-level fragment (Swift suites); needs the owner at install |
| 7 | A rate limit; continue after | none | skipped: no agentscript of a rejected rate limit; needs the owner at install |
| 8 | Fill the journal's volume (a tiny disk image), free it: paused, continued, nothing lost | none | skipped: not automated; `SoakTests.aTurnThatNeverEnds…` covers the journal's own cap, the disk image needs the owner |
| 9 | Rewind | none | skipped: `claude/rewind.agentscript` is a driver-level fragment (Swift suites) |
| 9 | Fork | none | skipped: `codex/fork.agentscript` is a driver-level fragment (Swift suites) |
| 9 | End the session | `turn.agentscript` | passes |
| 9 | Open in terminal, type in the TUI, return; resume a saved conversation | none | skipped: needs a TUI stand-in in this script (`scripts/e2e.sh` covers open and return) |

Kind: cases 4, 5 and 6 and "7 the agent crashes" are resilience cases (the disrupted run
quits, kills or replaces the host, drops the link or kills the agent). The others run the
same script twice and check determinism: two runs give the same conversation, the same
messages to the agent and the same decisions.

"Asking" means the fixture's `echo hi` is replaced by `npm publish`: the rules allow
`echo hi` by themselves, so the recorded fixtures would never ask the user.

The client has a presence key, as the MacBook has after setup, and signs every approval
with it. The host refuses a remote approval of a flagged request ("npm publish"), of one
"for this session" and of a plan without that signature ("Not done: this laptop has no
approval key on the Studio."), and the agent then never gets its answer.

The plan case adds a reply ("planned") before the recorded turn's result: its two plans
are approval cards, so the recorded turn leaves the timeline empty, and an empty control
run proves nothing. In the crash case the resumed agent (started with `--resume`) plays
only the handshake.

The script exits 1 when any case fails, and keeps the failed cases' dumps (the log names
the folder); `scripts/terminal-parity-selftest.sh` checks that.

A case fails when `fake-agent.py` leaves its script (exit 2, 3 or 4: the host wrote a line
the script did not expect, or the agent's input closed while a line was still expected),
when a stand-in is called in a way no case expects, when the control run shows nothing,
when the two runs' dumps differ, or when the agents read a different set of user messages
(a message read twice shows there).

A slowed fixture has `delayMs` on every line the agent sends after the first message, so a
disruption lands in the middle of the turn.

## Running it

```sh
swift build
scripts/terminal-parity.sh                      # every workflow, fakes, .build/debug/Octopod
scripts/terminal-parity.sh --workflow 4 --keep  # one workflow, keeping the dumps
scripts/terminal-parity.sh --app build/Octopod.app/Contents/MacOS/Octopod \
    --second-app /path/to/second/Octopod.app/Contents/MacOS/Octopod     # workflow 5
```

## Live, at install time

1. `OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live --host <studio>` records the md5 of the
   Studio's `~/.claude/settings.json` and `~/.codex/config.toml` in
   `$TMPDIR/octopod-live-sums-<studio>`.
2. The owner runs workflows 1–4, 6 and 9 by hand from the MacBook in the installed app, on
   a scratch project, with Haiku and a read-only Codex turn, plus the cases marked "needs
   the owner at install" above.
3. `OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live-after --host <studio>` compares and
   fails on any difference. Nothing may change them.

The two-hour real-speed soak, `OCTOPOD_SOAK=1 scripts/soak.sh`, is also for the owner at
install time; it has not been run here.

`~/.claude.json` is not checked: the CLI itself rewrites it on every run (its project list
and counters), so its md5 changes whatever Octopod does.
