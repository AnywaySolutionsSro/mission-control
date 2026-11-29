# Client model for structured sessions

How the macOS client sends messages into a running turn, cycles permission modes, and draws
what a structured session adds to the conversation (notices, nested subagent work). The wire
types are in [wire-protocol.md](wire-protocol.md). Spec: §8 and §8a of
`docs/superpowers/specs/2026-11-29-structured-sessions-design.md`.

## Sending: no local queue

- `AppModel.sendComposer()` (`Sources/MCUI/Model/AppModel+Compose.swift`) always sends. It
  makes no difference whether the agent is working. `submit(_:to:clientId:)` sends the text
  at once as `ClientMessage.sendText(sessionId:text:clientId:mentions:queue:)` under a fresh
  `clientId`: exactly one message goes into the outbox, and nothing is awaited.
- Every sender goes through `submit`: the composer, the Review sheet, attachments.
- While the link comes back, the message waits in the offline queue
  (`AppModel+Offline.swift`). The `clientId` is minted when the message is queued
  (`QueuedAction.Kind.sendText(sessionId:text:clientId:)`), so a resend names the same message.
  Its chip shows once the message is sent.
- Removed: `QueuedMessages`, `AppModel+Queued`, `QueuedBubble`, "Send now", and
  `EditorCommand.sendNow`. Control-Return (`insertLineBreak:`) now reads as `.newline`.

## Pending chips: `SentInputs`

`Sources/MCUI/Model/Session/SentInputs.swift` is an immutable value, per session and oldest
first. Each `SentInput` has its `clientId`, its text, when it was sent, the host's last
`InputState`, and whether a take-back is waiting. Past 20 per session the oldest chip goes;
a dropped one, or one being taken back, goes only when nothing else can.

`AppModel.pendingChips(for:)` gives each chip a `PendingPhase`. It reads the clock only
while some chip has no answer yet.

| Phase | When | The chip offers |
|---|---|---|
| `fresh` | sent less than 2 s ago, no answer | nothing (no line) |
| `sending` | no answer for 2 s (`sendingAfter`) | "Sending…" |
| `unconfirmed` | no answer for 30 s (`unconfirmedAfter`) | **Send again** under the same `clientId`, only when `hostConfirmsInputs` |
| `queued` | `inputState(.queued)` | **Take back** |
| `takingBack` | `cancelInput` sent, no answer yet | "Taking back…" |
| `delivered` | `inputState(.delivered)` | nothing; the chip goes when the timeline shows the item or the turn ends |
| `dropped` | `inputState(.dropped)` | **Send again**, under a new `clientId` |

- **Take back** (`cancelSent`) needs a live link and a `queued` message. It sends
  `cancelInput`, and the chip stays until the host answers:
  - `dropped` removes the chip and appends the text to the composer's draft, on a new line;
  - `delivered` means the agent took it first, and the chip shows as delivered.
- **Send again** (`sendAgain`, shown by `PendingChip.offersSendAgain`) follows
  `canSendAgain(_:)`:
  - It needs `canWriteToSession`, so it is hidden while the link has failed.
  - A dropped chip may always be sent again, under a new id.
  - An unconfirmed one only when `hostConfirmsInputs`: the host has answered some
    `inputState` on this link, so it confirms and takes a repeated id once. Today's tmux
    engine ignores `clientId` and never answers, and sending again there would type the
    message twice.
  - The old chip goes only when the message was sent or queued; a full offline queue keeps
    it.
- **Refused sends keep their text.** `sendText` (through `submit`) returns false when
  nothing went: a failed link, a blank text, a gone session, a full offline queue.
  `sendComposer`, `sendReviewAsk` and `finishAttachmentSend` then keep the draft (and the
  uploaded attachments). Pressing Send while the link comes back with only uploaded
  attachments shows a toast with `attachmentsOfflineReason`.
- **`inputState` counts only on a live link** (`connection == .connected`).
- **`linkReset()`** runs on link loss and on every snapshot:
  - unconfirmed mode switches go;
  - take-backs are forgotten (`SentInputs.withoutTakeBacks`), so Take back can be asked
    again;
  - `hostConfirmsInputs` is cleared.
- **Appending a taken-back text.** When text is added after what the composer shows,
  `ComposerEditorCoordinator.show` appends it to the text storage, so the caret, the
  selection and an input method's composition stay put.
- **The timeline** removes a chip when it shows the message (`noteShown`, called from
  `applyTimeline`):
  - by item id: the drivers name the user item `clientId.uuidString.lowercased()`;
  - for new items only (never a reset), by the same normalized text stamped no earlier than
    the send. This covers a host that names items its own way, such as the tmux engine.
- **Clean-up** (`reconcileSentInputs`, after every host event): chips of gone or done
  sessions go. When a session stops working, its delivered chips go.

The chip view is `Sources/MCUI/Views/Session/PendingInputBubble.swift`.

