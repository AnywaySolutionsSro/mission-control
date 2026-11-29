# Wire protocol: structured sessions (version 3)

> This area is being rebuilt. The tmux engine is replaced by structured drivers; see
> `docs/superpowers/specs/2026-11-29-structured-sessions-design.md`. This page describes the
> wire types that exist in the code today.

The client and the host exchange JSON lines (`Sources/MCProtocol/LineCodec.swift`).
`ClientMessage` and `ServerMessage` are in `Sources/MCProtocol/Messages.swift`.

## Version and feature

- `ProtocolVersion.current` is `3`. A client that sees a host with a higher version asks the
  user to update (`Sources/MCClient/HostConnection.swift`).
- `HostFeature.structuredSessions` is announced in the snapshot's `features` list
  (`Sources/MCProtocol/HostFeature.swift`).

## Compatibility rules

- Every field added to an existing type is optional on decode. A peer that omits it gets the
  default; a malformed value reads as absent.
- A value an enum does not know decodes to a neutral case:

| Type | Unknown value reads as |
|---|---|
| `PermissionMode` | `.rules` |
| `SessionDrive` | `.structured` |
| `DecisionScope` | `.once` |
| `InputState` | `.queued` |
| `AgentCommandInfo.Source`, `AgentCommandInfo.Surface`, `McpServerInfo.State` | `.unknown` |
| `CommandOutput` | `.unknown` |
| `TimelineItem.Kind` | `.unknown` |
| `SessionInfo.restriction` | `nil` |

- `SessionCatalog` decodes leniently: a missing list is empty, a command that does not decode
  is left out, and repeated modes are dropped.
- `ClientMessage` and `ServerMessage` cases a peer does not know are skipped
  (`LineCodec.decodeKnown`).
- `SessionCommand`, `SessionCommand.Name`, `ReviewTarget`, `Mention.Kind` and `FormField.Kind`
  are strict. A message that carries a value they do not know fails to decode.

## Changed types

| Type | File | Change |
|---|---|---|
| `PermissionMode` | `Sources/MCProtocol/Models.swift` | gains `plan` |
| `SessionInfo` | `Sources/MCProtocol/Models.swift` | gains `drive: SessionDrive?` and `restriction: SessionRestriction?`, with `with(drive:)` and `with(restriction:)` |
| `DecisionRecord` | `Sources/MCProtocol/Models.swift` | gains `plan: String?`, `form: FormPrompt?` and `offersSessionScope: Bool` (default `false`) |
| `QuestionItem` | `Sources/MCProtocol/Questions.swift` | gains `secret: Bool` (default `false`) and `id: String?` |
| `TimelineItem.Kind` | `Sources/MCProtocol/Timeline.swift` | gains `notice(text:)` |
| `ToolCall` | `Sources/MCProtocol/Timeline.swift` | gains `parentToolUseId: String?` and `userModified: Bool?` |
| `ClientMessage.sendText` | `Sources/MCProtocol/Messages.swift` | gains `clientId: UUID?`, `mentions: [Mention]?` and `queue: Bool?` |
| `ClientMessage.decide` | `Sources/MCProtocol/Messages.swift` | gains `scope: DecisionScope?`, `form: [String: JSONValue]?` and `switchMode: PermissionMode?` |

## New types

- `Sources/MCProtocol/Models.swift`: `SessionDrive` (`structured`, `terminal`),
  `SessionRestriction` (`untrustedFolder`), `DecisionScope` (`once`, `session`).
- `Sources/MCProtocol/Questions.swift`: `FormPrompt` and `FormField` (kinds `text`, `number`,
  `boolean`, `choice`).
- `Sources/MCProtocol/AgentCatalog.swift`: `AgentCommandInfo` (with `Source`, `Surface` and
  `Route`), `McpServerInfo`, `SessionCatalog`, `Mention`, `FileMatch`, `InputState`.
- `Sources/MCProtocol/SessionCommands.swift`: `SessionCommand` (27 commands, each with a
  `SessionCommand.Name`), `ReviewTarget`, `CommandOutput`. `SessionCommand.allSamples` holds
  one command of every name, for tests.

## New messages

| `ClientMessage` | Meaning |
|---|---|
| `runCommand(sessionId:command:proof:)` | run a `SessionCommand` on the session's agent |
| `setSessionMode(sessionId:mode:proof:)` | switch the session's permission mode |
| `searchFiles(sessionId:query:requestId:)` | the agent's file search, for the `@` picker |
| `openInTerminal(sessionId:interrupt:proof:)` | hand the conversation to the agent's TUI |
| `returnFromTerminal(sessionId:)` | end the terminal hand-off |
| `cancelInput(sessionId:clientId:)` | take back a message the agent has not taken yet |

| `ServerMessage` | Meaning |
|---|---|
| `sessionCatalog(SessionCatalog)` | what a session offers |
| `fileMatches(sessionId:requestId:items:)` | the answer to `searchFiles` |
| `commandOutput(sessionId:command:output:)` | the answer to `runCommand` |
| `inputState(sessionId:clientId:state:)` | what became of a sent message |

## What the host and the client do with them today

- `HostEngine.handle` (`Sources/MCHost/Engine/HostEngine+Messages.swift`) answers each of the
  six new client messages with `.error("not available")`.
- `HostEngine` ignores the new fields of `sendText` and `decide`. A decision applies to the one
  request.
- The host does not send the four new server messages. `AppModel.apply`
  (`Sources/MCUI/Model/AppModel.swift`) ignores them.
- The client's timeline (`Sources/MCUI/Model/Timeline/TimelineStore.swift`) does not draw a
  `notice` item.
- The tmux launch lines map `PermissionMode.plan` to Claude Code's `--permission-mode plan`
  (`Sources/MCHost/Sessions/ClaudeCommand.swift`) and to Codex's `on-request` approval policy
  (`Sources/MCHost/Sessions/CodexCommand.swift`).
- The New session pickers offer `PermissionModeStyle.startModes`: rules, accept edits and
  bypass (`Sources/MCUI/Views/PermissionModeViews.swift`). They do not offer plan mode.
