# Agents and session lifecycle

The host manages the agent CLIs as well as the sessions: which are installed, whether they are signed in, which models they accept, and how a session is restarted, resumed or switched to another model.

- Host code: `Sources/MCHost/Lifecycle/`.
- Protocol types: `Sources/MCProtocol/Lifecycle.swift`.
- Client code: `Sources/MCUI/Model/Agents/`, `Sources/MCUI/Model/AppModel+Agents.swift`.

`AgentLifecycle` (`Sources/MCHost/Lifecycle/AgentLifecycle.swift`) bundles these parts. `HostEngine` runs without it in tests. Lifecycle requests are then refused.

> The commands in this area are typed into a tmux pane. That path belongs to the engine that is being replaced. See [session-engine-tmux.md](session-engine-tmux.md).

## Agents

`AgentKind` is `claude` or `codex`. Claude Code is required. Codex is optional: `HostConfig.codexPath` is filled in once a `codex` executable exists.

Both run on the user's own login. The host sets no API key for a session, and it removes variables that look like credentials from a session's environment (`TmuxController.isLeakedVariable`).

## Inventory

`AgentInventory` (`Sources/MCHost/Lifecycle/AgentInventory.swift`) finds the CLIs and asks them, read-only, for their version, sign-in state and, for Codex, models.

- It looks in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`, then on the login shell's `PATH`.
- Every call goes through `ProcessRunning`, which bounds its time and output. Every answer is checked before use.
- The result is cached until the next refresh.

Clients get `ServerMessage.agentInventory([AgentStatus])` on subscribe, on `listAgents` and when it changes. `AgentStatus` carries `installed`, `usable`, `path`, `version`, `loggedIn`, `loginExpiresAt`, `updateAvailable`, `latestVersion`, `models`, `defaultModel`, `defaultEffort` and `isDefault`. It never carries an account's email, organisation or tokens.

## Models and efforts

`ModelCatalog` (`Sources/MCHost/Lifecycle/ModelCatalog.swift`) holds the models and efforts an agent accepts. Everything the host passes to a CLI as a model or effort is checked against it first.

- `ModelCatalog.validate` returns a `LaunchChoice`. `nil` means the agent's default.
- Codex's models come from `codex debug models` (`CodexModelList`).
- `HostEngine.launchChoice` uses the client's choice or, when it sent none, the host's defaults (`HostConfig.claudeDefaults`, `codexDefaults`). Defaults that no longer validate are dropped.
- `LaunchFlags` (`Sources/MCHost/Lifecycle/LaunchFlags.swift`) turns a choice into flags: `--model` and `--effort` for Claude, `-m` and `-c model_reasoning_effort="…"` for Codex.

Model and effort always travel as flags of that one process. They are never set through environment variables or by editing the user's own settings.

## Per-session lifecycle state

`SessionLifecycleState` is sent as `ServerMessage.sessionLifecycle` on subscribe and whenever it changes: `sessionId`, `needsLogin`, `model`, `effort`, `restartAvailable`, `busy`.

The store keeps how each session was launched in the session's own row of `sessions` (`Store+Launch.swift`, `LaunchRecord.swift`): conversation id, model, effort, the CLI version its agent reported at its last handshake, and working directory. See [store.md](store.md#the-host-only-columns-of-sessions).

## Restart, model change and resume

`Sources/MCHost/Lifecycle/HostEngine+Relaunch.swift`. All of these act only on an idle session: no turn running and nothing in progress.

| Request | What happens |
|---|---|
| `restartSession(sessionId:)` | Claude: `/restart` is typed and Claude re-execs itself. Codex: the agent is asked to quit, then the pane runs `codex resume <thread>` with every launch flag again |
| `setSessionModel(sessionId:model:effort:)` | Codex: `/model <slug> --reasoning=<level>`. Claude: a new model needs a restart with `--model`; a new effort goes through the effort slider (`ClaudeEffortSlider`), else a restart with `--effort` |
| `resumeConversation(projectPath:agent:conversationId:…)` | Starts a new session that continues a saved conversation |
| `listConversations(projectPath:)` | Answered with `conversations(projectPath:items:)` |

Typing `/model` in Claude, or `/effort <level>`, would save the value as the user's default. The host never types those forms.

Every command is typed only into a pane that shows the agent's prompt right then (`IdlePrompt`). On any other screen the Enter would answer whatever dialog is there.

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

The host notices that a sign-in is needed in two ways: a `StopFailure` hook with a sign-in error, and a scan of the bottom of each session's screen on the inventory tick.

## Updating an agent

`Sources/MCHost/Lifecycle/HostEngine+Update.swift`. `updateAgent(agent:)` reports progress as `agentUpdate(agent:phase:message:)`.

- **Claude** installs updates itself in the background and keeps the versions running sessions use. "Update" restarts the idle sessions that run an older build.
- **Codex:** `codex update` also updates the shared app-server daemon, which may interrupt running work. So it runs only while every Codex session is idle. Then they resume.

The update runner has a 10-minute deadline (`HostRuntime`'s `updateRunner`).

## Client side

- `AgentStore` (`Sources/MCUI/Model/Agents/AgentStore.swift`) holds the inventory and lifecycle state.
- `LoginFlow` (`Sources/MCUI/Model/Agents/LoginFlow.swift`) drives the sign-in sheet.
- `SessionDefaults` holds what New Session preselects.
