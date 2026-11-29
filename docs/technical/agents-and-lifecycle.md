# Agents and session lifecycle

The host manages the agent CLIs as well as the sessions: which are installed, whether they are signed in, which models they accept, and how a session is restarted, resumed or switched to another model.

- Host code: `Sources/MCHost/Lifecycle/`.
- Protocol types: `Sources/MCProtocol/Lifecycle.swift`.
- Client code: `Sources/MCUI/Model/Agents/`, `Sources/MCUI/Model/AppModel+Agents.swift`.

`AgentLifecycle` (`Sources/MCHost/Lifecycle/AgentLifecycle.swift`) bundles these parts. `HostEngine` runs without it in tests. Lifecycle requests are then refused.

Restart, model, effort and update act on a session through its driver (`AgentSession`), not by typing into a pane. Sign-in still runs in a tmux window (below).

## Agents

`AgentKind` is `claude` or `codex`. Claude Code is required. Codex is optional: `HostConfig.codexPath` is filled in once a `codex` executable exists.

Both run on the user's own login. The host sets no API key for a session, and it removes variables that look like credentials from a session's environment (`TmuxController.isLeakedVariable`).

## Inventory

`AgentInventory` (`Sources/MCHost/Lifecycle/AgentInventory.swift`) finds the CLIs and asks them, read-only, for their version, sign-in state and, for Codex, models.

- It looks in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`, then on the login shell's `PATH`.
- Every call goes through `ProcessRunning`, which bounds its time and output. Every answer is checked before use.
- The result is cached until the next refresh.

Clients get `ServerMessage.agentInventory([AgentStatus])` on subscribe, on `listAgents` and when it changes. `AgentStatus` carries `installed`, `usable`, `unusableReason`, `path`, `version`, `loggedIn`, `loginExpiresAt`, `updateAvailable`, `latestVersion`, `models`, `defaultModel`, `defaultEffort` and `isDefault`. It never carries an account's email, organisation or tokens.

**The Codex version gate** (spec §4.3, R10). Octopod supports one Codex minor, `CodexVersionGate.supported` (`0.172`). `AgentInventory.unsupportedCodex` checks the version `codex --version` reported. Another minor sets `AgentProbe.unusableReason` to "Octopod supports Codex 0.172; this Mac has 0.180.0": `usable` is false, and `HostEngine.launchChoice` refuses to start or resume a Codex session with that text. The driver checks `initialize`'s `userAgent` again for every process.

## Models and efforts

`ModelCatalog` (`Sources/MCHost/Lifecycle/ModelCatalog.swift`) holds the models and efforts an agent accepts. Everything the host passes to a CLI as a model or effort is checked against it first.

- `ModelCatalog.validate` returns a `LaunchChoice`. `nil` means the agent's default.
- Codex's models come from `codex debug models` (`CodexModelList`).
- `HostEngine.launchChoice` uses the client's choice or, when it sent none, the host's defaults (`HostConfig.claudeDefaults`, `codexDefaults`). Defaults that no longer validate are dropped.
- A session whose agent listed models in its catalog (`SessionCatalog.models`) is checked against that list instead (`HostEngine.sessionCatalog(of:)`, `ModelCatalog.listed`). Each listed id and effort is checked again with `LaunchRecord.isSafeOption`.
- The drivers turn a choice into their own launch values (`ClaudeLaunch`, `CodexLaunch`).

Model and effort travel as launch arguments or protocol requests of that one session. They are never set through environment variables or by editing the user's own settings.

## Per-session lifecycle state

`SessionLifecycleState` is sent as `ServerMessage.sessionLifecycle` on subscribe and whenever it changes: `sessionId`, `needsLogin`, `model`, `effort`, `restartAvailable`, `busy`.

The store keeps how each session was launched in the session's own row of `sessions` (`Store+Launch.swift`, `LaunchRecord.swift`): conversation id, model, effort, the CLI version its agent reported at its last handshake, and working directory. See [store.md](store.md#the-host-only-columns-of-sessions).

## Restart, model change and resume

`Sources/MCHost/Lifecycle/HostEngine+Relaunch.swift`.

| Request | What happens |
|---|---|
| `restartSession(sessionId:)` | Only between turns (`isSettled`, else "session is busy"). The engine stops the session's agent (`stopAgent`) and starts it again on its own conversation (`ensureRunning`, which resumes it). An installed update applies |
| `setSessionModel(sessionId:model:effort:)` | Checked against the session's models (above). A live agent is told at once with `AgentSession.apply(.model)` and `apply(.effort)`, also while a turn runs. The stored choice (`SessionLaunch`) is what every later launch repeats. A session without a live agent only stores it |
| `resumeConversation(projectPath:agent:conversationId:…)` | Starts a new session that continues a saved conversation |
| `listConversations(projectPath:)` | Answered with `conversations(projectPath:items:)` |

A session open in a terminal refuses all of these with "this conversation is open in a terminal". A failure of the agent is answered with `AgentFailure.message`.

### Saved conversations

`ConversationIndex` (`Sources/MCHost/Lifecycle/ConversationIndex.swift`) lists a project's saved conversations for "Resume".

- Claude: `~/.claude/projects/<dir>/<uuid>.jsonl`. Codex: `~/.codex/sessions/Y/M/D/rollout-…-<uuid>.jsonl`.
- Only metadata and the first prompt are read, from the first 256 KiB of each file. The prompt is cut to 200 characters.
- At most 20 conversations are listed.
- Nothing is followed through a symlink.

## Signing an agent in

`Sources/MCHost/Lifecycle/HostEngine+Login.swift`, `LoginCoordinator.swift`, `LoginScreen.swift`.

1. `beginLogin(agent:)` starts the agent's sign-in command (`claude auth login` or `codex login --device-auth`) in a hidden window of a private tmux server, `mission-control-login`.
2. `LoginScreen` reads the link, and Codex's code, from that window. Only an `https` link on the agent's own sign-in hosts is passed on.
3. Every client gets `loginPrompt(agent:url:userCode:expiresAt:)`.
4. For Claude, the user pastes the code the page shows. `submitLoginCode(agent:code:)` types it into the window.
5. The host watches the window and sends `loginCompleted` or `loginFailed`.

`cancelLogin` ends it. There is one sign-in per agent for the whole host. Running sessions of the same account pick the new sign-in up themselves.

The host notices that a sign-in is needed when a session's agent says so (`AgentNotice.authRequired`): every session of that agent is flagged `needsLogin` (`HostEngine+DriveEvents`). The inventory tick probes the CLIs; it no longer reads any screen.

## Updating an agent

`Sources/MCHost/Lifecycle/HostEngine+Update.swift`. `updateAgent(agent:)` reports progress as `agentUpdate(agent:phase:message:)`.

- **Claude** installs updates itself in the background and keeps the versions running sessions use. "Update" restarts each session whose live agent runs an older build and is between turns. The others say they can restart later; a session without a live agent starts on the installed build when it is next used.
- **Codex:** `codex update` replaces the binary every Codex session runs. So it runs only while every Codex session is between turns. Then each live Codex agent is restarted ("Codex 0.172.4; restarted 1 running session(s).").

The update runner has a 10-minute deadline (`HostRuntime`'s `updateRunner`).

## Client side

- `AgentStore` (`Sources/MCUI/Model/Agents/AgentStore.swift`) holds the inventory and lifecycle state.
- `LoginFlow` (`Sources/MCUI/Model/Agents/LoginFlow.swift`) drives the sign-in sheet.
- `SessionDefaults` holds what New Session preselects.
