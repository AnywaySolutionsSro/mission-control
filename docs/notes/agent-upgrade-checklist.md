# Agent upgrade checklist

What to do before Octopod drives a new version of `codex` or `claude`. Work in a scratch
folder, never in a real project. Nothing here reads or changes `~/.claude`, `~/.codex` or
Octopod's data folder, except where a step says it is a live check.

## Codex

Octopod passes only the `major.minor` in `CodexVersionGate.supported`
(`Sources/MCHost/Agents/Codex/AppServer/CodexVersionGate.swift`, now `0.172`). Any other
version fails the session's handshake with "version unsupported".

1. **Schema.** Generate the wire subset for the old and the new version and diff them:

   ```sh
   scripts/codex-schema.sh "$(mktemp -d)" > subset-old.txt   # with the old codex on PATH
   scripts/codex-schema.sh "$(mktemp -d)" > subset-new.txt   # with the new codex on PATH
   diff subset-old.txt subset-new.txt
   ```

   The script runs Codex with an empty `CODEX_HOME` inside the scratch folder. The names it
   prints are listed in `scripts/codex-subset.txt`; add any new definition the drivers read.
2. **Read the subset diff.** For each changed definition, find its wire type in
   `Sources/MCHost/Agents/Codex/` and the decoding rules in
   [codex-app-server.md](../technical/codex-app-server.md). A renamed or removed field, a new
   required field, a new approval or request method, or a new item type needs a code change
   and a test before the gate moves.
3. **Re-run P0's trust probe** (it starts real `codex app-server` processes, each with an
   empty `CODEX_HOME`; no model turn):

   ```sh
   OCTOPOD_PROBE=1 scripts/probe-codex-trust.sh "$(mktemp -d)"
   ```

   It must still show that a read-only thread load records no trust, and that
   `config/read` reports the `projects` table `CodexTrust.recordsTrust` reads. If it does
   not, stop: the folder-trust rules in
   [codex-app-server.md](../technical/codex-app-server.md#folder-trust) need rework first.
4. **Bump `CodexVersionGate.supported`** to the new `major.minor`, together with the wire
   type changes from step 2, and update `CodexVersionGateTests`.
5. **Re-record the fixtures** under `Tests/MCHostTests/Fixtures/agentscript/codex/` that are
   marked as recorded (`handshake.agentscript`; see that folder's `README.md`), in a
   throwaway folder, and redact them as the README says. Check the hand-written ones against
   the new schema. `python3 -I scripts/fake-agent.py --self-test` must pass.
6. **Commands.** Compare the new version's slash commands with `CodexParity`
   (`Sources/MCHost/Agents/Codex/AppServer/CodexParity.swift`) and its `/init` prompt, and
   update spec §9.2 with any difference.
7. Run `scripts/check.sh`, then the Codex items of
   [live-checks.md](live-checks.md#codex-cli) and `OCTOPOD_LIVE=1 scripts/live-smoke.sh`.

## Claude Code

Octopod needs `claude_code_version` 2.1.332 or newer (`ClaudeLaunch.minimumVersion`,
`Sources/MCHost/Agents/Claude/Stream/ClaudeLaunch.swift`). There is no upper gate, so a new
version is driven as soon as it is installed: check it promptly.

1. **Diff `initialize`.** Run P0's launcher probe with the old and the new version (it sends
   `initialize` and control requests only, never a user message):

   ```sh
   OCTOPOD_PROBE=1 scripts/probe-claude-init.sh "$(mktemp -d)"
   ```

   Diff the `initialize` replies: the field names `ClaudeSession` checks
   (`claude_code_version`, `account.apiProvider`, `account.subscriptionType`,
   `current_permission_mode`) and the `commands`, `agents` and `models` lists.
2. **Check the `ClaudeParity` tables** (`Sources/MCHost/Agents/Claude/Stream/ClaudeParity.swift`)
   against the new `commands` list: `native`, `ui`, `terminalOnly`, `hidden`,
   `changesUserConfig` and `presenceText`. A built-in sits in at most one of the first five
   (`ClaudeParity.overlaps` must stay empty); a new one that changes user configuration
   belongs in `changesUserConfig`, which `ClaudeParity.needsPresence` reads.
3. **Check the control requests** Octopod sends (the `subtype` values in
   `Sources/MCHost/Agents/Claude/Stream/ClaudeOutbound.swift`, from `initialize` to `reload_skills`)
   against the new CLI's control schema: a renamed request or a changed reply shape needs a
   code change and a fixture.
4. **Hook events.** Compare `ConfigValidity.knownHookEvents`
   (`Sources/MCHost/Doctor/ConfigValidity.swift`) with the hook events the new CLI documents.
5. **Re-record the fixtures** under `Tests/MCHostTests/Fixtures/agentscript/claude/` that are
   marked as recorded, redacted as that folder's `README.md` says, and run
   `python3 -I scripts/fake-agent.py --self-test`.
6. Run `scripts/check.sh`, then the Claude items of
   [live-checks.md](live-checks.md#claude-cli) and `OCTOPOD_LIVE=1 scripts/live-smoke.sh`.
