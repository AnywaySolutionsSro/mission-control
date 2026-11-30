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

## Protocol

`Sources/MCProtocol/McpConfig.swift`, `Sources/MCProtocol/McpValidation.swift`.

| Message | Answer | Notes |
|---|---|---|
| `ClientMessage.listMcpServers(agent:projectPath:)` | `ServerMessage.mcpServers(McpServerList)` | `projectPath` nil is the user's own servers |
| `previewMcpChange(agent:projectPath:change:)` | `mcpChangePreview(McpChangePreview)` | Nothing runs |
| `confirmMcpChange(token:proof:)` | `mcpChangeResult(McpChangeResult)`, then `mcpServers` | Runs the preview's commands once |

- A client sends them only to a host that announces `HostFeature.mcpServers`
  (`ClientMessage.requiredFeature`).
- `McpChange` is `add(McpServerSpec)`, `replace(name:scope:with:)` or `remove(name:scope:)`.
- `McpServerSpec` has a name, a scope (`local`, `project`, `user`), a transport (`stdio`,
  `http`, `sse`), a program with arguments (an array, never a shell line), environment
  variables, an address and headers.
- `McpSetting.value` nil is an edit that keeps the server's current value.
- `McpServerEntry` carries only the names of variables and headers, never their values.
  `signInSession` names a live session that lists the server: where Sign in runs.
- `McpChangePreview` masks every value. Its initializer and its decoder both mask
  `change`, so a preview never carries a secret back.
- `McpValidation.problem(with:agent:keeping:)` is the one set of rules. The client checks
  it to show the problem in the form; the host checks it again. Names are 1–64 bytes of the
  CLI's own characters (Claude: letters, digits, `-`, `_`; Codex also `:@/.`), never
  starting with `-`. Programs and arguments have no control or format characters.
  Addresses are `http` or `https`, printable ASCII, no user or password, at most 2 048
  bytes. Values are at most 8 192 bytes without line breaks. Codex takes no headers, no SSE
  and no scope but `user`.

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
- shown text goes through `TextSanitizer` and is cut;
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
- Codex has no input form: its values are arguments. They are visible to processes of the
  same user while `codex mcp add` runs.
- `McpInvocation.shown` and `shownInput` are the same with every value as `•••`.

### Previews and confirmation

- `previewMcpChange` checks the change (`HostEngine.mcpProblem`), resolves the CLI and
  holds the change under a new token for 5 minutes (`McpConfigService.preview`). At most
  16 are held; the oldest gives way.
- `confirmMcpChange` takes the token once (`redeem`), then checks the change, the project
  and the CLI again. An edit that keeps a value reads it with `get` at that moment, from
  the scope the edit names (`keptValuesFilled`); a value that is not there fails the change
  ("The current value of X could not be read. Enter it again.").
- `McpConfigService.apply` runs the steps in order and stops at the first that fails. What
  the CLI said comes back with every value masked first, then cleaned and cut to 300
  characters. A later step that fails says what the earlier one did ("Removed web, but
  adding it again failed: …").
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
  are (`mcp_status`); otherwise `authUrl` is handed on as `CommandOutput.openURL` only when
  it is a plain `https` address. The CLI listens for the callback on a localhost port of the
  Studio and connects the server itself when it comes. The headless CLI also has
  `mcp_oauth_callback_url` and `mcp_clear_auth`; Octopod sends neither.
- **Codex.** `mcpServer/oauth/login` (see [codex-app-server.md](codex-app-server.md)).
- Either way the session must be running; `mcpLogin` needs presence from a laptop
  (`ClaudeParity.needsPresence`, `CodexParity.needsPresence`).
- After a page went out, `HostEngine.watchMcpSignIn` asks the session for its servers
  every 3 s for up to 10 minutes, until the server no longer needs a sign-in. Each answer
  reaches every client in the session's catalog (`mcpArrived`).

## Client

`Sources/MCUI/Model/Mcp/`, `Sources/MCUI/Model/AppModel+Mcp.swift`,
`Sources/MCUI/Views/Mcp/`.

- `McpServersModel` holds the sheet (`McpSheet`: agent and project), the lists, the phase
  (`list`, `form`, `confirm`, `running`) and the last notice. Save and Remove only ask for
  a preview; `confirm()` sends the token through `AppModel.sendProven` (Touch ID from a
  laptop; a declined prompt goes back to the confirmation).
- `McpServerDraft` is the form. An edit starts with the server's variables and headers by
  name, each `keeps` until the user types a value.
- `AppModel.openMcpServers(projectPath:agent:)` opens it from the project page's header,
  Settings › Agents (each agent's **MCP servers…**, the user's own) and the session's MCP
  panel (**Manage servers…**). `mcpServersUnavailable` says why it can't: offline, or a
  Studio without `HostFeature.mcpServers`.
- `AppModel.signInMcpServer` sends `mcpLogin` to the entry's `signInSession`. The page that
  comes opens in this Mac's browser (`openMcpPage`, `SignInModel.openMcpPage`): on a laptop
  the callback port of its `redirect_uri` is forwarded first, as one of the session's
  ports. `McpSignIn.opening` says how it went; **Open again** retries.
- A session's MCP panel and the sheet follow the session's catalog, so a finished sign-in
  shows without a refresh (`followCatalogServers`, `mcpState(of:)`).
- With a Studio without `HostFeature.mcpServers`, a Claude session's **Sign in** still opens
  the session in a terminal (`mcpSignInTitle`).
- Keys are `ShortcutCatalog.mcp` (scope `mcpServers`), routed by `AppModel.mcpKey`; the
  form's and the confirmation's buttons take ⌘↩ and Escape from the same rows.
- A host error answering one of the three requests is shown in the sheet, not as a toast.

## Tests

`McpConfigProtocolTests`, `McpValidationTests`, `McpCommandBuilderTests`,
`McpListReaderTests` (outputs shaped like the CLIs', in `Tests/MCHostTests/Mcp/McpFixtures.swift`),
`HostEngineMcpTests` (a fake CLI, `FakeMcpCli`), `ClaudeMcpSignInTests`,
`McpServersModelTests`, `McpServerDraftTests`, `AppModelMcpTests`, `McpEntryPointTests`,
`McpSheetSnapshotTests`. No test runs a real `claude` or `codex`; the client's opener
records instead of opening a browser.

## Not confirmed live

The output formats were read from the installed CLIs in an empty sandbox home, and the
`mcp_authenticate` answer from the CLI's own handler. See
[live-checks.md](../notes/live-checks.md#5-mcp-servers-mcp1).
