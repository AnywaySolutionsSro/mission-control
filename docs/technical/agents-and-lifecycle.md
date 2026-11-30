# Agents and session lifecycle

The host manages the agent CLIs as well as the sessions: which are installed, whether they are signed in, which models they accept, and how a session is restarted, resumed or switched to another model.

- Host code: `Sources/MCHost/Lifecycle/`.
- Protocol types: `Sources/MCProtocol/Lifecycle.swift`.
- Client code: `Sources/MCUI/Model/Agents/`, `Sources/MCUI/Model/AppModel+Agents.swift`.

`AgentLifecycle` (`Sources/MCHost/Lifecycle/AgentLifecycle.swift`) bundles these parts. `HostEngine` runs without it in tests. Lifecycle requests are then refused.

Restart, model, effort and update act on a session through its driver (`AgentSession`), not by typing into a pane. Sign-in still runs in a tmux window (below).

## Agents

`AgentKind` is `claude` or `codex`. Claude Code is required. Codex is optional: `HostConfig.codexPath` is filled in once a `codex` executable exists.

Both run on the user's own login. The host sets no API key for a session, and it removes variables that look like credentials from a session's environment (`AgentEnvironment.scrubbed`, `Sources/MCHost/Drive/Transport/AgentEnvironment.swift`). `TmuxController.isLeakedVariable` does the same for terminal windows only.

## Inventory

`AgentInventory` (`Sources/MCHost/Lifecycle/AgentInventory.swift`) finds the CLIs and asks them, read-only, for their version, sign-in state and, for Codex, models.

