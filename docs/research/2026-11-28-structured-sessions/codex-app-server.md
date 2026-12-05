# Spike: driving Codex through `codex app-server`

Date: 2026-11-28 · codex-cli 0.172.0 · time-boxed feasibility spike (no product change)

Harness: stdlib-only Python JSON-RPC driver that spawns `codex app-server` over stdio
(scratch: `/private/tmp/claude-501/-Users-jakubzak-code-mission-control/add8dba9-aaf1-4709-845f-4293c3bb1710/scratchpad/spike-codex/`,
`driver.py` + scenarios `s1_meta.py`…`s6.py`, redacted logs under `logs/`). Schemas were generated with
`codex app-server generate-ts --out ts` (stable) and `--experimental --out tsx`. They're the authoritative
message types: 703 v2 files and about 120 client methods.

Budget used: 13 short model turns (11 through app-server, 2 through `codex exec`), all in a fresh `git init` scratch folder, read-only or
workspace-write sandbox. No API key was created, set or used.

> **Incident: action needed.** `thread/start` with `sandbox: "workspace-write"` on the untrusted scratch
> folder made app-server **write a trust entry into `~/.codex/config.toml`** without asking
> (mtime 22:10:02.339, the same millisecond as the thread's UUIDv7). The added lines are exactly:
>
> ```toml
> [projects."/private/tmp/claude-501/-Users-jakubzak-code-mission-control/add8dba9-aaf1-4709-845f-4293c3bb1710/scratchpad/spike-codex/ws"]
> trust_level = "trusted"
> ```
>
> Removing those two lines plus the blank line after them restores the original file
> (md5 verified: `9537f8ba…` before the spike and after the removal). My attempt to restore it was blocked by the
> permission classifier, so the user needs to delete the block by hand. `hooks.json` is unchanged.
> **For Octopod this is a real gotcha:** a workspace-write thread silently persists folder trust.

## Verdict

| # | Question | Verdict | Evidence |
|---|---|---|---|
| 1 | Subscription auth, no API key | **Works** | `account/read` → `{"account":{"type":"chatgpt","planType":"prolite",…},"requiresOpenaiAuth":true}`; `getAuthStatus` → `{"authMethod":"chatgpt","authToken":null}`. auth.json is `auth_mode=chatgpt` with `OPENAI_API_KEY: null`; no env key. Rate limits are readable through `account/rateLimits/read`. |
| 2a | Thread → turn → streamed items | **Works** | `thread/start` → `turn/start` → `item/started`/`item/completed` for `userMessage`, `agentMessage` (+ `item/agentMessage/delta`), `commandExecution` (+ `item/commandExecution/outputDelta`), `fileChange` (+ `turn/diff/updated`), `reasoning`, `mcpToolCall`, `plan` (+ `item/plan/delta`), then `turn/completed`. |
| 2b | Second turn on same thread | **Works** | 3 sequential turns on one thread; context carried over. |
| 2c | Add input mid-turn | **Works** | `turn/steer {threadId, expectedTurnId, input}` → `{"turnId":…}`; it's injected as a `userMessage` item in the running turn, and the model obeyed it ("done steered"). Steering an idle thread → error `-32600 "no active turn to steer"`. The experimental API also has `thread/queue/*`. |
| 3a | Command/file approvals | **Works** | Server→client requests `item/commandExecution/requestApproval` and `item/fileChange/requestApproval`; the reply is `{"decision": "accept" \| "acceptForSession" \| "decline" \| "cancel"}` (commands can also return an `acceptWithExecpolicyAmendment` or `applyNetworkPolicyAmendment` decision). Followed by `serverRequest/resolved`; the thread status flag is `waitingOnApproval`. |
| 3b | MCP tool approvals and elicitations | **Works** | Both arrive as `mcpServer/elicitation/request`. A tool approval is tagged `_meta.codex_approval_kind: "mcp_tool_call"` and carries the tool name, annotations and params; the reply is `{"action":"accept","content":null,"_meta":null}`. Not a hook PermissionRequest. |
| 3c | Approval policy and sandbox per thread/turn | **Works** | `thread/start`/`thread/resume` take `approvalPolicy` (`untrusted\|on-request\|never\|{granular}`) and `sandbox` (`read-only\|workspace-write\|danger-full-access`). `turn/start` overrides them with `approvalPolicy` and `sandboxPolicy` (`{type:"workspaceWrite",…}`). `never` + workspaceWrite → `touch c.txt` ran with no request. read-only + on-request → escalation request. |
| 4 | Ask the user (request_user_input) | **Works (plan mode, experimental)** | `turn/start … collaborationMode:{mode:"plan",settings:{model,reasoning_effort,developer_instructions}}` → server request `item/tool/requestUserInput {questions:[{id,header,question,isOther,isSecret,options:[{label,description}]}]}`. The reply is `{"answers":{"<id>":{"answers":["Tabs"]}}}`. Needs `experimentalApi:true`. Default mode has it behind the `default_mode_request_user_input` feature (off). |
| 5 | Interrupt | **Works, with a caveat** | `turn/interrupt {threadId, turnId}` → `{}`, and `turn/completed status:"interrupted"` arrives within about 10 ms. The running `sleep 60` was killed. Caveat: the in-flight `commandExecution` item never got an `item/completed`. |
| 6a | Resume across app-server restarts | **Works** | A new process, `thread/resume {threadId}`, returns the full history (turns with items) and the next turn has context. `excludeTurns:true` plus `thread/turns/list`/`thread/items/list` is the recommended paging (a `deprecationNotice` is sent otherwise). |
| 6b | app-server ↔ CLI/TUI hand-off | **Partial** | app-server → CLI: `codex exec resume <id>` continued the app-server thread with full context. CLI → app-server: a `codex exec` thread resumed in app-server and recalled its codeword. TUI: `codex resume <id>` lists the thread in "Agent command center" but first shows the **folder-trust dialog** ("Your trust decision will be saved"). I didn't answer it, so opening the thread in the TUI is unverified. A `-c projects."…".trust_level` override did not suppress the dialog. |
| 6c | Rollouts still written | **Works** | `~/.codex/sessions/2026/11/28/rollout-…-<threadId>.jsonl` is written (`originator:"octopod_spike"`, `source:"vscode"`). `thread/start` returns its `path`. The existing rollout tailer would keep working. |
| 7a | MCP servers from config.toml | **Works** | `mcpServerStatus/list` lists `zoo` (61 tools) and `node_repl`, plus plugin servers. `node_repl.js` was called successfully (`6*7` → `42`). |
| 7b | User hooks.json under app-server | **Run, same failures, but structured and switch-off-able** | `hooks/list` shows the hooks as `trustStatus:"trusted"`. They run and still fail (`"hook returned invalid pre-tool-use JSON output"`, 38 of 42 runs in one session), but they surface as `hook/started`/`hook/completed` notifications, not as UI noise. `--disable hooks` (process) or `config:{"features.hooks":false}` on `thread/start` → zero hook events. |
| 7c | Per-thread overrides | **Works** | `thread/start {model:"gpt-6.2-sol", cwd, sandbox, approvalPolicy, config:{model_reasoning_effort:"low"}}` → the response echoes `model:"gpt-6.2-sol"`, `reasoningEffort:"low"`. `turn/start` takes `model`, `effort`, `cwd`, `summary`, `personality`. The `config` map is **not** persisted: after `thread/resume` without it, hooks ran again. |
| 8 | Model, effort, usage | **Works** | `model/list` → `[{id, displayName, isDefault, supportedReasoningEfforts:[{reasoningEffort}], defaultReasoningEffort, …}]`. Events: `thread/tokenUsage/updated` (total/last tokens and context window), `account/rateLimits/updated` (sparse), `account/rateLimits/read` (snapshot, e.g. `primary.usedPercent`, `windowDurationMins:10080`, `resetsAt`). |
| 9 | Failure modes | **Partial** | SIGKILL of app-server → client stdout EOF in 10 ms, and the child `sleep` died too (no orphan). After a restart, `thread/resume` works, but the killed turn is recorded as `status:"completed"` with only its `userMessage` (the command item is lost). Closing stdin → clean exit, code 0, in 10 ms. Auth expiry was not observable. The protocol has `account/chatgptAuthTokens/refresh` (server→client, only for client-supplied tokens), `modelProvider/authRecovery*`, and `CodexErrorInfo` values such as `unauthorized` and `usageLimitExceeded`. |

## Message shapes observed (trimmed)

```jsonc
// handshake
→ {"id":1,"method":"initialize","params":{"clientInfo":{"name":"octopod_spike","title":"Octopod spike","version":"0.0.1"},
                                          "capabilities":{"experimentalApi":true,"requestAttestation":false}}}
← {"id":1,"result":{"userAgent":"octopod_spike/0.172.0 (…)","codexHome":"~/.codex","platformOs":"macos"}}
→ {"method":"initialized"}

// thread + turn
→ {"id":2,"method":"thread/start","params":{"cwd":"…/ws","sandbox":"read-only","approvalPolicy":"on-request"}}
← {"id":2,"result":{"thread":{"id":"01a223fb-…","path":"~/.codex/sessions/…/rollout-….jsonl","source":"vscode",
     "model":"gpt-6.2-astra","reasoningEffort":"high","status":{"type":"idle"},"turns":[]}, …}}
→ {"id":3,"method":"turn/start","params":{"threadId":"01a223fb-…","effort":"low",
     "input":[{"type":"text","text":"Run the shell command `echo hi`, then reply with just: done","text_elements":[]}]}}
← {"method":"turn/started","params":{"threadId":"…","turn":{"id":"01a223fb-a6f1-…","status":"inProgress"}}}
← {"method":"item/started","params":{"item":{"type":"commandExecution","id":"exec-ba17…","command":"/bin/zsh -lc 'echo hi'",
     "cwd":"…/ws","status":"inProgress","commandActions":[{"type":"unknown","command":"echo hi"}]},"threadId":"…","turnId":"…"}}
← {"method":"item/commandExecution/outputDelta","params":{"itemId":"exec-a6f3…","delta":"tick 2\n", …}}
← {"method":"item/completed","params":{"item":{"type":"commandExecution","status":"completed","aggregatedOutput":"hi\n","exitCode":0, …}}}
← {"method":"item/agentMessage/delta","params":{"itemId":"msg_…","delta":"do", …}}
← {"method":"item/completed","params":{"item":{"type":"agentMessage","text":"done","phase":"final_answer"}, …}}
← {"method":"thread/tokenUsage/updated","params":{"tokenUsage":{"total":{"totalTokens":53094,"inputTokens":53053,
     "cachedInputTokens":33664,"outputTokens":41,"reasoningOutputTokens":0},"last":{…},"modelContextWindow":…}}}
← {"method":"turn/completed","params":{"turn":{"id":"…","status":"completed","items":[/* final agentMessage only */],"itemsView":"…"}}}

// file change approval (read-only sandbox)
← {"method":"item/started","params":{"item":{"type":"fileChange","changes":[{"path":"…/ws/note.txt","kind":{"type":"add"},"diff":"hi\n"}],"status":"inProgress"}}}
← {"method":"thread/status/changed","params":{"status":{"type":"active","activeFlags":["waitingOnApproval"]}}}
← {"id":0,"method":"item/fileChange/requestApproval","params":{"threadId":"…","turnId":"…","itemId":"exec-9661…","reason":null,"grantRoot":null}}
→ {"id":0,"result":{"decision":"accept"}}
← {"method":"serverRequest/resolved","params":{"threadId":"…","requestId":0}}
← {"method":"turn/diff/updated","params":{"diff":"diff --git a/note.txt b/note.txt\nnew file mode 100644…"}}

// command approval
← {"id":1,"method":"item/commandExecution/requestApproval","params":{"kind":"command","threadId":"…","turnId":"…","itemId":"exec-23bf…",
     "reason":"Allow touch b.txt to write in the workspace?","command":"/bin/zsh -lc 'touch b.txt'","cwd":"…/ws", "commandActions":[…],
     "proposedExecpolicyAmendment":…}}
→ {"id":1,"result":{"decision":"decline"}}          // item/completed then shows status:"declined"

// MCP tool approval (forced with -c mcp_servers.node_repl.tools.js.approval_mode="prompt")
← {"id":…,"method":"mcpServer/elicitation/request","params":{"threadId":"…","turnId":"…","serverName":"node_repl","mode":"form",
     "message":"Allow the node_repl MCP server to run tool \"js\"?","requestedSchema":{"type":"object","properties":{}},
     "_meta":{"codex_approval_kind":"mcp_tool_call","tool_name":"js","tool_annotations":{"readOnlyHint":true,…},
              "tool_params":{"code":"nodeRepl.write(6*7)"},"tool_params_display":[{"name":"code","value":"…","display_name":"code"}]}}}
→ {"id":…,"result":{"action":"accept","content":null,"_meta":null}}

// request_user_input (plan mode)
← {"id":…,"method":"item/tool/requestUserInput","params":{"threadId":"…","turnId":"…","itemId":"…","isBlocking":true,"autoResolutionMs":null,
     "questions":[{"id":"indentation","header":"Indentation","question":"Tabs or spaces?","isOther":true,"isSecret":false,
                   "options":[{"label":"Spaces (Recommended)","description":"…"},{"label":"Tabs","description":"…"}]}]}}
→ {"id":…,"result":{"answers":{"indentation":{"answers":["Tabs"]}}}}

// steer / interrupt
→ {"id":4,"method":"turn/steer","params":{"threadId":"…","expectedTurnId":"01a223fc-85d8-…","input":[{"type":"text","text":"Also: … done steered","text_elements":[]}]}}
← {"id":4,"result":{"turnId":"01a223fc-85d8-…"}}   // + item/started userMessage inside the running turn
→ {"id":7,"method":"turn/interrupt","params":{"threadId":"…","turnId":"01a223fc-d1cb-…"}}
← {"id":7,"result":{}}
← {"method":"turn/completed","params":{"turn":{"id":"01a223fc-d1cb-…","status":"interrupted","error":null,"durationMs":6292}}}

// hooks
← {"method":"hook/completed","params":{"threadId":"…","turnId":"…","run":{"eventName":"stop","source":"user","status":"failed",
     "sourcePath":"~/.codex/hooks.json","entries":[{"kind":"error","text":"hook returned invalid stop hook JSON output"}]}}}
```

Other server requests in the schema that weren't exercised: `item/permissions/requestApproval` (sandbox profile
escalation), `item/tool/call` (client-implemented "dynamic tools"), `account/chatgptAuthTokens/refresh`, and the legacy v1
`execCommandApproval`/`applyPatchApproval`.