## Catalog and modes

- `SessionCatalogStore` (`Sources/MCUI/Model/Session/SessionCatalogStore.swift`) keeps each
  session's latest `sessionCatalog`.
  - A catalog for an unknown session is dropped.
  - The lists are cut to 1 000 commands, 256 agents, 64 models and 128 MCP servers.
  - Texts are cut (`SessionCatalogStore.Text`): a summary to 240 scalars, a hint to 120 and
    a label to 64. Names and ids are never cut: they are sent back as they are. An entry
    whose name or id is too long (64 or 128 UTF-8 bytes) is left out. A model keeps at most
    12 efforts, and a command at most 8 aliases.
  - Each mode is kept once, in the order the host gives.
  - Catalogs of gone sessions go.
- `AppModel+Modes.swift`:
  - `cycleMode(sessionId:)` is ⇧⇥ in the composer (`EditorCommand.previous`) and a click on
    the mode chip. It moves to the next mode in `catalog.modes` after the shown one, and
    wraps. If the shown mode isn't listed, it goes to the first.
  - `setMode` records a `ModeChange` in `modeChanges` before it sends
    `setSessionMode(sessionId:mode:proof:)`. The chip (`chipMode(for:)`) moves in the same
    update.
  - A session update that reports the mode settles the change.
  - An `.error` reverts only the change of a session whose id it names.
  - A change not confirmed within 5 s (`modeConfirmWindow`, checked on `tick`) reverts.
  - A lost link or a snapshot drops every unconfirmed change.
  - In the session composer ⇧⇥ is always the mode key: it never moves focus, and it does
    nothing when there is nothing to cycle.
  - `bypass` is never sent straight away. Choosing it, or cycling into it, sets
    `pendingBypassConfirmation`, and the composer shows `BypassConfirmBar`
    (`Views/Session/BypassConfirmBar.swift`; the chip is `ModeChip.swift`).
    `confirmBypass()` sends. ⇧⇥ again moves past it.
- `menuChoices(for:)` feeds the model and effort menus. With catalog models:
  - the rows are the catalog's;
  - the current model is matched by id or label and checked by its catalog id;
  - the efforts are that model's.
  The note says "Applies at once" for each list that came from the catalog.

## Conversation rows

`TimelineStore` (`Sources/MCUI/Model/Timeline/TimelineStore.swift`) handles the new row kinds.

- **Notices.** A `.notice` item becomes `TimelineRow.notice`, a row of its own
  (`Views/Session/NoticeRow.swift`, a thin centred line). Its text is sanitized and kept to 200 characters.
- **Nested calls.** A call whose `parentToolUseId` names a call already held joins that
  call's `children` (`ToolCallRow.children`), one level deep: a grandchild joins the
  top-level call.
  - Only the parent's strip row is rebuilt.
  - A call whose parent isn't held, a question, or a call under a question, is drawn as
    before.
  - `ToolStrip` draws a parent with its children indented behind a hairline. It shows the
    newest 24 children and counts the rest.
- **Edited calls.** `ToolCall.userModified == true` shows "edited" on the capsule
  (`ToolCallRow.isEdited`).
- **`lastBuiltRowIds`** lists the rows built anew in the last update, not taken from the row
  cache. Tests read it through `RowProbe` (in `Tests/MCUITests/StreamingSnapshotTests.swift`)
  to assert spec §8a.2: a notice or a nested call rebuilds exactly one row.

## Terminal hand-off

`Sources/MCUI/Model/AppModel+Handoff.swift` is the client's side of spec §6.9.

- **Drive.** The session view shows the terminal while `SessionInfo.drive == .terminal`, and
  the conversation otherwise. There is no local pane state: `AppModel.isInTerminal(_:)` reads
  the host's session. One `sessionUpdated` swaps the composer for `TerminalHandoffBar`
  (`Views/Session/TerminalHandoffBar.swift`) and the conversation for `TerminalPane`.
  - `showsLiveTerminal` is true while the shown session is in a terminal; the window's
    shortcut focus then steps aside.
  - `watchTarget` is nil for a session in a terminal, so its timeline is unwatched.
  - `reconcileHandoff()` (after every host event) drops the composer's focus when the shown
    session is in a terminal. `focusComposer()` refuses then.
- **Open.** `openInTerminal(sessionId:)` (⌘T, the More menu, a banner):
  - needs `connection == .connected`, a live session not already in a terminal, and a
    known agent; nothing is queued offline;
  - an idle session sends `openInTerminal(sessionId:interrupt: false, proof:)` at once;
  - a working session (`working` or `waitingOnMe`) sets `pendingTerminalOpen`, and the
    composer shows `OpenInTerminalConfirmBar`. `confirmOpenInTerminal()` (the button, or ⌘T
    again) checks again: the session must still be live, not in a terminal, and the link
    up. It sends `interrupt: true` only if a turn still runs.
  - The message goes through `sendProven` with `PresenceStatement.openInTerminal(sessionId:)`
    (`Sources/MCProtocol/Presence.swift`), so a laptop with an approval key signs it. A
    declined Touch ID sends nothing.
