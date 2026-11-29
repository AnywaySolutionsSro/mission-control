# Probes: structured sessions (plan task P0)

Date: 2026-11-29 · Claude Code 2.1.332 · codex-cli 0.172.0 · macOS 27.2.1 (arm64)

Proves or disproves the spec's **[V]** items (§4.2, §4.3, §7.3, R2–R5, risk 7). Scripts:
`scripts/probe-codex-trust.sh` and `scripts/probe-claude-init.sh`. Both refuse to run without
`OCTOPOD_PROBE=1`.

## Limits kept

- **No model turn.**
  - Claude got only `initialize` and the control requests listed below, then stdin was closed. No `user` line was sent.
  - Codex never got `turn/start`.
- **Codex used only throwaway, empty homes.**
  - `CODEX_HOME=<scratch>/<case>/home` (0700, no `auth.json`), set on the child process only.
  - `OPENAI*`/`CODEX*`/`ANTHROPIC*`/`CLAUDE*`/`AZURE*` were stripped from its environment.
  - Every case had its own home and its own `git init` workspace.
  - `account/read` answered `{"account":null,"requiresOpenaiAuth":true}`, so the probe had no login. That did not matter: `thread/start` does not need one.
- **Claude's environment:** `CLAUDE*` and `ANTHROPIC*` were stripped, which also covers `CLAUDECODE` and `CLAUDE_CODE_*`.
  - It ran in a temp folder. The fork cases ran in the earlier spike's scratch folder, against the spike's own throwaway conversation.
  - Account e-mail, organization and id fields were dropped at the reader, before logging.
  - `get_settings` replies were cut down to their effort fields.
- **Checksums (md5), before and after the whole run:**

  | File | Before | After |
  |---|---|---|
  | `~/.codex/config.toml` | `fafc7423c5072b5e1a9017042e3b8b9f` | `fafc7423c5072b5e1a9017042e3b8b9f` |
  | `~/.codex/hooks.json` | `116b6af61f00d65641c7f9034bf4fe20` | `116b6af61f00d65641c7f9034bf4fe20` |
  | `~/.claude/settings.json` | `025d3018d074f5a9cf4762c80ded2004` | `025d3018d074f5a9cf4762c80ded2004` |

  - `~/.claude.json` did change (224627 → 221027 bytes, new mtime). That is the CLI's own project bookkeeping, and it is expected.
  - The spike transcript used for the fork cases is unchanged (md5 `02eaeaa7…` before and after), and the fork cases wrote no new transcript file.
  - The rollout copied as the Codex history fixture was only read; the copy lives in the scratch home.

## Codex (§4.3, §7.3)

Launch: `codex app-server --disable hooks -c check_for_update_on_startup=false`.
The handshake was `initialize {clientInfo:{name:"octopod_probe",…}, capabilities:{experimentalApi:true}}`, then `initialized`.
`<ws>` is the case's fresh, realpath'd `git init` folder.

| Case | Exact request | Exact reply (trimmed) | `<home>/config.toml` after | Conclusion |
|---|---|---|---|---|
| (a) read-only start | `thread/start {"sandbox":"read-only","approvalPolicy":"on-request","cwd":"<ws>"}` | `result.thread.id` set; `sandbox:{"type":"readOnly","networkAccess":false}` | absent, also after exit | **Holds.** A read-only start writes nothing. |
| (b) workspace-write start | `thread/start {"sandbox":"workspace-write","approvalPolicy":"on-request","cwd":"<ws>"}` | `sandbox:{"type":"workspaceWrite","writableRoots":[],…}` | `[projects."<ws>"]` / `trust_level = "trusted"`, written during `thread/start` | **Reproduced.** The spike's incident is real and needs no login. |
| (c) read-only start, then settings | (a), then `thread/settings/update {"threadId":…,"sandboxPolicy":{"type":"workspaceWrite"}}` | `{"result":{}}` plus a `thread/settings/updated` notification with `sandboxPolicy:{"type":"workspaceWrite",…}` | absent, also after exit | **Holds for `thread/settings/update`.** The thread is in workspaceWrite and no trust was written. Not proven: whether the first `turn/start` in that state writes trust, because running one needs a model turn. |
| (d) workspace-write + override | `thread/start {"sandbox":"workspace-write","approvalPolicy":"on-request","config":{"projects.\"<ws>\".trust_level":"untrusted"},"cwd":"<ws>"}` | accepted; `sandbox` workspaceWrite | `trust_level = "trusted"` | **Fails.** A `config` override does not stop the write. |

### History and trust reads (Step 2, R4, risk 7)

