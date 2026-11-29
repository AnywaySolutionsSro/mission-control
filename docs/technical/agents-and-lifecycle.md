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

`Sources/MCHost/Lifecycle/HostEngine+Login.swift`, `LoginCoordinator.swift`. Nothing is typed into a window and no screen is read (spec §9.3, R14).

**Codex** (`beginLogin(agent: .codex)`):

1. The host starts a short-lived `codex app-server` through the engine's `AgentRuntime.makeTransport`: the probed executable, `CodexLaunch.arguments`, the sessions' scrubbed environment without `CodexLaunch.forbiddenEnvironment` and with `BROWSER=/usr/bin/true`, in the home folder. `LoginCoordinator.keep(codex:)` holds the transport; a newer sign-in or a cancel stops it.
2. `CodexLogin.start` runs `initialize`, `initialized` and `account/login/start` (`type: chatgpt`) and returns the `https` address.
3. Every client gets `loginPrompt(agent: .codex, url:, userCode: nil, expiresAt:)`, with `expiresAt` 600 s ahead (`CodexLogin.defaultLoginTimeout`).
4. `account/login/completed` for this login id ends it: `loginCompleted`, or `loginFailed` with "The sign-in did not complete." A start that fails sends "The sign-in could not start."

**Claude** (`beginLogin(agent: .claude)`):

1. `LoginCoordinator.openWindow` starts `[claudePath, "auth", "login"]` (`HostEngine.claudeLoginCommand`, never `--console`) in the window `login-claude` of the private tmux server `mission-control-login`, with `BROWSER=/usr/bin/true`. No `loginPrompt` is sent: the user signs in in that window.
2. The host looks every `LifecycleTiming.loginPoll`: whether the window is still listed (`tmux list`), and every 5th look (`claudeLoginProbeEvery`), or once the window is gone, the inventory's `claude auth status`.
3. It sends `loginCompleted` when the probe turns signed-in (when it already read signed-in at the start, only once the window has gone), and `loginFailed` when the window ends signed out or after `loginPolls` looks.

`submitLoginCode` is refused for both agents ("this agent takes no code"). `cancelLogin` kills Claude's window or stops Codex's process, and sends `loginFailed` with "Sign-in cancelled.". There is one sign-in per agent for the whole host; each is numbered (`LifecycleRuntime.loginGenerations`), and the watcher of a replaced or cancelled one ends without a message. Running sessions of the same account pick the new sign-in up themselves.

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
