# Presence, notifications and phone approvals

This page covers how the host knows who is asking, how the user is told that a session needs them, and how a decision can be answered from a phone.

| Area | Host code | Client code |
|---|---|---|
| Presence proofs | `Sources/MCHost/Engine/PresenceGate.swift`, `HostEngine+Presence.swift` | `Sources/MCAccess/PresenceKeyStore.swift`, `Sources/MCUI/App/PresenceSigner.swift`, `Sources/MCUI/Model/AppModel+Presence.swift` |
| New devices | `Sources/MCHost/Engine/HostEngine+Clients.swift`, `NewDeviceLimiter.swift`, `RelayPeerCheck.swift` | `Sources/MCUI/App/NotificationRouter.swift` |
| Phone pushes | `Sources/MCHost/Notify/`, `Sources/MCHost/Attention/` | |
| macOS notifications and "Needs you" | | `Sources/MCUI/App/NotificationRouter*.swift`, `Sources/MCUI/Model/Attention/` |
| App lock | | `Sources/MCUI/App/AppLock.swift` |

The threat model and what these controls promise are in [SECURITY.md](../../SECURITY.md).

## Local and remote connections

Every control connection has a `ConnectionPresence` (`PresenceGate.swift`):

- `local`: the Studio's own window, connected straight to the socket.
- `remote(key:)`: a connection that `mc-relay` announced with `relayHello`. The key is the laptop's presence key from its `authorized_keys` line, or `nil`.

`ControlServer` sets it from the connection's first line. A `relayHello` counts only when `RelayPeerCheck` confirms that the connecting process runs the host's own `mc-relay`. It asks the kernel for the peer's pid (`LOCAL_PEERPID`) and that pid's executable (`proc_pidpath`).

## Presence proofs

A presence proof shows that a person was at the laptop when a sensitive request was made. Types are in `Sources/MCProtocol/Presence.swift`.

### The key

- `PresenceKeyStore` (`Sources/MCAccess/PresenceKeyStore.swift`) makes a P-256 key inside the laptop's Secure Enclave. Its access control is `.privateKeyUsage` and `.userPresence`, so it signs only after Touch ID or the account password.
- The file on disk holds the Enclave's wrapped blob. It is usable on that Mac's Enclave only. It is mode 0600.
- The public half travels as `PresenceKeyText`: the 64-byte raw point in base64url, 86 characters.
- It is enrolled by writing it into the Studio's `authorized_keys` line as `mc-relay --presence <key>`. So only someone who could already edit that file can enroll one.
- `mc-relay` reports it to the host in `relayHello(presenceKey:)`.

### What needs a proof

`HostEngine.presenceStatement(for:)` lists the sensitive requests. Each maps to a `PresenceStatement`.

