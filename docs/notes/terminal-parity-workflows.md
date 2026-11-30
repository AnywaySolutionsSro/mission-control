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

| # | Workflow | Case in the script | Status with fakes |
|---|---|---|---|
| 1 | Start with a prompt; reply | `turn.agentscript` | runs |
| 1 | Reply while working (inject) | `inject.agentscript` | runs |
| 1 | Interrupt | `interrupt.agentscript` | runs |
| 1 | Resend from history | `turn.agentscript`, its turn twice | runs |
| 2 | Approve | `permission-allow.agentscript` | runs |
| 2 | Deny with a note | `permission-deny.agentscript` | runs |
| 2 | Approve for the session | `permission-allow.agentscript`, scope `session` | runs |
| 2 | Answer a question | `question.agentscript` | runs |
| 2 | Approve a plan | `plan.agentscript` | runs |
| 2 | An approval that waits ten minutes | `permission-allow.agentscript`, `PARITY_APPROVAL_WAIT` (600 s) | runs |
| 3 | Compact | `compact.agentscript` | runs |
| 3 | A background task ending by itself | `codex/background.agentscript` | runs |
| 3 | Cycle the mode; switch model and effort; a passthrough slash command; an `@` mention | none | skipped: no agentscript of the host's own control traffic for these |
| 4 | Quit the host mid-turn (SIGTERM) and start it again | `turn.agentscript`, slowed | runs |
| 4 | `kill -9` the host with an approval open, start it, approve | `permission-allow.agentscript` | runs |
| 5 | Replace the app bundle while a turn runs; the old broker is re-attached | `turn.agentscript`, slowed | requires bundle: `--second-app` |
| 6 | Drop the relay connection three times mid-stream; send while disconnected | `inject.agentscript`, slowed | runs |
| 7 | The agent crashes; resume | `crash.agentscript` | runs |
| 7 | The agent reports logged out; sign in (fake); continue | `codex/login.agentscript` | runs |
| 7 | A rate limit; continue after | none | skipped: no agentscript of a rejected rate limit |
| 8 | Fill the journal's volume (a tiny disk image), free it: paused, continued, nothing lost | none | skipped: requires `PARITY_DISK_IMAGE=1`; the image run is not automated |
| 9 | Rewind | `rewind.agentscript` | runs |
| 9 | Fork | `codex/fork.agentscript` | runs |
| 9 | End the session | `turn.agentscript` | runs |
| 9 | Open in terminal, type in the TUI, return; resume a saved conversation | none | skipped: requires a fake TUI for the hand-off |

"Runs" means the script carries the case out. Whether a case passes depends on the
fixture matching what the host writes to the agent: `fake-agent.py` exits with status 3
on the first line it did not expect, and the case fails with the host's log.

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

`OCTOPOD_LIVE=1 scripts/terminal-parity.sh --live --host <studio>` prints the md5 of the
Studio's `~/.claude/settings.json`, `~/.claude.json` and `~/.codex/config.toml`. The owner
then runs workflows 1–4, 6 and 9 by hand from the MacBook in the installed app, on a
scratch project, with Haiku and a read-only Codex turn, and compares the md5 printed before
with a second `--live` run after. Nothing may change them.
