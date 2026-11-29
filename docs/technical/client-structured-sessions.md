# Client model for structured sessions

How the macOS client sends messages into a running turn, cycles permission modes, and draws
what a structured session adds to the conversation (notices, nested subagent work). The wire
types are in [wire-protocol.md](wire-protocol.md). Spec: §8 and §8a of
`docs/superpowers/specs/2026-11-29-structured-sessions-design.md`.

## Sending: no local queue

- `AppModel.sendComposer()` (`Sources/MCUI/Model/AppModel+Compose.swift`) always sends. It
  makes no difference whether the agent is working. The text goes out at once as
  `ClientMessage.sendText(sessionId:text:clientId:mentions:queue:)`, under a fresh
  `clientId`. Exactly one message goes into the outbox, and nothing is awaited.
- Every sender goes through `deliver(_:to:)`: the composer, the Review sheet, attachments,
  and the offline queue's flush (`AppModel+Offline.swift`). A message held while the link
  comes back gets its `clientId` when it is sent.
- Removed: `QueuedMessages`, `AppModel+Queued`, `QueuedBubble`, "Send now", and the
  composer's Control-Return. Control-Return now falls back to a line break.

## Pending chips: `SentInputs`

`Sources/MCUI/Model/Session/SentInputs.swift` is an immutable value, per session and oldest
first, capped at 20 per session. Each `SentInput` has its `clientId`, its text, when it was
sent, and the host's last `InputState`.

- **`inputState` from the host** goes to `AppModel.applyInputState`:
  - `queued`: the chip says the agent reads it after the current step, and offers
    **Take back**. That calls `cancelSent`, which sends `cancelInput`, removes the chip, and
    puts the text back into an empty composer.
  - `delivered`: the chip goes now if the timeline already holds the user item. Otherwise it
    stays, marked "Delivered into the current step", until the item arrives.
  - `dropped`: the chip stays, with **Send again** (`sendAgain`). That sends the text anew
    under a new `clientId`.
- **The timeline** removes a chip when it shows the message (`noteShown`, called from
  `applyTimeline`):
  - by item id: the drivers name the user item `clientId.uuidString.lowercased()`;
  - for new items only (never a reset), by the same normalized text stamped no earlier than
    the send. This covers a host that names items its own way, such as the tmux engine.
- **Clean-up** (`reconcileSentInputs`, after every host event): chips of gone or done
  sessions go. When a session stops working, its delivered chips go.

The chip view is `PendingInputBubble` in `Sources/MCUI/Views/Session/ConversationList.swift`.

## Catalog and modes

- `SessionCatalogStore` (`Sources/MCUI/Model/Session/SessionCatalogStore.swift`) keeps each
  session's latest `sessionCatalog`.
  - A catalog for an unknown session is dropped.
  - The lists are cut to 1 000 commands, 256 agents, 64 models and 128 MCP servers.
  - Each mode is kept once, in the order the host gives.
  - Catalogs of gone sessions go.
- `AppModel+Modes.swift`:
  - `cycleMode(sessionId:)` is ⇧⇥ in the composer (`EditorCommand.previous`) and a click on
    the mode chip. It moves to the next mode in `catalog.modes` after the shown one, and
    wraps. If the shown mode isn't listed, it goes to the first.
  - `setMode` records a `ModeChange` in `modeChanges` before it sends
    `setSessionMode(sessionId:mode:proof:)`. The chip (`chipMode(for:)`) moves in the same
    update.
  - A session update that reports the mode settles the change. Any `.error` reply reverts
    every unconfirmed change, because errors name no request.
  - `bypass` is never sent straight away. Choosing it, or cycling into it, sets
    `pendingBypassConfirmation`, and the composer shows `BypassConfirmBar`.
    `confirmBypass()` sends. ⇧⇥ again moves past it.
- The model menu lists `catalog.models` when the session reports them
  (`menuModels(for:)`), and its note says the change applies at once.

## Conversation rows

`TimelineStore` (`Sources/MCUI/Model/Timeline/TimelineStore.swift`) handles the new row kinds.

- **Notices.** A `.notice` item becomes `TimelineRow.notice`, a row of its own (`NoticeRow`,
  a thin centred line). Its text is sanitized and kept to 200 characters.
- **Nested calls.** A call whose `parentToolUseId` names a call already held joins that
  call's `children` (`ToolCallRow.children`), one level deep: a grandchild joins the
  top-level call.
  - Only the parent's strip row is rebuilt.
  - A call whose parent isn't held, or a question, is drawn as before.
  - `ToolStrip` draws a parent with its children indented behind a hairline. It shows the
    newest 24 children and counts the rest.
- **Edited calls.** `ToolCall.userModified == true` shows "edited" on the capsule
  (`ToolCallRow.isEdited`).
- **`lastBuiltRowIds`** lists the rows built anew in the last update, not taken from the row
  cache. Tests read it through `RowProbe` (in `Tests/MCUITests/StreamingSnapshotTests.swift`)
  to assert spec §8a.2: a notice or a nested call rebuilds exactly one row.
- **`holds(itemId:)`** tells `applyInputState` whether the timeline already shows a message.
