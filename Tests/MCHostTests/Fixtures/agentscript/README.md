# `.agentscript` fixtures

Recorded conversations with `claude` (stream-json) and `codex` (app-server), replayed in tests
instead of a real agent:

- `ScriptedTransport` (`Tests/MCHostTests/Support/Drive/`) replays a script in-process. Driver
  tests load fixtures with `AgentScript(fixture: "claude/handshake", variables: [...])`.
- `python3 -I scripts/fake-agent.py --script <file>` replays a script as a real executable,
  for the end-to-end script. Always run it with `-I` (isolated: no user site-packages, no
  `PYTHON*` variables, no script folder on the import path); its shebang does the same.
- `python3 -I scripts/fake-agent.py --self-test` replays every `.agentscript` here against
  itself, plus built-in cases for each way a process ends (exit status, SIGTERM, SIGKILL),
  and exits 0. `scripts/check.sh` runs it.

## Format

JSON Lines: one step per line. **Step N is line N.** A single trailing newline is allowed;
any other empty line is an error. The format is strict. A line with an unknown key, two
actions, or a value of the wrong type fails the test that loads it. `NaN` and `Infinity` are
not JSON and are refused.

| Step | Meaning |
|---|---|
| `{"comment":"…"}` | Nothing. The first line says what was recorded, with which version, and what was trimmed. |
| `{"expect":PATTERN}` | The next line the client writes must contain `PATTERN`. Every key in an object pattern must be present and match, recursively. Arrays match element by element and must be the same length. `"*"` matches any value that is present. |
| `{"expectAny":true}` | Consumes the next client line without checking it. |
| `"capture":{"name":"dotted.path"}` | On `expect` / `expectAny`: binds the value at that path of the client line (`a.b`, `items.0.id`). |
| `{"send":JSON}` | One line to the client, written as compact JSON. |
| `{"sendRaw":"text"}` | One line, sent as is (malformed input, ANSI, broken JSON). |
| `{"oversized":N}` | The transport reports a dropped line of `N` bytes. The fake agent writes `N` bytes. |
| `"delayMs":N` | On `send`, `sendRaw` and `oversized`. Virtual time in `ScriptedTransport` (only `virtualElapsed` grows); a real sleep in the fake agent. |
| `{"exit":N}` | The process ends with status `N`: `0` is `endOfStream`, anything else is `crashed`. It must be the last line. |
| `{"signal":N}` | The process dies of `HUP` (1), `INT` (2), `KILL` (9) or `TERM` (15). It must be the last line. |
| `"stderr":"text"` | On `exit` / `signal`: the process's stderr tail. |

**A pattern matches a subset.** Extra keys in the client line are fine, so an `expect`
cannot say that something is absent. To assert that the client did not send a field or a
line, check `ScriptedTransport.written` in the test.

`${name}` in a `send`, `sendRaw` or `expect` is replaced by a captured value or a variable.

- A string that is exactly `"${id}"` takes the bound value with its type, so a captured
  numeric JSON-RPC id stays a number.
- Inside a longer string, the bound value is spliced in as text.
- `$${` is a literal `${`: `"$${HOME}"` sends `${HOME}`.
- `${SESSION}` and `${CWD}` are always defined. Tests pass their own; the defaults are in
  `AgentScript.defaultVariables`. The fake agent takes `${SESSION}` from `--session-id` /
  `--resume`, and `${CWD}` from its working directory.
