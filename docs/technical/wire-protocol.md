# Wire protocol

The app and the host talk JSON lines over a Unix socket. The types live in `Sources/MCProtocol/`. The same protocol runs on the Studio (a direct socket) and from the laptop (the socket, reached through ssh).

There are two sockets, both in the host folder:

| Socket | Server | Peer | Lines |
|---|---|---|---|
| `control.sock` | `ControlServer` (`Sources/MCHost/Engine/ControlServer.swift`) | the app, `mc-relay` | `ClientMessage` in, `ServerMessage` out |
| `hook.sock` | `HookIntake` (`Sources/MCHost/Engine/HookIntake.swift`) | `mc-hook` | one `HookEnvelope` in, at most one `HookReply` out |

The hook socket belongs to the tmux session engine. See [session-engine-tmux.md](session-engine-tmux.md).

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

`ControlServer.encode` never fails a connection over a large decision detail. It tries three encodings in order:

1. The message as it is.
2. Every decision detail cut to 256 bytes plus `…` (`ControlServer.shrunkDetailBytes`).
3. Every decision detail replaced by `(detail too large)` (`ControlServer.droppedDetail`).

A record whose detail changed is marked `detailTruncated`. The UI never offers Approve for such a record. Only events carry details, so only `ServerMessage.event` is rewritten (`ServerMessage.mappingDetails`).

## Message shapes

`ClientMessage` and `ServerMessage` are Swift enums with synthesised `Codable`. On the wire a case is an object with one key, the case name. Its value holds the labelled fields, or `_0`, `_1` for unlabelled ones.

```
{"ping":{"nonce":7}}
{"event":{"_1":{"sessionRemoved":{"id":"…"}},"seq":41}}
```

`HostEvent` has hand-written coding with the same shape (`Sources/MCProtocol/Messages.swift`). It differs in two ways:

- An event case this side does not know decodes as `HostEvent.unknown`. The stream goes on. `.unknown` is never encoded.
- A snapshot's missing `resolved` and `protocolVersion` fields take defaults.

## Connection lifecycle

`ControlServer.serve` handles one connection.

1. **Relay hello, optional.** `mc-relay` writes `ClientMessage.relayHello` before any client byte. The host honours it only as the first line, and only when `RelayPeerCheck` says the connecting process runs the host's own copy of `mc-relay`. Otherwise it answers `error("relay hello refused")` and closes. A `relayHello` anywhere else gets `error("unexpected relay hello")`.
2. **Hello.** The client sends `hello(cursor:protocolVersion:)`. The host calls `HostEngine.subscribe` and streams events. A second `hello` gets `error("already subscribed")`.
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
| A request the host refuses | `error(<reason>)` or the feature's own error message |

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
4. `supervisorBudget`, when the supervisor exists.

A snapshot carries:

- every session;
- at most `HostEngine.maxSnapshotPending` (200) pending decisions, oldest first;
- at most `HostEngine.maxSnapshotResolved` (50) resolved decisions, newest first, with their `detail` emptied;
- `protocolVersion`;
- `features`: the sorted raw values of `HostFeature.current`.

The snapshot is stored as an event at most once per `HostEngine.snapshotInterval` (60 s). A snapshot built sooner is sent with the current `lastSeq` and is not stored.

### The cursor

The client sends the last `seq` it saw in `hello(cursor:)`. **The host does not use it.** `subscribe(from:)` always answers with a fresh snapshot and never replays stored events. The doc comment on `HostConnection` still says the host replays what was missed. The code does not.

On the client, `HostConnection.deliver` (`Sources/MCClient/HostConnection.swift`) applies these rules:

- A snapshot is always delivered and resets `lastSeq`.
- A `usage` event is always delivered.
- Any other event at or below `lastSeq` is dropped as a duplicate.

### Slow subscribers

