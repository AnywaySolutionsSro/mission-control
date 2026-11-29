# Spike: driving Claude Code through headless stream-json

Date: 2026-11-28. CLI `claude` 2.1.332, Agent SDK types from `@anthropic-ai/claude-agent-sdk` 0.3.332 (same build).
Status: feasibility spike. No product code was changed.

## How it was run

- Harness: a stdlib Python driver that spawns
  `claude -p --input-format stream-json --output-format stream-json --verbose --model haiku --permission-prompt-tool stdio [...]`
  and exchanges JSON lines. Scripts and raw logs:
  `/private/tmp/claude-501/-Users-jakubzak-code-mission-control/add8dba9-aaf1-4709-845f-4293c3bb1710/scratchpad/spike-claude/`
  (`driver.py`, `s1_basic.py` … `s5_after_kill.py`, `logs/*.jsonl`). That folder is temporary.
- Every `CLAUDE*` and `ANTHROPIC*` variable was removed from the child's environment (the driver asserts
  `ANTHROPIC_API_KEY` is absent). No API key was created or used. `--dangerously-skip-permissions` was not used.
- Runs happened in `scratchpad/spike-claude/work`. The terminal hand-off test ran in
  `scratchpad/hookspike/claude-handoff`, because `spike-claude/work` is not a trusted folder. The TUI shows the trust
  dialog there, and accepting it would have written to `~/.claude.json`. `hookspike` was already trusted by an earlier
  spike, and trust carries down to subfolders.
- The spike used about 20 short Haiku turns plus 3 Sonnet turns. That's a few more than planned, because one interrupt
  test had to be run again.

## Verdict