- An agent the config names (`claudePath`, and `codexPath` when it names one; `AgentLifecycle.standard(claudePath:codexPath:…)`, from `HostRuntime`) is probed at that path only (`AgentInventory.locate`). A configured path that is not absolute or not executable reads as not installed: the inventory never shows another copy than the one a session launches.
- Only for an agent the config names none for (Codex without `codexPath`) does it look in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`, then on the login shell's `PATH`. A Codex launch without `codexPath` uses what this search found (`HostEngine.launchSpec`).
- Every call goes through `ProcessRunning`, which bounds its time and output. Every answer is checked before use.
- The probes, sign-ins and updates run in the environment the agents get (`AgentEnvironment.scrubbed`, given to the app's `SystemProcessRunner(environment:)` in `Sources/Octopod/OctopodApp.swift`; tmux shares that runner). So an API key exported where the app was started never makes a probe report "signed in" while the scrubbed sessions are signed out.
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

`SessionLifecycleState` is sent as `ServerMessage.sessionLifecycle` on subscribe and whenever it changes: `sessionId`, `needsLogin`, `model`, `effort`, `restartAvailable`, `busy`, `paused` (a `SessionPause`, `diskFull` or `unknown`, while the session's broker cannot keep its record; absent from an older host, and an unknown value decodes as `unknown`), and `crashed` (its agent crashed and none has run since; false when an older host does not send it).

The store keeps how each session was launched in the session's own row of `sessions` (`Store+Launch.swift`, `LaunchRecord.swift`): conversation id, model, effort, the CLI version its agent reported at its last handshake, and working directory. See [store.md](store.md#the-host-only-columns-of-sessions).

## Restart, model change and resume

`Sources/MCHost/Lifecycle/HostEngine+Relaunch.swift`.

| Request | What happens |
|---|---|
| `restartSession(sessionId:)` | Only between turns (`isSettled`, else "session is busy"). The engine stops the session's agent (`stopAgent`) and starts it again on its own conversation (`ensureRunning`, which resumes it). An installed update applies |
| `setSessionModel(sessionId:model:effort:)` | Checked against the session's models (above). A live agent is told at once with `AgentSession.apply(.model)` and `apply(.effort)`, also while a turn runs. Each part is stored once the agent took it (a model taken and an effort refused store the model only, and answer the failure). Only `launch_model` and `effort` are written, after the waits (`Store.saveLaunchChoice`): a conversation stored meanwhile stays. The stored choice (`SessionLaunch`) is what every later launch repeats. A session without a live agent only stores it |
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

`Sources/MCHost/Lifecycle/HostEngine+Login.swift`, `LoginCoordinator.swift`; on the client `Sources/MCUI/Model/Agents/LoginFlow.swift`, `AgentStore.swift`, `AppModel+Agents.swift`, `Sources/MCUI/Model/SignIn/SignInModel+Login.swift` and `Sources/MCUI/Views/SignInSheet.swift`. Nothing is typed into a window and no screen is read (spec §9.3, R14).

**Codex** (`beginLogin(agent: .codex)`):

1. The host starts a short-lived `codex app-server` through the engine's `AgentRuntime.makeTransport`: the probed executable, `CodexLaunch.arguments`, the sessions' environment scrubbed by `AgentEnvironment.scrubbed` and without `CodexLaunch.forbiddenEnvironment` (no `OPENAI_API_KEY`, `CODEX_API_KEY`, `CODEX_HOME` or `ANTHROPIC_*`), with `BROWSER=/usr/bin/true`, in the home folder. `LoginCoordinator.keep(codex:)` holds the transport; a newer sign-in or a cancel stops it.
2. `CodexLogin.start` runs `initialize`, `initialized` and `account/login/start` (`type: chatgpt`) and returns the `https` address.
3. The address must be an `https` page on `HostEngine.codexLoginHosts` (`auth.openai.com`) with no user, password or port (`isCodexLoginPage`). Any other ends the sign-in with "Codex gave a sign-in page that is not OpenAI's, so it was not shown." and stops Codex.
4. Every client gets `loginPrompt(agent: .codex, url:, userCode: nil, expiresAt:)`, with `expiresAt` 600 s ahead (`CodexLogin.defaultLoginTimeout`).
5. `account/login/completed` for this login id ends it: `loginCompleted`, or `loginFailed` with "The sign-in did not complete." A start that fails sends "The sign-in could not start."

The client shows the page (`LoginFlow.Phase.prompt`); no code field. A `userCode` (sent only by a host from before structured sessions, which runs `codex login --device-auth`) is kept after `LoginPrompt.cleanCode` and shown with Copy (`SignInDeviceCode`). **Open in browser** runs `SignInModel.openLogin`: on a client it first forwards the page's `redirect_uri` port (`SignInLinks.callback`) with the same forwarder as a session's sign-in links, under the owner `login-codex` and with `exactLocalPort`, then opens the page. A forward that fails is shown with `SignInModel.describeLogin` and nothing opens. The forward ends when the sheet closes or a new sign-in starts (`AppModel.endLoginForward`). With the app's own key the forward goes through `mc-relay`'s `authorizeForward`. `PortWatcher.authorize` allows it while the sign-in is under way, for exactly the callback port of the page the host received, and only when the sign-in's own app-server listens on it (`LoginCallback`, `HostEngine.loginCallbacks`, `scanRoots`); see [security.md](security.md).

**Claude** (`openSignInTerminal(agent: .claude, proof:)`, sent only to a host that announces `HostFeature.signInTerminal`):

0. From a laptop, the request needs a presence proof for `PresenceStatement.signIn(agent: .claude)` (`HostEngine.refuseSignIn`, through `PresenceGate`), and so does the older `beginLogin(agent: .claude, proof:)`: either opens a terminal that types into the Studio's own sign-in. The client signs it with `sendProven` (reason "open Claude sign-in on the Studio"); a declined prompt sends nothing and offers the button again (`AgentStore.markTerminalReady`). Codex's `beginLogin` needs no proof.

1. `handleOpenSignInTerminal` calls `HostEngine.openSignInTerminal(_:)` (`Sources/MCHost/Engine/HostEngine+Handoff.swift`), which starts `claude auth login` (`TerminalHandoff.signInCommand`, never `--console`) in the window `login-claude` on the sessions' tmux server, or keeps the one already there. It answers `signInTerminal(agent: .claude, window: "login-claude")`. A `beginLogin(agent: .claude)` from an older client opens the same window and answers nothing. A window that cannot be opened sends `loginFailed` with "The sign-in terminal could not be opened on the Studio."
2. The host looks every `LifecycleTiming.loginPoll`: whether the window is still there (`signInTerminalIsOpen`), and every 5th look (`claudeLoginProbeEvery`), or once the window is gone, Claude's `claude auth status` alone (`AgentInventory.refreshClaudeAuth`).
3. It sends `loginCompleted` when the probe turns signed-in (when it already read signed-in at the start, only once the window has gone), and `loginFailed` when the window ends signed out or after `loginPolls` looks. Either way it closes the window (`closeSignInTerminal`).

The client starts Claude's flow at `LoginFlow.TerminalStep.ready` and sends nothing until **Open sign-in in terminal**. It attaches only to a window named `LoginFlow.windowName(agent)`; any other name fails the sign-in. The sheet shows it in a `TerminalPane`: on the Studio a local `tmux attach`, on a laptop through `mc-relay`.

The terminal engine's `submitLoginCode` is refused with "not available" (code `unavailable`), whatever the agent. `cancelLogin` closes Claude's window or stops Codex's process, and sends `loginFailed` with "Sign-in cancelled.". There is one sign-in per agent for the whole host; each is numbered (`LifecycleRuntime.loginGenerations`), and the watcher of a replaced or cancelled one ends without a message. Running sessions of the same account pick the new sign-in up themselves.

The host notices that a sign-in is needed when a session's agent says so (`AgentNotice.authRequired`): every session of that agent is flagged `needsLogin` (`HostEngine+DriveEvents`), and the inventory records the agent as signed out. The inventory tick probes the CLIs; it no longer reads any screen. A handshake or a completed turn marks the agent signed in again. A probe that was under way when a newer state was told keeps the told state (`AgentInventory.settled`). A probe that then finds the agent signed in clears the flag of every session of that agent, and the agents that run carry on without a restart.

## Updating an agent

`Sources/MCHost/Lifecycle/HostEngine+Update.swift`. `updateAgent(agent:facts:)` reports progress as `agentUpdate(agent:phase:message:)`.

- **From a suggestion card** (`facts` set to the item's facts, for example `0.172.1->0.172.3`): the host first reads the inventory again and goes on only if it still offers exactly that update, inside the supported Codex minor (`AgentCliCheck`). Otherwise it sends `phase: .failed` with "The update on offer changed since the suggestion was made; look at it again before updating." (`HostEngine.staleSuggestion`) and runs nothing. Settings sends no facts. See [Checks: agent CLIs and environment](supervisor.md#checks-agent-clis-and-environment). `codex update` takes no version, so it installs whatever Codex's server offers: if a newer release ships after `~/.codex/version.json` was last refreshed, the click can install it, and the next hourly check then shows the "not supported" warning.

- **Claude** installs updates itself in the background and keeps the versions running sessions use. "Update" restarts each session whose live agent runs an older build and is between turns. The others say they can restart later; a session without a live agent starts on the installed build when it is next used.
- **Codex:** `codex update` replaces the binary every Codex session runs. So it runs only while every Codex session is between turns. Then each live Codex agent is restarted ("Codex 0.172.4; restarted 1 running session(s).").

The update runner has a 10-minute deadline (`HostRuntime`'s `updateRunner`).

## Client side

- `AgentStore` (`Sources/MCUI/Model/Agents/AgentStore.swift`) holds the inventory and lifecycle state.
- `LoginFlow` (`Sources/MCUI/Model/Agents/LoginFlow.swift`) drives the sign-in sheet.
- `SessionDefaults` holds what New Session preselects.
