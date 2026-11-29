# Codex app-server: the wire subset

> This area is being rebuilt (structured sessions, spec
> `docs/superpowers/specs/2026-11-29-structured-sessions-design.md` §4.3, §7.2, §7.3). Today the
> code holds the wire layer only. `CodexSession` (which drives it) and the event mapper come next.

A structured Codex session runs one `codex app-server` per session over stdio. Each line is
one JSON-RPC 2.0 message without the `jsonrpc` member. The code is in
`Sources/MCHost/Agents/Codex/AppServer/`.

| File | What it holds |
|---|---|
| `JSONRPC.swift` | `JSONRPCMessage` (request, notification, result, error), `JSONRPCID`, the decoder and the encoder |
| `CodexWire.swift` | policy enums (`CodexApprovalPolicy`, `CodexSandboxMode`, `CodexSandboxPolicy`, `CodexCollaboration`), `CodexInput`, `CodexItemStatus`, `WireField` |
| `CodexWire+Items.swift` | `CodexThreadItem` (the schema's `ThreadItem`) and its payload structs |
| `CodexWire+Requests.swift` | `CodexServerRequest` (what app-server asks Octopod) and `CodexApprovalDecision` |
| `CodexMethod.swift` | `CodexMethod`: every request Octopod can send, with its name and params |
| `CodexLaunch.swift` | the launch line, the per-mode policy, the `config` map and the terminal resume line |
| `CodexVersionGate.swift` | the supported Codex minor (`0.172`) |

## Decoding

Every inbound line is untrusted.

- `JSONRPCMessage.decode` accepts only an object of one of the four shapes. Any of these decodes to `nil`:
  - a line over 8 MiB, a line that is not JSON, or invalid UTF-8;
  - an id that is not an integer below 2^53 or a string of 1–128 bytes;
  - a response with both `result` and `error` (or neither);
  - a call (`method`) that also carries `result` or `error`.

  Only an error may have no id. Very deep nesting is refused by `JSONDecoder`.
- `WireField` bounds ids and lists, not free text:
  - Every id in the subset is read with `WireField.id`, so it is 1–128 bytes. That covers thread, turn, item, approval, elicitation, client, process and subagent-thread ids, JSON-RPC string ids, and the ids of unknown items.
  - An over-long or empty optional id reads as missing. A required one drops the item or makes the request unsupported.
  - A list keeps at most 512 elements. Every list in the subset is read this way: user-message content, patch changes, subagent receivers, available decisions, questions and options.
  - Free text (commands, messages, output, diffs) is kept as sent. Only the transport's 8 MiB line bound applies, and the mapper sanitizes and cuts it before it is shown.
- `CodexThreadItem.decode` returns `nil` without a `type`. It also returns `nil` for a known
  type that lacks its id or a required field. An unknown type is `.unknown(type:id:)`, which
  the mapper skips. An unknown status is `.unknown`. A member of the wrong type counts as
  missing.
- `CodexServerRequest.decode` understands five requests: command, file-change and
  permissions approvals, MCP elicitations and `request_user_input`. Every other method is
  `.unsupported(method:)`, and so is a malformed request of one of the five. The event mapper
  answers an unsupported request itself: with a JSON-RPC error, or with `denied` for the
  legacy `execCommandApproval` and `applyPatchApproval`. It never answers with an allow.
- A command approval keeps what widens the command, so the card can show it and the broker can escalate it:
  - `kind`, which is `command` when absent;
  - `additionalPermissions`: the file-system profile as sent, and `network.enabled`;
  - `networkApprovalContext`: the host, and a protocol that is one of `http`, `https`, `socks5Tcp` and `socks5Udp`.
- A command approval decodes as `.unsupported` (fail closed) in any of these cases:
  - it names neither a command nor a host (a blank command counts as none);
  - its `networkApprovalContext` is present but unreadable (a blank host, or an unknown protocol);
  - its `additionalPermissions` is present but has the wrong shape.

  `{"fileSystem": null, "network": null}` reads as "asks for nothing more".
- Amendment decisions in `availableDecisions` are dropped when the request is decoded.
  `CodexApprovalDecision` has only `accept`, `acceptForSession`, `decline` and `cancel`.

## Sending

- `JSONRPCMessage.request(id:_:)` takes a `CodexMethod`, so only a listed method can be
  sent. The session's writer (X3) must accept requests only in that form, never as a bare
  `.request(id:method:params:)` with a method string. The rule of spec §7.2 holds only while
  that is the one door. The writers of spec §7.2 are not cases: config, plugin, skills-config, account
  logout, memory reset, `fs/*`, `command/exec`, `process/spawn` and `thread/shellCommand`.
  `CodexMethodTests` checks the whole list of names. Its exhaustive switch over every case
  fails to compile when a new case has no sample.
- `encoded()` writes keys in sorted order and ids as integers. It returns `nil` for a value
  that has no JSON form (an infinite number), so such a message is never written.
- Every `turn/start` carries `collaborationMode`, `approvalPolicy` and `sandboxPolicy`, and
  always the model. `collaborationMode.settings` requires the model, so `CodexTurnParams.model`
  is not optional: the driver passes the thread's model from its start or resume result.
  `turn/start` and `turn/steer` carry the client's message id as `clientUserMessageId`, and
  Codex echoes it on the `userMessage` item.
  `thread/start` and `thread/resume` both send the policy and the `config` map, because Codex
  keeps neither across a load. A resume's own members (`threadId`, `excludeTurns`) never
  overlap the policy's: a precondition checks that, and the policy is written last. `thread/resume` sends `excludeTurns: true`. History is then read
  with `thread/turns/list`, oldest first, with every item (`sortDirection: asc`,
  `itemsView: full`).
- `thread/fork` loads the copy read-only with `on-request`. The forked session resumes it with
  its own policy.
- `account/login/start` always asks for `chatgpt` (the subscription), never an API key.

## Launch and policy

- The launch line is `codex app-server -c check_for_update_on_startup=false`. The user's own Codex
  hooks run by default, as in their terminal. `hooksEnabled: false` is the off switch. It
  adds `--disable hooks` to the process and `features.hooks: false` to every thread's
  `config`. `CODEX_HOME`, `OPENAI_API_KEY` and `CODEX_API_KEY` are removed from the child's
  environment, even though the environment builder already removes them.
- `CodexLaunch.policy(mode:folderTrusted:)` follows spec §4.4:

  | Mode | Approval | Turn sandbox | Thread sandbox | Collaboration |
  |---|---|---|---|---|
  | rules, acceptEdits | on-request | workspaceWrite | workspace-write | default |
  | plan | on-request | readOnly | read-only | plan |
  | bypass | never | workspaceWrite | workspace-write | default |

  An untrusted folder is read-only with `on-request` in every mode (spec §7.3), because a writable
  load there makes Codex record the folder as trusted in `~/.codex/config.toml`. Network
  access is always off.
- `terminalResume` is `codex resume -- <threadId>`. The `--` keeps the id from being read as an
  option.

## Version gate

`CodexVersionGate.check(versionOutput:)` passes only `0.172.x`. Any other version fails with
`AgentFailure.versionUnsupported(found:supported:)`, and output with no version fails with
`found: "unknown"`. `check(userAgent:)` reads the version right after the client name in
`initialize`'s `userAgent` (`octopod/0.172.0 (…)`), for every process.

## Upgrading Codex

`scripts/codex-schema.sh <scratch dir>` generates the schema with
`codex app-server generate-json-schema --experimental`. Codex runs with an empty `CODEX_HOME`
inside the scratch dir. The script prints the definitions listed in `scripts/codex-subset.txt`.
Diff the output of two Codex versions, then update the wire types and
`CodexVersionGate.supported` together.

## Tests

`Tests/MCHostTests/Codex/`: `JSONRPCTests`, `CodexWireTests`, `CodexServerRequestTests`,
`CodexMethodTests`, `CodexLaunchTests` and `CodexVersionGateTests`. The lines they read are in
`Tests/MCHostTests/Fixtures/agentscript/codex/` (`lines-turn`, `lines-approvals` and
`lines-malformed`), loaded by `CodexFixtures.swift`. The lines are hand-built from the 0.172
schema and the research note, not recorded from a live run.