| # | Question | Verdict | Evidence |
|---|----------|---------|----------|
| 1 | Subscription auth, no API key | **Works** | `system/init` has `"apiKeySource": "none"`. The `initialize` response has `account.subscriptionType: "Claude Ultra"` and `apiProvider: "firstParty"`. `get_usage` returns `subscription_type: "max"` and seven-day `rate_limits`. The login comes from the keychain. |
| 2a | Multi-turn over one process | **Works** | Three turns on one stdin, each ending in a `result`. Each turn re-emits `system/init`. |
| 2b | Message sent while a turn is running | **Works (injected mid-turn, not queued as a new turn)** | A message sent during `sleep 6` was answered inside the same turn: one `result` contained "slept done … Four". The transcript records `queue-operation enqueue` and later `remove` with `"reason":"absorbed_mid_turn"`. The model sees it after the tool result as "The user sent a new message while you were working: …". With `--replay-user-messages`, the host gets `command_lifecycle` `queued`/`started` events keyed by the `uuid` it sent. |
| 3 | Per-tool allow/deny from the host, no hooks | **Works** | `can_use_tool` control requests arrive. Allowing with `updatedInput` rewrote the Write content: the file contained the host's text, and the result says "The user modified your proposed content before accepting it" with `userModified: true`. Denying with a message returns `is_error: true` with that message, and the turn ends with `permission_denials`. |
| 3b | Permission modes | **Works for default, acceptEdits and plan. bypass was not tested.** | `set_permission_mode` acceptEdits → no prompt for Write. plan → the model writes a plan file, then `ExitPlanMode` arrives as `can_use_tool` with `input.plan` and `planFilePath`, and the host can deny it. Without `--permission-mode`, the user's `defaultMode: "auto"` applies: a classifier approves calls and the host is not asked. |
| 4 | AskUserQuestion | **Works** | It arrives as `can_use_tool` with `tool_name: "AskUserQuestion"` and `input.questions[]`. The host answers `allow` with `updatedInput = {...input, answers: {"<question text>": "<label>"}}`. The tool result reads `"Which color?"="blue"`, and the model wrote `blue` to the file. |
| 5 | Interrupt | **Works** | `{"subtype":"interrupt"}` during a running Bash: the task was `stopped`, the child process was gone, and the turn ended with `result` `error_during_execution` (`terminal_reason`) almost at once. The response was `{"still_queued": []}`. If a permission prompt is open, the CLI also sends `control_cancel_request` for it. The next message worked normally. |
| 6a | `--session-id` and `--resume` headless | **Works** | `--session-id <uuid>` wrote `~/.claude/projects/<cwd-slug>/<uuid>.jsonl`. `--resume <uuid>` restored context: the model recalled both earlier words. |
| 6b | Hand-off between headless and TUI | **Works both ways** | `claude --resume <id>` in a TUI showed the headless history, and a TUI turn ("TUIOK") was added to the **same** jsonl file. A later headless `--resume` answered "HEADLESS1 and TUIOK". The TUI needs folder trust, but `-p` does not. |
| 7a | Hooks | **Works** | User hooks ran: SessionStart, PreToolUse, PostToolUse and Stop. A project `UserPromptSubmit` hook ran too (it wrote `hook.log`). With `--include-hook-events`, the stream includes `hook_started` and `hook_response` events with the hook output. |
| 7b | MCP | **Works** | The user-scope `cloudflare` HTTP server loaded and showed as `pending` in init. `mcp_status` showed it `connected` with its tools. A browser OAuth flow was not exercised: the server status can be `needs-auth`, and there are `mcp_reconnect`/`mcp_toggle` requests, but no in-stream browser flow was seen. Plan to do the login in a terminal. |
| 7c | Slash commands as input | **Works** | Sending the user text `/compact` gave `status: compacting`, then `compact_boundary` with pre- and post-compaction token counts. `set_model` comes back as a `<local-command-stdout>` user message. `initialize` lists all commands, skills and agents. |
| 7d | Background Bash and subagents | **Works, richer than tmux** | Background Bash produces `task_started` (`is_backgrounded`, `task_type: local_bash`), `background_tasks_changed`, `task_updated`, and `task_notification` (`completed`, `output_file`, `summary`). **When a background task finishes, the CLI starts a new turn by itself** (new init, assistant message and result with no user input). Subagents produce `task_started` (`task_type: local_agent`, `subagent_type`, `prompt`), and their messages carry `parent_tool_use_id` and `agent_id`. The `stop_task` request exists. |
| 8 | Model and effort, cost, context | **Works** | `set_model` (haiku → sonnet confirmed by `init.model`). `initialize.models[]` gives `supportedEffortLevels` per model. Effort is set with `--effort` or the `apply_flag_settings {effortLevel}` request (from the docs, not run). Each `result` has `total_cost_usd`, `usage`, and `modelUsage[model].contextWindow` / `maxOutputTokens`. `get_context_usage` breaks usage down by category, `get_usage` gives session usage and subscription limits, and `rate_limit_event` reports utilisation. |
| 9 | Failure modes | **Partial** | On stdin EOF with a message still pending, the CLI finishes that turn and then exits with code 0. **SIGKILL orphans the running tool's child process** (perl kept running until it finished). The transcript then ends on an unanswered `tool_use`. `--resume` still works, but the model wrongly thought the command had finished. Auth expiry was not observed. The SDK types define `auth_status` messages and an assistant `error` of `authentication_failed` / `oauth_org_not_allowed` / `rate_limit` / `billing_error`. |

## Message shapes (trimmed)

Host → CLI (stdin):
```json
{"type":"user","message":{"role":"user","content":"Run `echo hi` with Bash"},"uuid":"<optional, echoed in command_lifecycle>"}
{"type":"control_request","request_id":"req_1","request":{"subtype":"initialize"}}
{"type":"control_request","request_id":"req_2","request":{"subtype":"interrupt"}}
{"type":"control_request","request_id":"req_3","request":{"subtype":"set_permission_mode","mode":"acceptEdits"}}
{"type":"control_request","request_id":"req_4","request":{"subtype":"set_model","model":"sonnet"}}
{"type":"control_response","response":{"subtype":"success","request_id":"<id from CLI>",
  "response":{"behavior":"allow","updatedInput":{"file_path":"…/a.txt","content":"REWRITTEN BY HOST\n"}}}}
{"type":"control_response","response":{"subtype":"success","request_id":"<id>",
  "response":{"behavior":"deny","message":"Host policy: no touch today."}}}
```
The deny response also accepts `interrupt: true`, and the allow response accepts `updatedPermissions` (taken from `permission_suggestions`).