| Case | Exact request | Exact reply (trimmed) | Conclusion |
|---|---|---|---|
| Zero-turn thread, new process | `thread/read {"threadId":<b's id>,"includeTurns":false}` | `{"error":{"code":-32600,"message":"thread not loaded: …"}}` | A thread with no turns is never persisted: `thread/list {sourceKinds:[cli,vscode,exec,appServer]}` gives `data:[]`. |
| Same | `thread/turns/list {"threadId":…,"limit":10}` | the same `-32600 thread not loaded` | Same. |
| Thread with turns, not loaded (fixture: the spike's own app-server rollout copied into a fresh home) | `thread/read {"threadId":"01a223fb-…","includeTurns":false}` | `result.thread` with `preview`, `model`, `status:{"type":"notLoaded"}` | **Works.** It answers from disk without loading. |
| Same, not loaded | `thread/turns/list {"threadId":"01a223fb-…","limit":50,"itemsView":"full"}` | `{"result":{"data":[],"nextCursor":null,"backwardsCursor":null}}` | **Trap.** It succeeds with an empty page, which looks like "no history". |
| Same, after `thread/resume {"threadId":…,"excludeTurns":true,"sandbox":"read-only","approvalPolicy":"on-request"}` | `thread/turns/list` (same params) | 6 turns, 23 items (`userMessage`, `agentMessage`, `commandExecution`, `fileChange`, `reasoning`); one turn `interrupted` | **Complete.** It matches the rollout exactly: 6 `task_started` and 23 `item_completed`. The interrupted turn keeps its command item. R4 holds once the thread is loaded. |
| Trust read | `config/read {"cwd":"<ws>"}` (and with `includeLayers:true`) | (a)/(c): `config.projects: null`. (b)/(d), and a new process on (b)'s home: `config.projects: {"<ws>":{"trust_level":"trusted"}}` | **Works.** `config/read` exposes the `projects` table, so the file-scan fallback is not needed for 0.172. It reports the on-disk value; a thread's `config` override is not reflected. |

Side notes:
- Each app-server sent `remoteControl/status/changed {"status":"disabled"}` unprompted.
- After `thread/settings/update` (case c), stderr logged one `failed to connect to Responses WebSocket`, which looks like a prewarm attempt; no turn ran.
- The user's managed app-server daemon (started 26 Nov) was running throughout. The probe did not touch it.

## Claude (§4.2, R2, R3, risk 7)

Launch, every case:

```
claude -p --input-format stream-json --output-format stream-json --verbose \
  --include-partial-messages --replay-user-messages --permission-prompt-tool stdio \
  <case flags> --session-id <fresh uuid>
```

The fork cases replace `--session-id` with `--resume`. Every case's first request was
`{"type":"control_request","request_id":"init_1","request":{"subtype":"initialize"}}`.

In every case that started:
- The `initialize` reply had `account.subscriptionType: "Claude Ultra"`, `apiProvider: "firstParty"` and `session_state: "idle"`.
- stdout carried only `system/hook_started` and `system/hook_response`: the user's SessionStart hooks run in `-p` too.
- The process exited 0 within a second of stdin closing.

| Case | Flags / request | Exact reply | Conclusion |
|---|---|---|---|
| default | `--permission-mode default` | `current_permission_mode: "default"` | **R2 holds:** `default` is accepted although `--help` omits it. |
| manual | `--permission-mode manual` | `current_permission_mode: "default"` | `manual` is an accepted alias that reports itself as `default`. Either works; keep `default`. |
| bypass, no allow flag | `--permission-mode bypassPermissions` | `current_permission_mode: "bypassPermissions"` | Bypass starts **without** `--allow-dangerously-skip-permissions`. |
| bypass + allow flag | `--permission-mode bypassPermissions --allow-dangerously-skip-permissions` | `current_permission_mode: "bypassPermissions"` | Same result; on a bypass launch the flag is redundant. |
| switch into bypass, no flag | launch `default`, then `{"subtype":"set_permission_mode","mode":"bypassPermissions"}` | `{"subtype":"error","error":"Cannot set permission mode to bypassPermissions because the session was not launched with --dangerously-skip-permissions","error_code":"bypass_not_launched"}` | **R3 holds:** nothing in the stream can move a non-bypass session into bypass. |
| switch into bypass, with flag | launch `default --allow-dangerously-skip-permissions`, then the same request | `{"subtype":"success","response":{"mode":"bypassPermissions"}}` | The allow flag is exactly what unlocks the stream switch. It must never be passed to a non-bypass session. |
| bypass → default → bypass | launch `bypassPermissions` (no allow flag), then `set_permission_mode default`, then `set_permission_mode bypassPermissions` | both `success` (`mode: "default"`, then `mode: "bypassPermissions"`) | A session launched in bypass may leave bypass and come back without a restart. |
| effort | launch `default --effort high`; `get_settings`; `{"subtype":"apply_flag_settings","settings":{"effortLevel":"low"}}`; `get_settings` | `applied.effort: "high"`; `{"subtype":"success"}`; `effective.effortLevel: "low"`, `applied.effort: "low"` | **Risk 7 resolved:** `apply_flag_settings {settings:{effortLevel}}` works live. Note the `settings` wrapper. No relaunch is needed. |
| fork at a message | `--resume c74b48ff-… --fork-session --resume-session-at d0393293-…` (a real message uuid) | `initialize` success, exit 0 | **Accepted** with `--fork-session`, although `--help` does not list it. |
| fork at unknown message | the same with a random uuid | no `initialize` reply; `result/error_during_execution`; exit 1; stderr `No message found with message.uuid of: <uuid>` | The CLI validates the message id at launch. |
| fork only | `--resume c74b48ff-… --fork-session` | `initialize` success, exit 0 | Baseline. |
| sign-in | `claude auth login --help` | options `--claudeai` (subscription, default), `--console` (API billing), `--email`, `--sso` | R14 works. The terminal command must be `claude auth login --claudeai` (or no flag), **never `--console`**. |

Not proven without a turn: that the fork really truncates the history at the given message. The CLI accepts and validates the flag, but no message was sent, so the forked transcript was never written. The live smoke should confirm it once; the terminal fallback stays until then.

## Conclusions

| Item | Verdict | Effect on the spec |
|---|---|---|
| R2 | `default` accepted; `manual` is an alias of it | None. |
| R3 | The restart is needed for a switch into bypass. The allow flag is not needed for a bypass launch, and it is dangerous on any other launch. | Small: see Spec change 1. |
| R4 | Codex history is complete, but only after `thread/resume`; an unloaded `thread/turns/list` returns an empty page | See Spec change 2. |
| R5 / §7.3 | (a) holds, (b) reproduced, (c) holds at `thread/settings/update` but is unproven at `turn/start`, (d) fails | The shipped read-only + on-request policy stays. See Spec change 3. |
| Risk 7: `apply_flag_settings {effortLevel}` | Works | The fallback (relaunch with `--effort`) is not needed. The request body is `{"subtype":"apply_flag_settings","settings":{"effortLevel":…}}`. |
| Risk 7: fork at a message | The flag is accepted and validated; truncation is unproven without a turn | Keep the terminal fallback until the live smoke confirms it. |
| Risk 7: `config/read` project trust | Works (`config.projects["<path>"].trust_level`) | Use `config/read`. The file scan may remain as a defensive fallback. |
| Risk 7: Codex history completeness | Complete (6/6 turns, 23/23 items) | R4 holds, with Spec change 2. |

## Spec change

These are flagged for the user. No product code was changed here.

1. **R3 / §4.2.**
   - `--permission-mode bypassPermissions` alone starts a bypass session. `--allow-dangerously-skip-permissions` only adds the ability to switch *into* bypass over the stream.
   - Proposal: keep R3's rule that the flag is passed only on bypass launches (it is harmless there), and add a unit test that no non-bypass launch line ever contains it.
   - A process launched in bypass can switch to `default` and back without a restart. A restart is needed only when the process was not launched in bypass.
2. **R4 / §4.5.**
   - `thread/turns/list` on a thread the process has not loaded returns `data: []` with no error. History must be read after `thread/resume {excludeTurns:true}`, never before.
   - The decoder must also not treat an empty first page from an unloaded thread as "no history". `thread/read` (metadata, `status: notLoaded`) does work unloaded.
   - This affects R6 (lazy spawn): showing a Codex session's history after a relaunch needs a process and a resume, even if no input follows.
   - A thread with zero turns is never persisted (`thread not loaded`). Treat that as "nothing to show", not as an error.
3. **§7.3.**
   - Option (d) is disproven: a `config` override does not prevent the trust write. Drop it from the plan.
   - Option (c) is only half-proven: `read-only` at `thread/start` followed by `thread/settings/update {sandboxPolicy: workspaceWrite}` wrote nothing, but whether a `turn/start` carrying `sandboxPolicy: workspaceWrite` writes trust was not tested, because that needs a model turn (and, in an isolated home, credentials).
   - The banner stays as specified. The softening must wait for a turn-level probe in a throwaway home the user signs into on purpose.
4. **R14.** The terminal sign-in must pin `claude auth login` with no flag or `--claudeai`. `--console` switches to API billing, which decision 2 forbids.

## Re-running

```
OCTOPOD_PROBE=1 PROBE_ROLLOUT_FIXTURE=<an app-server rollout with turns> scripts/probe-codex-trust.sh <scratch>
OCTOPOD_PROBE=1 PROBE_RESUME_ID=<throwaway session> PROBE_RESUME_CWD=<its folder> PROBE_RESUME_AT=<a message uuid in it> \
  scripts/probe-claude-init.sh <scratch>
```

Re-run both on every Codex or Claude upgrade (spec §12, risk 4).