Each subscriber has a buffer of `HostEngine.subscriberBuffer` (1 024) messages. `broadcast` drops a subscriber whose buffer is full. `ControlServer` then closes the connection. The client reconnects and starts again from a snapshot.

## Versions and features

- `ProtocolVersion.current` is `2`. Version 2 added `DecidedBy.phone`.
- The client reads the snapshot's `protocolVersion`. If it is higher than its own, the client stops reconnecting and shows `HostConnection.updateMessage`. When a newer snapshot does not decode at all, `HostConnection.announcedVersion` still reads the version from the raw line.
- `HostFeature` (`Sources/MCProtocol/HostFeature.swift`) lists optional abilities. The only one is `ping`. The client reads `features` from the raw snapshot line with `HostFeature.announced(in:)` and pings only a host that announces it.

Compatibility inside one version rests on optional fields:

- New fields are optional and omitted when `nil`.
- Enums with an `unknown` case decode unknown raw values to it: `SessionStatus`, `AgentKind`.
- `PermissionMode` decodes an unknown value as `.rules`, the mode that asks the most.
- `SessionInfo` and `DecisionRecord` have hand-written decoders that default missing fields.

## Client messages

All cases of `ClientMessage`, grouped by area. Each area's page describes the behaviour.

| Area | Messages |
|---|---|
| Link | `hello`, `ping`, `relayHello` |
| Decisions | `decide`, `answerQuestion`, `answerTrustPrompt` |
| Sessions | `startSession`, `renameSession`, `sendText`, `sendNow`, `interrupt`, `retire`, `resumeSession`, `setSessionModel`, `restartSession`, `resumeConversation` |
| Projects | `listProjects`, `listConversations`, `fetchProjectLogo`, `findProjectLogos`, `setProjectLogo` |
| Project sources and projects | `listProjectSources`, `previewProjectSource`, `browseDirectory`, `addProjectSource` (with `kind: project`, an explicit project), `removeProjectSource` (a source or a project, by stored or full path) |
| Timeline | `watchTimeline`, `unwatchTimeline` |
| Supervisor | `openProject`, `closeProject`, `refreshProjectSummary`, `requestIdeas`, `acceptIdea`, `dismissIdea`, `dismissProposal`, `sendThreadMessage`, `openSupervisor`, `closeSupervisor`, `sendSupervisorMessage` |
| Agents | `listAgents`, `beginLogin`, `submitLoginCode`, `cancelLogin`, `updateAgent` |
| Git | `gitStatus`, `previewGitAction`, `confirmGitAction` |
| Review | `listChanges`, `fileDiff`, `readFile` |
| Health | `watchHealth`, `unwatchHealth` |
| Ports | `watchPorts`, `unwatchPorts`, `authorizeForward` |
| Artifacts | `listArtifacts`, `pinArtifact`, `unpinArtifact`, `readArtifactChunk`, `prepareArtifactDownload`, `readDownloadChunk`, `releaseArtifactDownload` |
| Attachments | `beginAttachment`, `attachmentChunk`, `endAttachment`, `cancelAttachment` |
| Housekeeping | `scanLeftovers`, `cleanUpLeftovers` |

Six messages can carry a `PresenceProof`: `decide`, `startSession`, `resumeConversation`, `answerTrustPrompt`, `addProjectSource` and `removeProjectSource`. See [presence-and-phone.md](presence-and-phone.md).

## Server messages

All cases of `ServerMessage`.

