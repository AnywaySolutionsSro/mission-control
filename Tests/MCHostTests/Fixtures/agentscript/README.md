# `.agentscript` fixtures

Recorded conversations with `claude` (stream-json) and `codex` (app-server), replayed in tests
instead of a real agent:

- `ScriptedTransport` (`Tests/MCHostTests/Support/Drive/`) replays a script in-process. Driver
  tests load fixtures with `AgentScript(fixture: "claude/handshake", variables: [...])`.
- `scripts/fake-agent.py --script <file>` replays a script as a real executable, for the
  end-to-end script. `python3 scripts/fake-agent.py --self-test` replays both handshakes
  against themselves and exits 0.

## Format

JSON Lines: one step per line. **Step N is line N.** A single trailing newline is allowed;
any other empty line is an error. The format is strict. A line with an unknown key, two
actions, or a value of the wrong type fails the test that loads it.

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
| `{"signal":N}` | The process dies of signal `N`. It must be the last line. |
| `"stderr":"text"` | On `exit` / `signal`: the process's stderr tail. |

`${name}` in a `send`, `sendRaw` or `expect` is replaced by a captured value or a variable.

- A string that is exactly `"${id}"` takes the bound value with its type, so a captured
  numeric JSON-RPC id stays a number.
- Inside a longer string, the bound value is spliced in as text.
- `${SESSION}` and `${CWD}` are always defined. Tests pass their own; the defaults are in
  `AgentScript.defaultVariables`. The fake agent takes `${SESSION}` from `--session-id` /
  `--resume`, and `${CWD}` from its working directory.
- An unbound name is left as written and reported as `step N: unbound variable name`.

A script that reaches its end without `exit` keeps running until it is stopped, as an idle
agent does. Client lines written after the end are recorded and not checked.

## Failures

`ScriptedTransport.unmetExpectations` is empty when the script ran to its end. Otherwise it
holds one of these:

- `step 2: expected {…} got {…}`: a mismatch. Both lines are compact JSON with sorted keys.
  This also records a test issue, and the script stops there.
- `step 2: expected {…} never written`, `step 2: expected a line, none written`: the
  script was still waiting when the test looked.
- `step 1: not reached`: the transport never started.
- `step 3: capture rid: no request_id in {…}`: the client line lacked a captured path.

## Recording and redaction

Record with the spike harnesses: a log of every line in and out of a real CLI, in a
throwaway working directory, never in a real project. Then trim the log to the lines the
test needs and write them as steps.

Before a fixture is committed:

- **Redact.** Leave out or replace with `"<redacted>"`: emails, organisation and account
  names, user and account ids, host names, installation ids, tokens and keys, and every
  path under a real home folder. Paths become `${CWD}` or something under
  `/tmp/octopod-scripted`.
- **Trim.** Cut long lists (commands, models, tools, MCP servers) to a few representative
  entries. Drop the user's own hooks, skills, plugins and memory paths. Hook output becomes
  `(trimmed)`.
- **Use placeholders.** Ids the client chose are captured, never copied. Session and thread
  ids are `${SESSION}`. Other uuids become `00000000-0000-4000-8000-…`.

`AgentScriptTests.fixturesNameNoPersonalData` fails on an `@`, a `/Users/` path, the real
home, or a token-shaped value in any fixture.

## Fixtures

| File | Recorded | Notes |
|---|---|---|
| `claude/handshake.agentscript` | claude 2.1.332 | `initialize`, a SessionStart hook, then the reply. `system/init` arrives only after the first client line: in every recorded run, `init` came after the first user message, never before it. |
| `codex/handshake.agentscript` | codex-cli 0.172.0 | `initialize`, `initialized`, `account/read` (ChatGPT plan), `thread/start` (read-only) with `thread/started`. |