- **Return.** `returnFromTerminal(sessionId:)` sends `returnFromTerminal` only for a session
  in a terminal, on a live link. ⌘T in a terminal returns.
- **No agent text in a command.** The messages carry the session id only. `TerminalPane`
  attaches with `TerminalCommand.attach`: an argument array, the tmux target `=<name>`, and
  a name that must be 1–64 characters of `[a-z0-9-]` (anything else is refused, never
  rewritten).
- **Removed:** `SessionPane` and the Conversation / Terminal switch, `NeedsTerminalBar`, the
  trust card (`TrustQuestion`, `AttentionAction.trustFolder`, `AppModel.trustFolder(of:)`),
  and the unavailable state's "Open terminal" button.

## Banners

`SessionBanner.banners(for:lifecycle:catalog:usage:agent:now:)`
(`Views/Session/SessionBanners.swift`) lists, in this order:

| Banner | From |
|---|---|
| `loginRequired(agent)` | `SessionLifecycleState.needsLogin` |
| `unsupportedVersion(version)` | the inventory's `AgentStatus` for the session's agent: installed, not usable, and reporting a version (one with no version is not answering; Settings says so) |
| `interrupted` | `status == .interrupted` |
| `usageLimit(resetsAt:)` | a Claude session that `errored` while `AppModel.isAtLimit(usage)`; the earliest future reset of a window at the limit |
| `untrustedFolder` | `SessionInfo.restriction == .untrustedFolder` |
| `mcpNeedsAuth(names)` | catalog MCP servers in `needsAuth`, at most 8 names, through `PanelServer.rows` (sanitized) |

`AppModel.banners(for:)` feeds them to `SessionBanners`, above the Now card. Their buttons
are `focusable(false)`, so a banner never takes the keyboard. A banner is a row above the
list; the list's scroll position and follow state do not change.

## Panels

`SessionPanel` (`Model/Session/SessionPanel.swift`): `mcp`, `context`, `usage`, `rules`,
`hooks`, `memory`, `info`. Each runs one `SessionCommand` (`runCommand`): `mcpList`,
`context`, `usage`, `permissionRules`, `hooks`, `memoryFiles`, `status`.

- `AppModel.panels` is a `SessionPanels` value: the open panel, and each panel's last
  `PanelState` (content, `isRefreshing`, the MCP sign-in URL) per session.
- `open(_:sessionId:)` opens the panel at once on its last content and sends the command
  (offline it sends nothing). The MCP panel's first content is the catalog's server list.
- `commandOutput` goes through `applyCommandOutput`: only for a live session; into the
  panel of its command. `PanelContent.of` sanitizes and bounds the output: text with
  `TextSanitizer.multiline` to 64 KiB; tables to 512 rows, 16 columns and 512 characters a
  cell; MCP servers once each, at most 128, without an empty name or one over 128 bytes.
- `SessionPanelSheet` (`Views/Session/Panels/SessionPanelSheet.swift`) draws every panel;
  `McpPanel.swift` draws the servers. The other six panels share the sheet's text and
  table views.
- MCP sign-in, `signInMcp(server:sessionId:)`: only for a server the open panel lists in
  `needsAuth`, by its exact name. Codex sends `runCommand(.mcpLogin(server:))`; the
  `openURL` answer is shown as sanitized text (the session's sign-in card opens the page).
  Claude closes the panel and calls `openInTerminal`.
- Panels and their content go with their session; a dropped link stops every refresh.

## Background work, rewind and fork

- `BackgroundStopButton` on each background task sends `runCommand(.stopTask(id:))`, only
  for a task id the session reports.
- A user message's context menu (`UserRowMenu` in `ConversationList.swift`), only for a live
  session:
  - **Rewind files to here** sets `rewind` and sends `rewindFiles(itemId:dryRun: true)`. The
    `rewindPreview` answer fills `RewindRequest.preview` (sanitized, 50 files listed). Only
    then does `confirmRewindFiles()` send `dryRun: false`. `RewindConfirmBar` shows it.
  - **Fork from here** sends `fork(itemId:)`; a `forked` answer shows a toast.
  - **Rewind conversation to here** sends `rewindConversation(itemId:)`.

## Plan mode at start

`PermissionModeStyle.startModes` is `[.rules, .acceptEdits, .plan, .bypass]` (keys 1–4 in
New session and the supervisor's start picker). A start in any mode but `rules` is signed
from a laptop (`sendStart`).

## Settings › Agents

`AgentSettingsCard.notes(for:)` adds two lines to the Codex card: the supported version
(`AgentSettingsCard.supportedCodex`, equal to the host's `CodexVersionGate.supported`, which
a test checks) and that trust questions are answered in a terminal.
