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