## Gotchas

1. **Silent trust persistence.** A `workspace-write` `thread/start` on an untrusted cwd wrote `trust_level="trusted"` to the
   global config.toml (see the incident above). Octopod would need to accept or explain this, or use read-only plus approvals
   for untrusted folders. A config-isolation option (a per-thread `config` override) is worth testing before adoption.
2. **`collaborationMode` is sticky.** After a plan-mode turn, the next turn without `collaborationMode` stayed in plan mode
   and only produced a `plan` item. Always send `collaborationMode` explicitly.
3. **`config` overrides are per-load, not persisted.** `features.hooks=false` passed to `thread/start` was gone after
   `thread/resume`. Re-send it on every resume, or start the process with `--disable hooks`.
4. **Turn-level `effort` doesn't show in the thread object** (it still said `"high"` from config.toml). Set
   `config.model_reasoning_effort` on start or resume if the header must reflect it.
5. **Lost item lifecycle.** An interrupt (and a crash) leaves the running `commandExecution` without `item/completed`. A crashed
   turn comes back as `status:"completed"` with only the user message. The UI must close dangling items on `turn/completed`
   and treat EOF as "turn died". stderr once logged `failed to record rollout items: thread … not found` around interrupt and shutdown.
6. **`turn/completed.items` holds only the final answer** (`itemsView`). Build the transcript from the `item/*` stream or
   `thread/items/list`, not from `turn/completed`.