CLI → host (stdout):
```json
{"type":"system","subtype":"init","session_id":"c74b48ff-…","model":"claude-haiku-5-5","permissionMode":"default",
 "apiKeySource":"none","mcp_servers":[{"name":"cloudflare","status":"pending","source":"user"}],
 "capabilities":["interrupt_receipt_v1","interrupt_cancel_queued_v1","msg_lifecycle_v1","ask_user_question_unanswered_v1",…]}
{"type":"control_request","request_id":"f1201067-…","request":{"subtype":"can_use_tool","tool_name":"Write","display_name":"Write",
 "input":{"file_path":"…/a.txt","content":"ORIGINAL"},"description":"a.txt",
 "permission_suggestions":[{"type":"setMode","mode":"acceptEdits","destination":"session"}],"tool_use_id":"toolu_01Dc…"}}
{"type":"control_request","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion",
 "input":{"questions":[{"question":"Which color?","header":"Color","options":[{"label":"red",…},{"label":"blue",…}],"multiSelect":false}]}}}
{"type":"control_request","request":{"subtype":"can_use_tool","tool_name":"ExitPlanMode","input":{"plan":"Create `z.txt` …","planFilePath":"~/.claude/plans/….md"}}}
{"type":"control_cancel_request","request_id":"fd6401ae-…"}
{"type":"assistant","message":{"model":"claude-haiku-5-5","content":[{"type":"tool_use","id":"toolu_01UF…","name":"Bash","input":{"command":"echo hi"}}],"usage":{…}},
 "parent_tool_use_id":null,"session_id":"…","uuid":"…"}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_01UF…","content":"hi","is_error":false}]},
 "tool_use_result":{"stdout":"hi","stderr":"","interrupted":false},
 "tool_result_meta":[{"id":"toolu_01UF…","permission_decision":{"decision":"accept","source":"config"}}]}
{"type":"system","subtype":"task_started","task_id":"bk2wftbu9","tool_use_id":"toolu_01YS…","is_backgrounded":true,"task_type":"local_bash","description":"…"}
{"type":"system","subtype":"task_notification","task_id":"bk2wftbu9","status":"completed","output_file":"/private/tmp/…/tasks/bk2wftbu9.output","summary":"Background command … completed (exit code 0)"}
{"type":"system","subtype":"task_started","task_id":"a8319d…","task_type":"local_agent","subagent_type":"general-purpose","prompt":"Reply with the word pong…"}
{"type":"user","message":{…},"parent_tool_use_id":"toolu_016v…","agent_id":"a8319d061fd3fa2b5"}
{"type":"system","subtype":"status","status":"compacting"}
{"type":"system","subtype":"compact_boundary","compact_metadata":{"trigger":"manual","pre_tokens":49692,"post_tokens":14888}}
{"type":"command_lifecycle","command_uuid":"1111…","state":"queued"}   // then "started"
{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","rateLimitType":"seven_day","utilization":0.44,"resetsAt":1796446800}}
{"type":"result","subtype":"success","is_error":false,"result":"hi\ndone","session_id":"…","total_cost_usd":0.0079,
 "usage":{…},"modelUsage":{"claude-haiku-5-5":{"contextWindow":1000000,"maxOutputTokens":128000,"costUSD":0.0079,…}},
 "permission_denials":[]}
{"type":"result","subtype":"error_during_execution","is_error":true,"stop_reason":"tool_use","permission_denials":[{"tool_name":"Bash",…}]}
{"type":"control_response","response":{"subtype":"success","request_id":"req_2","response":{"still_queued":[]}}}
```
`--include-partial-messages` adds `stream_event` lines that wrap the raw Anthropic SSE events (`message_start`,
`content_block_delta` with `text_delta`/`input_json_delta`, …). Use them for live typing.

Other control requests listed in `sdk.d.ts`: `get_context_usage`, `get_usage`, `get_session_cost`, `mcp_status`,
`mcp_reconnect`, `mcp_toggle`, `mcp_set_servers`, `stop_task`, `get_task_output`, `rewind_files`,
`set_max_thinking_tokens`, `apply_flag_settings`, `reload_plugins`, `reload_skills`. **Avoid `update_settings`**,
because it writes the user's or the project's settings files.

## Gotchas

1. **Set the permission mode explicitly.** With no `--permission-mode`, the user's `defaultMode: "auto"` applies, so a
   classifier approves tools and the host never sees `can_use_tool`. Safe read-only commands such as `echo` never
   prompt, even in default mode.
2. **Pass `--permission-prompt-tool stdio`, as the SDK does.** All tests used it, and running without it was not
   tried. The help text also lists `--permission-prompts host|none`. `none` denies anything that would need a prompt.
