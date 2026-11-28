# Claude Code hook behaviour (Task 0 spike)

Claude Code 2.1.332, macOS, tmux 3.8, model haiku, `claude --settings <file> --permission-mode default`.
Each finding is marked **VERIFIED** (observed in a real tmux session) or **DOCUMENTED** (docs only,
https://code.claude.com/docs/en/hooks).

## Headline results

- **Timeout: VERIFIED, fail-open to the normal prompt.** A `PermissionRequest` hook that exceeds
  its `timeout` is killed, its late output is discarded, and the normal interactive permission
  dialog stays on screen. No decision is made. This is the expected outcome, so no WARNING is needed.
- **The dialog is shown concurrently with the hook, not after it.** The prompt is already visible
  while the hook is still running. A hook decision that arrives while the dialog is open closes the
  dialog and applies the decision (VERIFIED with a 3 s hook: dialog appeared, then vanished and the
  command ran). The relay must answer quickly or the user may answer in the terminal first.
- `PermissionRequest` stdin has **no `tool_use_id`** (VERIFIED, matches docs). Nothing in the payload
  identifies the tool call except `session_id` + `prompt_id` + `tool_input`; correlate by those.
- Env set by `tmux new-session -e MC_SESSION_ID=abc` **is** visible to every hook process (VERIFIED).

## Setup used

```json
{"hooks":{
 "PermissionRequest":[{"matcher":"","hooks":[{"type":"command","command":"<dir>/hook.sh","timeout":5}]}],
 "Notification":[{"matcher":"","hooks":[{"type":"command","command":"<dir>/hook.sh"}]}],
 "Stop":[{"matcher":"","hooks":[{"type":"command","command":"<dir>/hook.sh"}]}],
 "StopFailure":[{"matcher":"","hooks":[{"type":"command","command":"<dir>/hook.sh"}]}]
}}
```

`tmux -L mc-spike new-session -d -s s -x 200 -y 50 -c <dir> -e MC_SESSION_ID=abc "claude --model haiku --permission-mode default --settings <dir>/settings.json"`.
Prompt sent: `Run this exact Bash command and nothing else: touch spike-marker.txt`.

Practical tmux notes (VERIFIED):
- The first run in a new directory shows a "trust this folder" dialog (Down, Enter to accept) before the TUI accepts input. The host never accepts it by itself: it becomes a *Trust this folder?* card, and the keys are sent on the user's click.
- `send-keys "text" Enter` in one call did not submit; send the text, wait about 1 s, then send `Enter` separately.
- This user's global config defaults to auto mode, which suppresses permission prompts entirely. Pass `--permission-mode default`, otherwise no `PermissionRequest` fires.

## PermissionRequest stdin (VERIFIED)

```json
{"session_id":"24464519-64e9-4d5d-b024-83ab73c54723","transcript_path":"~/.claude/projects/-private-tmp-spike/24464519-64e9-4d5d-b024-83ab73c54723.jsonl","cwd":"/private/tmp/spike","scratchpad_dir":"/private/tmp/claude-501/-private-tmp-spike/24464519-64e9-4d5d-b024-83ab73c54723/scratchpad","prompt_id":"a736874e-7265-48ea-9874-bd9a483a74e7","permission_mode":"default","effort":{"level":"medium"},"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"touch spike-marker.txt","description":"Create empty spike-marker.txt in current directory"},"permission_suggestions":[{"type":"addDirectories","directories":["/private/tmp/spike"],"destination":"session"},{"type":"setMode","mode":"acceptEdits","destination":"session"}]}
```

Fields: `session_id`, `transcript_path`, `cwd`, `scratchpad_dir`, `prompt_id`, `permission_mode`,
`effort.level`, `hook_event_name`, `tool_name`, `tool_input`, `permission_suggestions`. No `tool_use_id`.
`cwd` was the realpath (`/private/tmp/...`), not a symlinked form.

## PermissionRequest stdout

Allow (VERIFIED; TUI showed "Allowed by PermissionRequest hook", command ran):

```json
{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}
```

Deny with message (VERIFIED; command did not run; TUI showed "Not run · permission denied / Reason: <message>"
and "Denied by PermissionRequest hook"; Claude received the message and reported it):

```json
{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied by Mission Control spike"}}}
```

Exit code 0 in both. DOCUMENTED, not tested: `decision.interrupt: true` (deny only, stops Claude),
`decision.updatedInput` (allow only), `decision.updatedPermissions` (allow only; may echo a
`permission_suggestions` entry). Exit code 2 is NOT a decision on this event (DOCUMENTED).

## Empty stdout + exit 0 (VERIFIED)

The normal interactive dialog appears and waits (1. Yes / 2. Yes, always allow ... / 3. Yes, and switch to auto mode / 4. No).
The command does not run until a human answers. After about 6 s a `Notification` with `permission_prompt` fires.
Answering in the terminal (`1`) lets the command proceed. This is the fail-open path to use for "defer to the terminal".

## Hook exceeds its `timeout` (VERIFIED)

Setup: `"timeout": 5`, hook sleeps 10 then prints allow. The normal dialog stayed up; the command did not run;
the hook process never reached the line after `sleep 10` (killed; marker never written; no leftover process);
the late allow had no effect. Docs agree (DOCUMENTED): a timed-out hook's output is discarded and on most
events no decision is rendered. The timeout is in seconds.

## Dialog vs hook race (VERIFIED)

Hook that sleeps 3 s then allows (timeout 5): the dialog was visible during the sleep; once the hook returned,
the dialog closed and the command ran with no keypress. So a relay answering inside the hook window resolves
the prompt, and a human answering first in tmux wins. Not tested: what the hook sees if the human answers first
(assume it is cancelled or ignored).

## Notification stdin (VERIFIED)

No `permission_mode`, no `tool_*` fields. `permission_prompt` fired about 6 s after the dialog opened, even
though a PermissionRequest hook had already run.

```json
{"session_id":"879b0719-4c07-4204-8f03-2ba2e2631571","transcript_path":"~/.claude/projects/-private-tmp-spike/879b0719-4c07-4204-8f03-2ba2e2631571.jsonl","cwd":"/private/tmp/spike","scratchpad_dir":"/private/tmp/claude-501/-private-tmp-spike/879b0719-4c07-4204-8f03-2ba2e2631571/scratchpad","prompt_id":"5725551e-45be-4746-b7f8-9b8bd1814a08","hook_event_name":"Notification","message":"Claude needs your permission","notification_type":"permission_prompt"}
```

`idle_prompt` (VERIFIED; fired 60 s after Stop: Stop 17:29:19, Notification 17:30:19):

```json
{"session_id":"879b0719-4c07-4204-8f03-2ba2e2631571","transcript_path":"~/.claude/projects/-private-tmp-spike/879b0719-4c07-4204-8f03-2ba2e2631571.jsonl","cwd":"/private/tmp/spike","scratchpad_dir":"/private/tmp/claude-501/-private-tmp-spike/879b0719-4c07-4204-8f03-2ba2e2631571/scratchpad","prompt_id":"5725551e-45be-4746-b7f8-9b8bd1814a08","hook_event_name":"Notification","message":"Claude is waiting for your input","notification_type":"idle_prompt"}
```

Observed types: `permission_prompt`, `idle_prompt`. DOCUMENTED but not observed: `auth_success`,
`auth_storage_failure`, `elicitation_dialog`, `elicitation_url_dialog`, `elicitation_complete`,
`elicitation_response`, `agent_needs_input`, `agent_completed`, `quota_auto_resume_fired`,
`quota_auto_resume_stale`, `quota_auto_resume_disabled`, `plugin_notification`. Notification hooks cannot block or modify.

## Stop stdin (VERIFIED)

```json
{"session_id":"24464519-64e9-4d5d-b024-83ab73c54723","transcript_path":"~/.claude/projects/-private-tmp-spike/24464519-64e9-4d5d-b024-83ab73c54723.jsonl","cwd":"/private/tmp/spike","scratchpad_dir":"/private/tmp/claude-501/-private-tmp-spike/24464519-64e9-4d5d-b024-83ab73c54723/scratchpad","prompt_id":"a736874e-7265-48ea-9874-bd9a483a74e7","permission_mode":"default","effort":{"level":"medium"},"hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"I ran `touch spike-marker.txt`. It completed with no output, so `spike-marker.txt` should now exist in the working directory.","background_tasks":[],"session_crons":[]}
```

Stop printed nothing and exited 0; the session stopped normally. Stop also fired after a denied tool call.

## StopFailure stdin (VERIFIED; triggered cheaply with `--model nonexistent-model-xyz`)

```json
{"session_id":"1a40ea45-61cb-4973-b984-f7383322a183","transcript_path":"~/.claude/projects/-private-tmp-spike/1a40ea45-61cb-4973-b984-f7383322a183.jsonl","cwd":"/private/tmp/spike","scratchpad_dir":"/private/tmp/claude-501/-private-tmp-spike/1a40ea45-61cb-4973-b984-f7383322a183/scratchpad","prompt_id":"69286457-00c6-4077-a0b3-33ebc1f14596","effort":{"level":"high"},"hook_event_name":"StopFailure","error":"model_not_found","last_assistant_message":"There's an issue with the selected model (nonexistent-model-xyz). It may not exist or you may not have access to it. Run /model to pick a different model."}
```

No `permission_mode`; `error_details` absent here (optional). DOCUMENTED `error` values: `rate_limit`,
`authentication_failed`, `oauth_org_not_allowed`, `account_on_hold`, `billing_error`, `invalid_request`,
`model_not_found`, `server_error`, `max_output_tokens`, `cloud_credential_error`, `unknown`. Output and exit code are ignored.

## Environment (VERIFIED)

`MC_SESSION_ID=abc` (from `tmux new-session -e`) was present in the hook environment for PermissionRequest,
Notification, Stop and StopFailure. Hooks are children of the claude process, so `$MC_SESSION_ID` is the
reliable key mapping a hook call to a Mission Control session (Claude's own `session_id` is a UUID that
only appears once claude is running).

## Implications for later tasks

- Relay (Tasks 4/5): answer within the hook `timeout`; on any relay failure exit 0 with empty stdout so the
  user falls back to the terminal dialog. Set `timeout` generously if the app should wait on a human; the
  default is 600 s for command hooks (DOCUMENTED).
- Correlate permission requests by `$MC_SESSION_ID` + `prompt_id` + `tool_name`/`tool_input`; there is no `tool_use_id`.
- Treat `idle_prompt` (60 s after Stop) and `permission_prompt` (about 6 s after dialog) as late, secondary signals;
  `Stop` and `PermissionRequest` are the immediate ones.