7. **`thread/list` filters by source by default.** It returned only app-server (`vscode`) threads until
   `sourceKinds:["cli","vscode","exec","appServer"]` was passed. app-server threads are tagged `source:"vscode"`
   regardless of `clientInfo`, though `originator` is the client name.
8. **The user's hooks still fail** (they emit Claude-style JSON). Under app-server that's just structured `hook/completed failed`
   events, so Octopod can hide or badge them, or disable hooks for its threads.
9. **The surface is large and partly experimental** (`[experimental]` on the subcommand; plan mode, queue, and
   request_user_input need `experimentalApi`). Pin the codex version and regenerate types on upgrade (`generate-json-schema` is
   built in, so Swift Codable types could be generated in CI).
10. **The first turn costs about 26k input tokens** (system prompt, tools, plugins, 108 `codex_apps` tools). That's the same as the TUI, but worth
    knowing for the subscription budget; plugins can be trimmed per turn with `disabledPluginIds`.
11. **`app-server daemon` and `proxy` exist** (a shared control socket, used by Codex Desktop). Spawning one stdio app-server per
    Octopod session is simpler and worked fine.

## Gain and loss versus tmux and the TUI

**Gain**
- One typed, bidirectional channel replaces three sources (rollout tailing, `-c hooks.X` injection, send-keys). Items carry
  ids and lifecycles, deltas stream, and the diff arrives as `turn/diff/updated`.