| Area | Messages |
|---|---|
| Link | `event`, `error`, `pong` |
| Projects | `projects`, `conversations`, `projectLogo`, `projectLogoCandidates` |
| Project sources | `projectSources` (each folder's `suggestions` ride in its `ProjectSourceStatus`; absent from an older host), `projectSourcePreview`, `directoryListing` |
| Timeline | `timeline` |
| Supervisor | `projectState`, `ideaUpdated`, `threadMessage`, `projectSummary`, `supervisorBudget`, `newSessionDraft`, `supervisorThread` |
| Agents | `agentInventory`, `sessionLifecycle`, `loginPrompt`, `loginCompleted`, `loginFailed`, `agentUpdate` |
| Git | `gitInfo`, `gitActionPreview`, `gitActionResult` |
| Review | `changes`, `fileDiff`, `fileChunk` |
| Health | `health` |
| Ports | `ports`, `forwardAuthorized`, `signInLinks` |
| Artifacts | `artifacts`, `artifactChunk`, `artifactPrepared`, `artifactError` |
| Attachments | `attachmentProgress`, `attachmentStored`, `attachmentError` |
| Housekeeping | `housekeeping`, `housekeepingResult` |

Three kinds of delivery exist:

- **Reply:** to the requesting connection, from `HostEngine.handle`.
- **Broadcast:** to every subscriber, through `HostEngine.broadcast`. Events, `projects` after a change, `supervisorBudget`, `housekeeping`, `projectSources`.
- **Push:** to one client's `ClientOutbox`. Timeline items and supervisor updates.

## Core models

`Sources/MCProtocol/Models.swift`:

- `SessionInfo`: `id`, `name` (the tmux name), `projectPath`, `status`, `lastActivity`, `task`, `agent`, `permissionMode`, and the optional `needsTerminal`, `model`, `contextUsedPercent`, `costUSD`, `trustPrompt`, `backgroundTasks`, `title`. `displayName` is `title ?? name`.
- `SessionStatus`: `working`, `waitingOnMe`, `idle`, `done`, `errored`, `interrupted`, `unknown`.
- `AgentKind`: `claude`, `codex`, `unknown`.
- `PermissionMode`: `rules`, `acceptEdits`, `bypass`.
- `DecisionRecord`: `id`, `sessionId`, `requestId`, `toolName`, `headline`, `detail`, `status`, `decidedBy`, `reason`, `createdAt`, `decidedAt`, `ruleReason`, `detailTruncated`, `question`.
- `DecisionStatus`: `pending`, `allowed`, `denied`, `expired`.
- `DecidedBy`: `rule(String)`, `user`, `phone`.
- `Verdict`: `allow`, `deny`.
- `ProjectInfo`: `name`, `path`, `logoHash`, `hasGit`.

Other payload types sit in the file named after their area: `Artifacts.swift`, `Attachments.swift`, `Git.swift`, `Review.swift`, `Health.swift`, `Housekeeping.swift`, `Lifecycle.swift`, `Ports.swift`, `SignIn.swift`, `Supervisor.swift`, `SupervisorContext.swift`, `Timeline.swift`, `Questions.swift`, `ProjectSources.swift`, `ProjectLogos.swift`, `Presence.swift`, `ClientDevice.swift`.

## Text that crosses the wire

The protocol target also holds the checks both sides share:

- `TextSanitizer` (`Sources/MCProtocol/TextSanitizer.swift`, `TextSanitizer+Multiline.swift`) and `ScalarFilter` clean text for display.
- `EscapeSequence` recognises terminal escape sequences.
- `ShellQuote` quotes one argument for the remote shell and says which arguments are safe.
- `HostAddress` validates an ssh destination so it can never be read as an option.
- `SessionTitle` checks a session name the user typed.
- `JSONValue` is the untyped JSON used for hook payloads and tool inputs.

## The hook socket

`mc-hook` opens one connection per hook, writes one `HookEnvelope` line and, for a permission request only, waits for one `HookReply`.

- `HookEnvelope`: `kind` (`HookKind`), `sessionId` (the session's `MC_SESSION_ID`), `requestId` (a UUID made once per invocation and re-sent on retry), `payload` (`JSONValue`).
- `HookReply`: `verdict` (`nil` means no decision), `message`, `requestId`, `updatedInput`.
- `HookIntake` allows 256 connections (`HookIntake.maxConnections`). A connection that sends no line within 5 s is closed.

`mc-hook` ignores a verdict whose `requestId` does not match the request it sent.