3. **Some turns start on their own.** A finished background task starts a model turn by itself. The host can't treat
   "one user message, one result" as an invariant. Track turns by `system/init` and `result`.
4. **`init` comes once per turn,** not once per process. Read session and model state from the latest one.
5. **Kill the process group.** SIGKILL on `claude` orphans the tool's children. Start `claude` in its own process group
   and signal the whole group. Better still, send `interrupt`, then close stdin, and kill only as a last resort.
6. **Interrupt cancels open prompts.** An interrupt during an open permission prompt cancels it with
   `control_cancel_request`. The host must close its dialog, and a late answer is ignored.
7. **The model sees `updatedInput` as a user edit** ("The user modified your proposed content"). Haiku complained that
   the task wasn't done "as asked". That's fine, but the UI should present it as an edit.
8. **Foreground `sleep N` is blocked by the harness** (`Blocked: sleep 40 …`). Use another command when testing long
   tools.
9. **Folder trust:** `-p` skips the trust dialog. An interactive hand-off in an untrusted folder shows it.
10. **`total_cost_usd` is list price.** It is not billed on a subscription. Use `get_usage` and `rate_limit_event` for
    real budget.
11. **Large context overhead.** The user's plugins and hooks add heavy SessionStart context: the first Sonnet turn
    showed $0.21 list price, mostly cache creation. `--setting-sources` can trim this, but it also drops those hooks.
12. **Transcript size.** Transcripts still go to `~/.claude/projects/<cwd-slug>/<id>.jsonl`, as with the TUI. They now
    also carry `api-request-blob` and `queue-operation` lines, at 0.5–1 MB for a few turns.
13. **Environment.** The child must not inherit `CLAUDE_CODE_*` and `CLAUDECODE` from a parent Claude.

## Octopod: what it gains and loses compared with tmux

**Gains**
- One ordered, typed event stream per session. It replaces transcript tailing, hook relays and send-keys. No more
  rebuilding state from three sources that race each other.
- Permissions, AskUserQuestion and ExitPlanMode become request/response pairs with ids, `tool_use_id`, suggestions
  and `updatedInput`. That's simpler than PermissionRequest hooks through MCHookKit, and there is nothing to type into
  a TUI.
- Interrupt, model, effort and mode switching, compaction, MCP status and stopping tasks are explicit RPCs with
  replies, instead of keystrokes.
- First-class events for background tasks and subagents (`task_*`, `parent_tool_use_id`), with live token streaming
  and context, usage and rate-limit numbers.
- Same engine, hooks, MCP, skills, transcripts and subscription. Sessions stay resumable in a terminal with
  `claude --resume <id>`.

**Losses and costs**
- No live terminal for the user to type into while Octopod owns the process. Hand-off means stopping the headless
  process and running `claude --resume` (or the reverse), not attaching to a pane. Two processes must never write one
  session at the same time.
- Octopod must keep the `claude` process alive itself: tmux no longer keeps sessions running after an app restart.
  On relaunch, sessions resume from the transcript with `--resume`.
- TUI-only features (`terminal_slash_commands` such as `/doctor` and `/color`, the trust dialog, interactive MCP
  OAuth) need a terminal fallback.
- The protocol is wide and still changing: capabilities are versioned strings such as `interrupt_receipt_v1`. Keep the
  Swift decoders tolerant of unknown types and fields, and test against the bundled CLI version.

## Recommendation

Adopt stream-json as the primary Claude transport, behind the existing session abstraction:

1. Spawn `claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages
   --permission-prompt-tool stdio --permission-mode <explicit> --session-id <uuid>|--resume <id> --replay-user-messages`
   in its own process group, with `CLAUDE*`/`ANTHROPIC*` stripped from the environment.
2. Send `initialize` first, to get commands, models, effort levels and account info.
3. Map `can_use_tool` onto the existing permission, question and plan UI, and drop the PermissionRequest hook path for
   these sessions.
4. Keep the transcript parser for history and for resuming sessions that were started in a terminal. Keep tmux only
   for an explicit "open in terminal" hand-off, which stops the headless process first.

The next step is a small Swift proof of concept: one session, a permission card, interrupt and resume. The remaining
unknowns to test there are bypass mode, which needs `--allow-dangerously-skip-permissions` at launch, MCP OAuth when a
server reports `needs-auth`, and the auth-expiry path.