- Approvals become first-class requests with explicit decisions (accept / for session / decline / cancel). MCP approvals
  and elicitations stop masquerading as hook PermissionRequests.
- No alternate-screen and scroll problems, no terminal parsing, no keystroke races. Steer, interrupt and request_user_input are RPCs.
- Per-thread or per-turn model, effort, sandbox, approval policy and cwd. Hooks can be switched off per thread.
- Model list, rate limits and token usage are available as data (for the self-budgeting supervisor idea).
- Same subscription auth (`chatgpt`), same rollout files, same thread ids. `codex exec resume <id>` interop proven.

**Lose / risk**
- No real terminal: "open this session in a terminal" becomes `codex resume <id>` in a new tmux window. That works for
  exec, but the TUI wants a trust decision for unknown folders (and app-server may already have saved one).
- The protocol is marked experimental and is huge, so expect churn between codex versions. We'd own a client for it.
- Some edge cases need client-side handling: dangling items, crash-as-completed, sticky modes, and re-sending config on resume.
- TUI-only niceties (slash commands, its own rendering) would be ours to rebuild. Much of it has RPCs (`review/start`,
  `thread/compact/start`, `thread/name/set`, `thread/fork`, `thread/revert`).

## Recommendation

**Adopt app-server for Codex sessions, behind a flag, starting with a thin Swift client.** The protocol answers every pain point
behind this spike (scrolling, MCP approvals as hooks, hook noise) and every question here works or mostly works. Keep the tmux
path as a fallback and as the "open in terminal" hand-off through `codex resume <id>`.

Before building:
1. Decide the trust policy: default Octopod Codex threads to `read-only` + `on-request`, or knowingly accept that
   workspace-write persists folder trust. Test whether a per-thread `config` override avoids the write.
2. Generate Codable types from `generate-json-schema` pinned to the installed codex version, and add a version check on startup.
3. Spawn one `codex app-server --disable hooks` per session (or per app) with `experimentalApi:true`. Always send
   `collaborationMode`, `approvalPolicy` and `sandboxPolicy` on each `turn/start`, and re-send the `config` overrides on `thread/resume`.
4. Treat EOF and `turn/completed` as authoritative: close any open items, then reload with `thread/turns/list` after a restart.