- An unbound name is left as written and reported as `step N: unbound variable name` (in
  `unmetExpectations`, and on the fake agent's stderr).

A script that reaches its end without `exit` keeps running, as an idle agent does, until it
is stopped or its input closes. On end of input it exits with status 0 (`endOfStream`).
Client lines written after the end are recorded and not checked.

## Failures

`ScriptedTransport.unmetExpectations` is empty when the script ran to its end. Otherwise it
holds one of these:

- `step 2: expected {…} got {…}`: a mismatch. Both lines are compact JSON with sorted keys.
  The script stops there, and a test issue is recorded unless the transport was made with
  `recordsIssues: false`.
- `step 2: expected {…} never written`, `step 2: expected a line, none written`: the
  script was still waiting when the test looked.
- `step 1: not reached`: the transport never started.
- `step 3: capture rid: no request_id in {…}`: the client line lacked a captured path.

The fake agent's own exit codes:

| Code | Meaning |
|---|---|
| 2 | The script is malformed, or cannot be read. |
| 3 | A mismatch or a missing capture; both lines are on stderr. |
| 4 | Its input closed while a line was still expected. |

## Recording and redaction

Record with the spike harnesses: a log of every line in and out of a real CLI, in a
throwaway working directory, never in a real project. Then trim the log to the lines the
test needs and write them as steps.

Before a fixture is committed:

- **Redact.** Leave out or replace with `"<redacted>"`: emails, organisation and account
  names, user and account ids, host names, installation ids, tokens and keys, OS builds,
  and every path under a real home folder. Paths become `${CWD}` or something under
  `/tmp/octopod-scripted`.
- **Trim.** Cut long lists (commands, models, tools, MCP servers) to a few representative
  entries. Drop the user's own hooks, skills, agents, plugins and memory paths, or rename
  them to neutral ones (`example-skill`, `example-agent`). Hook output becomes `(trimmed)`.
- **Use placeholders.** Ids the client chose are captured, never copied. Session and thread
  ids are `${SESSION}`. Other uuids become `00000000-0000-4000-8000-…`.

`AgentScriptTests.fixturesNameNoPersonalData` scans every `.agentscript` under this folder.
It fails on an `@`, the real home, `/Users/`, `/home/` or `/var/folders` paths, a `.local`
host, an `org_` / `user_` id, a token or key, or a uuid that is not a placeholder.

## `.journal` fixtures

A `.journal` file is a session broker's journal as it is on disk
(`docs/technical/session-broker.md`): JSON Lines, one entry per line, numbered from 1.

| Entry | Meaning |
|---|---|
| `{"seq":N,"dir":"in","at":MS,"line":"<Base64>"}` | A line the agent wrote. |
| `{"seq":N,"dir":"out","at":MS,"id":"<uuid>","line":"<Base64>"}` | A line the host wrote to the agent, with its write id. |
| `{"seq":N,"at":MS,"dropped":BYTES}` | A line of the agent that was too long to keep. |
| `{"seq":N,"at":MS,"exit":{…}}` | How the agent ended. It is the last entry. |

`at` is milliseconds since 1970. A line is Base64, so the scans of this folder cannot read
it: `ClaudeRestoreEdgeTests.theJournalFixturesNameNoPersonalData` decodes every line and
applies the same patterns. The redaction rules below apply to the decoded lines. Write ids
are placeholder uuids. The fake agent does not replay these files.

To read one: `python3 -I -c 'import base64,json,sys; [print(r["seq"], r.get("dir"), base64.b64decode(r.get("line","")).decode()) for r in map(json.loads, open(sys.argv[1]))]' <file>`.

## Fixtures

| File | Recorded | Notes |
|---|---|---|
| `claude/handshake.agentscript` | claude 2.1.332 | `initialize`, a SessionStart hook, then the reply. `system/init` arrives only after the first client line: in every recorded run, `init` came after the first user message, never before it. |
| `claude/turn.agentscript` | claude 2.1.332 | Shaped after the recorded live turn: one message, `command_lifecycle`, `system/init`, streamed text, `result`. |
| `claude/inject.agentscript` | claude 2.1.332 | A second message while the first turn runs is taken into that turn. |
| `claude/permission-allow.agentscript`, `permission-deny.agentscript` | claude 2.1.332 | `can_use_tool` for Bash, answered with an allow or a deny. The allow fixture's request has one session-scoped and one settings-file suggestion. |
| `claude/question.agentscript` | claude 2.1.332 | `AskUserQuestion` as `can_use_tool`; the answers go back inside its input. |
| `claude/plan.agentscript` | claude 2.1.332 | `ExitPlanMode` twice. The second carries `allowedPrompts`, which no card shows. |
| `claude/interrupt.agentscript` | claude 2.1.332 | An interrupt with a permission prompt open: `control_cancel_request`, `still_queued`, then `result` `error_during_execution`. |
| `claude/cancelled-prompt.agentscript` | claude 2.1.332 | The CLI withdraws a permission prompt. |
| `claude/api-key.agentscript`, `old-version.agentscript`, `crash.agentscript` | hand-written | An `initialize` reply without a subscription; one from CLI 2.0.9; the process killed while a request waits. |
| `claude/catalog.agentscript` | hand-written | An `initialize` reply with built-ins of every parity table, a user command and a plugin skill, then `commands_changed` with one more skill. |
| `claude/file-suggestions.agentscript`, `mcp.agentscript`, `rewind.agentscript`, `context.agentscript`, `usage.agentscript` | hand-written | One control request each and its answer, shaped after the control schema inside the CLI binary: `file_suggestions`; `mcp_status`, `mcp_reconnect`, `mcp_toggle`; `rewind_files` as a dry run and for real; `get_context_usage`; `get_usage` and `get_settings`. No live answer was recorded. |
| `claude/compact.agentscript`, `clear.agentscript` | hand-written | `/compact` and `/clear` written as `user` lines. After `/clear` the first `system/init` names a new conversation. |
| `codex/handshake.agentscript` | codex-cli 0.172.0 | `initialize`, `initialized`, `account/read` (ChatGPT plan), `thread/start` (read-only) with `thread/started`. |
| `codex/handshake-trusted.agentscript` | not recorded | The same start in a folder Codex trusts: `config/read` names `/tmp/octopod-scripted` as trusted, and the thread is loaded `workspace-write`. Use the default `${CWD}` with it. |
| `codex/handshake-reads.agentscript` | not recorded | What follows either start: `account/rateLimits/read`, `model/list`, `collaborationMode/list`, `skills/list`. |
| `codex/turn.agentscript`, `steer`, `steer-idle`, `interrupt`, `crash` | not recorded | One turn each, after a start: a streamed answer; a steer; a steer answered "no active turn"; an interrupt; the process dying with a command running and an approval open. |
| `codex/approval-accept.agentscript`, `approval-decline`, `user-input`, `elicitation`, `untrusted` | not recorded | Server requests and the client's answers: commands (with and without the session offered), `request_user_input` with a secret, a form and an MCP tool approval, a patch in a read-only turn. |
| `codex/api-key.agentscript`, `wrong-version` | not recorded | Starts that must fail: an API-key account, and Codex 0.180.0. |
| `claude/journal-idle.journal` | from `turn.agentscript` | The whole turn, with the host's `initialize` and message as `out` records. The session is idle at the end. |
| `claude/journal-mid-turn.journal` | from `turn.agentscript` | Ends after two streamed pieces. Holds a `set_model` request (`octopod_2`) and its answer. |
| `claude/journal-exited.journal` | from `turn.agentscript` | Ends mid-turn with an exit entry (killed by signal 9). |
| `claude/journal-open-approval.journal` | from `permission-allow.agentscript` | Ends at the `can_use_tool` request `f1`, unanswered. |
| `claude/journal-cancelled-message.journal` | from `turn.agentscript` | A second message is queued while the turn runs, then taken back with `cancel_async_message` (`octopod_2`, answered `cancelled: true`). The turn runs to its end. |
| `claude/journal-answered-approval.journal` | from `permission-allow.agentscript` | The same, then the host's allow and the tool's result. |
| `codex/review.agentscript`, `compact`, `fork`, `revert` | not recorded | Commands on the thread, after a start: a review against a base branch, a compaction, a fork through `turn-3` (the new thread's id is a placeholder uuid), a rewind to before `turn-3`. |
| `codex/mcp.agentscript`, `mcp-login` | not recorded | `mcpServerStatus/list` with a reload between two lists; an MCP sign-in: the list, the login that answers with a URL, its completion, and the list again. |
| `codex/file-search.agentscript`, `queue`, `background`, `history`, `catalog` | not recorded | After a start: `fuzzyFileSearch` with a match under another root and one that climbs out; a queued message added, listed and deleted during a turn; background terminals stopped and cleaned; three turns of history in two pages; `skills/changed` followed by `skills/list`. |
| `codex/login.agentscript` | not recorded | A whole script, no thread: `initialize`, `initialized`, `account/login/start`, `account/login/completed`. |
| `claude/lines-subagents.jsonl` | constructed | Mapper lines, not a script: a foreground `Agent` call with `task_started`, two `task_progress` lines (`usage.total_tokens`) and its result's `tool_use_result.totalTokens`; then a background `Agent` call (`async_launched`), `background_tasks_changed`, `task_progress` and `task_notification`. Shaped after the SDK's message types; no live run was recorded. |
| `codex/lines-subagents.jsonl` | constructed | Mapper lines: a `spawnAgent` collab call that names its subagent thread, that thread's `thread/tokenUsage/updated` twice, a `wait` call, and the session thread's own usage. Shaped after the 0.172.0 schema; no live run was recorded. |

| `codex/journal-idle.journal` | made from `handshake`, `handshake-reads`, `turn` | A session's journal in a folder Codex does not trust: the start, one whole turn. Idle at the end. |
| `codex/journal-mid-turn.journal` | made from `handshake-trusted`, `handshake-reads`, `turn` | A trusted folder (with the `config/read` reply). Ends after two streamed pieces of the answer. |
| `codex/journal-open-approval.journal`, `journal-answered-approval.journal` | made from `handshake-trusted`, `handshake-reads`, `approval-accept` | Ends at the command approval (JSON-RPC id 0), unanswered; and the same with the host's `accept` and the rest of the turn. |
| `codex/journal-exited.journal` | made from `handshake-trusted`, `handshake-reads`, `crash` | Ends with an exit entry (signal 9) while a command runs and an approval is open. |

The `codex/journal-*.journal` files are a session broker's journal as it is on disk
(`docs/technical/session-broker.md`): one entry per line, numbered from 1, each agent line in
Base64. `CodexRestoreJournalTests.theJournalFixturesAreWhatALiveSessionJournals` makes each one
again from the scripts named above and compares the lines, and
`theJournalFixturesNameNoPersonalData` applies the scan below to the decoded lines. The fake
agent does not replay them.

The fixtures marked "not recorded" are written by hand from the 0.172.0 schema shapes; their
first line says so. A test joins them: a start, then `handshake-reads`, then one turn.
