# Wire protocol

The app and the host talk JSON lines over a Unix socket. The types live in `Sources/MCProtocol/`. The same protocol runs on the Studio (a direct socket) and from the laptop (the socket, reached through ssh).

There is one socket, in the host folder:

| Socket | Server | Peer | Lines |
|---|---|---|---|
| `control.sock` | `ControlServer` (`Sources/MCHost/Engine/ControlServer.swift`) | the app, `mc-relay` | `ClientMessage` in, `ServerMessage` out |

The terminal engine's hook socket, `hook.sock`, and the hook relay `mc-hook` with its wire types are gone; the host removes the files an earlier build left ([session-engine-tmux.md](session-engine-tmux.md#what-the-old-engine-left-in-the-data-folder)).

## The line codec

`LineCodec` (`Sources/MCProtocol/LineCodec.swift`) frames every message.

- One JSON document per line, ended by `\n`.
- Dates are ISO 8601.
- Keys are sorted. Slashes are not escaped.
- A line is at most `LineCodec.maxLineBytes` (1 048 576 bytes, 1 MiB), newline included.
- `encode` throws `LineCodecError.tooLarge` above the cap.
- `decode` throws `.tooLarge` above the cap. It throws `.invalidEncoding` when the line starts with a byte-order mark, contains a NUL byte, or is not valid UTF-8. So `JSONDecoder` never auto-detects UTF-16 or UTF-32.

`LineCodec.decodeKnown` (`Sources/MCProtocol/HostFeature.swift`) decodes a line like `decode`. It returns `nil` for a well-formed message with one case this side does not know. That is how a newer peer's message is skipped without ending the link. Any other failure still throws.

The readers enforce the same cap while they buffer:

- `LineConnection` (`Sources/MCSocket/UnixSocketClient.swift`) reads in 65 536-byte chunks. It buffers at most one cap plus one chunk.
- `LineBuffer` (`Sources/MCClient/LineIO.swift`) does the same on the client's channels.

### Oversized server lines

`ControlServer.encode` never fails a connection over large decisions. It tries three encodings in order:

1. The message as it is.
2. Every decision detail cut to 256 bytes plus `…` (`ControlServer.shrunkDetailBytes`). A decision whose detail was cut is marked `detailTruncated` and loses its plan (the same text); its question, form, session scope and notes travel with it.
3. Every decision bare (`DecisionRecord.bare`): its detail replaced by `(detail too large)` (`ControlServer.droppedDetail`), and no question, plan, form, notes or session scope. Each is marked `detailTruncated`, so no card offers Approve for it.

A snapshot lists resolved decisions summarized (`DecisionRecord.summarized`): no detail, plan, form or question; their notes stay. `ControlServerTests.aSnapshotOfTheLargestDecisionsStillEncodes` builds the fullest snapshot of the largest decisions there can be and shows that it encodes.

A record whose detail changed is marked `detailTruncated`. The UI never offers Approve for such a record. Only events carry decisions, so only `ServerMessage.event` is rewritten (`ServerMessage.mappingDecisions`).

## Message shapes

`ClientMessage` and `ServerMessage` are Swift enums with synthesised `Codable`. On the wire a case is an object with one key, the case name. Its value holds the labelled fields, or `_0`, `_1` for unlabelled ones.

```
{"ping":{"nonce":7}}
{"event":{"_1":{"sessionRemoved":{"id":"…"}},"seq":41}}
```

A ping's nonce is echoed in the `pong`. To a host that announces `HostFeature.linkAck`, a client also packs into it the bytes it has received, which the host uses for flow control (`LinkAck`, see [remote-link.md](remote-link.md#flow-control)).

`HostEvent` has hand-written coding with the same shape (`Sources/MCProtocol/Messages.swift`). It differs in two ways:

- An event case this side does not know decodes as `HostEvent.unknown`. The stream goes on. `.unknown` is never encoded.
- A snapshot's missing `resolved` and `protocolVersion` fields take defaults.

## Connection lifecycle

`ControlServer.serve` handles one connection.

1. **Relay hello, optional.** `mc-relay` writes `ClientMessage.relayHello` before any client byte. The host honours it only as the first line, and only when `RelayPeerCheck` says the connecting process runs the host's own copy of `mc-relay`. Otherwise it answers `error("relay hello refused")` and closes. A `relayHello` anywhere else gets `error("unexpected relay hello")`.
2. **Hello.** The client sends `hello(cursor:protocolVersion:features:)`. `features` lists the `ClientFeature` raw values the client announces; an older client omits it. The host calls `HostEngine.subscribe` and streams events. A second `hello` gets `error("already subscribed")`.
3. **Requests.** Every other message goes to `HostEngine.handle`. Its replies go to the requesting connection only.
4. **End.** When the connection closes, its subscription, timeline watches, supervisor subscriptions, health watch, port watches, forward lease, uploads and prepared downloads end with it.

Three request groups are served per connection before they reach the engine:

- `watchHealth`, `unwatchHealth`: `HealthWatch` (`Sources/MCHost/Engine/HealthWatch.swift`).
- `watchPorts`, `unwatchPorts`, `authorizeForward`: `PortWatcher.intercept` (`Sources/MCHost/Ports/PortWatcher.swift`).
- Messages whose `answersInBackground` is true are answered in a separate task, so a slow answer (packing a bundle) does not block the connection.

### Errors

| Situation | Answer |
|---|---|
| The line does not decode | `error("invalid message")`, then the connection closes |
| A well-formed message with an unknown case | `error("unsupported message")`, the link stays |
| `runCommand` with a command the host cannot read | `error("unsupported command")`, the link stays |
| A request the host refuses | `error(<reason>)` or the feature's own error message |

The table shows the plain form. A client that announced `ClientFeature.structuredErrors` gets each of these as `failure(HostError)` instead (next section).

### Structured errors

`ServerMessage.error(String)` carries only text. `ServerMessage.failure(HostError)` (`Sources/MCProtocol/HostError.swift`) carries the same text plus its target:

- `code`: a `HostErrorCode`, stable across versions: `refused`, `unknownSession`, `unknownProject`, `unknownItem`, `notFound`, `storeFailure`, `unavailable`, `busy`, `invalid`, `unsupported`, `failed`, `presenceRequired` (the request carried no presence proof and needs one; nothing was done, and the client sends it again with a proof), `outcomeUnknown` (the request was handed on and whether it took effect is not known: a `sendText` that may not have been sent; the client neither repeats it nor reads it as refused). A code this side does not know decodes as `unknown`.
- `subject`: a `HostErrorSubject`, or nil when no request caused the error. Its fields are each optional:
  - `request`: the `ClientMessage` case name of the request it answers (`ClientMessage.requestName`), 1–64 ASCII letters and digits;
  - `sessionId` (1–128 bytes);
  - `path`: the project path, or the source path of a project source request (1–4096 bytes);
  - `itemId` (1–128 bytes): the decision, idea, proposal, upload, download, artifact or file search id, the git confirmation token, the command's name, or the agent;
  - `requestId`: the `requestId` a `runCommand` carried (a UUID), so the error settles that request and no other. Nil when it had none, from an older host, and when it is not a UUID.
  A received field out of bounds or of the wrong type decodes as nil, and a malformed subject as no subject. Such a field targets nothing.
- `message`: the text, for display only, cut to 8 KiB on a character boundary.

How the host fills it (`Sources/MCHost/Engine/HostErrors.swift`):