| Request | Statement |
|---|---|
| `decide` with `allow`, for a pending request the rules escalated, and any `decide` with `allow` and `scope: .session` | `approve(id:detailHash:)`, built by `PresenceStatement.approve(_:scope:form:switchMode:)`. The client signs both (`AppModel.signsApproval(of:scope:)`) |
| `setSessionMode` to any mode that is not narrower than the session's own (`HostEngine.modeStatement`) | `setMode(sessionId:mode:)`, signed as `mode\|<mode>\|<sha256 of the id>`. The client signs it (`AppModel.sendMode`), after the user confirmed "Allow everything" for `bypass`; a declined prompt sends nothing and the chip goes back |
| `startSession` or `resumeConversation` in `acceptEdits` or `bypass` (`PermissionMode.runNeedsPresence`; `rules` and `plan` need none, on the host and in the client's `AppModel.sendStart`) | `start(projectPath:mode:agent:prompt:conversationId:isolation:model:effort:)`, signed as `start-bound\|<mode>\|<sha256 of the path>\|<sha256 of the agent, the prompt, the conversation id being resumed, the isolation, the model and the effort, as the request carries them>`. The host builds it from the request (a `startSession` has no conversation id; a `resumeConversation` has no prompt and no isolation), so a proof for one prompt, agent, conversation, checkout, model or effort never fits another. A laptop that does not announce `ClientFeature.boundPresence` and is refused for a missing or unmatched proof of a bound start or a note change is told to update Octopod (`HostEngine.oldLaptopRefusal`). A laptop signs the older `start\|<mode>\|<sha256 of the path>` form only for a host that does not announce `HostFeature.boundPresence` |
| `startSession` of a supervisor proposal's brief (its `origin` names a `proposalId`), in any mode | `startBrief(proposalId:brief:briefHash:)`, built by `PresenceStatement.startBrief(proposalId:brief:content:)` and signed as `brief-start\|<proposal id, lowercase>\|<brief index>\|<sha256 of the brief's JSON, sorted keys>`. The host builds it from the brief it stored with the record (`HostEngine.storedBriefStart`, from `SupervisorService.storedBrief`, read without the actor). A start whose stored content cannot be found (no supervisor, an unknown record, row or revision, or a store that cannot be read) is refused outright, from any connection, before presence is checked: no statement is built for it. The client signs the brief its card showed when the host's draft for it arrives (`AppModel.startProposedBrief`); a declined prompt sends nothing. A start of a revision the user made on the start sheet (`StartOrigin.revision`) is bound to that stored revision's content |
| `startSession` of a row of a batch (`StartOrigin.batch`, from a host with `assistantEdits`) | `startBriefs(proposalId:rows:listHash:)`, built by `PresenceStatement.startBriefs(proposalId:rows:contents:)` and signed as `briefs-start\|<proposal id>\|<count>\|<rows, comma-separated>\|<sha256 of the briefs' content hashes, one per line>`. The host rebuilds it from the stored briefs of `batch` (1 to 4 distinct rows, the start's row among them, no revision). Any other list is refused outright ("that batch does not match its proposal; start it from its card"). One proof covers every row it lists: `PresenceGate.check(use:)` spends it once per row (`brief <n>`), so a row cannot start twice with it and an unlisted row never. The client signs once at **Start selected (n)** (`AppModel.actOnBatch`). A row whose draft comes again after its proof was used, or more than 90 seconds after it was made (`BatchProof.fits`), is proven on its own with `startBrief`, so a retry never meets "already used" |
| `giveGrant` (a standing grant, [supervisor.md](supervisor.md#grants)) | `giveGrant(draftHash:)`, built by `PresenceStatement.giveGrant(_:)` and signed as `grant-give\|<sha256 of the draft's JSON, sorted keys>`: a proof of one scope, project, goal or duration never gives another. Any refusal answers "confirm on this Mac to give a grant". On the Studio itself the client asks for Touch ID or the Mac's password first |
| `actOnProposal` of a plan, a note or a note's retirement ([supervisor.md](supervisor.md#acting-by-id)) | `actOnProposal(proposalId:actionHash:)`, built by `PresenceStatement.actOnProposal(proposalId:action:)` from the record the host stored and signed as `proposal-act\|<record id>\|<sha256 of the action's JSON, sorted keys>`: a proof of one record, or of other content, never carries out another. A plan changes what a goal's grant covers; a note changes the Supervisor's memory. Another record (a brief only opens the start sheet) needs none |
| `sendText`, `runCommand` or `restartSession` from a laptop that would start the agent of a cold session (no driver, no launch under way) whose stored mode is `acceptEdits` or `bypass` (checked in `HostEngine.wakeRefusal`, `HostEngine+Wake.swift`). A command with a proof of its own is covered by it | answered with the code `presenceRequired` and nothing changes. The client signs `resume(sessionId:mode:)` once (`AppModel.proveWake`, `AppModel+Wake.swift`), sends `wakeSession` with it, then sends the refused input again (a message by its client id, a command by its request id, a restart, a supervisor control's claim by its message id, `AppModel.rememberForWake`); input refused while the prompt is up waits and goes with it. A declined prompt marks the held messages dropped, so the composer offers "Send again". An awake session needs no proof. The supervisor's resume control carries the client's `resume` proof (`ClaimedControl.request`, `AppModel.controlStatement`). What else could start a cold session's agent is listed in `HostEngine+Wake.swift`: `setSessionModel`, `setSessionMode`, `returnFromTerminal`, `openInTerminal` and `interrupt` start none |
| `wakeSession` | `resume(sessionId:mode:)`, as `resumeSession` |
| `sendText` from a laptop whose text needs a proof by `TextPresence.needsPresence` (`Sources/MCCore/TextPresence.swift`; checked in `HostEngine.textPresenceRefusal`, `Sources/MCHost/Engine/HostEngine+TextPresence.swift`, after the session is found and before the message reaches its driver, not in `presenceStatement(for:)`): an `@` mention that resolves outside the session's checkout, project and upload folder, or whose part below the root it resolves under names a secret (`SensitiveNames`; the root's own path is not checked, so a project in `secrets-manager` or under `~/.config` keeps its files free); or a first word that is a Claude command in `TextPresence.claudeConfigCommands` (the set `ClaudeParity.changesUserConfig` uses) or any name or alias of a catalog row marked `changesUserConfig` (Codex's `/init` too). See [security.md](security.md#text-from-a-laptop) | `message(sessionId:textHash:)`, built by `PresenceStatement.message(sessionId:text:)` from the text exactly as the client sent it and signed as `message\|<sha256 of the id>\|<sha256 of the text>`: a proof for one text or session never fits another. A refusal answers `inputState dropped` and `error(HostEngine.textPresenceReason + <the gate's reason>)`. The client signs in `AppModel.deliver` when `AppModel.textNeedsPresence` says so, with the exact text in the prompt (`AppModel.textReason`); a declined prompt sends nothing and marks the chip not sent (`messageNotConfirmed`). Without a proof the host answers `failure` with code `presenceRequired` and a message that opens with `TextPresence.refusalReason` (`HostEngine.textRefusal`); any other gate refusal is a plain error. The client then signs and sends again whichever rule fired on the host, a link inside the project that leads out included (`AppModel.proveText`, `Sources/MCUI/Model/AppModel+TextProof.swift`). This is how a message sent again after the link came back (`AppModel.resendUnconfirmed`, which carries no proof) gets one. Declined, or with no key on the Mac, the chip reads "Not sent: it needs Touch ID on this Mac" (`PendingPhase.unproven`, `SentInput.isUnproven`) and offers Send again |
| `runCommand` whose free text needs a proof by the same rule: a compact's instructions, a goal, a custom review's request (`TextPresence.text(of:)`, checked in `presenceStatement(for:)`) | `command(sessionId:command:)`, bound to the whole command. Without a proof: `presenceRequired`, and the client signs with the text in the prompt and sends again (`AppModel.sendCommand` signs at once when its own check says so) |
| `sendProposedReply` whose stored text needs a proof | its `proof` is for `message(sessionId:textHash:)` of the claimed session and text, checked by the `sendText` it runs (`HostEngine.runProposedReply`). The card signs at **Send** (`AppModel.sendReply`); a `presenceRequired` answer is signed and sent again; a declined prompt frees the card |
| `startSession` (not a proposal's brief) whose prompt needs a proof by the same rule, with the project folder as the only root | `startPrompt(projectPath:mode:agent:promptHash:runHash:)`, built by `PresenceStatement.startPrompt(projectPath:mode:agent:prompt:isolation:model:effort:)` and signed as `start-prompt\|<mode, or default>\|<agent>\|<sha256 of the folder>\|<sha256 of the prompt>\|<sha256 of the isolation, model and effort, as the request carries them>`. It replaces the `start` statement for that start, so it binds the mode, the agent, the checkout, the model and the effort too, as the bound `start` does. The client signs in `AppModel.sendStart(projectPath:mode:agent:prompt:conversationId:isolation:model:effort:)` |
| `confirmMcpChange` ([mcp-servers.md](mcp-servers.md#presence)) | `mcpChange(token:commandHash:)`, built by `PresenceStatement.mcpChange(_:)` from the preview the host holds under the token and signed as `mcp-change\|<token, lowercase>\|<sha256 of the agent, project, folder, input and command lines as shown, each after a NUL>`: a proof of one preview never runs another, nor the same token with other commands. Every setting is shown by name with its value masked, kept ones included, so the proof binds each name that runs. A token the host does not hold signs as nothing a proof can match. The client signs at **Run** (`McpServersModel.confirm`); a declined prompt sends nothing and keeps the confirmation open |
| `setMcpServersOff` ([mcp-servers.md](mcp-servers.md#use-in-octopod)) | `mcpUse(agent:off:namesHash:)`, built by `PresenceStatement.mcpUse(agent:names:off:)` and signed as `mcp-use\|<agent>\|off or on\|<sha256 of the names, sorted and each once, each after a NUL>`: it changes what every session of the agent loads, so a proof for one set of names, one agent or one direction fits no other. The client signs at the sheet's switch (`AppModel.setMcpServer`) and at the banner's **Don't ask for these** before its Undo toast (`AppModel.dontAskForMcp`); a declined prompt sends nothing |
| `trustFolder` ([codex-app-server.md](codex-app-server.md#asking-codex-to-record-trust)) | `trustFolder(agent:path:)`, signed as `folder-trust\|<agent>\|<sha256 of the folder>`: a proof for one folder or agent never trusts another. The client signs at **Trust** (`AppModel.confirmTrustFolder`); a declined prompt sends nothing. `readFolderTrust` needs none |
| `resumeSession` of a session whose stored mode is `acceptEdits` or `bypass` | `resume(sessionId:mode:)`, signed as `resume\|<mode>\|<sha256 of the id>`. The client signs it when the session's mode is wider than `rules` (`AppModel.resume(sessionId:)`, `resumeAllInterrupted`); a declined prompt sends nothing |
| `addSupervisorNote` from a laptop | `addNote(projectPath:textHash:)`, signed as `note-add\|<sha256 of the path>\|<sha256 of the text as sent>`. A note is read by every later Supervisor run, so a proof for one text or project never saves another |
| `editNote` from a laptop | `editNote(id:textHash:)`, signed as `note-edit\|<note id, lowercase>\|<sha256 of the new text as sent>`. It also confirms the note |
| `confirmNote` from a laptop | `confirmNote(id:)`, signed as `note-confirm\|<note id, lowercase>` |
| `deleteSupervisorNote` from a laptop | `deleteNote(projectPath:id:)`, signed as `note-delete\|<sha256 of the path>\|<note id, lowercase>`. The client signs each note change at the click (save, edit, the memory view's check, delete), only for a host that announces `HostFeature.boundPresence`; a declined prompt sends nothing |
| `authorizeAttach` (sent by `mc-relay` before it attaches a laptop's terminal; see [Terminal attach](#terminal-attach)) | `attach(window:)`, signed as `terminal-attach\|<sha256 of the window name>` |
| `openInTerminal` (checked in `HostEngine.openInTerminal`, `HostEngine+Handoff.swift`, not in `presenceStatement(for:)`) | `openInTerminal(sessionId:interrupt:)`, signed as `terminal\|interrupt` or `no-interrupt\|<sha256 of the id>` |
| `openSignInTerminal`, and `beginLogin` for either agent (checked in `HostEngine.refuseSignIn`, `Sources/MCHost/Lifecycle/HostEngine+Login.swift`): a sign-in replaces the account every session of that agent runs under | `signIn(agent:)`, signed as `sign-in\|claude` or `sign-in\|codex`. The client signs Codex's at "Sign in" (`AppModel.beginLogin`); a declined prompt closes the sheet |
| `updateAgent` (checked in `HostEngine.refuseUpdate`): it replaces the program every Codex session runs, or restarts Claude's idle sessions | `updateAgent(agent:facts:)`, signed as `agent-update\|<agent>`, followed by `\|<sha256 of the facts>` when the message carries version facts. The client signs at "Update" (`AppModel.updateAgent`); a declined prompt sends nothing and frees the button, and so does the host's refusal (`AgentStore.requestFailed`) |
| `returnFromTerminal` from a remote client while the terminal's agent runs (checked in `HostEngine.returnFromTerminal`; without a proof the host answers the code `presenceRequired`, and the client signs and sends again) | `returnFromTerminal(sessionId:)`, signed as `terminal-return\|<sha256 of the id>` |
| `runHookTest` (a doctor's hook test: the user's own hook runs on the Studio; checked in `HostEngine.hookTestRefusal`, not in `presenceStatement(for:)`) | `hookTest(messageId:detailHash:)`, built by `PresenceStatement.hookTest(messageId:agent:event:source:command:sample:projectFile:)` and signed as `hook-test\|<message id, lowercase>\|<sha256 of the fields, NUL-separated>`. The client signs what the card showed (`HookTestProposalModel.statement`); the host builds it from the test it stored. A declined prompt sends nothing |
| `addProjectSource` | `addSource(path:kind:depth:)` |
| `skipLingeringCheck` | `skipLingeringCheck`, signed as `lingering-skip`. The client signs at the banner's "Continue without checking" (`AppModel.skipLingeringCheck`, through `sendProven`); a declined prompt sends nothing |
| `endLingeringSessions` | `endLingering(ids:)`, signed as `lingering-end\|<SHA-256 of each id's SHA-256, joined by commas>`, so a proof fits exactly that list in that order. The client signs at End and End All (`AppModel.endLingering`, `endAllLingering`, through `sendProven`); a declined prompt sends nothing and frees the buttons |
| `purgeCleanup` | `purgeCleanup(id:)`, signed as `cleanup-purge\|<the record's id, lowercase>`. The client signs at the confirmation's "Delete for good" (`AppModel.confirmPurge`, through `sendProven`); a declined prompt sends nothing and frees the row. `restoreCleanup` needs none |
| `removeProjectSource` | `removeSource(path:)`. The client signs at the click (`AppModel.prove`), then holds the signed message behind its Undo toast: `AppModel.defaultUndoLifetime` (8 s), paused while hovered, and never more than `defaultUndoMaxLife` (30 s) in all, so it is sent well inside the proof's two minutes |

These need no proof: a deny, a plain approval of a request that is only `not covered by rules`, an answer to a question, and a session in `rules` mode.

**A store that cannot answer refuses.** Whether an approval is escalated, whether a request has notes (`notesRefusal`), what mode a session to resume has, and whether a session is in a terminal (`returnFromTerminal`) are read from the store. When that read fails, a remote request is refused with the store failure, never let through as one that needs no proof (`presenceRefusal`, `HostEngine+Presence.swift`). A `runCommand` whose agent the store cannot name, and a mode switch whose current mode it cannot read, ask for a proof.

### The signed bytes

`PresenceStatement.message(signedAt:)` is one line, fields joined by `|`:

```
mc-presence-1|<statement fields>|<signedAt, whole seconds>
```

Free text is hashed with SHA-256 before it is signed. An approve statement is bound to the decision's id and to the hash of its whole `detail` followed by each of its `notes` after a NUL byte. A proof for one request never fits another.

An approval that asks for more than "allow once" signs that too. When `scope` is `.session`, or a `switchMode` or `form` is sent, the hashed text continues with `PresenceStatement.extrasMark` (two control bytes no detail or note is shown with), the scope (`once` or `session`), the mode's raw value and the hash of the form's values (`formHash`: their JSON with sorted keys), each after a NUL byte. The host builds the statement from the `decide` it received, so a proof for "once" does not approve "for this session", a proof for one mode does not switch to another, and a proof for one set of values does not submit another. A plain approval signs exactly the bytes it signed before these fields existed.

`PresenceProof` carries `signedAt` and the DER-encoded ECDSA signature.

### The check

`HostEngine.handle` calls `presenceRefusal` before it applies any message. `PresenceGate.check`:

- A `local` connection needs no proof.
- A `remote` connection without an enrolled key cannot make sensitive requests at all.
- The proof must verify against that connection's key.
- It must be at most 120 s old (`PresenceGate.maxAge`) and at most 30 s in the future (`maxSkew`).
- It must never have been seen before. The gate remembers up to 1 024 used proofs (`maxSpent`), in memory and in the store (`PresenceGate.kept(in:)`, `Store.spendPresence`, table `spent_presence`, keyed by the SHA-256 of the signed message), so a proof used before a host restart is still refused after it. Entries older than `maxAge` + `maxSkew` are forgotten as new ones are written. A proof the store cannot record is refused (`unrecorded`: "the Studio could not record the confirmation").

A refusal is answered with `error(<reason>)` and logged.

### On the laptop

`EnclavePresenceSigner` signs with the Enclave key. The Enclave itself asks for Touch ID, so the signature is the authentication. The blocking call runs off the main actor.

Each prompt runs in a task the model keeps until it ends (`AppModel.confirming`, `Sources/MCUI/Model/AppModel+Presence.swift`, in `AppModel.confirmations`): every signed request through `prove` and `sendProven`, and an approval's Touch ID or app-lock prompt in `AppModel.decide`. The task includes what follows the answer: the send, or the refusal's toast and the `declined` action. `confirmationsSettled()` returns once every such task has ended, those started meanwhile included. The app does not call it; tests await it instead of polling (see [testing.md](testing.md#timing-in-tests)).

## Terminal attach

A laptop's live terminal (a session open in a terminal, and the Claude sign-in sheet) reaches the Studio's tmux server through `mc-relay`. Attaching to such a window means typing into the agent's own TUI, so it needs presence like any other sensitive request.

- `mc-relay` accepts only `attach <window> <unix-seconds> <signature-base64url>` from the app's key (`RelayRequest.attach(session:proof:)`, `Sources/MCRelayKit/RelayRequest.swift`). The old `tmux -L mission-control attach -t '=<name>'` command an older laptop sends is `RelayRequest.legacyAttach`: refused, with a message that says to update Octopod on the laptop (`Relay.legacyAttachMessage`).
- Before it starts tmux, the relay connects to the control socket, sends `relayHello`, then `ClientMessage.authorizeAttach(window:proof:)`, and reads one line (`Sources/MCRelayKit/Relay.swift`, `RelayAttach.swift`). It attaches only on `ServerMessage.attachAuthorized(window:allowed: true)`. A refusal prints the host's reason (`error` or `failure`, control characters replaced, cut to 300 characters; `RelayAttach.Refusal`), or says the Studio did not answer.
- The host checks the proof for `PresenceStatement.attach(window:)` with `PresenceGate`, so it is spent once in the replay ledger. It then allows only a window Octopod opened itself (`Sources/MCHost/Engine/HostEngine+Attach.swift`): the hand-off window of a session named `window` whose drive is `.terminal` and whose window tmux lists, or Claude's sign-in window `login-claude` while it is open. No other agent's sign-in window name is allowed.
- Everything else refuses: no proof, a proof for another window, a replay, another window name, a store or tmux error, or no answer in time.
- On the laptop the pane asks for Touch ID before it connects, with a reason that names the window. A declined prompt leaves the pane showing a refusal. A proof serves one attach: the terminal view is keyed by it, and a terminal that leaves the screen drops it, so showing it again asks for a new one. With a host that does not announce `HostFeature.boundPresence`, the laptop sends the old command, which that host's relay expects. A laptop without an approval key cannot attach to a Studio whose relay checks.

## New devices

Every connection that `mc-relay` announces is recorded (`HostEngine.noteClient`).

- The address and fingerprint are reduced to strict forms first: `ClientDevice.address(from:)` accepts only an IP literal, and `ClientDevice.fingerprint(from:)` only `SHA256:` plus 43 base64 characters. Nothing a relay sends reaches the log, a notification or the store as free text.
- The store keeps one `clients` row per (address, key) pair.
- A device never seen before is announced three ways: `HostEvent.clientConnected` to every client, a macOS notification, and a phone push. The push names no address, because ntfy is a third party.
- `NewDeviceLimiter` records at most 5 new devices per hour. Past that, new devices are dropped, and the user is told once per window that devices keep trying.

Settings › Security on the Studio lists the devices (`HostRuntime.clients`).

## Phone pushes through ntfy

`NtfyNotifier` (`Sources/MCHost/Notify/NtfyNotifier.swift`) posts a headline to an ntfy topic.

- `NtfyConfig` holds `server` (default `https://ntfy.sh`), `topic`, `enabled` and `kinds`. The first-run topic is random: 160 bits, 32 base32 characters. Pushes are off until the user turns them on.
- The push is a headline only, at most 120 characters. It never carries tool input or anything the agent wrote. `Headline.notification` writes "<project> · <tool> needs you". `AttentionPush.headline` writes the others.
- The notifier never throws. It never logs the topic or the full URL, only the server host and the HTTP status.

### Which kinds are pushed

`AttentionKind` (`Sources/MCProtocol/Attention.swift`) names why a session needs the user: `approval`, `question`, `errored`, `loginRequired`, `limitReached`, `finished`, `stuck`. The terminal engine's `needsTerminal` is gone; a saved setting that names it is read without it (`AttentionKind.kinds(named:)` ignores names it does not know).

- `NtfyConfig.kinds` selects the kinds that reach the phone. Without it, the defaults are approvals, questions, errors and login.
- `PushGate` lets a non-approval push through at most once per session and kind in two minutes. Approvals are never coalesced.
- Two `errored` pushes have their own headlines (`AttentionPush`): an agent that crashed, "<project>'s agent crashed · resume it in the app" (`crashedHeadline`), and sessions the Studio paused, "The Studio's disk is full · sessions are paused" (`pausedHeadline`). The pause is one push for the whole Studio: it is coalesced under one key (`HostEngine.diskPushKey`), whichever sessions pause.
- A `stopFailure` hook maps its error to a kind: `authentication_failed` and `oauth_org_not_allowed` mean `loginRequired`; `rate_limit`, `billing_error` and `account_on_hold` mean `limitReached`.

## Approve from phone

With "Approve from phone" on, a push carries buttons. No inbound port is opened. Code: `Sources/MCHost/Notify/PhoneApprovals.swift`, `PhoneToken.swift`, `PhoneScope.swift`, `Sources/MCHost/Engine/HostEngine+Phone.swift`.

### The path of a tap

1. The push carries ntfy `http` action buttons. Each holds a signed token.
2. Tapping a button makes the phone POST the token to a second topic, `PhoneApprovalsConfig.replyTopic`, on the same server.
3. `NtfySubscriber` reads that topic over an outbound stream (`GET <server>/<topic>/json`). It reconnects with backoff and resumes after the last message it saw.
4. `PhoneApprovals` verifies the token.
5. `HostEngine.decideFromPhone` reads the record again and applies the verdict. The record is stored with `decidedBy: .phone`.

### The token

`PhoneTokenSigner` signs with HMAC-SHA256 under a 32-byte secret.

```
mc2.<decision uuid>.<a|d|t>.<expiry>.<nonce>.<command hash>.<mac>
```

- The verdict is inside the signed bytes. A deny token cannot be turned into an approve.
- The command hash is the SHA-256 of the exact detail the push showed, followed by each of the record's notes after a NUL byte. A record with notes is never offered Approve.
- The secret lives in the user's login Keychain (`KeychainSecretStore`). It is never written to the config file, a log or the network.

### The checks

A token is acted on only when all of these hold:

1. It is well formed and its signature verifies.
2. It has not expired. A token lives 10 minutes (`PhoneApprovals.tokenLifetime`).
3. Its nonce was issued by this running host and has not been used. A restart voids every button already sent.
4. The decision is still pending and its detail still hashes to the token's command hash.
5. For an approve: the request runs inside the session's checkout, and `PhoneScope` still allows it.

`HostEngine.decideFromPhone` then calls `HostEngine.decide` as `.phone`, which holds the approve to everything any allow is held to ([rules-and-decisions.md](rules-and-decisions.md#deciding)). An answer that could not be stored or delivered is reported as `failed`, not as decided. An approve of a request that changed since it was shown is denied: the outcome is `changed`, and the phone gets a push, "PROJECT · not approved from the phone: the request changed, so it was denied".

### What the phone may approve

Both topics are treated as public. Whoever runs the server or learns a topic can see a button's token and post it. So `PhoneScope` offers Approve only for a closed list, and no setting widens it:

- The rules engine did not escalate the request.
- The request runs inside the session's checkout (`HostEngine.runsInCheckout`, `PendingApprovals.cwdInside`). Codex names the working directory with each request; Claude's is the one its last `system/init` reported. It is judged from the live request each time: absolute, no `..`, no link on the way that leads out. No known working directory means Deny alone.
- It is a `Bash` command the push shows in full: one line, at most 80 characters, no hidden characters.
- It is exactly one runner from `PhoneScope.runners`: `npm test`, `pnpm test`, `yarn test`, `swift test`, `pytest`, `cargo test`, `go test`, `make test`. Plain words may follow. No option, no shell syntax, nothing absolute, no `..`.
- Nothing in it looks like a credential.

Everything else gets Deny alone: a plan, a form, a request with notes, a request for more permissions. The one note that does not count is the session offer (`for the session: …`): the phone only ever allows once. A question is never offered to the phone, not even to skip it.

### When the phone is asked

`HostEngine.notifyPhone`:

- Without phone approvals, the headline-only push goes out at once.
- With them, the push goes out at once when no laptop is connected. Otherwise it waits `PhoneApprovalsConfig.delaySeconds` (default 120, at most 3 600) and goes out only if the decision is still pending.
- Only a remote client counts as a laptop. The Studio's own window is always connected.

`HostRuntime.testPhone` sends a test push whose button decides nothing.

## macOS notifications

`NotificationRouter` (`Sources/MCUI/App/NotificationRouter.swift`) posts notifications on the Mac that runs the app.

- A pending decision posts a notification with Approve and Deny actions (category `DECISION`). A decision that must be read in the app first uses `DECISION_REVIEW`, which offers only Open.
- Every other attention kind posts through `NotificationRouter+Attention.swift` (category `ATTENTION`). Clicking it opens the item.
- New devices and housekeeping results have their own threads.
- `AttentionSettings` (`Sources/MCUI/Model/Attention/AttentionSettings.swift`) holds which kinds notify and after how many minutes a quiet working session counts as stuck (default 10).
- `AttentionCoalescer` lets at most one alert through per session and kind in two minutes. `finished` and `question` count as one kind.

## The "Needs you" queue

`AttentionDerivation` (`Sources/MCUI/Model/Attention/AttentionDerivation.swift`) turns sessions and pending decisions into `AttentionItem`s. It is pure: the same input gives the same items in priority order. `AttentionQueue` holds them. `AttentionMarks` remembers what the user has seen or dismissed, in `UserDefaults`.

## App lock

`AppLock` (`Sources/MCUI/App/AppLock.swift`) locks the laptop's window.

- It authenticates with `LAContext` and the policy `deviceOwnerAuthentication`: Touch ID, Apple Watch or the account password. Any failure counts as "no".
- `LockPreferences` are in `UserDefaults`: whether the lock is on, the idle time (default 15 minutes; choices 1, 5, 15, 30, 60) and `ApprovalAuth`, which says when approving asks for authentication again.
- The lock keeps someone at an unattended laptop out of the app. It is a preference, not a secret. What limits a stolen key is the Studio's `authorized_keys` line and the presence proof.

### Asking by itself

The lock screen starts the unlock prompt without a click (LOCK1). The prompt is the same `unlock()` the **Unlock** button calls: same reason ("unlock Octopod"), same policy, and `isLocked` changes only when it succeeds. Nothing about the result is kept.

- **Arming.** `lock()` (launch, sleep, wake, screen lock, idle) arms one prompt and bumps `lockCount`. `lockNow()`, the user's own lock, arms none.
- **Starting.** `LockScreen` (`Sources/MCUI/Views/LockScreen.swift`) runs `.task(id: lock.lockCount) { await lock.lockScreenShown() }`, so a new lock asks again even while the screen is already up. `AppShell.observeActivation(of:on:)` forwards `NSApplication.didResignActiveNotification` to `appResignedActive()` and `didBecomeActiveNotification` to `appBecameActive()`, on `AppEnvironment.appEvents`.
- **Guards.** `promptIfArmed()` prompts only while locked, armed, with no prompt up (`isAuthenticating`), with the app in front (`isAppActive`, from `AppEnvironment.isAppActive`; the default is never) and with `DeviceAuthenticating.canUseBiometrics()` true. `LocalDeviceAuthenticator` answers that with `canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics)` on a fresh context; it prompts nothing. A prompt disarms before it starts, so the lock screen and an activation arriving together ask once.
- **Outcome.** Both prompts go through `attemptUnlock(notesFailure:)`. It records `lockCount` before the evaluation and ignores a success if the lock engaged again meanwhile (sleep, wake or idle while the sheet was up): the new lock stays. An approval's prompt (`authorize`) does the same: when the lock engaged again while it was up, it returns false, the approval is not given and the new lock stays. Only the button's `unlock()` sets `unlockFailed` after a failure; the lock screen's own prompt leaves it as it was.
- **No loop.** A failed or cancelled prompt is not re-armed. `appBecameActive()` re-arms only after `appResignedActive()` saw the app leave the front while no prompt was up: the system's own Touch ID sheet taking the app out of the front does not count.

### Locking by hand

`AppModel.lockApp()` (`Sources/MCUI/Model/AppModel+AppLock.swift`) calls `AppLock.lockNow()` while `AppModel.canLockApp` (`AppLock.canLockNow`: applies, on, not locked). `AppShell` sets `AppModel.appLock` in the client role and clears it when the role stops. Four ways reach it:

- `ShortcutCatalog.appLock`: ⌃⌘L, intent `KeyIntent.lockApp`, scope `anywhere`. `AppModel.handle(_:)` checks it first, as it does the grants chord, so it works while a field has the keyboard. `ShortcutCatalog.active(for:session:grants:appLock:)` lists it only with `appLock: canLockApp`.
- The menu's **Octopod › Lock Octopod** (`AppCommands`, `CommandActions.lockNow`).
- The palette row `AppLockPaletteRow` (section "App", action `PaletteRow.Action.lockApp`), added by `paletteWithPlaces` while `canLockApp` and listed once the user types.
- `SidebarLockButton` (`Sources/MCUI/Views/SidebarLockButton.swift`) above the pin, in the full sidebar and the rail, shown only while `canLockApp`. With the lock off it is hidden, not replaced by a "turn on" offer.

The manual describes these settings: [../manual/README.md](../manual/README.md).
