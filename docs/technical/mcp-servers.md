# MCP servers

How Octopod lists, adds, edits, removes and signs in to the agents' MCP servers. What the
user sees is in the manual's [MCP servers](../manual/mcp-servers.md) page.

## The rule

Octopod changes an MCP server only through the agent's own CLI, and only after the user
clicked Run on the exact commands:

- `claude mcp list|get|add-json|remove` and `codex mcp list|get|add|remove`;
- signing in is the session's own request: Claude's `mcp_authenticate` control request, or
  Codex's `mcpServer/oauth/login`.

It never writes `~/.claude.json`, `.mcp.json` or `~/.codex/config.toml` itself.

Turning a server off in Octopod ([Use in Octopod](#use-in-octopod)) writes no agent file
either: the set is Octopod's own setting, and each Claude session turns the servers off with
its own `mcp_toggle` control request. Whether Claude Code itself then remembers the choice
per project (as interactive `/mcp` may, in `~/.claude.json`) is not confirmed: no fixture or
note shows it either way (live check 5.16).

## Protocol

`Sources/MCProtocol/McpConfig.swift`, `Sources/MCProtocol/McpValidation.swift`.

| Message | Answer | Notes |
|---|---|---|
| `ClientMessage.listMcpServers(agent:projectPath:)` | `ServerMessage.mcpServers(McpServerList)` | `projectPath` nil is the user's own servers |
| `previewMcpChange(agent:projectPath:change:)` | `mcpChangePreview(McpChangePreview)` | Nothing runs |
| `confirmMcpChange(token:proof:)` | `mcpChangeResult(McpChangeResult)`, then `mcpServers` | Runs the preview's commands once |
| `discardMcpChange(token:)` | nothing | The user left the confirmation: the host forgets the preview and its secrets |

- A client sends them only to a host that announces `HostFeature.mcpServers`
  (`ClientMessage.requiredFeature`).
- `McpChange` is `add(McpServerSpec)`, `replace(name:scope:with:)` or `remove(name:scope:)`.
- `McpServerSpec` has a name, a scope (`local`, `project`, `user`), a transport (`stdio`,
  `http`, `sse`), a program with arguments (an array, never a shell line), environment
  variables, an address and headers, and for Codex's address servers `bearerTokenEnvVar`,
  the name of the variable Codex reads its token from.
- `McpSetting.value` nil is an edit that keeps the server's current value.
- `McpServerEntry` carries only the names of variables and headers, never their values.
  `signInSession` names a live session that lists the server: where Sign in runs.
  `argsFromText` says its arguments were read back from text that joins them with spaces
  (`claude mcp get`); `isCut` says the program, an argument or the address was cut or
  cleaned when read. `canEdit` is false for a cut server.
- `McpChangePreview` masks every value. Its initializer and its decoder both mask
  `change`, so a preview never carries a secret back.
- `McpValidation.problem(with:agent:keeping:userOnly:)` is the one set of rules. The client checks
  it to show the problem in the form; the host checks it again. Names are 1–64 bytes of the
  CLI's own characters (Claude: letters, digits, `-`, `_`; Codex also `:@/.`), never
  starting with `-`. Programs and arguments have no control or format characters.
  Addresses are `http` or `https`, printable ASCII, no user or password, at most 2 048
  bytes. Values are at most 8 192 bytes without line breaks. Codex takes no headers, no SSE
  and no scope but `user`. Headers go only to an `https` address or to this Mac's loopback
  (`localhost`, `127.0.0.1`, `::1`). A bearer variable is an environment variable's name,
  for a Codex `http` server only. `userOnly` (no project named) allows only the `user`
  scope, for a new server and for the one an edit or removal names.
- `CommandOutput.signInPage(url:callbackPort:)` is Claude's sign-in page and the port of the
  Studio its CLI waits on (see [Signing in](#signing-in)).

## Host

`Sources/MCHost/Mcp/` and `Sources/MCHost/Engine/HostEngine+Mcp.swift`.

### Where the CLI runs

`HostEngine.mcpCli(_:_:)`:

- the program is `config.claudePath`, or `config.codexPath` (else the inventory's Codex);
- the folder is the project, which must be one the scan lists, matched exactly; for the
  user's own servers it is `HostPaths.mcpDir`, an empty 0700 folder of the host's, so no
  project's servers are listed with them;
- the environment is the agents' (`AgentEnvironment.scrubbed`). It drops `CLAUDECODE` and
  the other `CLAUDE*` names but `CLAUDE_CONFIG_DIR`, which also keeps
  `claude mcp add-json -` from refusing its input as "inside a Claude Code session".

Every run goes through `HookProcessRunning` (`SpawnedHookProcess` in the app): an
argument array, the call's environment only, a time limit (60 s to read, 30 s to change)
after which the whole process group is killed, and 256 KiB of output.

### Listing

`HostEngine.listMcpServers(_:_:force:)` answers from the last read of that agent and
project for 30 s (`mcpListFresh`); an ask while a read runs waits for it, and the list sent
after a change always reads again (`McpListCache`). The cache keeps the entries a client
gets (names only, issues masked), never a value a read saw.

`McpConfigService.list(_:)`:

- **Claude.** `claude mcp list` gives each server's name, kind and state. Then
  `claude mcp get <name>` gives its scope, program, arguments, address, variables and
  headers. At most 4 `get` run at once: each starts the server to check it. A server
  awaiting approval (`⏸`) is in the project's `.mcp.json`, which `get` does not show; it is
  listed as `project`.
- **Codex.** `codex mcp list --json`. Codex does not connect to list: a server is
  `needsAuth` when `auth_status` is `not_logged_in`, `disabled` when it is off, and
  otherwise `unknown` ("Not checked") until a session reports it.
- For the user's own list only `user`-scope servers are kept.
- `withLiveState` then lays over what a live session of that agent last reported
  (`compose.mcp`): the state, the tool count and `signInSession`. A session open in a
  terminal is not used.

`McpListReader` reads the output. It is untrusted:

- it is cut to 256 KiB before it is read; at most 128 servers and 64 settings each;
- a line or member of another shape is skipped;
- shown text goes through `TextSanitizer` and is cut; a program, argument or address that
  this changed marks the server `isCut`, and so do more than 64 arguments;
- `claude mcp get` is read strictly: its fields come first, and one after the first section
  (`OAuth`, `Timeout`) is not read; a field, a section or a setting said twice makes the
  whole output unreadable;
- an issue is shown with every value of the server's variables and headers masked
  (`McpMask`);
- a name the CLI would not take back (a claude.ai connector, `claude.ai Example`) is
  cleaned for display and gets scope `unknown`: nothing ever runs with it;
- status marks: `✓` connected, `! Needs authentication` needs sign-in, `⏸` pending, `⊘`
  disabled, `✘`, other `!` and `-` failed, anything else unknown.

`McpServerDetails` holds the values of variables and headers on the host only, for an
edit that keeps them. `entry` drops them.

### Commands

`McpCommandBuilder`:

| Change | Claude | Codex |
|---|---|---|
| add | `claude mcp add-json -s <scope> <name> -`, the server as JSON on stdin | `codex mcp add <name> [--env NAME=VALUE]… -- <program> <args>…` or `codex mcp add <name> --url <address>` |
| remove | `claude mcp remove -s <scope> <name>` | `codex mcp remove <name>` |
| edit, same name and scope | remove, then add | add (Codex's add replaces) |
| edit, new name or scope | add, then remove | add, then remove |

- Claude gets the JSON on stdin so that no value is in the process list, and so its
  variadic `-e` and `-H` options cannot take the name as a value.
- Codex has no input form: a program server's values are arguments, visible to other
  processes of the same user while `codex mcp add` runs. The form and the confirmation say
  so. An address server's token stays in the user's environment: Octopod passes only the
  variable's name (`--bearer-token-env-var NAME`). Octopod does not write Codex's config
  through its app-server.
- `McpInvocation.shown` and `shownInput` are the same with every setting as `•••`, kept
  ones (no value yet) included, so what is shown names every setting that runs and the
  presence proof binds them.

### Previews and confirmation

- `previewMcpChange` checks the change (`HostEngine.mcpProblem`), resolves the CLI and
  holds the change under a new token for 5 minutes (`McpConfigService.preview`). At most
  16 are held; the oldest gives way.
- `discardMcpChange` forgets a preview the user left; the engine's maintenance purges
  expired ones (`purgeExpired`).
- `confirmMcpChange` takes the token once (`redeem`). The change then waits for every
  earlier change of its agent (`McpConfigService.serialized`): two changes never run their
  steps at once, although the engine handles other requests meanwhile.
- It checks the change, the project and the CLI again. An edit reads the server with `get`
  at that moment, in the scope the edit names (`currentServer`), and does not run when:
  - the server cannot be read there ("The server could not be read just now…");
  - it was cut when read (`isCut`, "Octopod can't write this server back as it is…");
  - a kept value is missing, or looks masked or cut (`•`, `…`, `*****`): "The current value
    of X could not be read. Enter it again."
- `McpConfigService.apply` runs the steps in order and stops at the first that fails,
  including a step that never started or timed out. When an edit removed the server and
  adding it again failed, it puts the server back from what `get` showed
  (`McpServerDetails.restoreSpec`, nil for a server Octopod does not write, one cut when read,
  or one with a value that looks masked or cut) and says which happened:
  - "Adding web again failed (…). The old server was put back as the agent showed it."
    (plus "Check its arguments" when they were read back from text);
  - "Removed web; adding it again failed (…): enter its values again." (plus "Putting the
    old server back failed too." when that was tried).
  An add that did not finish (no answer, or the time limit) may have run, so nothing is put
  back: "Removed web; the new server may not have been added (the agent's CLI did not
  finish). Read the list again; if it is missing, enter its values again." An add that
  worked before a failed removal says "Added X, but removing the old server failed: …".
- What the CLI said is masked first (`McpMask`: every value and its JSON-escaped form,
  longest first; values of one or two characters are left), then cleaned and cut to 300
  characters.
- The log names the agent, the step and the exit status, never an argument, input or output.

### Presence

From a laptop `confirmMcpChange` needs a proof of `PresenceStatement.mcpChange(preview)`:
the token and a hash of the agent, project, folder, input and command lines as shown
(`HostEngine+Presence`). The host builds it from the preview it holds; a token it does not
hold signs as nothing a proof can match. See [presence-and-phone.md](presence-and-phone.md).

### Signing in

- **Claude.** `SessionCommand.mcpLogin` sends `mcp_authenticate {serverName}`
  (`ClaudeOutbound.mcpAuthenticate`). `ClaudeReplies.signIn` reads the answer:
  `requiresUserAction: false` is "already signed in" and answers with the servers as they
  are (`mcp_status`). Otherwise `authUrl` is handed on as
  `CommandOutput.signInPage(url:callbackPort:)` only when it is a plain `https` address and,
  when the CLI expects a callback, its loopback `redirect_uri` names exactly the
  `callbackPort` the CLI waits on. A page that would send the browser to another port of the
  Studio (another session's, say), or a loopback return while no callback is expected, is
  refused. The CLI listens on that port and connects the server itself when the callback
  comes. The headless CLI also has
  `mcp_oauth_callback_url` and `mcp_clear_auth`; Octopod sends neither.
- **Codex.** `mcpServer/oauth/login` (see [codex-app-server.md](codex-app-server.md)).
- Either way the session must be running; `mcpLogin` needs presence from a laptop
  (`ClaudeParity.needsPresence`, `CodexParity.needsPresence`).
- After a page went out, `HostEngine.watchMcpSignIn` asks the session for its servers
  every 3 s for up to 10 minutes, until the server no longer needs a sign-in. Each answer
  reaches every client in the session's catalog (`mcpArrived`). One watch runs per session
  and server (`mcpWatches`).

## Client

`Sources/MCUI/Model/Mcp/`, `Sources/MCUI/Model/AppModel+Mcp.swift`,
`Sources/MCUI/Views/Mcp/`.

- `McpServersModel` holds the sheet (`McpSheet`: agent and project), the lists, the phase
  (`list`, `form`, `confirm`, `running`) and the last notice. Save and Remove only ask for
  a preview; `confirm()` sends the token through `AppModel.sendProven` (Touch ID from a
  laptop; a declined prompt goes back to the confirmation).
- A running change whose result can't come back goes to the list with
  `McpServersModel.unansweredNotice` ("The Studio didn’t answer. The change may or may not
  have been made: press Refresh to read the list again."). That happens on a dropped link
  (`AppModel.apply(_ state:)` calls `mcp.linkLost()`, which also stops every list loading),
  on a `confirmMcpChange` that could not be written (`AppModel.sendFailed`), and on Cancel
  or Escape while running: `cancel()` then sends `discardMcpChange`, so a Run still waiting
  for Touch ID is refused by the host.
- `McpServerDraft` is the form. An edit starts with the server's variables and headers by
  name, each `keeps` until the user types a value. Arguments read back from text
  (`argsFromText`) are flagged (`argsNeedCheck`): Show the command stays off until the user
  changes them or presses **They are right** (`confirmArgs`). A cut server has no Edit. The
  user's own sheet offers only the `user` scope. A Codex address server has a token
  variable field.
- The confirmation shows each command and the input in full, or, when cleaning or the
  8 000-character cap would change any of it, says so and keeps Run off
  (`McpChangeConfirmView.shown`). An edit shows the server before and after. A Codex program
  server with variables says they travel on the command line. Cancel there sends
  `discardMcpChange`, and so does closing the sheet on a confirmation.
- `AppModel.openMcpServers(projectPath:agent:)` opens it from the project page's header,
  Settings › Agents (each agent's **MCP servers…**, the user's own) and the session's MCP
  panel (**Manage servers…**). `mcpServersUnavailable` says why it can't: offline, or a
  Studio without `HostFeature.mcpServers`.
- `AppModel.signInMcpServer` sends `mcpLogin` to the entry's `signInSession`. The page that
  comes is shown with its host and opens only when the user clicks **Open in browser**
  (`openMcpPage`, `SignInModel.openMcpPage`). `McpSignIn.forwardPort` is the one port a
  laptop forwards first, as one of the session's ports: Claude's `callbackPort`, after
  `McpSignIn.claudePage` checked that the page's `redirect_uri` names it (else the page is
  unreadable), or the loopback port of Codex's page (`codexPage`). `McpSignIn.opening` says
  how it went; **Open again** retries.
- A session's MCP panel and the sheet follow the session's catalog, so a finished sign-in
  shows without a refresh (`followCatalogServers`, `mcpState(of:)`).
- With a Studio without `HostFeature.mcpServers`, a Claude session's **Sign in** still opens
  the session in a terminal (`mcpSignInTitle`).
- Keys are `ShortcutCatalog.mcp` (scope `mcpServers`), routed by `AppModel.mcpKey`; the
  form's and the confirmation's buttons take ⌘↩ and Escape from the same rows.
- A host error answering one of the three requests is shown in the sheet, not as a toast.

## Use in Octopod

`HostFeature.mcpUseInOctopod`. The owner turns any Claude server off for Octopod's sessions,
including ones Octopod cannot remove (claude.ai connectors, plug-ins, managed servers), so they
stop asking for a sign-in.

### Protocol

`Sources/MCProtocol/McpServersOff.swift`.

| Message | Answer | Notes |
|---|---|---|
| `ClientMessage.setMcpServersOff(agent:names:off:proof:)` | `ServerMessage.mcpServersOff(McpServersOff)`, also to every client | `off` false turns the names back on |

- `McpServersOff` is one agent's set: `names` sorted, each once.
- `McpServersOff.supports(_:)` is true for Claude only. Codex's app-server has no per-thread
  switch: it turns a server off only by writing its configuration, which Octopod does not do
  (see [codex-app-server.md](codex-app-server.md)). The host refuses Codex ("Only Claude's
  servers can be turned off in Octopod. Turn a Codex server off in Codex.").
- `McpServersOff.isName(_:)`: 1–128 characters, no control, format or separator character,
  so a name goes back to the agent exactly as a session listed it. At most `maxNames` (128)
  per agent.
- `McpServersOff.isConnector(_:)`: a name starting with `claude.ai ` is a claude.ai connector.
  `connectorSettings` is `https://claude.ai/settings/connectors`.
- From a laptop `setMcpServersOff` needs a proof of `PresenceStatement.mcpUse(agent:names:off:)`:
  `mcp-use|<agent>|off|on|<sha256 of the names, sorted and each once, after a NUL each>`
  (`HostEngine+Presence`). A proof for one set, agent or direction fits no other.

### Host

`Sources/MCHost/Engine/HostEngine+McpOff.swift`.

- The set lives in `HostConfig.mcpOff` (`[agent: [names]]`, nil when empty) in Octopod's own
  config file. `setMcpServersOff` checks the agent and the names, loads the file fresh, sets
  the agent's list (`HostConfig.settingMcpOff`), validates and saves it, then applies it
  (`HostEngine.useMcpOff`). A file that cannot be written leaves the set as it was ("The
  Studio couldn’t save its settings."). `HostConfig.validate` refuses a list for an agent
  without the switch, a duplicate, a bad name, or more than 128.
- Every client gets the set after its snapshot (`mcpOffGreeting`, in `lifecycleGreeting`)
  and on every change.
- **New sessions.** `handle` (`HostEngine+DriveEvents`) calls `askForMcpOff` after each
  `.catalog` event and `turnOffListed` after each `.mcp` event:
  - `askForMcpOff`: when any server of the agent is off, a launch that was not asked yet is
    asked for its servers once (`SessionCommand.mcpList`, Claude's `mcp_status`), right after
    its first catalog, so the toggles can go before the first turn. If that request fails it
    is logged and the next catalog of the launch asks once more (`McpOffAsked.listFailures`).
  - `turnOffListed`: each listed server that is in the set, not `disabled`, and not sent in
    this launch, gets `SessionCommand.mcpToggle(server:enabled: false)` (Claude's
    `mcp_toggle {serverName, enabled: false}`, `ClaudeOutbound.mcpToggle`), one after the
    other, then `mcpList` again so the catalog shows them off. The `system/init` list comes
    in the same way.
  - `ComposeState.mcpOff` keeps, per session, the launch (`SessionRegistry` generation) and
    what was asked (`McpOffAsked`). A new launch starts afresh; a toggle the agent refuses is
    logged by count and not tried again in that launch. It is forgotten with the session.
- **Running sessions.** A change applies to every running Claude session whose last list names
  the servers (`toggleRunning`). Off skips a server the session already has `disabled` and
  never records it as sent. Back on sends `enabled: true` only for servers that were in the set
  and that Octopod turned off in that launch (`McpOffAsked.sent`); a server the user or Claude
  turned off stays off, and turning on a name that was not off sends nothing.
- Nothing is sent to a Codex session, a session in a terminal, or while a session's events
  are a replay (`mcpOffDriver`).
- The log names counts and the agent, never a server name.

### Client

`Sources/MCUI/Model/Mcp/McpOffModel.swift`, `Sources/MCUI/Model/AppModel+McpOff.swift`,
`Sources/MCUI/Views/Mcp/McpUseViews.swift`.

- `McpOffModel` holds the host's sets (`host`), the sheet's switches sent and not answered
  (`asked`), and what the banner's **Don't ask for these** holds behind its Undo toast
  (`held`). `offNames(_:)` is what counts as off here. The host's next set clears `asked`; a
  refusal or a failed send does too (`AppModel+HostErrors`, `AppModel.sendFailed`).
- `AppModel.canTurnOffMcp(_:)`: connected, `HostFeature.mcpUseInOctopod`, and Claude.
  `mcpOffNames(_:)` is empty with a Studio without the feature.
- The sheet: each Claude row has `McpUseSwitch` (**Use in Octopod**); `u` is
  `KeyIntent.toggleMcpUse` (`ShortcutCatalog` row `mcp-use`). `AppModel.setMcpServer` signs
  `mcpUse` from a laptop, then marks the switch and sends. A server off in Octopod is dimmed
  (`McpPanel.offOpacity`), its state reads **Off in Octopod** and it has no **Sign in**. A
  claude.ai connector shows `McpConnectorHint`; **Open claude.ai** calls
  `AppModel.openConnectorSettings`, which opens the page through the ports' `URLOpening`
  on click only.
- The banner: `SessionBanner.banners(..., mcpOff:)` leaves servers off in Octopod out of
  `mcpNeedsAuth`. `SessionBannerActions.dontAskMcp` (set only where `canTurnOffMcp`) adds
  **Don't ask for these** (`secondary(for:)`). `AppModel.dontAskForMcp(sessionId:)` takes the
  session's servers that need a sign-in, signs `mcpUse` for them, holds them
  (`showUndoToast`) and sends one `setMcpServersOff` when the toast goes; Undo releases them
  and sends nothing; a Studio out of reach by then gets a toast and nothing is sent. While its
  Touch ID prompt is open a second click is ignored (`McpOffModel.asking`).
- A refused `setMcpServersOff` with the sheet open shows in the sheet, on the tab of the agent
  it was for (`AppModel.mcpOffFailed`); otherwise it is a toast.
- The session's MCP panel gets the set (`SessionPanelSheet.mcpOff`, `McpPanel.offInOctopod`)
  and shows those rows dimmed as **Off in Octopod**, without **Sign in**.

## Tests

`McpConfigProtocolTests`, `McpValidationTests`, `McpCommandBuilderTests`,
`McpListReaderTests` (outputs shaped like the CLIs', in `Tests/MCHostTests/Mcp/McpFixtures.swift`),
`HostEngineMcpTests` (a fake CLI, `FakeMcpCli`), `HostEngineMcpEdgeTests`, `McpReviewFixTests`,
`ClaudeMcpSignInTests`, `McpServersModelTests`, `McpServerDraftTests`, `AppModelMcpTests`,
`McpEntryPointTests`, `McpViewActionTests`, `McpPageOpeningTests`, `McpClientFixTests`,
`McpSheetSnapshotTests`. Use in Octopod: `McpServersOffProtocolTests`, `HostConfigMcpOffTests`,
`McpOffEngineTests` (compose agents record each `mcpToggle`), `ClaudeMcpOffStreamTests` (an
engine driving a real `ClaudeSession` over a hand-driven stream: the toggle after `system/init`,
and the catalog showing the server `disabled`), `McpOffClientTests`, `McpOffViewActionTests`,
`McpOffSnapshotTests`. `LiveDefaultsTests` makes every test that builds a `PortsModel` or
`SignInModel` name its opener. No test runs a real `claude` or `codex`; the client's opener
records instead of opening a browser.

## Not confirmed live

The output formats were read from the installed CLIs in an empty sandbox home, and the
`mcp_authenticate` answer from the CLI's own handler. That `mcp_toggle {enabled: false}` stops
a claude.ai connector asking for a sign-in, and that `mcp_status` is answered before the first
turn, are live checks 5.14 and 5.15. See
[live-checks.md](../notes/live-checks.md#5-mcp-servers-mcp1).