- Request handlers still return `error(text)`. `ControlServer.serve` turns each `error` reply into a `failure` with `ServerMessage.answering(request)`: the subject is `ClientMessage.errorSubject` of the request it answers, and the code is `HostErrorCode(hostText:)`, a table of the host's own fixed texts. A text not in the table is `refused`. The "too many requests" refusal of a full lane names its request the same way.
- A supervisor run's failure, pushed later through the `ClientOutbox`, is sent as a `failure` with code `failed`: a global run's names the request `sendSupervisorMessage`, a project run's names the project's path.
- A handler that returns a `failure` itself without a subject gets its request's subject the same way. The refusals of `HealthWatch` (`watchHealth`) and `PortWatcher` (`watchPorts`, too many watches) name their request too.
- `ClientWriter` turns every message into the form the client reads (`ServerMessage.forClient`) when it encodes it. Until the client's `hello` announces `ClientFeature.structuredErrors`, and for a client that never does, every `failure` goes out as `error(message)`. That text is the `failure`'s `message`, so it is cut to 8 KiB as well. After the announcement, every `error` goes out as a `failure`; one no request caused (a line that did not decode, the link's last word) has no subject.
- The texts a client acts on are shared constants (`HostErrorText`: "unknown session", "unknown project", "store failure", "the project has no logo"), used by the handlers and the code table alike. `HostErrorTableTests` fails when a handler's fixed `.error("…")` text has no code in the table and is not a listed plain refusal, or when a table entry is no longer sent.
- The host announces `HostFeature.structuredErrors` in its snapshot.

How the client routes it (`Sources/MCUI/Model/AppModel+HostErrors.swift`): `AppModel.applyHostError` gives each handler only the errors that answer its own request (`RequestName`):

| Request | Handler | What happens |
|---|---|---|
| `setSessionMode` | `revertModeChange(of:)` | The named session's mode chip goes back |
| `watchTimeline`, `unwatchTimeline` | `applyTimelineError(sessionId:_:)` | The named session's timeline, while loading, becomes unavailable; never a toast |
| `runCommand` | `commandsFailed(_:)` | The named session's refresh of the named command's panel, its MCP sign-in page (`mcpLogin`) or its rewind dry run fails |
| `openInTerminal`, `returnFromTerminal` | `commandsFailed(_:)` | The named session's hand-off stops waiting |
| `setSessionModel`, `restartSession`, `listConversations`, `beginLogin` | `AgentStore.requestFailed(_:)` | Only the named session's switch or restart, the named project's list, or the named agent's sign-in stops waiting |
| `sendSupervisorMessage` | `SupervisorPanelStore.noteError` | The global supervisor panel stops waiting |
| none, code `failed`, with a `path` (a project's supervisor run) | `ProjectPageStore.noteRunFailure` | That project's page shows "Last run failed: …" beside Ideas until its next run |
| `addSupervisorNote` | `ProjectPageStore.noteSaveFailed(path:)` | The page lets that project's notes be sent again (Save is no longer "Saving…") |
| `addProjectSource`, `removeProjectSource` | `ProjectSourcesModel.noteFailure(path:removal:_:)` | Only the add or removal in flight for that same path takes it; a failed source removal puts back only its own source |
| `fetchProjectLogo` | `ProjectLogos.noteFailure(of:)` | The named fetch's place is freed; `notFound` raises no toast |

An `unknownSession` error answering a per-session panel's request (`AppModel.scopedRequests`, the requests `scope(of:)` covers) for a session this client knows is gone raises no toast (`isQuiet`). Every other error is a toast and changes nothing else.

`HostConnection` counts a `failure` like an `error` as the host's last word ([remote-link.md](remote-link.md)).

A plain `error(text)` comes only from a host that predates structured errors, or before the `hello`. For it the client keeps the older text matching (`applyLegacyError`): every handler that may be waiting reacts, `revertModeChanges(namedIn:)` reverts the chips whose session id the text contains, timeline texts go to the watched session, and `PortsModel` takes `error("invalid message")` as a host without ports.

### Per-client channel

Each connection has a `ClientOutbox` (`Sources/MCHost/Engine/ClientOutbox.swift`). It carries what the host sends that client alone, later than a reply: timeline pushes and supervisor updates. Its buffer holds 256 messages (`ClientOutbox.defaultBuffer`). A client that falls further behind is disconnected.

The outbox's `id` names the connection for port watches, artifact downloads, attachment uploads and rate limits. Its `presence` says whether the connection is local or came through `mc-relay` (`ConnectionPresence`).

## Events, snapshots and sequence numbers

`ServerMessage.event(seq:, HostEvent)` carries the host's shared state.

| `HostEvent` | Meaning |
|---|---|
| `snapshot(sessions:pending:resolved:protocolVersion:)` | The host's whole state |
| `sessionUpdated(SessionInfo)` | A session is new or changed |
| `sessionRemoved(id:)` | A session is gone |
| `decisionCreated(DecisionRecord)` | A request waits for the user |
| `decisionResolved(DecisionRecord)` | A request was allowed, denied or expired |
| `usage(SubscriptionUsage)` | The subscription's 5-hour and 7-day limits changed |
| `clientConnected(ClientDevice)` | A device never seen before connected through `mc-relay` |

### Sequence numbers

- `HostEngine.emit` appends each event to the store's `events` table. The row's `seq` (SQLite `AUTOINCREMENT`) is the event's sequence number. Then the event is broadcast.
- `HostEngine.lastSeq` holds the newest number.
- The event log is pruned to the newest `HostEngine.defaultEventsKept` (10 000) rows.

### Snapshots

Every subscription starts with a snapshot. `HostEngine.subscribe` (`Sources/MCHost/Engine/HostEngine+Events.swift`) sends, in order:

1. The snapshot.
2. `usage`, at `lastSeq`, when the host has limits.
3. The lifecycle greeting (`agentInventory` and lifecycle state).
4. `lingeringSessions`, when agents from before the update still run without Octopod.
5. `lingeringCheckFailed(true)`, while the listing of those agents keeps failing.
6. `supervisorBudget`, when the supervisor exists.

A snapshot carries:

- every session;
- at most `HostEngine.maxSnapshotPending` (200) pending decisions, oldest first;
- at most `HostEngine.maxSnapshotResolved` (50) resolved decisions, newest first, with their `detail` emptied;
- `protocolVersion`;
- `features`: the sorted raw values of `HostFeature.current`.

The snapshot is stored as an event at most once per `HostEngine.snapshotInterval` (60 s). A snapshot built sooner is sent with the current `lastSeq` and is not stored.

### The cursor

The client sends the last `seq` it saw in `hello(cursor:)`. **The host does not use it.** `subscribe(from:)` always answers with a fresh snapshot and never replays stored events, as the doc comment on `HostConnection` says.

On the client, `HostConnection.deliver` (`Sources/MCClient/HostConnection.swift`) applies these rules:

- A snapshot is always delivered and resets `lastSeq`.
- A `usage` event is always delivered.
- Any other event at or below `lastSeq` is dropped as a duplicate.
- `decisionState` is not an event: it is delivered whatever `lastSeq` is, and does not move it.

The host never answers a request with an event under a number it already used. Such a reply would be dropped by a client that is caught up, and one that arrived before the real event of that number would make the client drop the real event.

### Slow subscribers

Each subscriber has a buffer of `HostEngine.subscriberBuffer` (1 024) messages. `broadcast` drops a subscriber whose buffer is full. `ControlServer` then closes the connection. The client reconnects and starts again from a snapshot.

## Versions and features

- `ProtocolVersion.current` is `3`. Version 2 added `DecidedBy.phone`. Version 3 added the structured-session types (see [Structured sessions](#structured-sessions-version-3)).
- The client reads the snapshot's `protocolVersion`. If it is higher than its own, the client stops reconnecting and shows `HostConnection.updateMessage`. When a newer snapshot does not decode at all, `HostConnection.announcedVersion` still reads the version from the raw line.
- `HostFeature` (`Sources/MCProtocol/HostFeature.swift`) lists optional abilities: `ping`, `linkAck`, `adaptiveAck` (the host reads acknowledgements of bytes still arriving and admits lines by time on a slow link; only with it does a client acknowledge in small steps, see [remote-link.md](remote-link.md#flow-control)), `structuredSessions`, `structuredErrors`, `signInTerminal` (the host answers `openSignInTerminal` with `signInTerminal`; a client sends it to no other host) and `runsProposedControls` (the host claims and runs a supervisor's session control on `recordProposalControl`; a client sends that to no other host, see [supervisor.md](supervisor.md#session-control)). `HostFeature.current` is what the host announces. It is listed by hand and holds all twenty-one features, `structuredSessions` and `confirmsInput` (the host answers `sendText` with `inputState`) among them. The client reads `features` from the raw snapshot line with `HostFeature.announced(in:)`. It pings only a host that announces `ping`, and sends acknowledgements and uses the fast liveness limits only with one that announces `linkAck` ([remote-link.md](remote-link.md#liveness)). `supervisorAssistant` says the host serves the [assistant's messages](#the-assistants-messages); `HostFeature.current` holds it. `ClientMessage.requiredFeature` names the feature a message needs (`supervisorAssistant` for those ten; the features below name their own messages; nil for every other message), and `isServed(by:)` says whether a host that announced a set of features serves it (`Sources/MCProtocol/AssistantMessages.swift`). A client sends none of them to a host that does not announce it. `assistantEdits` says the host serves `orderGoals`, `reviseBrief` and a batch's single proof (`StartOrigin.batch`); `HostFeature.current` holds it, and those two messages need it. `memoryView` says the host lists every note (`openMemory`, `closeMemory`, `memoryNotes`); `HostFeature.current` holds it and those two messages need it. `supervisorStreaming` says the host streams the Supervisor's answers and serves `stopSupervisorTurn` and `newSupervisorConversation` ([The Supervisor's streamed answers](#the-supervisors-streamed-answers)); `HostFeature.current` holds it, and those two messages need it. `SupervisorContext.Area` has `supervisor` (the Supervisor page); an older host decodes it as `unknown` and attaches no context. `grants` says the host serves [standing grants](#standing-grants); `HostFeature.current` holds it, and the grant messages need it. `supervisorHelping` says the host answers `supervisorHelping` with the last seven days' counts ([Is it helping?](#is-it-helping)); `HostFeature.current` holds it, and that message needs it. `messageAuthors` says the host marks a user message a standing grant sent with `TimelineItem.author` ([supervisor.md](supervisor.md#who-sent-a-message)); `HostFeature.current` holds it, and a client draws the mark only from such a host. `agentUsage` says the host sends every agent's usage windows as `ServerMessage.agentUsage` to a client whose `hello` announced `ClientFeature.agentUsage`, reads Codex's itself while none of its sessions runs, and answers `refreshUsage(agent:)` ([health-and-housekeeping.md](health-and-housekeeping.md#usage-probes)); `HostFeature.current` holds it, and `refreshUsage` needs it (`ClientMessage.requiredFeature`). Without it, a client reads Claude's windows from `HostEvent.usage` and Codex's from the health sample. `mcpServers` says the host lists, previews and runs MCP server changes through the agents' CLIs and signs a Claude session in to a server (`mcp_authenticate`) ([mcp-servers.md](mcp-servers.md)); `HostFeature.current` holds it, and the four MCP messages (`listMcpServers`, `previewMcpChange`, `confirmMcpChange`, `discardMcpChange`) need it. Without it a client's Claude MCP sign-in opens the session in a terminal. `folderTrust` says the host answers `readFolderTrust` and `trustFolder` with `folderTrust(FolderTrust)` ([session-engine-structured.md](session-engine-structured.md#start-outcomes-and-folder-trust)); both messages need it. `startOutcomes` says the host answers every `startSession` and `resumeConversation` with `sessionStarted(sessionId:projectPath:)` once the agent runs, or with a `failure` whose `HostError.reason` (`StartFailureReason`, `Sources/MCProtocol/FolderTrust.swift`) says why; only with it does New session stay open until the answer. `HostError.reason` is optional, omitted by older hosts, and a value a client does not know reads as `unknown`; `FolderTrust.State` reads an unknown value as `unknown`, never trusted. `HostFeature.current` holds both. `mcpUseInOctopod` says the host keeps the MCP servers turned off in Octopod, sends them as `mcpServersOff` and turns them off in every Claude session ([mcp-servers.md](mcp-servers.md#use-in-octopod)); `HostFeature.current` holds it, and `setMcpServersOff` needs it. `boundPresence` says the host checks the newer presence statements: a `start` bound to the agent, the prompt and the conversation id (`start-bound`), proofs for `addSupervisorNote`, `editNote`, `confirmNote` and `deleteSupervisorNote`, and a proof for every terminal attach through `mc-relay` (`authorizeAttach`). A client signs these forms, and sends the `attach` command, only to a host that announces it; with an older host it signs the old `start` form, sends note changes without a proof and sends the tmux attach command ([presence-and-phone.md](presence-and-phone.md)). `HostFeature.current` holds it.
- `ClientFeature` (same file) lists what a client announces in its `hello`: `structuredErrors`; `notesCards` (it draws `DecisionRecord.notes` on every card that offers Approve; without it the host refuses its approval of a record with notes); `timelineAppend` (it reads `timelineAppend`, see [Appended text](#appended-text)); `lineParts` (it joins `linePart` pieces, see [Long lines in pieces](#long-lines-in-pieces)); `adaptiveAck` (it acknowledges in steps of a tenth of a second of the link and once the host is quiet; only for such a client does the host admit lines by time on a slow link, see [remote-link.md](remote-link.md#flow-control)); `threadDeltas` (it reads `threadDelta` and `threadActivity`, see [The Supervisor's streamed answers](#the-supervisors-streamed-answers)); and `agentUsage` (it reads `agentUsage`; the host passes the `hello`'s features to `HostEngine.subscribe`, and sends it to no other client). `boundPresence` (it signs the SEC1 forms for a host that announces `HostFeature.boundPresence`; a client without it that is refused for a missing or unmatched proof of a bound start or a note change is told to update Octopod on the laptop). `ClientFeature.current` is what this client announces (`ClientFeature.announced`, sent by `HostConnection`). The host reads the list with `ClientFeature.named(in:)` and skips unknown names; a `hello` without the field announces nothing.

Compatibility inside one version rests on optional fields:

- New fields are optional and omitted when `nil`.
- Enums with an `unknown` case decode unknown raw values to it: `SessionStatus`, `AgentKind`.
- `PermissionMode` decodes an unknown value as `.rules`, the mode that asks the most.
- `SessionInfo` and `DecisionRecord` have hand-written decoders that default missing fields.
- The version 3 types follow the same rules. [Structured sessions](#structured-sessions-version-3) lists what each one does with a value it does not know.

## Client messages

All cases of `ClientMessage`, grouped by area. Each area's page describes the behaviour.

| Area | Messages |
|---|---|
| Link | `hello`, `ping`, `relayHello` |
| Decisions | `decide`, `answerQuestion` |
| Sessions | `startSession`, `renameSession`, `sendText`, `interrupt`, `retire`, `resumeSession`, `setSessionModel`, `restartSession`, `resumeConversation` |
| Structured sessions | `runCommand`, `setSessionMode`, `searchFiles`, `openInTerminal`, `returnFromTerminal`, `cancelInput` |
| Projects | `listProjects`, `listConversations`, `fetchProjectLogo`, `findProjectLogos`, `setProjectLogo` |
| Project sources and projects | `listProjectSources`, `previewProjectSource`, `browseDirectory`, `addProjectSource` (with `kind: project`, an explicit project), `removeProjectSource` (a source or a project, by stored or full path) |
| Timeline | `watchTimeline`, `unwatchTimeline` |
| Supervisor | `openProject`, `closeProject`, `refreshProjectSummary`, `requestIdeas`, `acceptIdea`, `dismissIdea`, `dismissProposal`, `sendThreadMessage`, `openSupervisor`, `closeSupervisor`, `sendSupervisorMessage`, `runHookTest`, `addSupervisorNote`, `deleteSupervisorNote` |
| Suggestions | `openSuggestions`, `closeSuggestions`, `dismissSuggestion`, `snoozeSuggestion`, `muteSuggestions`, `runSuggestedUpdate`, `openSoftwareUpdate` |
| Supervisor assistant (`supervisorAssistant`) | `openBoard`, `closeBoard`, `saveGoal`, `setStep`, `removeGoal`, `followGoal`, `actOnProposal`, `dismissProposalRecord`, `editNote`, `confirmNote` |
| Assistant edits (`assistantEdits`) | `orderGoals`, `reviseBrief`; and a client sends `StartOrigin.batch` (one proof for a batch) only to such a host |
| Standing grants (`grants`) | `openGrants`, `giveGrant`, `revokeGrants`, `auditEntries`, `sendProposedReply` |
| Memory view (`memoryView`) | `openMemory`, `closeMemory` |
| Supervisor streaming (`supervisorStreaming`) | `stopSupervisorTurn`, `newSupervisorConversation` |
| Is it helping? (`supervisorHelping`) | `supervisorHelping` |
| Agents | `listAgents`, `beginLogin`, `cancelLogin`, `openSignInTerminal`, `updateAgent` (an optional `facts`: from a suggestion card, the item's facts, which must still hold; see [Updating an agent](agents-and-lifecycle.md#updating-an-agent)) |
| Git | `gitStatus`, `previewGitAction`, `confirmGitAction` |
| MCP servers (`mcpServers`) | `listMcpServers`, `previewMcpChange`, `confirmMcpChange`, `discardMcpChange` (answered with `mcpServers`, `mcpChangePreview`, `mcpChangeResult`, or nothing for a discard; see [mcp-servers.md](mcp-servers.md#protocol)). `CommandOutput.signInPage(url:callbackPort:)` answers Claude's `mcpLogin`; an older client reads it as `unknown` |
| Use in Octopod (`mcpUseInOctopod`) | `setMcpServersOff` (answered with `mcpServersOff`, which every client also gets after its snapshot and on every change; see [mcp-servers.md](mcp-servers.md#use-in-octopod)). An older client skips `mcpServersOff` (`LineCodec.decodeKnown`) |
| Review | `listChanges`, `fileDiff`, `readFile` |
| Health | `watchHealth`, `unwatchHealth` |
| Ports | `watchPorts`, `unwatchPorts`, `authorizeForward` |
| Terminal attach (`boundPresence`) | `authorizeAttach(window:proof:)`, sent only by `mc-relay` before it attaches a laptop's terminal; answered with `attachAuthorized(window:allowed:)` ([presence-and-phone.md](presence-and-phone.md#terminal-attach)) |
| Artifacts | `listArtifacts`, `pinArtifact`, `unpinArtifact`, `readArtifactChunk`, `prepareArtifactDownload`, `readDownloadChunk`, `releaseArtifactDownload` |
| Attachments | `beginAttachment`, `attachmentChunk`, `endAttachment`, `cancelAttachment` |
| Housekeeping | `scanLeftovers`, `cleanUpLeftovers`, `restoreCleanup`, `purgeCleanup` |
| Doctor | `applyConfigChange`, `undoConfigChange` (only the message id; the host applies the change it stored) |
| Folder trust | `readFolderTrust`, `trustFolder` (`HostFeature.folderTrust`; answered with `folderTrust`) |
| The terminal engine's, still read | `sendNow`, `answerTrustPrompt`, `submitLoginCode`: the current client sends none; the host answers each with `error("not available")`, code `unavailable`, and does nothing else ([session-engine-tmux.md](session-engine-tmux.md#wire-messages-of-the-old-engine)) |

These messages carry a `PresenceProof` that the host checks from a laptop (`HostEngine.presenceStatement`, `Sources/MCHost/Engine/HostEngine+Presence.swift`):

- `decide`: an allow of a request the rules escalated, or any allow "for this session". The proof also covers its `scope`, `form` and `switchMode`.
- `startSession` and `resumeConversation`: a start in a mode that does more without asking than `rules` (`PermissionMode.runNeedsPresence`: `acceptEdits` and `bypass`; `plan` and `rules` need none). A proposal's brief always needs one, whatever its mode: `PresenceStatement.startBrief(proposalId:brief:briefHash:)`, bound to the brief the host stored, see [supervisor.md](supervisor.md#briefs-acted-on-by-id).
- `resumeSession` and `wakeSession`: a session whose stored mode needs one by the same rule (`PresenceStatement.resume`).
- `setSessionMode`: any switch that is not to a narrower mode than the session's own (`HostEngine.modeStatement`).
- `runCommand`: a command the agent's own table says needs presence (`HostEngine.commandNeedsPresence`).
- `addProjectSource`, `removeProjectSource`, `purgeCleanup`.
- `runSuggestedUpdate` (`PresenceStatement.runUpdate(suggestionId:facts:)`, bound to the facts the card showed) and `openSoftwareUpdate`.
- `endLingeringSessions` (bound to the ids, in order) and `skipLingeringCheck`.
- `applyConfigChange` and `undoConfigChange`: always, from a laptop; `PresenceStatement.configChange(messageId:undo:filesHash:)`, bound to the stored files' new hashes, see [supervisor.md](supervisor.md#config-changes).
- `giveGrant`, bound to the draft's hash.
- `trustFolder` (`PresenceStatement.trustFolder(agent:path:)`), bound to the agent and the folder.
- `beginLogin` and `openSignInTerminal` (`HostEngine.refuseSignIn`), and `updateAgent` (`HostEngine.refuseUpdate`), checked in `handle`.
- `runHookTest` (`PresenceStatement.hookTest(messageId:detailHash:)`, signed as `hook-test|<message id>|<hash of the stored test>`; checked in the handler, `HostEngine.hookTestRefusal`).
- `recordProposalControl`: the proof of the request it claims.
- `openInTerminal` and `returnFromTerminal`: checked in the hand-off (`HostEngine+Handoff.swift`).

See [presence-and-phone.md](presence-and-phone.md).
The features of a client's `hello` are kept for its connection (`ClientOutbox.features`). A client that did not announce `ClientFeature.notesCards`, or has sent no `hello`, cannot approve a decision that has `notes`: it does not draw them. See [rules-and-decisions.md](rules-and-decisions.md#what-an-older-client-may-approve).

A `decide` the host refuses while its decision is still pending is answered with the error and then `decisionState` carrying the record with status `pending`, to that client only (`HostEngine.decide`, `HostEngine.stillPending`). A `decide` of a decision that is already resolved is answered with `decisionState` carrying the resolved record. `decisionState` is a reply, not a numbered event: the client applies it whatever its last seq (`AppModel.applyDecisionState`), so the card comes back on a client that is caught up, on a laptop and on the Studio's own window. A pending record of a decision the client already saw resolved is older than that resolution and changes nothing. An older client skips the line; its card comes back with the next snapshot.

## Server messages

All cases of `ServerMessage`.

| Area | Messages |
|---|---|
| Link | `event`, `error`, `failure`, `pong` |
| Decisions | `decisionState` (the answer to this client's `decide`) |
| Projects | `projects`, `conversations`, `projectLogo`, `projectLogoCandidates` |
| Project sources | `projectSources` (each folder's `suggestions` ride in its `ProjectSourceStatus`; absent from an older host), `projectSourcePreview`, `directoryListing` |
| Timeline | `timeline`, `timelineAppend` |
| Link pieces | `linePart` |
| Structured sessions | `sessionCatalog`, `fileMatches`, `commandOutput`, `inputState` |
| Supervisor | `projectState`, `ideaUpdated`, `threadMessage`, `projectSummary`, `supervisorBudget`, `newSessionDraft`, `supervisorThread` |
| Supervisor assistant | `boardState`, `goalUpdated`, `goalRemoved`, `proposalUpdated`, `globalNotes`, `memoryNotes` |
| Supervisor streaming | `threadDelta`, `threadActivity` (only to a client that announced `threadDeltas`) |
| Suggestions | `suggestions`, `updateProgress` |
| Agents | `agentInventory`, `sessionLifecycle`, `loginPrompt`, `loginCompleted`, `loginFailed`, `signInTerminal`, `agentUpdate` |
| Git | `gitInfo`, `gitActionPreview`, `gitActionResult` |
| Review | `changes`, `fileDiff`, `fileChunk` |
| Health | `health` |
| Ports | `ports`, `forwardAuthorized`, `signInLinks` |
| Terminal attach | `attachAuthorized` |
| Artifacts | `artifacts`, `artifactChunk`, `artifactPrepared`, `artifactError` |
| Attachments | `attachmentProgress`, `attachmentStored`, `attachmentError` |
| Housekeeping | `housekeeping`, `housekeepingResult` |
| Doctor | `configChangeState` (`applied`, `undone` or `expired`; after a click, and after `supervisorThread` for each change applied before or older than 30 days) |
| Starts | `sessionStarted` (to the client whose `startSession` or `resumeConversation` started; `HostFeature.startOutcomes`) |
| Folder trust | `folderTrust` (`HostFeature.folderTrust`) |

`FileDiff` has an optional `note`: a sentence from the host about what it left out of a diff it does show. It is absent when nothing was left out, and an older peer ignores it.

### Appended text

`timelineAppend(sessionId:itemId:offset:text:)` adds `text` after the first `offset` Unicode scalars of the text of an item the client holds (spec §8a.7, R25). It applies to a message (`userMessage`, `assistantText`) or a notice. The host sends it only to a client that announced `ClientFeature.timelineAppend`; an older client gets the whole item in `timeline` each time, at most every 250 ms. An older client that did receive one would skip it: `LineCodec.decodeKnown` returns nil for a case it does not know. A client whose item is not `offset` scalars long asks for the conversation again (`AppModel.applyTimelineAppend`). Offsets count Unicode scalars because they do not change when two strings are joined; grapheme clusters do.

### Long lines in pieces

`linePart(id:index:last:text:)` carries one piece of a line longer than the link's piece size, to a client that announced `ClientFeature.lineParts` (`Sources/MCProtocol/LineParts.swift`). The size is `LineParts.unmeasuredPieceBytes` (8 KiB) until the host has measured the link, then `LineParts.splitAbove` (32 KiB), or less on a slow link for a client that announced `adaptiveAck` (`OutboundScheduler.pieceLimit`, `FlowWindow.pieceBytes`, see [remote-link.md](remote-link.md#flow-control)). The host cuts the line's JSON (without its newline) into pieces of at most `LineParts.textBytes(for:)` of UTF-8 (half the size less 512 bytes, at least 128; 15.5 KiB for 32 KiB), never inside a character, so a piece's own line stays within the size even when JSON escapes every byte. `index` counts from 0 and `last` marks the end. Lines of other lanes may come between two pieces, which is the point: an approval goes between them.

`OutboundScheduler` cuts a line of every lane but `urgent` when it is next to go (`cutsLongLines`, set by `ClientWriter.useLineParts`). The event stream is never cut: the client reads a snapshot's features from its own line, and events must stay in order.

The client joins pieces in `HostConnection` before it decodes the line (`LineAssembler`). Pieces of one id must come in order; at most `LineAssembler.maxOpen` (8) lines may be open at once; a joined line may not reach `LineCodec.maxLineBytes`. Anything else throws, the connection ends and the client reconnects from a snapshot, so a line with a piece missing is never acted on.

Three kinds of delivery exist:

- **Reply:** to the requesting connection, from `HostEngine.handle`.
- **Broadcast:** to every subscriber, through `HostEngine.broadcast`. Events, `projects` after a change, `supervisorBudget`, `housekeeping`, `projectSources`.
- **Push:** to one client's `ClientOutbox`. Timeline items and supervisor updates.

## Core models

`Sources/MCProtocol/Models.swift`:

- `SessionInfo`: `id`, `name` (the tmux name), `projectPath`, `status`, `lastActivity`, `task`, `agent`, `permissionMode`, and the optional `model`, `contextUsedPercent`, `costUSD`, `backgroundTasks`, `title`, `drive`, `restriction`. `displayName` is `title ?? name`. An older host's `needsTerminal` and `trustPrompt` keys (the terminal engine's) are ignored when decoding, and never sent. A session stored without a `drive` is sent as `structured`.
- `BackgroundTaskInfo` (`Sources/MCProtocol/BackgroundTasks.swift`): `id`, `kind` (`shell`, `agent`, `unknown`), `summary`, and the optional `startedAt` (when the host first heard of the task, on its clock), `toolUseId` (the call that launched it, 1–128 bytes) and `tokens` (`TokenCount`). Each optional field that is missing, malformed or out of bounds decodes as nil; an older host sends none.
- `SessionStatus`: `working`, `waitingOnMe`, `idle`, `done`, `errored`, `interrupted`, `unknown`.
- `AgentKind`: `claude`, `codex`, `unknown`.
- `PermissionMode`: `rules`, `acceptEdits`, `plan`, `bypass`.
- `SessionDrive`: `structured`, `terminal`. `SessionRestriction`: `untrustedFolder`.
- `DecisionRecord`: `id`, `sessionId`, `requestId`, `toolName`, `headline`, `detail`, `status`, `decidedBy`, `reason`, `createdAt`, `decidedAt`, `ruleReason`, `detailTruncated`, `question`, `plan`, `form`, `offersSessionScope`, `notes` (what a command asks beyond its text, in the host's words; empty from an older host).
- `DecisionScope`: `once`, `session`.
- `DecisionStatus`: `pending`, `allowed`, `denied`, `expired`.
- `DecidedBy`: `rule(String)`, `user`, `phone`.
- `Verdict`: `allow`, `deny`.
- `ProjectInfo`: `name`, `path`, `logoHash`, `hasGit`.

Other payload types sit in the file named after their area: `Artifacts.swift`, `Attachments.swift`, `Git.swift`, `Review.swift`, `Health.swift`, `Housekeeping.swift`, `Lifecycle.swift`, `Ports.swift`, `SignIn.swift`, `Supervisor.swift`, `SupervisorActions.swift`, `SupervisorAssistant.swift`, `SupervisorBoard.swift`, `SupervisorGrants.swift`, `SupervisorContext.swift`, `Timeline.swift`, `Questions.swift`, `ProjectSources.swift`, `ProjectLogos.swift`, `Presence.swift`, `ClientDevice.swift`.

## Supervisor actions and notes

`ThreadMessage.action` carries what a supervisor reply proposes (`ThreadAction`, `Sources/MCProtocol/Supervisor.swift`). It is encoded as `{"<case>":{...}}`. Every case is only a proposal: the user's click on its card acts, through a request the app already sends.

| Case | Fields | Since |
|---|---|---|
| `startSession` | `ideaId?`, `prompt` | v1 |
| `chooseProjectLogo` | `projectPath`, `candidates` | v1 |
| `replyToSession` | `sessionId`, `text` | v1 |
| `cleanUp` | `items` | v1 |
| `gitAction` | `target` (`GitTarget`), `action` (`GitAction`) | supervisor tools v2 |
| `saveNote` | `projectPath`, `text`, `kind?` (`MemoryKind`), `reason?`, `scope?` (`MemoryScope`); the last three are left out when nil | supervisor tools v2; the optional fields with the supervisor assistant |
| `sessionControl` | `sessionId`, `control` (`SessionControl`), `reason` | supervisor tools v2 |
| `reviewDecision` | `decisionId`, `suggestion?` (`Verdict`, left out when none), `reason` | supervisor tools v2 |
| `savePlan` | `draft` (`PlanDraft`) | supervisor assistant |
| `startBrief` | `brief` (`SessionBrief`) | supervisor assistant |
| `startBriefs` | `briefs` (1 to 4 `SessionBrief`) | supervisor assistant |
| `retireNote` | `noteId`, `reason`, `replacement?` | supervisor assistant |
| `giveGrant` | `grant` (`GrantDraft`) | supervisor assistant |
| `hookTest` | `agent` (`AgentKind`), `event`, `command` (redacted by the host), `source` (`~` for the home folder), `sample` (the JSON its stdin gets), `projectFile?` (left out when false) | supervisor tools v2 (doctor) |
| `configChange` | `files` (1 to 4 `ConfigFileChange`: `target`, `displayPath`, `isNew`, `executable`, `diff`, `baseSHA256?`, `newSHA256`), `backupFolder`, `projectPath?` | environment doctor (S18) |

The host sends `saveNote` with its optional fields (`propose_note`). It sends no `savePlan` or `retireNote` while `propose_plan` and `propose_note_retire` are held back ([supervisor.md](supervisor.md#plan-tools)), no `startBrief` or `startBriefs` while the delegation tools are off ([supervisor.md](supervisor.md#delegation-tools)), and `giveGrant` only from `propose_grant`, as a card that opens the user's grant sheet. Their payload types are in `Sources/MCProtocol/SupervisorAssistant.swift`, `SupervisorBoard.swift` and `SupervisorGrants.swift`, and described in [supervisor.md](supervisor.md#the-assistants-contracts).

`runHookTest(messageId:proof:)` is the click on a `hookTest` card. It carries only the message's id: the host runs the test it stored with that message, once, and answers with an error (its subject names `runHookTest` and the message id) or nothing. The message comes back with `started` set, then the result arrives as a `threadMessage`. A host that predates it cannot decode the line and drops it.

`SessionControl` (`Sources/MCProtocol/SupervisorActions.swift`) is `interrupt`, `compact(instructions?)`, `setModel(model?, effort?)`, `stopTask(id)` or `resume`, encoded the same way (`{"interrupt":{}}`, `{"stopTask":{"id":"…"}}`).

An older or newer peer:

- an action case this version does not know decodes as `.unknown`, and `ThreadMessage` reads it as no action;
- a known case with a control, git action or verdict this version does not know, or with a missing field, fails to decode, and the message also reads as having no action. The message itself always arrives.
- an assistant case fails to decode the same way when it asks for more than it may: a brief whose `mode` is not `plan` or `rules`, a brief with an unknown `isolation` or agent, a text that is empty or over its bound (`BoardLimits`), a batch that is empty or holds more than 4 briefs, a plan of more than 40 steps or with a step that depends on itself or on a position outside the plan, a retirement whose reason or replacement is over a note's 500 bytes, or a grant outside `SupervisorGrant.Limits`. A `saveNote` with a reason over 500 bytes fails too; an unknown `kind` or `scope` reads as `fact` or `project`.

`SupervisorProposal.doneBy` (`SupervisorProposal.Actor`) is `{"user":{}}` or `{"grant":{"id":"<uuid>"}}`. Any other shape, a second key or a missing `id` fails to decode. `proposalUpdated` carries a `SupervisorProposal` ([The assistant's messages](#the-assistants-messages)).

`StartOrigin` (`Sources/MCProtocol/ProposalStarts.swift`) has an optional `proposalId` and `briefIndex` beside `messageId` and `ideaId`. Both are left out when nil and an older client does not send them. `proposalId` names a proposal record, `briefIndex` the brief of it the start carries out (its position in a batch; absent means 0). The host checks and records such a start ([supervisor.md](supervisor.md#briefs-acted-on-by-id)).

`ClientMessage.addSupervisorNote(projectPath:text:)` saves a note for a listed project and `deleteSupervisorNote(projectPath:id:)` deletes one. The host answers nothing on success and pushes `projectState` to every client on the project page; otherwise it answers one error ("unknown project", "a note is at most 500 bytes", "empty note", "that looks like a secret", "that note is already saved", "this project already has 20 notes", "unknown note", "store failure"). A host that predates them answers "unsupported message" (`LineCodec.decodeKnown`). See [supervisor.md](supervisor.md#notes-on-the-wire-and-on-the-page).

`ProjectSupervisorState.notes` lists the project's saved notes (`SupervisorNote`: `id`, `projectPath`, `text`, `createdAt`, and optional `kind`, `reason`, `scope` and `confirmedAt`, which no host sends yet: the page still reads notes without them), oldest first. A state from an older host has no `notes` field; it, and a `notes` that is not a list, decode as no notes. One malformed note is left out and the others are kept. `SupervisorNoteLimits` bounds them: 20 notes per project, 500 bytes each.

### Suggestions

The whole feed travels as `suggestions(items:more:mutes:)`: at most 50 `Suggestion`s in feed order (kinds `stepReady` and `reviewReady` are a wake's items, see [supervisor.md](supervisor.md#events-and-wakes), and `briefing` is the daily or weekly briefing, see [supervisor.md](supervisor.md#briefings); an older client reads them as `unknown`), the count of the rest, and at most 200 `SuggestionMute`s (`kind`, `subject`; a nil subject is the whole kind; a kind this version does not know reads as `unknown`). The host sends it on `openSuggestions` and again whenever the feed or the mutes change. An update's progress is `updateProgress(id:state:logTail:)`; `UpdateState` is `running`, `succeeded`, `failed(status:)` (124: stopped after 15 minutes; 126: did not run to its end) or `refused(_:)` with the reason. `logTail` is the whole log so far, at most 64 KiB of clean lines. `snoozeSuggestion` takes `days` 1 or 7 only. `runSuggestedUpdate(id:facts:proof:)` carries the item's facts as the card showed them; the host runs nothing unless they are still the stored and the freshly checked ones. `logTail` arrives while the update runs, at most every 250 ms. See [supervisor.md](supervisor.md#acting-on-a-suggestion).

`ProjectSupervisorState.suggestions` lists the project's suggestions feed (`Suggestion`, see [supervisor.md](supervisor.md#the-feed)) in feed order, at most 50 (`ProjectSupervisorState.maxSuggestions`). A state from an older host has no `suggestions` field; it, and a `suggestions` that is not a list, decode as none. One malformed item is left out and the others are kept.

### Standing grants

Sent only to a host that announces `HostFeature.grants`. See [supervisor.md](supervisor.md#grants).

| Client message | Answer |
|---|---|
| `openGrants` | Subscribes this client: the answer is `grants(GrantsState)`, sent again on every change |
| `giveGrant(draft:proof:)` | The user gives a grant (`GrantDraft`). From a laptop it needs `PresenceStatement.giveGrant(draft)`; any refusal is "confirm on this Mac to give a grant". Refused while grants are off ("grants are off; turn them on in Settings › Supervisor"), for an unlisted project, for a goal that is not an active goal of the project, and while the project has a live grant of that kind ("this project already has a live grant of that kind; revoke it first"). Nothing on success |
| `revokeGrants(id:interruptSessions:)` | Revokes grant `id`, or every grant when nil. `interruptSessions` (default false) also interrupts the working sessions they covered. Nothing on success |
| `auditEntries` | `auditEntries([GrantActivity])`: the audit, newest first, at most 512 rows |
| `sendProposedReply(messageId:projectPath:text:)` | **Send to session** on a proposed message. The host claims the message once (against other clicks and a grant) and sends its stored text, only when it is exactly `text`, through `sendText`'s own checks. Errors: "that message was already sent" (code `refused`), "that message differs from the one proposed; send it from its card", "unknown proposed message", "that session is not in this project". Nothing else on success but `sendText`'s own answers |

| Server message | When |
|---|---|
| `grants(GrantsState)` | After `openGrants`, and to every client that opened them on each give, revoke, use, expiry, end or switch: `enabled`, the `live` grants, the `sessions` started under a grant, and `starts` (each session with the proposal it carried out; absent from an earlier host). Each list is cut to 512 |
| `auditEntries([GrantActivity])` | The answer to `auditEntries`. A used row has `outcome` (`started`, `sent`, `interrupted`, `compacted`, `refused`; `unknown` from a newer host) and `messageId`, when the host can read its proposal |

### Is it helping?

`ClientMessage.supervisorHelping` asks for the Supervisor's last seven days, counted by the host from what it stores ([supervisor.md](supervisor.md#is-it-helping)). The answer is `ServerMessage.supervisorHelping(HelpingReport)` (`Sources/MCProtocol/SupervisorHelping.swift`), or `storeFailure`:

| Field | Meaning |
|---|---|
| `since`, `until` | The week counted |
| `cards` | Per `CardKind` shown: `shown`, `accepted`, `dismissed`, `left` |
| `feedShown`, `feedPutAway` | Feed items first shown in the week, and of those the ones dismissed or snoozed |
| `stepsDone` | Board steps whose session ended in the week |
| `reviewLatency`, `reviewsCounted` | The median seconds from a session finishing to its review, nil when none was reviewed, and how many were counted |
| `turns`, `dollars` | The Supervisor's runs in the week and their cost |
| `underused` | Kinds accepted under 30% over two weeks |

`CardKind` names the recorded `ThreadAction` cases (`savePlan`, `startBrief`, `startBriefs`, `saveNote`, `retireNote`, `giveGrant`, `replyToSession`, `sessionControl`); a kind from a newer host reads `unknown`. The report holds no text. A weekly briefing's feed item (`Suggestion`, kind `briefing`) carries the host's figures after a line break in `detail`; `Suggestion.briefingParts` splits them, and an older client shows them as part of the detail.

### The assistant's messages

Sent only to a host that announces `HostFeature.supervisorAssistant`; a host without a supervisor answers each with "supervisor not available". See [supervisor.md](supervisor.md#the-board-on-the-wire) and [Proposal records](supervisor.md#proposal-records).

| Client message | Answer |
|---|---|
| `openBoard`, `closeBoard` | Subscribes to or leaves the board. The answer is empty; the client's channel then gets `boardState`, then a `goalUpdated` for each goal that did not fit it |
| `saveGoal(Goal)` | A new goal with no steps, or a new title, status or Follow for an existing one. Nothing on success |
| `setStep(id:status:)` | The user's mark (`ManualStatus`) on a step |
| `removeGoal(id:)` | Removes a goal and its plan; board clients get `goalRemoved` |
| `followGoal(id:on:)` | The goal's Follow switch |
| `orderGoals(ids:)` | The user's order of one listed project's open goals (or of the open goals of no project): 1 to 64 ids (`BoardLimits.orderedGoals`), each once, exactly those open goals; closed goals are not ordered. Board clients get `goalsOrdered`. Needs `assistantEdits` |
| `reviseBrief(proposalId:brief:revised:)` | A brief the user edited on the start sheet. The host checks it (same workflow and step, an effort only with a model, the agent's catalog, a free step, not started, at most 16 revisions) and stores it; the answer is its `newSessionDraft` with `StartOrigin.revision`. Needs `assistantEdits` |
| `actOnProposal(id:selection:proof:)` | Carries out a proposal record by its id. A plan or a note: nothing on success. A brief or a batch: one `newSessionDraft` per chosen brief. `selection` (positions; nil is every brief) and `proof` default to nil. From a laptop, a plan, a note or a note's retirement needs `proof` for `PresenceStatement.actOnProposal` of the stored action ([presence-and-phone.md](presence-and-phone.md)) |
| `dismissProposalRecord(id:)` | Dismisses an open record |
| `editNote(id:text:)`, `confirmNote(id:)` | Changes or confirms a note, project or global. Nothing on success |
| `openMemory`, `closeMemory` | Subscribes this client to every note, or stops. `openMemory` is answered with `memoryNotes`; "store failure" when the notes cannot be read. Needs `memoryView` |

Errors are plain text: "unknown proposal", "that proposal was already carried out", "that proposal was dismissed", "that proposal is out of date; ask the Supervisor again" (with the reason in brackets when the check at the click failed), "the plan changed since this was drafted; ask the Supervisor to draft it again", "choose which sessions to start", "those sessions were already started", "a grant is given from its sheet, not from the card" (for a proposed grant), "unknown goal", "unknown step", "the goal changed since you last saw it", the notes' errors above, and "store failure". A structured error names the proposal, goal, step or note id as its item (`Sources/MCProtocol/HostError+Requests.swift`).

| Server message | When |
|---|---|
| `boardState([GoalWithSteps])` | After `openBoard`, before any `goalUpdated` to that client: open goals first, each step with its host-derived status. One line of at most `BoardWire.maxStateBytes` (64 KiB): the goals that do not fit, from the first one that does not, follow as `goalUpdated` (`BoardWire.messages`) |
| `goalUpdated(GoalWithSteps)`, `goalRemoved(UUID)` | To every board client after each change |
| `goalsOrdered([UUID])` | To every board client after `orderGoals`: those goals, in that order, in the places they held |
| `proposalUpdated(SupervisorProposal)` | To the thread's clients after the message that proposes it, after `projectState` or `supervisorThread` for the shown messages that have a record, and whenever its state changes |
| `globalNotes([SupervisorNote])` | To the panel's clients: on `openSupervisor` when there are global notes, and after each change of them |
| `memoryNotes(notes:more:)` | To the memory view's clients: on `openMemory`, and after each successful note request or act on a proposal. The global notes, then each listed project's. One line of at most `MemoryWire.maxBytes` (512 KiB): `more` counts the notes left out |

`newSessionDraft` has two optional fields, `brief` (`SessionBrief`) and `origin` (`StartOrigin`). A brief's draft carries both; an older host sends neither and an older client ignores them. A current client starts a brief's draft at once only when it acted on that record and row itself, and opens nothing for any other brief's draft ([supervisor.md](supervisor.md#the-clients-board-and-cards)). `StartOrigin` has two more optional fields: `revision` (the stored revision of the brief a start carries, from `reviseBrief`) and `batch` (the ticked rows of a batch, in the order one proof signed them, `PresenceStatement.startBriefs`). An older host ignores both. `deleteSupervisorNote` with an empty `projectPath` deletes a global note.

### The Supervisor's streamed answers

Assistant spec §8.6; the behaviour is in [supervisor.md](supervisor.md#streaming-stop-and-new-conversation). Types in `Sources/MCProtocol/ThreadStreaming.swift`. A thread is named by its key: a listed project's path, or `ThreadMessage.globalThread` (`mc:global`) for the panel.

| Message | Meaning |
|---|---|
| `threadDelta(thread:messageId:offset:text:)` | More text of the reply `messageId` being written: `text` goes after the first `offset` Unicode scalars of the client's draft. Offset 0 starts the draft again (a new request of the turn). A client whose draft is not `offset` scalars long keeps what it has and waits for the whole reply |
| `threadActivity(thread:messageId:activity:)` | `ThreadActivity.tool(name:phase:)` (`running`, `finished`, `refused`; a registered tool's name, at most 64 bytes), or `.ended`: the turn is over with no reply, and the draft goes |
| `threadMessage` | As before. A Supervisor reply has the id its deltas were sent under and replaces the draft, so a missed delta costs nothing |
| `stopSupervisorTurn(thread:)` | Stops the turn in flight in the thread, once; the turn's own end answers it. When no turn holds the thread, the answer is `threadActivity(thread:messageId:activity: .ended)` with a fresh id, so the asker stops waiting |
| `newSupervisorConversation(thread:)` | Starts the thread afresh: no answer, then `supervisorThread` or `projectState` to the thread's clients. Errors: "the supervisor is still answering", "unknown project", "store failure" |

The host sends the two server messages only to clients that announced `ClientFeature.threadDeltas`; an older client would skip them anyway (`decodeKnown`). A client sends the two client messages only to a host that announces `HostFeature.supervisorStreaming` (`ClientMessage.requiredFeature`). `SupervisorBudget` has an optional `today` (`UnattendedToday`: `scheduledUSD`, `scheduledCeilingUSD`, `wakes`, `maxWakes`), absent from an older host.

## Structured sessions (version 3)

> This area is being rebuilt. See [session-engine-structured.md](session-engine-structured.md). This section describes the wire types that exist in the code today. The host does not drive sessions through them yet.

### Types

- `Sources/MCProtocol/AgentCatalog.swift`: `SessionCatalog` (a session's commands, agents, models, modes and MCP servers), `AgentCommandInfo` (with `Source`, `Surface` and `Route`), `McpServerInfo`, `Mention`, `FileMatch`, `InputState`.
- `Sources/MCProtocol/SessionCommands.swift`: `SessionCommand` (27 commands, each with a `SessionCommand.Name`), `ReviewTarget`, `CommandOutput`. `SessionCommand.allSamples` holds one command of every name, for tests.
- `Sources/MCProtocol/Questions.swift`: `FormPrompt` and `FormField` (kinds `text`, `number`, `boolean`, `choice`). `QuestionItem` gains `secret` (default `false`) and `id`.
- `Sources/MCProtocol/Timeline.swift`: `TimelineItem.Kind.notice(text:)`. `TimelineItem.author` (`MessageAuthor`: `supervisor`, or `unknown` for a value a reader does not know; absent means the user's) marks a `userMessage` a standing grant sent; an older reader ignores the key. `ToolCall` gains `parentToolUseId`, `userModified` and `summaryIsWhole` (a command's summary is the whole command; absent from an older host, and then a reader treats the summary as part of the command), and later `tokens`: a subagent call's token count as last reported (`TokenCount`: a whole number from 0 to 2^50; anything else decodes as nil).
- `Sources/MCProtocol/Models.swift`: `PermissionMode.plan`, `SessionDrive`, `SessionRestriction`, `DecisionScope`, and the new `SessionInfo` and `DecisionRecord` fields listed under [Core models](#core-models).

### Messages

| `ClientMessage` | Meaning |
|---|---|
| `runCommand(sessionId:command:proof:)` | Run a `SessionCommand` on the session's agent |
| `setSessionMode(sessionId:mode:proof:)` | Switch the session's permission mode |
| `searchFiles(sessionId:query:requestId:)` | The agent's file search |
| `openInTerminal(sessionId:interrupt:proof:)` | Hand the conversation to the agent's terminal UI |
| `returnFromTerminal(sessionId:proof:)` | End the terminal hand-off |
| `cancelInput(sessionId:clientId:)` | Take back a message the agent has not taken yet |
| `retryLingeringCheck`, `skipLingeringCheck(proof:)` | The banner's Retry and "Continue without checking" while the host cannot check for old terminal sessions; the second from a laptop with a presence proof |
| `endLingeringSessions(ids:proof:)` | End the listed agents that run without Octopod (the banner's End and End all); sent only to a host that listed them. From a laptop with a presence proof for exactly these ids |

| `ServerMessage` | Meaning |
|---|---|
| `sessionCatalog(SessionCatalog)` | What a session offers |
| `fileMatches(sessionId:requestId:items:)` | The answer to `searchFiles` |
| `commandOutput(sessionId:command:output:)` | The answer to `runCommand` |
| `inputState(sessionId:clientId:state:)` | What became of a sent message |
| `lingeringCheckFailed(Bool)` | True while the host's check for old terminal sessions has failed again and again and nothing is resumed; after the snapshot while true, and to every client on a change |
| `lingeringSessions([LingeringSession])` | The agents that run on the Studio without Octopod (`Sources/MCProtocol/LingeringSessions.swift`): terminal sessions from before the update, and agents the host cannot take over. Sent after the snapshot when not empty, and to every client when it changes. Ids are at most 160 bytes, names and folders are cleaned by `TextSanitizer`, a conversation id that is not a UUID is dropped, and a kind a client does not know decodes as `unknown` (shown, never ended). At most 64 |

The Agents view adds no message. It reads `SessionInfo.backgroundTasks` and the conversation's
tool calls, and stops or reads a task with `runCommand(.stopTask(id:))` and
`runCommand(.taskOutput(id:))`. Each stop carries a `requestId`; a `commandOutput` that echoes
it, or a `failure` whose `HostErrorSubject.requestId` names it, settles that stop. An answer
without one (an older host) settles the oldest stop still awaited in that session
([client-structured-sessions.md](client-structured-sessions.md#agents-view)).

Two existing messages gained optional fields:

- `sendText`: `clientId`, `mentions`, `queue`, `proof` (a laptop's proof for text that needs one, [presence-and-phone.md](presence-and-phone.md#what-needs-a-proof)).
- `decide`: `scope`, `form`, `switchMode`.

Without the new fields both encode exactly as in version 2.

### Values a peer does not know

Every field added to an existing type is optional on decode. A missing field takes its default. A malformed one reads as absent.

| Type | A value this side does not know reads as |
|---|---|
| `PermissionMode` | `.rules` |
| `SessionDrive` | `.structured` |
| `SessionInfo.restriction` | `nil` |
| `DecisionScope` | `.once`, the narrowest |
| `InputState` | `.queued` |
| `TimelineItem.Kind` | `.unknown` |
| `AgentCommandInfo.Source`, `AgentCommandInfo.Surface`, `McpServerInfo.State` | `.unknown` |
| `CommandOutput` | `.unknown` |
| `SessionCommand.Name` | `.unknown`, which is not in `allCases` |
| `SessionCommand` | `.unknown`. So does a known command whose arguments do not decode |
| `ReviewTarget` | `.unknown` |
| `Mention.Kind` | `.unknown` |
| `FormField.Kind` | `.unknown` |

`SessionCommand`, `ReviewTarget`, `FormField.Kind` and `CommandOutput` are read by hand in the shape Swift synthesises (`WireCase` and `WireKey` in `Sources/MCProtocol/SessionCommands.swift`). They refuse only a value that is not a JSON object. So no nested value of these types ends a connection.

What each side does with an unknown value:

- **Command.** `SessionCommand.isUnknown` is true for `.unknown` and for `.review(.unknown)`. `HostEngine.handle` answers `runCommand` with such a command with `error("unsupported command")`.
- **Mention.** `[Mention].known` drops the mentions of an unknown kind. The message itself is kept.
- **Form field.** A form keeps every field it can read. A field of an unknown kind stays in `FormPrompt.fields` with kind `.unknown`, so a client can show it as unsupported. `FormPrompt.canBeAccepted` is false when a required field has an unknown kind: the user cannot fill it in, so the form can only be declined. A form that does not decode at all still reads as `nil` in `DecisionRecord.form`.
- **Catalog.** `SessionCatalog` decodes leniently. A missing list is empty. A command, model or MCP server that does not decode is left out. A command whose route is `.native(.unknown)` is left out. A repeated mode is dropped.

### What the host and the client do today

- `HostEngine.handle` (`Sources/MCHost/Engine/HostEngine+Messages.swift`) serves `runCommand`, `setSessionMode`, `searchFiles` and `cancelInput`, and the `clientId`, `mentions` and `queue` of `sendText` ([session-engine-structured.md](session-engine-structured.md#engine-composer-commands-catalog-and-usage)). It answers `openInTerminal` and `returnFromTerminal` with `error("not available")`. A `setSessionMode` that is not to a narrower mode is checked for a laptop's presence proof first. `decide`'s `scope`, `form` and `switchMode` are honoured where the decision's request allows them ([rules-and-decisions.md](rules-and-decisions.md#deciding)).
- The host sends `sessionCatalog`, `fileMatches`, `commandOutput` and `inputState`, and announces `HostFeature.structuredSessions` and `HostFeature.confirmsInput` in its snapshot. `confirmsInput` says every `sendText` with a `clientId` is answered with its `inputState` or an error, a repeated `clientId` is acknowledged and not sent again, and every `cancelInput` is answered `dropped` or `delivered`.
- `runCommand` carries an optional `requestId`, and the host echoes it on that request's `commandOutput(sessionId:command:output:requestId:)`. Both are nil from a peer that predates them.
- `SessionCatalog.apps` (Codex's apps, for the `@` picker) decodes as empty when missing or unreadable. `AgentStatus.unusableReason` is optional. `PresenceStatement` has `command(sessionId:command:)` (the command as sorted-key JSON, hashed) and `setMode(sessionId:mode:)`. `SessionCommand.needsPresence` and `PermissionMode.breadth` / `isNarrower(than:)` are the client's side of the host's presence rules.
- `AppModel.apply` (`Sources/MCUI/Model/AppModel.swift`) reads `sessionCatalog`, `inputState`, `commandOutput` and `fileMatches` (see [client-structured-sessions.md](client-structured-sessions.md)).
- `interrupt` reaches the driver of a session that has a live agent (`HostEngine.interruptTurn`), and what the session had pending expires first.
- The client's timeline (`Sources/MCUI/Model/Timeline/TimelineStore.swift`) does not draw a `notice` item.
- The drivers map `PermissionMode.plan` to Claude Code's `--permission-mode plan` (`ClaudeLaunch.modeValue`) and to Codex's plan collaboration mode, read-only (`CodexLaunch.policy`).
- The New session pickers offer `PermissionModeStyle.startModes`: rules, accept edits, plan and bypass, keys 1–4 (`Sources/MCUI/Views/PermissionModeViews.swift`).

## Text that crosses the wire

The protocol target also holds the checks both sides share:

- `TextSanitizer` (`Sources/MCProtocol/TextSanitizer.swift`, `TextSanitizer+Multiline.swift`, `TextSanitizer+Clusters.swift`) and `ScalarFilter` clean text for display.
  - `ScalarFilter` hides controls, format characters, private-use and unassigned scalars, line and paragraph separators, every default-ignorable code point (U+034F, U+17B4, U+17B5, U+180B–U+180F, the Hangul fillers and the like), tags and variation selectors.
  - It also drops what is past a per-base limit (`ScalarFilter.Kind.excess`): nonspacing and enclosing marks beyond four per base, spacing marks beyond three, viramas (canonical combining class 9) beyond five per stack, and regional indicators beyond sixteen in a row (a long run is slow to lay out). A base right after a virama joins its stack; a space or a base without a virama starts a new one. The limits are loose on purpose: real Tibetan, Arabic, Hebrew and Sanskrit pass, and the cards' layout check refuses what still draws badly.
  - A Character with more than `TextSanitizer.maxScalarsPerCharacter` (8) scalars or more than one Prepend scalar is replaced whole: by U+FFFD in `plain` and `multiline`, by its scalars as `\u{XXXX}` tokens in `reveal` (which then sets `hadHiddenCharacters`). Replacing it whole never merges what is left with a neighbour, so sanitizing a sanitized text changes nothing.
  - `plainResult` and `multilineResult` return a `SanitizedText` with `capped`: whether a per-base limit or the Character bound changed the text, from the pass that made it. Removing hidden scalars and escape sequences is not a cap. `FormSchema` and `CardText.plainResult` (the approval and form cards) treat a capped text as not whole, and compare texts as UTF-8 (`utf8.elementsEqual`).
- `EscapeSequence` recognises terminal escape sequences.
- `ShellQuote` quotes one argument for the remote shell and says which arguments are safe.
- `HostAddress` validates an ssh destination so it can never be read as an option.
- `SessionTitle` checks a session name the user typed.
- `JSONValue` is the untyped JSON used for tool inputs and agent payloads.
