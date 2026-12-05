# Client model for structured sessions

How the macOS client sends messages into a running turn, cycles permission modes, runs
commands from the palette and the `/` list, mentions files, agents and skills with `@`, and draws what a structured session adds to the
conversation (notices, nested subagent work). The wire
types are in [wire-protocol.md](wire-protocol.md). Spec: §8 and §8a of
`docs/superpowers/specs/2026-11-29-structured-sessions-design.md`.

## Sending: no local queue

- `AppModel.sendComposer()` (`Sources/MCUI/Model/AppModel+Compose.swift`) always sends. It
  makes no difference whether the agent is working. `submit(_:to:clientId:)` sends the text
  at once as `ClientMessage.sendText(sessionId:text:clientId:mentions:queue:)` under a fresh
  `clientId`: exactly one message goes into the outbox, and nothing is awaited.
- Every sender goes through `submit`: the composer, the Review sheet, attachments.
- While the link comes back, the message is held (`HeldSends`, see "After a drop" below).
  The `clientId` is minted when the message is held, so a resend names the same message.
  Its chip shows once the message is sent.
- A message's mentions (`[Mention]`, see "Mentions" below) go with it through `submit`,
  `deliver`, `HeldSend` and its `SentInput`. "Send again" sends them again, and a
  taken-back message brings them back into the draft. No mentions go as `mentions: nil`.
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
| `dropped` | `inputState(.dropped)`, or a failure answering its `sendText` while the chip had no answer yet (`AppModel.messageNotConfirmed`; an older host's "may not have been sent" with the code `failed` too) | **Send again**, under a new `clientId` |
| `uncertain` | the failure `outcomeUnknown` answering its `sendText` while the chip had no answer yet (the host's "may not have been sent": `AppModel.messageMayNotHaveBeenSent`, `SentInput.isUncertain`). The agent's later `inputState` replaces it | "May not have been sent: check the conversation", and **Send again**, under a new `clientId` |

- **Take back** (`cancelSent`) needs a live link and a `queued` message. It sends
  `cancelInput`, and the chip stays until the host answers:
  - `dropped` removes the chip and appends the text to the composer's draft, on a new line;
  - `delivered` means the agent took it first, and the chip shows as delivered.
- **Send again** (`sendAgain`, shown by `PendingChip.offersSendAgain`) follows
  `canSendAgain(_:)`:
  - It needs `canWriteToSession`, so it is hidden while the link has failed.
  - A dropped or uncertain chip may always be sent again, under a new id.
  - An unconfirmed one only when the host confirms messages and takes a repeated id once:
    it announced `HostFeature.confirmsInput`, or it answered some `inputState` on this link
    (`hostConfirmsInputs`). A host that does neither would type the message twice.
  - The old chip goes only when the message was sent or held; when 50 are held already it
    stays.
- **Refused sends keep their text.** `sendText` (through `submit`) returns false when
  nothing went: a failed link, a blank text, a gone session, 50 messages held already.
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

## Optimistic echo

The user's bubble is drawn the moment Return is pressed (spec §8a.1); nothing waits for the
host.

A user message the user did not type carries `TimelineItem.author`: `TimelineStore.authors`
keeps it (by item id, as many as the items it keeps), and from a host that announces `HostFeature.messageAuthors`
(`AppModel.messageAuthors(in:)`) `ConversationList` passes it to the row's `Face`, so
`UserBubble` draws the chip "Supervisor, under your grant" (`BubbleText.authorChip`) and its
accessibility label starts with it.

- **Drawing.** `deliver` adds the `SentInput` and calls `showEcho(of:in:)`
  (`Sources/MCUI/Model/AppModel+Echoes.swift`). That gives the session's held
  `TimelineStore` an echo: a user item from `OptimisticEcho.item(clientId:text:at:)`
  (`Sources/MCUI/Model/Session/OptimisticEcho.swift`), id `clientId.uuidString.lowercased()`.
- **The store** (`Sources/MCUI/Model/Timeline/TimelineStore+Echoes.swift`) keeps echoes
  apart from the host's rows, oldest first, at most `TimelineStore.maxEchoes` (20). They are
  drawn after every host row, so the agent's rows of a running turn arrive above a message
  sent into it. An echo is never the watch cursor, is never trimmed, and survives a reset
  that does not name it. `addEcho` refuses an id the store holds, held before a trim, or
  holds as a plan. Echo text is bounded and sanitized like any user row. Every echo change
  costs O(echoes), never O(rows).
- **Confirmation.** The host's item with an echo's id removes the echo and is placed where
  the host's order puts it, like any new item (it is not counted as new in
  `lastBatchCount`). So host order `a1, a2, user` draws that way, and the next tool call
  after the user item starts a new strip. `lastId` moves to it.
- **Removal** without the host's item (`removeEchoes`, counted in `rowIdentityChanges`):
  - the host showed the message under its own id (`noteShown`, matched by text);
  - a take-back the host dropped;
  - "Send again" under a new id (the new echo goes last);
  - a reset, for an echo whose message no longer has a chip;
  - the session ended (gone or done).
- **A settled message keeps its echo.** When the turn ends, a delivered message's chip
  goes (`reconcileSentInputs`), but its echo stays, drawn as a plain bubble, until its item
  comes or a reset drops it. The bubble never blinks out between the turn's end and the
  item.
- **Drawing the chip.** `ConversationList` gets `localIds` (the store's `echoIds`). A row
  that is an echo with a pending chip is drawn as that chip's `PendingInputBubble`. A chip
  without an echo is drawn below the rows (`ConversationList.unechoed`). An echo row offers
  no rewind or fork menu.
- **Rewind and fork never target an echo.** The `/rewind` rows look for the last user
  message among `hostRows(of:)`. `rewindFiles`, `rewindConversation` and `fork` refuse an
  item id that is an echo (`isEcho`).
- "Sending…" shows after `OptimisticEcho.unconfirmedAfter` (2 s). `AppModel.sendingAfter`
  is the same value.
- **No echo** while the conversation is not held, or while the message is held for the
  link (`HeldSends`). A held message is echoed when the catch-up sends it.

## After a drop: the catch-up

Spec §7a row 3 and R26. The model side is `Sources/MCUI/Model/AppModel+Offline.swift`; the
link state it keeps between events is `LinkMemory` (`AppModel.link`).

- **The composer stays live.** While the connection is `connecting` or `reconnecting`,
  `submit` holds the message instead of sending it: `hold(_:to:clientId:mentions:)` adds a
  `HeldSend` (its `clientId`, session, text, mentions, time) to `AppModel.heldSends`. Only a
  `failed` connection disables the composer (`composerState(_:)` is then `.disconnected`).
- **Bounds.** `HeldSends.capacity` is 50 messages over all sessions. The 51st is refused
  with the toast `HeldSends.fullMessage` ("Too many messages are waiting for the Studio")
  and the draft stays. A held message never expires. A snapshot or an update that no
  longer lists its session drops it, with a toast (`droppedMessage(_:)`).
- **Shown and cancellable.** `SessionView` draws the session's held messages above the
  composer with `HeldSendsView` (`Sources/MCUI/Views/ReconnectChip.swift`): one line each,
  "Waiting for the Studio", and **Cancel**. `cancelHeld(_:sessionId:)` removes it and puts
  its text and mentions back into the composer, after what is there
  (`returnToComposer(_:mentions:in:)`).
- **The catch-up.** `flushQueueIfLive()` runs after every event; once the link is
  `connected` and a snapshot has arrived on it, it sends, in this order:
  1. the queued verdicts (`OfflineQueue`), each still checked against the snapshot;
  2. every `SentInput` without an answer (`state == nil`, not being taken back), again under
     its own `clientId`. It may have been lost in the dead pipe, or its answer may have
     been. This happens only when `LinkMemory.confirmsInputs` is true. `noteStudioConfirms()`
     learns it from every non-empty feature announcement (`apply(hostFeatures:)`, which comes
     after the snapshot and may be the last thing an idle Studio sends), from every
     `inputState` answered (`applyInputState`), and at each catch-up. It is kept across drops;
     an empty set (a link that ended) changes nothing. A Studio
     that does not confirm is never sent a repeat; the chip then says "Not confirmed".
  3. the held messages, oldest first, through `deliver` (chip and echo appear then). Held
     messages to a session now open in a terminal are not sent: they go with an info note
     (`inTerminalMessage(_:)`), here and whenever the queue is pruned, never as a dropped
     chip and an error.
  It runs once per link (`LinkMemory.caughtUp`). Until it has run, `holdsSends` is true and
  new messages are held too, so nothing overtakes what waited.
- **Exactly once.** The host acknowledges a repeated `clientId` and never gives it to the
  agent again (`RecentInputs`, [host-engine.md](host-engine.md)). A lost verdict is re-sent
  once by `retryLostVerdicts`; deciding a resolved decision changes nothing on the host.
- **The timeline.** `syncWatch` watches again with `after: store.lastId`; the host sends what
  changed after it, or the whole conversation with `reset` when it no longer holds that id.
  A reset keeps the echoes that still have chips. When the reader is not following the
  newest row, `keepWindow(of:in:)` keeps the window at least as wide as before the reset,
  also while the rest of the conversation arrives in further chunks
  (`LinkMemory.windowFloors`), so the row being read stays drawn.
- **The chip.** `linkLost()` notes when a live link dropped and schedules
  `refreshReconnectChip()` after `LinkMemory.chipDelay` (1 s); `tick()` calls it too. Once the
  drop has lasted that long, `AppModel.reconnectChip` is `.reconnecting` and `RootView`
  draws `ReconnectChipView` as an overlay at the top of the content, so nothing moves.
  `linkRestored()` removes it at `.connected`, with no toast. While the link is back but
  held messages still wait for the snapshot, the chip is `.syncing` ("Syncing…"); the
  catch-up removes it, and a new drop replaces it with the drop's own late chip. The big `ConnectionBanner` is
  shown only before the first live link of the run and for a `failed` link
  (`showsConnectionBanner`).
- **Touch ID across a drop.** A signed approval whose Touch ID finished after the link
  dropped is neither queued (its proof would be stale) nor sent without its proof: the card
  stays and the toast `reconfirmMessage` asks to approve again once the Studio is back
  (`AppModel+Intents.swift`).
- **Other waits end.** `linkLost()` also clears `ProjectSourcesModel.pendingRemoval` and
  `queuedAdd`: their answer will not come on the old link.
- **Tests.** `Tests/MCUITests/Support/FlakyHost.swift` plays a Studio behind a link that
  drops, with the host's own `TimelineStore` and a repeated-`clientId` rule.
  `LinkResyncTests` runs a long turn with three drops and compares the rows with an
  uninterrupted run; `HeldSendsTests` and `ReconnectChipTests` cover the rest, and
  `ReconnectReplayTests` (MCClientTests) the link itself.

## Drafts and prompt history

`Sources/MCUI/Model/AppModel+Drafts.swift`, `AppModel+PromptHistory.swift` and
`AppModel+DraftCache.swift` keep the composer's local state (spec §8a.3, §8a.4 rule 3).
None of it waits for the host.

- **`DraftStore`** (`Sources/MCUI/Model/Session/DraftStore.swift`) holds each session's
  `Draft`: text, `selection` (UTF-16, clamped into the text) and mentions (at most
  `DraftMentions.limit`). An empty draft is not kept. One session's change is made in place
  (`updateDraft(of:_:)`), so a keystroke costs that draft, not every draft.
  `reconcileDrafts(live:)` drops the drafts and histories of removed sessions.
- **Observation.** `AppModel.draftStore` is `@ObservationIgnored`.
  - `draft(for:)` and `composerDraft(for:)` observe one session's draft, through the key path
    `\.[observedDraft: sessionId]`.
  - A change of a draft's text or mentions notifies only that key, plus `\.composerDrafts`
    or `\.composerMentions` for readers of the whole maps.
  - A change of the caret or selection alone (`setDraftSelection`) notifies nobody.
  - So a keystroke invalidates the composer and nothing else. `ComposerIsolationTests`
    checks this with an `InvalidationProbe`.
  - `composerDrafts` and `composerMentions` are computed views of the store.
- **The editor** (`Sources/MCUI/Views/Session/ComposerEditor.swift`; the text view is in
  `ComposerTextView.swift`):
  - It restores `ComposerEditor.selection` once, when it appears.
  - It reports every later selection change through `onSelection`, after the text on an
    edit, its own placements included.
  - The session view passes these through `DraftKeeping` (`Views/Session/DraftKeeping.swift`),
    which reads nothing under observation.
- **Measuring.** `ComposerTextView.fittingHeight` measures with a `TextMeasurer`: a second
  layout manager on the text view's own text storage, with a container of its own. It
  re-wraps the whole text only when the width asked about changes; an edit re-lays out its
  own range. `rewrapCount` counts the full re-wraps. Measuring never touches the views:
  SwiftUI asks about widths it never places the editor at (the window's minimum size, a
  list beside it), and the text view takes its width from its scroll view alone
  (`ComposerScrollView.tile`). Before FEEL2 `fit` gave the text view each width asked about
  and marked the scroll view for layout, so every window layout pass changed the views
  again and re-wrapped the whole draft twice.
- **`PromptHistory`** (`Sources/MCUI/Model/Session/PromptHistory.swift`), per session in
  `AppModel.promptHistories`:
  - It keeps at most 200 prompts, each at most `entryLimit` (16 384) scalars. A longer one
    is cut and ends in "…".
  - Every composer send is recorded as typed (`recordSent`): plain text, a message sent
    with attachments (without the host paths added for them), and a command Octopod ran
    itself. A command still waiting for its argument is not recorded.
  - The first reset of a conversation (`applyTimeline(reset: true)` or `restoreTimeline`)
    seeds the history once with the conversation's user messages, as the rows show them. A
    prompt already recorded that the conversation also shows is kept once, in the
    conversation's place.
- **↑ / ↓.**
  - `ComposerEditorCoordinator.handle` gives ↑ and ↓ to the `@` picker and the `/` list
    first.
  - Otherwise, with no input-method composition and no selection, ↑ with the caret on the
    first laid-out line (`ComposerTextView.caretEdges()`) or ↓ on the last calls
    `AppModel.recallPrompt(_:in:)`. A recalled multi-line prompt follows the same rule: ↑
    on its first line and ↓ on its last walk the history, and its other lines move the
    caret. While the composer shows a recalled prompt unedited (`isShowingRecalled`), the
    `/` list stays closed for that text.
  - While the session's `@` picker is open, there is no recall at all
    (`Composer.recallHandler` is nil, and `recallPrompt` refuses). A recall closes any other
    picker and cancels its search.
  - The first ↑ parks the unsent draft. ↓ past the newest prompt brings it back. So does
    sending a recalled prompt (the parked draft returns to the emptied composer).
  - Editing a recalled prompt ends the recall (`PromptHistory.editing`): ↓ no longer
    replaces the edit, and the next ↑ parks the edit as the draft.
  - The recalled text replaces the draft, and the caret goes to its end.
- **Drafts across a restart** (`AppModel+DraftCache.swift`, `CachedState.drafts`,
  `Sources/MCClient/Offline/CachedState.swift`):
  - The offline cache keeps the non-empty drafts of listed sessions, the selected session's
    first. At most `CachedDraft.maxCount` (32) are kept, each at most
    `CachedDraft.maxTextBytes` (64 KiB) of text; a longer one is not kept.
  - `OfflineCacheKeeper.save` also saves when only a draft changed.
  - At launch, `restore` puts drafts back into listed sessions whose draft is empty, even
    over a live snapshot. It reads the file as untrusted: it drops an id outside 1–128
    bytes, a text over the cap, a mention the picker would refuse, and entries past the
    cap, and it clamps the selection. A line holding a control, bidi or other hidden scalar
    comes back revealed (`TextSanitizer.reveal` tokens), with the caret at the end.
  - A file written before drafts were kept reads with none. The cache exists only on the
    MacBook (client role), so drafts on the Studio's own window last until the app quits.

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
    update. A switch that is not to a narrower mode (`PermissionMode.isNarrower(than:)`) is
    signed first (`PresenceStatement.setMode`); a declined prompt puts the chip back.
  - A mode narrowed while the session works applies from the next turn: `nextTurnModes`
    keeps it until the session stops working (`reconcileModes`), and the chip reads
    "<mode> · next turn" (`modeAppliesNextTurn(for:)`, `ModeChip.appliesNextTurn`).
  - A session update that reports the mode settles the change.
  - A `failure` answering that session's `setSessionMode` reverts only its change
    (`revertModeChange(of:)`). From an older host, an `.error` reverts only the change of a
    session whose id its text names (`revertModeChanges(namedIn:)`).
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
  The note says "Applies at once" for each list that came from the catalog. Such a session
  takes a model or effort change mid-turn (`SessionLifecycleModel.takesChangesMidTurn`,
  `canChooseModel`); a restart still waits for the turn to end.

## Commands: the palette and `/` completion

The command palette (⌘K) and the composer's `/` list both read the session's catalog
(spec §8, §9). Filtering is local: no keystroke reaches the host.

- **Rows, built once.** `CommandPalette.index(catalog:agent:)`
  (`Sources/MCUI/Model/Session/CommandPalette.swift`) builds a `PaletteIndex`
  (`PaletteIndex.swift`): the rows, sanitized, with names and summaries folded.
  - `AppModel.paletteIndexes` keeps one per session. It is rebuilt when a `sessionCatalog`
    arrives, and an open palette re-ranks at once.
  - A keystroke only ranks (`PaletteIndex.ranked(query:limit:include:)`) and sanitizes
    nothing. The budget test counts the sanitized strings through `SanitizeProbe`
    (`CommandPalette.$probe`): zero per keystroke.
  - Without a catalog (a session the host drives through its terminal), the static lists in
    `SlashCommands` (`Model/Timeline/SlashCommands.swift`) stand in, built once per agent.
    Their rows only insert text.
  - Sections, in this order: Octopod (native and UI routes), Commands, Skills (source
    `skill`), Agents (`catalog.agents`, which insert `@name `).
  - Ranking is `SlashCommands.rank`: exact name, then prefix, then contains, then summary.
    Ties keep section and catalog order.
  - The limit applies after filtering: the palette shows 50 rows (`PaletteState.rowLimit`),
    the `/` list 6 commands, and agents never take a command's place. `RankedRows.hidden`
    counts the rest ("N more").
  - At most `SessionCatalogStore.Limits.commands` and `.agents` entries are read, before any work.
- **Untrusted names.** A command or agent name goes back into the composer, so a name that
  is empty, over 64 bytes, not plain ASCII (letters, digits, `-`, `_`, `:`, `.`), or starts
  with `-` or `.` drops the entry. Summaries and terminal reasons go through `CardText.plain`.
- **Collisions** (`CommandPalette.effective`). Names are compared without case.
  - Where two collide, a native or UI route beats text, then an `octopod` or `builtin`
    source beats a custom one or a skill, then catalog order wins.
  - A kept command's aliases take their names too, so a skill or custom command can never
    pose as `/context`.
  - Typed, an exact name is matched before any alias.
- **Actions** (`PaletteRow.Action`), from the command's `route`:
  - `passthrough` → `.insert("/name ")`: it only fills the composer.
  - `terminal(reason)` → `.openTerminal(reason:)`: `openInTerminal(sessionId:)`, the
    terminal hand-off (a working session asks first). The row shows the reason as its
    tooltip and in its accessibility label.
  - `ui(surface)` → `.show(surface, argument:)`. The surface is the model or effort menu,
    the mode, Plan, rename, resume, help (the palette), End session or Review
    (`openReview`). `mention` puts `@` in the composer, where the picker opens on it.
    `background` (Codex's `/ps`, and the palette's own **Agents** row) opens the Agents view
    (`toggleAgents`, see [Agents view](#agents-view)). An `unknown` surface is left out.
  - `native(name)` → `CommandPalette.nativeAction`:
    - **Panels.** MCP, context, usage, status, rules, hooks and memory become
      `.openPanel(SessionPanel)`: `open(_:sessionId:)` opens the session panel.
    - **Rewind and fork.** `rewindFiles`, `rewindConversation` and `fork` become
      `.rewind(RewindKind)`. `AppModel.rewind(_:sessionId:)` resolves the target at the
      moment of action: the rewinds take the session's last user message, the fork its
      newest item. It then calls `rewindFiles(to:sessionId:)`, `rewindConversation(to:sessionId:)`
      or `fork(from:sessionId:)`, which ask before anything changes. With no message yet,
      it says "There is no message to go back to yet." and a typed one keeps its draft.
    - **Arguments.** `review`, `addDirectory` and `goal` become `.needsArgument`, and so
      does a `compact` with instructions that don't pass.
    - **Run at once.** `compact`, `newConversation`, `reloadPlugins`, `reloadSkills`,
      `export`, `queueList` and `cleanBackground` become `.run`.
    - **Left out.** Commands about one task or queued message (`stopTask`, `taskOutput`,
      `queueDelete`) belong to those items' menus.
  - `changesUserConfig` sets `caution` ("Changes your Claude settings").
  - `keyHint` is nil until the shortcut table exists.
- **Typed commands.** `sendComposer` calls `runTypedCommand` (`Model/AppModel+CommandActions.swift`).
  `CommandPalette.resolve(typed:catalog:refs:)` matches the name, then an alias.
  - An unknown name, or a passthrough command, returns nil, and the text is sent as typed.
  - A native or UI command never reaches the agent as text. One Octopod has nothing for
    (for example `/stop`, which needs a task) is refused with a toast, and the draft stays.
  - A typed argument runs only if it passes the sheet's checks. Otherwise the sheet opens
    with it and the reason, and the draft stays. The sheet clears the draft only when it
    runs, and only if the draft is still what opened it.
  - `/review x` reviews a branch when `x` is the session's branch or upstream (with or
    without the remote), and a commit when it starts one of its recent commits (four hex
    digits at least). Otherwise it is instructions. The refs come from the git panel's last
    report (`knownRefs(for:)`).
  - `/model x` and `/effort x` follow the model menu's rule (a live link, a settled
    session, no change in flight). Mid-turn they say "The model can change once this turn
    ends." and keep the draft.
- **Arguments.** `CommandArgument` (`Model/Session/CommandArgument.swift`) builds the command
  from the sheet's text. The text is trimmed, one line, at most 1 024 bytes, with no
  control or format characters (the emoji joiner is allowed).
  - A folder is an absolute path with no `..` component.
  - A branch or commit is one word that doesn't start with `-`.
  - Only "Uncommitted", and a compact, need no text.
  - A refused text keeps the sheet open with the reason (`AppModel+CommandSurfaces.swift`).
- **Running.** `runSessionCommand` sends `.runCommand(sessionId:command:proof:)` only on
  a live link. A command is never queued; a refusal shows "Not connected: the command was
  not sent." Every command goes through `sendCommand` (`AppModel+Presence.swift`): one whose
  `SessionCommand.needsPresence` is true is signed first (`PresenceStatement.command`, one
  Touch ID on a Mac with an approval key); a declined prompt sends nothing. Rewind, fork,
  background Stop, panels and MCP sign-in use it too.
- **State.** `AppModel.palette` (`PaletteState`), `commandArgument` (`CommandArgumentRequest`),
  `commandBackdrop` and `commandOutputs`.
  - The palette and the sheet add `TextInput.palette` / `.commandArgument` to
    `editingFields`, so the window's single-letter keys stay off.
  - Each remembers where focus came from (`FocusReturn`: the composer, the search field, or
    nothing) and gives it back on close.
  - Changing the session, area or project closes both (`closeCommandTransients`). A
    session that goes takes its rows, answers and transients (`reconcileCommands`).
- **Keys.** ⌘K is `KeyIntent.openPalette` (`ShortcutCatalog`, scope `anywhere`), also a Go menu item (`AppScenes`).
- **Outside a session** (A7). `togglePalette` opens the palette in every area. `PaletteState.sessionId` and
  `CommandBackdrop.sessionId` are then nil, and `AnywherePalette` (`Views/Session/CommandPaletteView.swift`) draws it
  over the area from `RootView`. Its rows are the Supervisor's section (`SupervisorPaletteRows`,
  `Sources/MCUI/Model/Supervisor/SupervisorPaletteRows.swift`, fixed strings built once per process) and, once the
  user types, the sessions and projects. Over a session the Supervisor's section joins the session's rows once the
  user types. A session's own row chosen outside a session does nothing.
  - When the typed text matches no row, `PaletteState.ranked` returns one row, `SupervisorPaletteRows.askRow`:
    "Ask the Supervisor: …" with the text cleaned and cut to 60 characters, and the action
    `.askSupervisor(text)` holding the trimmed text. It is a message, never a command.
  - ⌥↩ (`ShortcutCatalog` row `palette-ask`, scope `palette`) reaches the field as
    `insertNewlineIgnoringFieldEditor:`; `PaletteKeys` calls `PaletteFieldActions.onAsk`, which is
    `AppModel.askSupervisorFromPalette` ([supervisor.md](supervisor.md#the-supervisor-page-memory-and-asking-from-anywhere)).
  - Over a session, Return never asks: the ask row is not highlighted and `choosePaletteRow()` skips it
    (`PaletteState.showsHighlight`); ⌥↩ or a click asks. Outside a session Return on it asks.
  - `PaletteState.lead` is a row an empty query lists first and highlights: `AppModel.nextStepRow()` on the
    Supervisor page (the first followed goal's `BoardProgress.next` step) or a project page (its goals, followed
    first), action `.startStep(id)` → `startStep`, which unfolds the goal, selects the step and runs
    `openSelectedStep`.
  - `FocusReturn` also names the Supervisor composer, a project page's composer, the board (row), the memory list
    (row) and a feed (row, Home's or the project's). `takeFocusForPalette` records where the keyboard was and makes
    that place let go; `returnFocus` gives it back on close, and `cancelSupervisorComposer` after an ask.
  - Ranking leaves out a title's leading mark only when it is `/`, `@` or `›` (`PaletteIndex.name(of:)`); other titles
    are ranked whole.
  - No row is highlighted until the user types or moves (`PaletteState.showsHighlight`), and
    Return then chooses nothing. The field closes only its own opening
    (`closePalette(opening:)`), so a late report from a palette that went never closes one
    opened since.
  - `AppModel.cancel` (Escape at the window) closes the palette, then the sheet, before
    anything else. With no field taking text, it closes the shown answer card.
  - The field (`PaletteField`, `Views/Session/PaletteField.swift`) takes the keyboard as soon
    as it is in a window. `PaletteKeys` holds its keys:
    - ↑/↓ move and wrap, Return chooses, and Escape closes.
    - Tab and Shift-Tab are taken and do nothing, so the keyboard never leaves.
    - A held Return acts once.
    - The field losing the keyboard (a click elsewhere) closes the palette.
  - Return right after ⌘K, with no query and the highlight not moved, never chooses a `.run`
    row. The help row clears the query and keeps the palette open.
  - The review sheet (`Views/Session/CommandArgumentSheet.swift`) always has a keyboard
    owner: its field, or `KeyCatcher` when the target takes no text. ←/→ (in an empty
    field) and ⌘1…⌘4 choose the target (`moveReviewTarget`, `chooseReviewTarget(at:)`).
  - In the composer, `SlashSuggestions` holds the `/` list and `SuggestionMemo` ranks it
    once per change. Tab, or Return on a partial name, calls `acceptHighlighted`, which the
    key router can also call for →. A held Return (`ComposerTextView.keyIsRepeat`) sends once.
- **Backdrop and motion.** `CommandBackdropView` covers the session behind the palette or
  sheet, and a click on it closes them (`tapBackdrop`).
  - On close it lingers, clear, for `backdropLinger` (0.3 s, the exit transition), so the
    rest of a double-click lands nowhere. `lingerBackdrop` runs as the view's task.
  - Transitions are `CommandMotion`, which is the `paletteOpen` motion token (see
    "Motion"). The field takes the keyboard as it is inserted, so keys typed during the
    spring are kept.
- **Caret.** `ComposerEditorCoordinator.show` keeps the caret when text is only appended.
  When a completion or a palette row fills the composer, `ComposerEditor.caretRequest` goes
  up (`Composer.acceptedCount`, `AppModel.composerCaretRequest`). `place` then discards and
  ends any input-method composition, sets the text, and puts the caret at the end. Its own
  text change is not reported back as typing.
- **Answers.** `applyCommandOutput` (`AppModel+SessionPanels.swift`) first gives an output to
  whatever owns it: a panel, the rewind (any rewind preview), a pending MCP sign-in, or a
  toast (a fork, a stopped task, a done rewind). Anything else (an export's link, a review's
  text, a compact's `done`) becomes a card: `showCommandCard` (`AppModel+CommandAnswers.swift`)
  makes a `ShownCommandOutput` (`Model/Session/ShownCommandOutput.swift`), sanitized and cut
  once. Each answer is a new card with its own `id`. A session the client doesn't know is ignored.
  - `CommandOutputView` draws text, tables (200 rows, 8 columns), MCP servers and links.
  - A rewind preview never becomes a card.
  - A link is text with Copy (⌘⇧C) and Open (⌘⇧O). It is never opened by itself. Open
    appears only for a clean `http`/`https` URL with a host and no user name or password.

## Keyboard and focus

One table of shortcuts and one owner of focus (spec §8a.3, §8a.4). Sources are under
`Sources/MCUI/Model/Focus/` unless a path says otherwise.

- **`FocusTarget`** (`FocusTarget.swift`) names what has the keyboard: `.composer(sessionId:)`,
  `.conversation(sessionId:)`, `.approval(UUID)`, `.sidebar` (every list outside a session),
  `.terminal(sessionId:)`, or `.transient(...)`: `.completion` (the `@` picker), `.palette`,
  `.sheet(String)` (names in `FocusSheet`: the sheets, `field` for any text field that is not
  the composer, `bypass` for a focused "Allow everything?" bar), `.panel(SessionPanel)`,
  `.rewind`, `.shortcuts`, `.agents` (the Agents view).
- **`FocusCoordinator`** (`FocusCoordinator.swift`) is a value with the rules. Each returns the
  next coordinator.
  - `opening(_:)` remembers what a transient took focus from. `closing(_:exists:)` returns
    focus there, or to `fallback` (the shown session's composer, else `.sidebar`) when
    `exists` says the target is gone. A transient that closes under another leaves that one
    focused, and it returns focus where the closed one would have. At most `depthLimit` (8)
    are tracked.
  - `switching(to:drive:)` focuses the new session's composer, or its terminal.
  - `approvalArrived(_:sessionId:lastTyped:draftIsEmpty:now:)` gives the card focus only in
    the shown session and only from the composer, the conversation or the lists. A composer
    that changed within `typingGrace` (1.5 s) or holds unsent text keeps focus, and `hint` is
    true. A transient, the terminal or another focused card always keeps focus.
  - `approvalResolved(_:next:exists:)` returns focus from a focused card to where it took it
    from, or to `next`, the card waiting behind it. A card under an open transient (its note
    field) is replaced the same way.
  - `typed(printable:)` moves focus from the conversation to the composer.
  - `moving(to:)` is an explicit move (a click, ⌘L, ⌘↩) and forgets open transients.
- **`AppModel+Focus.swift`** keeps one coordinator in `AppModel.focusState`
  (`KeyboardFocus`) in step with the model. `focusClock` (`FocusClock`, not observed) holds
  the last Escape, the last typing time, the composer's caret and the announcer.
  - `reconcileFocus()` runs after every host event, every change of `selection` or
    `isComposerFocused`, an optimistic verdict, and before and after each key
    (`AppModel.swift`, `AppModel+Intents.swift`). `RootView` also calls it when the open
    transients change (`FocusReconciler` in `Views/FocusBinding.swift`), which covers closing
    by a click.
  - It settles, in order: the session shown (`settleSession`), the shown session's approvals
    (`settleApprovals`) and the transients open (`observedTransients`: a panel, Review, New
    session, the session sign-in sheet, Esc Esc's rewind, a focused bypass bar, a text field,
    the Agents view of the shown session, the palette, the argument sheet, the `@` picker,
    the shortcut overlay).
  - A session always opens with its composer focused. Approvals already pending in it are
    recorded as known, so none "arrives": its card shows the hint and no key is armed.
  - When one of those decided the focus, `applyFocus()` moves the keyboard: it sets
    `isComposerFocused`, or bumps `blurToken` so the window takes the keys. Otherwise
    `adoptObserved` follows the user: the composer when it reports focus, the conversation
    when it lost it, and outside a session the card the decision keys act on.
  - The composer reports focus late (`ComposerEditorCoordinator.focusChanged` in
    `Sources/MCUI/Views/Session/ComposerEditor.swift`): the text view's change is kept in
    `pendingFocus` (a later change replaces it) and `deliverFocus()` writes it to
    `isComposerFocused` on the next main-queue turn. Every session composer shares that
    flag. `deliverFocus()` drops the report when, as it lands, another session composer
    (a `ComposerTextView` whose delegate is a `ComposerEditorCoordinator`) is first
    responder of the window it reported from. On a switch the new composer takes the
    keyboard in the same turn (`ComposerTextView.viewDidMoveToWindow`), so the leaving
    composer's late "false" is dropped: a view update between it and the new composer's
    "true" (a menu's or a sheet's runloop, an animation frame) cannot make the new
    composer give the keyboard away. The same holds for quick A→B→A switches.
  - When a focused card goes and another already waits, that one takes focus and
    `settleUntil` is set: `y`, `a` and `n` do nothing for `settleDuration` (0.6 s).
    `windowBecameKey(_:)` (from `RootView`, on `NSWindow.didBecomeKeyNotification`) sets the
    same pause for a focused card. In the Inbox and on Home `adoptObserved` sets it when a
    key's own decision (`focusClock.isPerformingKey`, the card in `inFlight`) moved the
    selection to the next card; a click on a card's button sets none.
  - `setEditing(_:_:)` clears `isComposerFocused` when a field takes the keyboard, and
    reconciles: the field is the transient `.sheet(FocusSheet.field)`, so leaving search, a
    rename, a note or a form field returns focus where it was.
  - An approval's arrival is announced through `focusClock.announce`: politely
    (`accessibilitySpeechAnnouncementPriority = .low`) when the card did not take focus.
  - The composer's menus and an unfocused "Allow everything?" bar are not transients. They
    are entries of `AppModel.cancellable`, the ordered list of what Escape closes. Tab in the
    composer while the bar asks sets `bypassFocused` (`.sheet(FocusSheet.bypass)`): Return is
    `.confirm`, Tab `.focusComposer`, ⇧⇥ `.cycleMode`. `confirmByKey` confirms only with the
    bar focused and an empty draft, and takes the Return either way; `typed(_:in:)` clears
    `bypassFocused` and returns focus to the composer.
  - `FocusClock.announce(_:polite:)` builds the announcement (`message(_:polite:)`) and hands
    it to `announcer`; tests replace `announcer`.
- **`ShortcutCatalog`** (`ShortcutCatalog.swift`) is the table: `Shortcut` rows with `id`,
  `keys` (`KeyInput`), `title`, `intent` (`KeyIntent`), `scope`, `taps` (2 for Esc Esc) and
  `prefix` (the key pressed first in a two-key chord: ⌃X of ⌃X ⌃K; the hint draws both).
  Scopes: `anywhere`, `session`, `composer`, `list`, `approvalCard`, `transient`.
  - `hint(for:)` gives the key every card, button, the inbox legend (`KeyLegend`) and the
    overlay draw. `active(for:session:)` is what the overlay lists. `collisions` must be empty.
  - `typing` lists what typing does in the composer (Return, ⇧Return, `/`, `@`); those are the
    editor's, not routed.
  - `transientIntents(of:)` says which transient-scope rows a transient uses: Rewind picks and
    confirms, the bypass bar confirms, the overlay scrolls (↑/↓, Page keys), the Agents view
    moves, opens and stops. Rows whose id starts with `agents-` (`j`, `k`, `x`, ⌃K) work only
    in the Agents view (`agentsOnlyKeys`, `works(_:in:)`). The router and
    `active(for:session:)` both read them.
  - `KeyInput.canonical` turns a ⌃-letter that arrives as its control character (⌃K as
    U+000B) into the letter; Tab and Return keep their keys.
- **`KeyRouter.intent(for:focus:context:lastEscapeAt:now:)`** (`KeyRouter.swift`) is the only
  place a key becomes an intent. It reads the catalog's rows.
  - A chord (`anywhere`, `session`) means the same wherever focus is.
  - Escape: `.cancel` on a transient, a card or a list; in the composer or on the conversation
    `.cancel` when `KeyContext.canCancel` or a completion is open, else `.interrupt` when a
    turn runs, else `.openRewind` when the last Escape that did nothing was at most
    `doubleEscape` (0.5 s) ago and the draft is empty, else nil.
  - `y`, `n`, `a` only with focus on `.approval(id)` and `KeyContext.pendingApproval == id`.
    `a` without `offersSessionScope` is nil. Return is `.confirm` there only with
    `KeyContext.confirmsCard` (a plan whose Approve button `y` armed).
  - Composer: ⇧⇥ `.cycleMode`; Tab, or → at the end, `.acceptCompletion` with a completion
    open; ↑/↓ `.historyPrevious`/`.historyNext` with the caret on the first/last line.
  - Prompt history: the editor (`ComposerEditor.recall`) checks the caret's line as laid out,
    then `DraftKeeping.recall` calls `AppModel.recallByKey(_:in:)`. That routes ↑ or ↓ with the
    edge set (`FocusClock.caretEdge`), and `.historyPrevious` / `.historyNext` call
    `recallPrompt(_:in:)`. Nothing is recalled unless the composer has focus, so not while the
    `@` picker or anything else is open.
  - →: `EditorCommand.right`. `Composer.acceptByRightArrow` routes it for the `@` picker
    (`composerKey`), and accepts from the `/` list itself when `caretAtEnd` says so
    (`AppModel.isComposerCaretAtEnd(in:)`, from `noteComposerCaret`).
  - `KeyMap.intent(for:)` (`Model/KeyMap.swift`) is the router's answer for `.sidebar`.
- **`AppModel.handle(_:)`** (`Model/AppModel+Intents.swift`) reconciles, routes, and performs.
  Plain keys still belong to a text field or the terminal. A key with no intent typed on the
  conversation, or on a focused card of the session, goes into the composer
  (`typeIntoComposer`); a card's own keys and digits never do. `approveByKey` never sends an
  allow for a plan or a form: it calls `focusCard(id:)`. For a plan that may be approved, in
  its session, it also sets `armedPlan`; `confirmByKey` (Return) then calls `approvePlan`, and
  any other key clears it. `PlanApprovalCard` draws the ring and ↩ on Approve while armed.
  A repeating Escape is dropped before it is routed (`EditorCommandHandling.perform`,
  `PaletteKeys.perform`; the window only takes key-down presses).
- **The composer's keys.** `Composer.onKey` (`Views/Session/Composer.swift`) offers Escape,
  Tab, ⇧⇥ and Return to `AppModel.composerKey(_:)` after the `@` picker and the `/` list had
  them (and ↑/↓ while a transient is open over the composer). Escape, Tab and ⇧⇥ are always
  taken, so focus never leaves the composer.
  `SessionView` reports the caret (`noteComposerCaret`) and typing (`typed(_:in:)`).
- **Esc Esc.** `openRewindByKeys` asks `rewindConversation` for the last user message and
  opens `.transient(.rewind)`; `moveRewind(by:)` and `.confirm` are ↑/↓ and Return. Return
  confirms only with an empty draft, and `typed(_:in:)` cancels the question.
- **Session keys** (`Model/AppModel+SessionSwitch.swift`): `stepSession(by:)` walks
  `sidebarSessionIds`; `openSession(at:)` is ⌥⌘1…9; `jumpToApproval()` is ⌘↩ (it also ends any
  field's editing). ⌘L is `focusComposerByKey`, ⌘⇧L `focusConversationByKey`. The menu
  (`App/AppScenes.swift`) carries all of them, so they work while a text view has the
  keyboard: ⌃⇥, ⌃⇧⇥, ⌘], ⌘[, ⌥⌘1…9, ⌘↩, ⌘L, ⌘⇧L and ⌘/. While the New session panel is up
  the menu's ⌘↩ goes to the panel.
- **⌘N in a project** (`Model/AppModel+NewSession.swift`): `beginNewSession` ends with
  `openOnCurrentProject`. When `currentProjectPath` (the project page, or the shown session's
  project) is in `projects`, the panel chooses it and goes to the `.prompt` step, so starting
  a session there is ⌘N, the prompt, Return (spec §8a.6). Otherwise the panel opens at the
  Project step on `preselectProject()`'s choice (the last project, else the first). That
  includes a ⌘N before the host's projects list has arrived (`projects` empty, such as just
  after connecting): `beginNewSession` asks for the list each time, and the step stays at
  Project when the list comes. Shift-Tab walks back to the other steps. Resume
  (`beginResume`) goes through `beginNewSession` too, so it starts with the project on screen
  highlighted rather than the last one; `setNewSessionMode(.resume)` then goes back to the
  Project step, and a `projectPath` given to `beginResume` wins.
- **Loop and latency tests.** `Tests/MCUITests/Feel/KeystrokeLoopTests.swift` plays every loop
  of spec §8a.6 through `KeyScript` (`Feel/Support/KeyScript.swift`), which delivers keys as
  the window does: the New session panel, a reply field, the composer in `Composer.handleKey`'s
  order (`@` picker, `/` list, `composerKey`, then the editor's Return and ↑/↓), and
  `AppModel.handle` for everything else. `LoopHarness` builds the model on a scripted host
  with a virtual clock. `EfficiencyLoops` reads the loop table from the spec, so a loop added
  there without a test fails. `InteractionLatencyTests` times the warm switch, palette
  filtering over 500 commands and `y` on a card with `PerfHarness`, and checks that none of
  them sends anything but timeline watches before it is done.
- **Views.** `ShortcutOverlay` (`Views/ShortcutOverlay.swift`) draws
  `ShortcutGroup.groups(of: model.activeShortcuts)`: one row per action (keys that do the same
  share it), scrolled by `focusState.shortcutsScroll`. `DecisionCard` draws key caps only on
  the selected card. `InlineApprovals` draws `ApprovalHint`
  ("⌘↩ to review", `Views/Session/ApprovalHint.swift`) above a front card that waits, and the
  focus ring (`focusRing`) on one that has the keyboard; `InlineApprovalCard` draws key hints
  only then. `SessionRegion` sets VoiceOver's order: header, notices, conversation, approval,
  composer.
- **Tests:** `Tests/MCUITests/Feel/` (`FocusCoordinatorTests`, `KeyRouterTests`,
  `ShortcutCatalogTests`, `ApprovalFocusTests`, `ComposerKeyTests`, `FocusFixTests`),
  `ShortcutOverlaySnapshotTests`, `KeyboardTests`.

## Mentions: the `@` picker

The composer's `@` picker (spec §8, §8a.3) lists files from the agent's own search, then the
session's agents (Claude) or skills and apps (Codex, `SessionCatalog.apps`).

- **The word.** `MentionQuery.active(in:caret:)` (`Sources/MCUI/Model/Session/MentionQuery.swift`)
  finds the `@word` at the caret: the first `@` back from the caret that is at the start of
  the text or after whitespace, then no whitespace up to the caret. A later `@` belongs to the
  word (`@node_modules/@scope/x`). The caret is a UTF-16 offset. The range runs to the end of
  the word; the query is the text before the caret. A word longer than 256 bytes is not a mention.
- **Reporting the caret.** `ComposerEditor.onCaret` reports the text and the caret from
  `textViewDidChangeSelection`, and from `textDidChange` before the text itself (so a forward
  delete, which leaves the caret, re-reads the word). The caret is nil while text is selected
  or an input method composes. Changes made by `updateNSView` or `place` are not reported.
  `AppModel.composerCaretMoved(sessionId:text:caret:)` (`Sources/MCUI/Model/AppModel+Mentions.swift`)
  opens, ranks or closes `AppModel.mentionPicker`.
- **Rows.** `MentionPicker` (`Model/Session/MentionPicker.swift`) is a value.
  - `MentionIndex` (`MentionIndex.swift`) holds the agents, or the skills then the apps, built once when the
    picker opens and again when a `sessionCatalog` arrives. Names must pass
    `CommandPalette.isSafeName`, once each without case.
  - `typing(_:newId:)` ranks at once: the last file answer filtered by the query (its letters
    in order, over UTF-8 folded when the answer came), then the local rows. It returns the
    `searchFiles(sessionId:query:requestId:)` the query needs, or nil when the query did not change.
  - `receiving(requestId:items:catalog:)` takes only the latest request's answer and reads at
    most 512 items. The highlight stays on its row while that row is listed, when the user
    moved it or it was on a file; an unmoved highlight on an agent or skill gives way to the
    best file. `ending(requestId:)` stops the wait without an answer.
  - At most 20 rows; agents and skills keep five places when files would fill the list.
  - A keystroke folds no string: the budget tests count through `MentionPicker.$probe`
    (zero per keystroke) and time a keystroke over 512 files, 1 000 skills and a
    20 000-character draft (the fastest of seven runs, within 40 ms: the 8 ms budget with
    ×5 headroom for a loaded test machine).
- **Host paths are untrusted.** A path that is empty, absolute, starts with `~`, has an empty,
  `.` or `..` part, holds a NUL or is over 1 024 bytes is not listed (`isContainedPath`). A
  folder gets one trailing `/`. Rows are drawn through `TextSanitizer.reveal`
  (`MentionPicker.label(for:)`, once per row); a path with hidden characters is listed with
  them as tokens and fails `isAcceptable`, so a picked path is inserted exactly as listed.
- **File search.** Only a host that announces `HostFeature.structuredSessions` is asked
  (`canSearchFiles`). `HostConnection.features` yields each snapshot's announced features
  (`Sources/MCClient/HostConnection.swift`, empty when a live link ends), and `AppCoordinator`
  passes them to `AppModel.apply(hostFeatures:)`. Today's host does not announce it, so the
  picker lists agents and skills only and never says "Searching files…".
  - `scheduleMentionSearch` sends the search after `mentionDebounce` (60 ms) of quiet, through
    `mentionSleep` (tests use a virtual clock); `sendMentionSearch` checks again that the
    request is still the open picker's latest and the host searches.
  - `ServerMessage.fileMatches` goes to `applyFileMatches`. An `.error` from the host, or
    `mentionSearchTimeout` (2 s) without an answer, ends the wait (`endMentionSearch`).
  - `isSearchingMentions` is the picker's wait while the host searches.
- **Keys.** `Composer.handleKey` asks `AppModel.mentionKey(_:)` first, which decides on the
  picker as it is at the moment of the key. ↑/↓ move. Tab accepts, and is kept while nothing is
  listed, so focus never leaves the composer. Return accepts while rows are listed and
  otherwise sends. A held Return or Tab acts once (`EditorCommandHandling.perform` ignores the
  repeats). Escape goes through `AppModel.handle`: `cancel()` closes the picker after the
  palette and its sheet, keeps the composer focused, and keeps it closed until that session's
  draft changes (`mentionDismissedText`, per session).
- **Closing.** Besides Escape, the picker closes when the session changes, the message is
  sent (`sendComposer`), the draft no longer has the `@word` at `mentionCaret`
  (`mentionDraftChanged`, from `setComposerDraft`), the link fails or the session ends (the
  composer is disabled), or the composer loses the keyboard (`isComposerFocused` false). A row
  is not focusable, so clicking one keeps the composer's keyboard.
- **Accepting.** `acceptMention(at:)` finds the `@word` again in the live draft (nothing
  changes if it went) and replaces it with `MentionPicker.insertion(for:)`, plus a space unless
  whitespace already follows. The caret goes after the mention and after a following space or
  tab, never past a line break. Mentions no longer in the text are dropped, then the new one
  is added (`DraftMentions.adding`, at most 64). `composerCaret` carries the new text, the
  caret and the `Edit` (the `@word`'s range and its replacement); on the next `caretRequest`,
  `ComposerEditorCoordinator.place(_:caret:)` makes it through `shouldChangeText`,
  `replaceCharacters` and `didChangeText` as one undo step, after ending an input-method
  composition. If the view no longer shows the text the edit was made from, it shows the
  model's text instead. Any other draft change clears `composerCaret`.
- **The list.** `MentionPickerView` shows `window(count:selection:)`: the first `visibleRows`
  (8) rows, or the eight ending at the highlight once it moves past them, so the highlight is
  in view from the first frame; `position(of:count:)` adds "9–16 of 20". It is not a scroll
  view: the mouse wheel does not move it. VoiceOver hears "N mentions" when it opens, each new
  highlight, and the note.
- **Chips and sending.** `DraftMentions.ranges(of:in:)` finds each mention's text as a word of
  its own: after the start or whitespace, and before the end, whitespace, `, ; : ! ? ) ] }`,
  quotes, or a full stop followed by whitespace or the end. `MentionChips.draw` tints those
  ranges with the layout manager's temporary attributes, so the text and the caret are
  untouched. `sendComposer` sends `draftMentions(for:)`, the mentions whose text is still
  there. With attachments, `finishAttachmentSend` adds an image mention for each image stored
  inside the session's `projectPath`, by its path relative to it, and for each one stored in
  the host's upload folder of the session (`…/attachments/<sessionId>/<name>`), by its host
  path (`DraftMentions.images(from:in:sessionId:)`, `isUpload`). Both drivers read an image
  mention only from those two places and refuse the whole message otherwise. The host paths
  also stay in the text (`AttachmentPrompt`).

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
  - `ToolStrip` draws a parent with its children indented behind a hairline
    (`NestedToolSteps` in `Views/Session/ToolCapsule.swift`). It shows the newest 24
    children and counts the rest ("12 earlier steps"). A click on the count shows every
    child the store keeps, and "Show fewer" goes back.
  - The store keeps fewer than `TimelineStore.Limits.childrenPerCall` (250) children per
    call. At 250, 50 are forgotten like trimmed rows: the oldest finished ones first, and
    running ones only when there are not enough finished. They are counted in
    `ToolCallRow.hiddenChildren`, and the failed ones among them in `hiddenFailed`. A late
    result for a forgotten child is ignored.
  - Nested calls count as steps: `ToolCallRow.stepCount` is the call, its children and its
    forgotten children. `ToolStepsSummary` counts children in its steps, running, failed and
    edits, and forgotten children in its steps and failed. `ToolText.stripLabel` counts them.
- **Edited calls.** `ToolCall.userModified == true` shows "edited" on the capsule
  (`ToolCallRow.isEdited`).
- **`lastBuiltRowIds`** lists the rows built anew in the last update, not taken from the row
  cache. Tests read it through `RowProbe` (in `Tests/MCUITests/StreamingSnapshotTests.swift`)
  to assert spec §8a.2: a notice or a nested call rebuilds exactly one row.

## Streaming performance

Spec §8a.2 and §8a.5. The budgets are constants in `Sources/MCUI/Model/Feel/FeelBudget.swift`.
`FeelSignpost` (`Model/Feel/FeelSignpost.swift`) wraps budgeted work in `os` signposts
(subsystem `Octopod`, category `feel`); `timeline.apply` is the interval around one batch
reaching a store. Signpost names are static strings.

### One update per frame

`AppModel.applyTimeline` (`Model/AppModel+Timeline.swift`) hands the watched store at most one
batch per frame while `TimelineFlow.isCoalescing` is on. `RootView` turns it on when it appears
(`AppModel.coalesceTimelineFrames`). A model no window draws applies every batch at once.

- `FrameCoalescer` (`Model/Timeline/FrameCoalescer.swift`) is the gate. It is a pure value;
  time is an argument. The frame is `FeelBudget.frame` (16.667 ms).
- A batch that arrives a frame or more after the last hand-out is applied at once
  (`passes`). So the first token is not delayed.
- Later batches in the same frame are held. A held item is replaced by a newer item with the
  same id only when the store would treat both alike (`TimelineFlow.replaces`): two messages,
  two notices, two plans, two unknown records, or two tool calls with the same `toolUseId`,
  parent and question-or-not. Any other pair is held in order. The rows end up the same as
  without the gate.
- The model asks for one hand-out at the frame's end (`TimelineFlow.schedule`, one
  `Task.sleep`). It then applies everything held as one `merge`.
- The model's clock is a wall clock and may be set. The wait is clamped to one frame
  (`FrameCoalescer.delay`), the timer runs on real time, and a last hand-out that lies in the
  future is ignored. So a clock that moves back never holds the stream for more than a frame.
- `commitTimeline` is the one place that calls `dropStaleRewind` for a timeline batch.
- A reset drops what is held, because it carries the whole conversation, and is applied at
  once.
- `syncWatch` applies what is held before it leaves a session. Nothing received is dropped.
- At `TimelineStore.Limits.items` held items the model applies them without waiting.

### The idle client (FEEL2)

A laptop on the Sessions page does no work between heartbeats while the agents are idle.
`Tests/MCUITests/Feel/IdleClientTests.swift` drives the window's `RootView` through
`AppCoordinator` and a real `HostConnection` over a pretend remote link (`IdleStudio`):
heartbeats every 40 ms with their pongs and acknowledgements, the app's clock ticking every
second, and Git refreshes answered. A `RenderProbe` (`Model/Feel/RenderProbe.swift`, in the
environment as `\.renderProbe`; the app has none) counts the `body` evaluations of
`Sidebar`, `SessionsBoard`, `SessionView`, `ConversationBody`, `ConversationList` and
`TimelineRowView`. The tests run for a remote and a local link, in a 1× and a 2× window
(`RetinaTestWindow`).

- **Lines are decoded off the main actor.** `HostConnection` is an actor: it reads, decodes,
  assembles line parts, answers its own heartbeat and acknowledges bytes. A pong never
  reaches the main actor; only its round trip does (`HostConnection.latencies`).
- **The round trip changes nothing it does not show.** `AppModel.apply(latency:)` keeps a
  new round trip only when the connection tile would show it differently (`LinkQuality`:
  whole milliseconds and bars). In the sidebar only `SidebarConnection` reads it, inside an
  `ObservationScope` (`Model/Feel/RenderProbe.swift`): a view that reads the model in its
  own `body`, so what it reads invalidates it alone, never the `Sidebar` that built it.
  Home's connection tile (`ConnectionView` in `Views/Home/HomeSections.swift`) reads it too.
- **The clock invalidates only what shows time.** `AppModel.tick` moves `now` every second.
  `SessionView` reads it only inside the `ObservationScope` around `SessionBanners`; the
  inspector's Agents and Usage parts read it in their own views.
- **Streamed rows invalidate only the list.** `AppModel.runningAgents(in:)` reads the
  conversation's rows (`TimelineStore.runningAgentCalls`). Only `RunningAgentsChip` (the
  header's "N agents") and `InspectorAgentsSection` read it, each in its own body, so a
  streamed piece draws the conversation (once per frame, `FrameCoalescer`) and those two,
  never the session view around them.
- **The header measures nothing to fit (SES1).** `SessionHeader` used `ViewThatFits`, which
  built its choices again for every width (about 100 `GitChip` bodies per pass during a
  panel's glide, LOOP1). Its fit is now `SessionHeaderFit`, decided from the session's
  width alone (see [The session header and inspector](#the-session-header-and-inspector-ses1)).
  `GitRefresh` sits on the header's line once.
- **The offline cache records in place.** `OfflineCacheKeeper.record` calls
  `TimelineRecorder.apply(_:at:)`, which updates the one timeline in place and merges by id
  in linear time. Before, every streamed piece copied every kept timeline and searched the
  session's items once per item.

Targets, all asserted: no `body` evaluation of the watched views from heartbeats, pongs,
acknowledgements, the clock or Git answers; no window layout pass in an idle second; at
most one conversation draw per frame while a reply streams, and no session view draw.

### Scrolling on the laptop (FEEL3)

The conversation scrolls over local data: `TimelineStore` keeps the drawn window and the
items in memory, and only **Show earlier** past what the store holds asks the host again
(`TimelineStore.showEarlier` → `AppModel.reloadTimeline`). Scrolling sends nothing about
the viewport to the host. What scrolling did cost, and what changed:

- **The window's minimum is not measured.** AppKit asks the window's hosting view for its
  minimum size on layout passes; behind `.frame(minWidth:minHeight:)` SwiftUI answered by
  laying the whole window out again at 960 × 620 (the header's `ViewThatFits` choices, the
  Git chip, the project badge, the conversation). The roots now use `WindowMinimum`
  (`Sources/MCUI/Views/WindowMinimum.swift`, `.windowMinimum(width:height:)`): a `Layout`
  that answers a proposal at or below the minimum with the minimum and a larger one with
  itself, without asking its content; only an ideal-size question (a nil proposal) asks.
  It places the content centred with the bounds' size. `RootView` holds 960 × 620
  (`RootView.minimumSize`), `ShellView`'s other phases 760 × 560 (`ShellView.minimumSize`).
  The window's `contentMinSize` stays the same, and the window resizes and zooms as before.
- **The minimum question asks no alignment of the content (FEEL4).** The `Window` scene
  holds the root in a stack, and while answering the minimum the stack asks the root for
  its alignment guides. The `Layout` protocol's default `explicitAlignment` places the
  subviews to find theirs, which still laid the whole window out at the minimum size on
  every pass. `WindowMinimum` implements both `explicitAlignment(of:in:proposal:subviews:cache:)`
  methods (horizontal and vertical) and returns nil, so the stack uses its default guide and
  nothing is sized or placed. The conversation's own containers (`HeldWidth`, `SizingProbe`)
  keep the default: they are asked their guides only at the size they were just laid out
  at, which SwiftUI answers from its cache.
- **A layout pass measures nothing it is not placing (LOOP1).** Measured on the MacBook
  with the laptop benchmark, every layout pass of the window took about 80 ms. Any state
  change starts one (a row's hover, the follower, the clock), and so does every frame of a
  panel's move. Each pass sized the whole content again at other sizes:
  - The banners' `.safeAreaInset(edge: .top)` asked the content for its minimum height
    (`InsetViewLayout.primaryMinimum`) to place them. `TopBannersLayout`
    (`Sources/MCUI/Views/TopBanners.swift`) now puts the banners at their own height on
    top and the content in the rest. Given a size, it answers with that size without
    asking the content.
  - The stacks around the session view and the conversation asked them for their
    smallest and largest sizes (proposals of 0 and infinity). Behind `.frame(maxWidth:
    .infinity, maxHeight: .infinity)` that reached the whole subtree, and the header's
    `ViewThatFits` built its choices again for each width. The conversation now sits in
    `FillLayout` (`Sources/MCUI/Views/FillLayout.swift`, `.fillsProposal()`), which
    answers a given size, infinity included, with itself. It asks its content only for an
    unspecified (ideal) dimension.
  - Both layouts return nil from `explicitAlignment`, as
    `WindowMinimum` does (FEEL4). Without that, a stack's alignment question placed the
    window's content a second time on every frame of a panel's move.
- **Scrolling writes observed state only when something shown changes.**
  `AppModel.conversationScrolled(distanceFromBottom:byUser:in:)` writes the store's
  `follower` only when it changes (following stops or starts, the pill comes or goes). The
  list keeps its raw geometry in `ConversationList.Seen`, a reference that is never
  observed. `SidebarPointer.update` (the pointer over a sidebar element) writes only a
  change.
- **A row's hover is its own state (FEEL4).** `HoverReader`
  (`Sources/MCUI/Views/Session/Interactions.swift`: the copy button on a bubble, tool
  capsules, icon buttons) keeps the pointer in a `@State` Bool, written through `HoverWrite`
  only when it changes. Rows that pass under a still pointer while scrolling write no
  observed object: an `@Observable` write ran a whole-window transaction from inside
  `onHover`. `SidebarPointer` is only the sidebar's (`SidebarHoverSurface`). A changed follower draws `ConversationBody` and the list, never the
  session view, header, Git chip, project badge, composer or sidebar.
- **The artifact chips' refresh writes only what changed.** Each reply's
  `MentionedArtifactChips` asks the Studio to list the session's files when the reply names
  a path with no chip, at most every 10 s (`MentionedArtifacts.refreshInterval`), also as
  rows scroll into view. `ArtifactsModel.apply(.artifacts)` and `refresh` now write
  `listings`, `loading` and `notice` only when they change, so a listing answered the same
  redraws no row.
- **Other remote paths, checked.** No row fetches content as it appears other than that
  listing. The offline cache records messages in place and saves every 30 s on its store's
  actor (`OfflineCacheKeeper`), never on a scroll. Heartbeats and byte acknowledgements stay
  on the `HostConnection` actor.

`Tests/MCUITests/Feel/ScrollFeelTests.swift` hosts `RootView` as the app does (the hosting
view's `sizingOptions` is `[.minSize]`, and the root sits in a stack, as in the `Window`
scene) behind `AppCoordinator` and a `HostConnection` over
`IdleStudio`, with 400 items (replies with headings, lists and code blocks), and scrolls the
list's clip view by 60 pt per frame. It asserts, at 1× and 2× and for a remote and a local
link: no `body` evaluation of the sidebar, board, session view, header, Git chip, project
badge or composer; the conversation sized only at its own width (`SizingProbe` around the
list); main-thread work per frame within `FeelBudget.promotionFrame` (8.3 ms, a 120 Hz
frame). Over a link that answers 60 ms late, scrolling up through the history sends no
`watchTimeline`, at most one `listArtifacts`, no request twice, applies no timeline
update, and the reading place holds when the listing lands.

### Performance diagnostics

**Settings › General › Troubleshooting › Performance diagnostics** (`AppSettings.performanceDiagnostics`,
saved as `MissionControl.performanceDiagnostics`; also a launch argument,
`-MissionControl.performanceDiagnostics YES`) turns on `PerfDiagnostics`
(`Sources/MCUI/App/PerfDiagnostics.swift`), owned by `AppShell`.

- While on, there is one `RenderProbe` (`Sources/MCUI/Model/Feel/RenderProbe.swift`), the
  same counters the tests use: `ShellView` puts it in the environment (`\.renderProbe`) and
  `PerfDiagnostics` on the model (`AppModel.probe`). Off, there is none, and every counting
  site is a nil check. Counting is on the main actor, in plain integers and dictionaries
  keyed by enums or wire names: nothing is formatted per frame.
- What is counted: `body` evaluations (`RenderProbe.Site`: sidebar, board, session view,
  header, conversation body and list, rows, Git chip, project badge, composer,
  `HoverReader`); observed-state writes by source (`RenderProbe.Write`:
  `conversationScrolled`, `latency`, `clock`, `timelineApply`, `hover`); scroll geometry
  changes; timeline batches applied; the root's layout passes and their time, and its
  minimum-size questions and their time (`WindowMinimum`); messages sent and received by
  wire name, the items answers carried, and the longest time from `watchTimeline`,
  `listArtifacts` or `gitStatus` to its answer applied (`MessageTally`, counted in
  `AppCoordinator.enqueue` and `pumpMessages`).
- Frames: `FrameMeter` (`Sources/MCUI/Views/FrameMeter.swift`), behind the window's content
  while on, runs a display link and notes each frame in `FrameTally`, against the screen's
  own rate (`NSScreen.maximumFramesPerSecond`; 60 off screen). A gap over 1.5 frame
  budgets is a frame over budget.
- Each second `PerfReport.line` (`Sources/MCUI/Model/Feel/PerfReport.swift`) writes one
  line to `client-perf.log` (`RotatingLogFile`, two files of 1 MiB) and the counts start
  again. `DiagnosticsLog` (`Sources/MCUI/App/DiagnosticsLog.swift`) picks the folder: the
  host's `logs` in the data folder while this Mac's role runs the host (the running role,
  else the saved one), and otherwise (a laptop client, or no role yet) the user's logs
  folder, `~/Library/Logs/Octopod` (`AppEnvironment.userLogs`, set by the app). The folder
  is created 0700 and the file 0600 on the first write. Settings shows the file's path
  under the switch (`DiagnosticsLogRow`, home as `~`) with **Show in Finder**
  (`AppEnvironment.revealer`), which selects the file, or the nearest folder before it
  exists. Fields, in order: `page`, `link` (`remote` or
  `local`), `window` (size and backing scale), `display` (Hz), `budget`, `frames`,
  `overBudget`, `longest`, `layouts`, `layoutTime`, `minSizes`, `minSizeTime`, `scrolls`,
  `timelineApplies`, `writes`, `bodies`, `sent`, `received`, `items`, `answerTime`. Counted
  kinds read `name:count`, sorted; `-` is none. Pongs and acknowledgements never reach the
  main actor; only round trips the tile shows are counted (`latency`).

### The laptop benchmark (LOOP1)

`--octopod-benchmark scroll` measures scrolling and panel motion in the running app, on the
screen it runs on. Without the flag nothing changes: `AppEnvironment.benchmark` is nil and
no run starts. The live environment (`Sources/Octopod/OctopodApp.swift`) parses the
arguments with `BenchmarkOptions.parse` (`Sources/MCUI/Benchmark/BenchmarkOptions.swift`):

- `--benchmark-session <id>`: the conversation to scroll. Without it the run opens the
  three newest live conversations (not terminal sessions) and the three dearest
  (`costUSD`), and keeps the one with the most rows held.
- `--benchmark-seconds <5…300>`: how long it scrolls (20).
- `--benchmark-screen current|builtin|external`: where the window goes first.
- `--benchmark-tag <name>`: names the files (`result-<name>.json`); without it, the UTC time.
- Ids and tags are 1 to 64 of `A-Z a-z 0-9 . _ -`. A bad or unknown `--benchmark-…` flag
  still runs, only to write a result that names it, and quit.

`AppShell` starts a `BenchmarkRun` (`Sources/MCUI/Benchmark/BenchmarkRun.swift`) when the
launch asks for one. It talks to the app only through `BenchmarkApp`
(`Sources/MCUI/Benchmark/BenchmarkApp.swift`; `ShellBenchmarkApp` in the app), which can
open a conversation, hide and show the sessions list, pin and unpin the sidebar without
saving it (`SidebarLayout.setPinned(_:saving:)`), and turn the diagnostics' probe on for the
run without touching the setting. It never sends a message, approves, answers, starts or
ends a session. Opening a conversation sends what opening it by hand sends (`watchTimeline`
and the reads that follow).

The run, in order:

1. Waits up to 120 s for a role, an unlocked app (it never measures behind the app lock),
   the connection and the sessions.
2. Opens the chosen conversation and waits for its rows (10 s).
3. Moves the window to the asked screen, centred at its own size (`BenchmarkWindow`), and
   finds the conversation: the largest scroll view whose content is taller than it shows.
   If the pointer is on that screen, it moves the window so the pointer rests on the
   conversation, as a hand on a trackpad does (`pointerOverConversation`).
4. Measures, phase by phase (`BenchmarkPhase`): `idle` (2 s), `scroll`, `sessionList` (six
   toggles, 0.8 s apart), `sidebar` (six toggles) and `resize` (three steps of 120 pt
   narrower, three back, 0.5 s apart). Panels end as they began, and the window goes back
   to its frame.
5. Writes the result and quits (`NSApplication.terminate`), also when it stops early: the
   result's `error` says why.

Scrolling (`ScrollDriver`, `Sources/MCUI/Benchmark/ScrollDriver.swift`) sends real
`scrollWheel` events to the conversation's `NSScrollView`: `CGEvent`s, continuous, in pixels,
at the scroll view's centre, about one per frame. `ScrollGesture` shapes them: 1,400 pt/s
up for 1.2 s, coasting for 0.45 s, a 0.15 s pause, then the same down. The events carry no
gesture phases: with phases, `NSScrollView` hands the gesture to AppKit's concurrent
tracking, which then waits for the rest of the gesture from the window server, where an app
cannot put events. Each event scrolls the clip view at once, as a precise mouse wheel
does. `distancePt` is how far the content really moved.

What is recorded (`BenchmarkRecorder`, `Sources/MCUI/Benchmark/BenchmarkRecorder.swift`):

- Every frame's gap, from a display link on the window (`BenchmarkFrameClock`), against the
  screen's own rate. A gap over 1.5 budgets is a frame over budget.
- The main thread's awake time, from a run-loop observer (`MainThreadBusyMeter`).
- This process's CPU (`getrusage`, every thread), per second and per phase, in % of one core.
- Each second, the diagnostics probe's counts (`PerfDiagnostics.onSecond`, called before
  the probe starts the next second; diagnostics also write `client-perf.log` as usual).

The result (`BenchmarkResult`, `Sources/MCUI/Benchmark/BenchmarkResult.swift`) is sorted,
indented JSON: `environment` (screen name, built in or not, scale, refresh rate, budget,
window size, link, pointer over the conversation, app version, macOS), `scroll` (session id,
rows, events, distance, document height), `summary` (the scroll phase), `phases`,
`longFramesByPhase` and `perSecond`. Each phase and second has `frames` (`p50Ms`, `p95Ms`,
`p99Ms`, `longestMs`, `overBudget`, `overBudgetPercent`), `mainBusyMs`, `cpuPercent` and
`probe` (layouts, minimum-size questions and their times, scrolls, writes, bodies, messages).
`BenchmarkOutput` writes `result-<tag>.json` and `status-<tag>.txt` (the current phase, then
`done`) to `~/octopod-loop`, the folder 0700 and the files 0600, opened with `O_NOFOLLOW`.

The loop that installs and runs it on the MacBook is `scripts/laptop-loop.sh`
(docs/technical/testing.md).

### Appended text

A growing message comes as `timelineAppend` (spec §8a.7, R25; the client announces
`ClientFeature.timelineAppend`). `AppModel.applyTimelineAppend` (`Model/AppModel+Timeline.swift`)
turns it into the whole item and hands that to `applyTimeline`, so it takes the frame gate and
the store like any other item.

- `TimelineAppends` (`Model/Timeline/TimelineAppends.swift`), held by each `TimelineStore`
  (`appends`), keeps the host's own text of 32 text items (as many as the host remembers per
  watcher, `Watcher.maxSentTexts`), the least recently updated forgotten first, and the order of the last
  512 item ids. `applyTimeline` feeds it every batch before the frame gate, so an append counts
  from the newest text even while the batch that carried the text before it waits for the
  frame. A reset empties it. The store's drawn text is bounded (`TimelineText.bounded`) and is
  never the base of an offset.
- The offset is in Unicode scalars. When it matches, the text is added (at most 2 MiB in all,
  `maxTextBytes`).
- When it does not (an append was missed, the item is not held, or it is no longer text), the
  model sends `watchTimeline(sessionId:after:)` with the id that came in just before the item
  (nil when there is none or it is not known: the whole conversation). The host answers with
  everything changed after that id, the item whole among it. Until the item comes back whole,
  further appends to it are dropped, so one gap asks once. At most 32 items wait like that.
- Appends to another session than the watched one are dropped, as late timeline batches are.

The connection joins `linePart` pieces before the model sees a line
([wire-protocol.md](../technical/wire-protocol.md#long-lines-in-pieces)); the model ignores a
stray piece.

### One row per update

- The store builds only the row that changed (`lastBuiltRowIds`); the others are the cached
  values.
- `ConversationList` draws each row as `TimelineRowView(…).equatable()`.
  `TimelineRowView.==` compares `Face`: the row, the agent name, and only what that kind of
  row uses (a strip's expansion for a tool row, the sent attachments for a user row). The
  two callbacks are compared by presence. After an update, one row view of the window
  differs.
- No row reads its own geometry.
- `BubbleColumn` (`Views/Session/Bubbles.swift`) keeps a `RowHeightCache` as its layout
  cache. A bubble is measured once per width and the answer is reused to place it. SwiftUI
  empties the cache when the bubble's content changes.
- `SettledMentions` shows a reply's artifact chips for its text once the text has rested for
  300 ms. While the reply streams, the mentions are not searched on every update.
- `BubbleText.timestamp` keeps up to 512 formatted tooltip dates, so a bubble drawn again
  formats its date once.

### Markdown that grows

`StreamingMarkdown` (`Model/Timeline/StreamingMarkdown.swift`) renders a reply that grows.
Its output is always the output of `MarkdownRenderer.render` for the same text.

- It keeps closed blocks and an open tail. While the text only grows, an update sanitizes and
  parses the tail alone. Any other change starts over.
- A block is closed when the parser read nothing at or after the last line to make it.
  `MarkdownBlockParser.spans` gives the lines of each block. A list is closed when the next
  block starts before the last line. Any other block is closed when the line that ended it
  comes before the last line. A block that a table follows is closed only once the table's
  delimiter row comes before the last line: a table ends a paragraph or a list there.
- The tail is sanitized behind a sentinel (`"X\n"`: a visible character and a line break),
  so the tail starts a line and its indentation is kept as the whole text would keep it.
- Blocks close only while the text has no C0 or C1 control other than tab and line feed, and
  no U+2028 or U+2029 (`isPlain`). An escape introducer can still swallow what follows it,
  and other line breaks would break the mapping from sanitized lines to source bytes. Text
  with one is still rendered correctly, from its last closed block on every update.
- A source over `MarkdownRenderer.Limits.sourceBytes` is rendered whole. Once the sanitizer
  cut it (`isCut`), text added to it is not rendered again: the sanitizer stops reading at the
  limit, so nothing drawn can change. An escape introducer in the text ends that shortcut.
- At the block limit, with every block closed, nothing more is parsed.

`MarkdownCache` (`Model/Timeline/MarkdownCache.swift`) has two bounded stores.

- **Finished text**, by SHA-256 of the source: 256 entries and 4 MiB of source at most, least
  recently used first out.
- **Rows being drawn**, by row id (`rendering(for:row:)`): one `StreamingMarkdown` for each of
  the 8 rows used last. A row not held is looked up as finished text first. When a row
  leaves, its final blocks become a finished entry. The states in between never do.

`MarkdownRendering` carries the blocks as two arrays, `closed` and `open`. Renderings of one
growing reply share the closed array, so an update copies no closed block.

`MarkdownBlocksView` (`Views/Session/MarkdownBlocksView.swift`) draws each block as
`MarkdownBlockView(…).equatable()`. A closed block carries a `MarkdownBlockStamp` (the
rendering's generation and the block's index); two views with the same stamp are equal
without comparing text. A conversation row's text (`AssistantText` with a row id) sets
`Transaction.animation` to nil (`MarkdownBlocksView.still`), so text that arrives is never
animated.

### Tables

GFM pipe tables are a block of their own, `MarkdownBlock.table(MarkdownTable)`
(`Sources/MCUI/Model/Timeline/MarkdownTable.swift`).

- **Parsing.** `MarkdownTableRow` (`MarkdownTableRow.swift`) splits a row into cells. Outer
  pipes are optional. `\|` is a pipe in a cell, also inside inline code. A pipe inside a code
  span that closes on the same line does not split the cell either (a lenient step past GFM);
  backtick runs are indexed once, so a row is split in linear time. A table starts at a row
  with a pipe followed by a delimiter row with as many cells (`startsTable`); it ends a
  paragraph or a list there. It goes on while lines are not blank, hold a pipe and start no
  fence, heading, quote, list item or horizontal rule (`continues`). Missing cells are empty; extra cells are dropped.
- **Cells.** `MarkdownTableBuilder.cell` bounds the source, makes escaped pipes plain, renders
  it with `MarkdownInline.renderCell` (the inline parser only when the cell holds a markup
  character or `www.`; otherwise only `sanitizeRun`, which is what the parser makes of it),
  then `MarkdownBlock.inert`: a link reads as its text and its URL, and nothing opens. Each
  cell keeps its plain text and its source with pipes escaped.
- **Limits.** `MarkdownRenderer.Limits.tableColumns` (32), `tableRows` (1,000) and
  `tableCell` (1,000 characters). Cut rows and columns are counted (`droppedRows`,
  `droppedColumns`). A table counts as one block towards `Limits.blocks`.
- **Measuring.** Each column's width in character units (an East Asian wide character or an
  emoji counts two) is measured when the table is parsed: `inlineMeasures` (the header and
  the first `MarkdownTable.inlineRows`, 20) and `fullMeasures`. The table sits in
  `MarkdownCache` with the rest of the reply, so it is parsed and measured once.
- **Column widths.** `TableColumnLayout` turns the measures into points (7 pt a unit, plus
  16 pt padding): natural widths capped at a maximum, minimums from the longest word. With
  room, the natural widths; with less, each column gets its minimum plus a share of the rest
  in proportion to what it wants; with less still, the minimums.

`MarkdownTableView` (`Views/Session/MarkdownTableView.swift`) draws a table in the
conversation: a toolbar (label, "N rows × M columns", **Copy** as Markdown, **Open**), then the
grid, then "Show all N rows" when the table has more rows than it shows. The grid is a
`ViewThatFits`: a `TableGridLayout` that fits the width (its ideal width is the sum of the
minimums), else the same layout at natural widths in a sideways `ScrollView`.
`TableGridLayout` (`TableGridLayout.swift`) places the cells (`TableCellView`) row by row; a
row is as tall as its tallest cell at the column widths. Its cache keeps the widths and row
heights per width offered (4 at most), so a layout pass at the same width measures nothing.
Cells are selectable text. **Open** and "Show all" call the
`TableOpener` in the environment.

`TableViewerHost` (`Views/Session/TableViewerSheet.swift`), on `RootView`, puts the opener in
the environment and shows `TableViewerSheet` as a sheet. The app has no second window, and a
sheet goes away with the window's content when the app locks. `TableViewerModel`
(`Model/Timeline/TableViewerModel.swift`) holds its state:

- `order`: the rows shown, filtered (`setFilter`: a cell containing the text, ignoring case
  and diacritics), then sorted (`TableSort`, `TableSort.swift`: a header click goes
  ascending, descending, off; cells that read as numbers compare as numbers, numbers before
  text, text with `localizedStandardCompare`, empty cells last, ties in table order).
- The selection: a rectangle between `anchor` and `cursor`, by position in `order`. A filter
  or sort change clears it.
- `widths`: the full view's natural widths plus room for the sort arrow; a drag on a header's
  right edge sets one between 40 and 2,000 points.
- Keys: `handle` reads `AssistantKeys.intent(for:in: .tableViewer)`, rows of
  `ShortcutCatalog.tableView`. ⌘C from the Edit menu goes through `onCopyCommand`
  (`copySelectionProviders`).

`TableExport` (`TableExport.swift`) writes the text: Markdown from the cells' sources (header,
alignment row, pipes escaped); CSV per RFC 4180 with line feeds; TSV with tabs, a tab or line
break in a field made a space; a field with a `"` is quoted with the quotes doubled, as in CSV, so a paste cannot merge cells. CSV and TSV fields that a spreadsheet would read as a formula
(`=`, `+`, `-`, `@`, tab, carriage return, and not a number) get a leading `'`. **All** copies
the header and the rows shown; **Selection** copies the selected cells (Markdown adds the
selected columns' header). With nothing selected, a selection copy copies everything.

`ScrollFeelTests.scrollingTablesStaysWithinTheFrameBudget` scrolls a conversation with
narrow, wide and long tables within the same per-frame budget as without them.

### Scrolling

The rules are `TailFollower`'s (`Sources/MCUI/Model/Timeline/TailFollower.swift`):

- `followDistance` is 40 pt. `scrolled(distanceFromBottom:byUser:)` follows again within
  it (a bounce past the bottom counts; NaN does not), and away from it only the user's own
  scroll stops following.
- `contentGrew(by:aboveViewport:)` returns a `ScrollAdjustment`: `.followToBottom` for growth
  below while following, `.offsetWithoutAnimation(delta)` for growth above, `.none`
  otherwise (and for a delta that is not positive and finite). A reading user is never
  pulled down.
- `showsJumpToLatest` is true while not following.

`ConversationList` runs them on its geometry (`Sources/MCUI/Views/Session/TailFollow.swift`):

- `onScrollGeometryChange` gives `ListMetrics` (content height and distance from the bottom,
  in whole points), and `geometryChanged` applies `TailFollowLogic.react(old:new:follower:)`.
- Crossing the follow line is reported through `TailFollowInput.onScroll` with the distance
  and whether the user scrolled (`isUserDriven(phase)`); the model applies it with
  `AppModel.conversationScrolled(distanceFromBottom:byUser:in:)`.
- Growth that leaves the distance to the bottom unchanged happened above what the user
  reads, or under a list held at its bottom: `.offsetWithoutAnimation`. The list's
  `ScrollPosition` (by row id, with `scrollTargetLayout`) has already moved the offset in
  that layout pass, so the list does nothing more. Growth that moved the distance happened
  below: while following, and off the bottom, the list scrolls to it (`.followToBottom`),
  but never while the user scrolls (`userScrolling`), so a slow scroll up during streaming
  is not snapped back.
- A fresh list starts at its newest row (`defaultScrollAnchor`); `ConversationList.appeared`
  tells a reading follower so (`onJumpToLatest`), so a session left while reading history
  reopens at the bottom with no stale pill. With the turn cursor on a row (the list shown
  or hidden again), the fresh list scrolls back to that row and keeps reading. Coming back within the cross-fade revives the
  leaving view, which keeps its place and its pill.
- `sizeChangeAnchor` anchors the list to its bottom only while it follows.
- A reset of the timeline (`AppModel.commitTimeline`, a resync after a reconnect) re-arms
  the follower only when it was following; a reader keeps their place and their unseen count.

`JumpToLatestDock` (same file) docks the pill on the conversation's bottom edge, just above
the composer (SES1): an overlay on a band of `Palette.canvas` that fades in above it, so the
pill never draws over text and showing it never lays the conversation out again.

`JumpToLatestPill` (`Sources/MCUI/Views/Session/JumpToLatestPill.swift`) shows
"↓ Jump to latest", with "· N new" when items arrived unseen, while the follower
`showsJumpToLatest`. A click scrolls to the newest row and calls `onJumpToLatest`. While the
conversation has the keyboard (`TailFollowInput.showsKeys`), the pill names the keys
(`TailFollowLogic.pillKeys`, from the catalog: "End ⌘↓").

End and ⌘↓ are `KeyIntent.jumpToLatest`, two `.list` rows of `ShortcutCatalog`
(`jump-to-latest`, `jump-to-latest-command`). `KeyRouter` gives them only with focus on
`.conversation`; on the sidebar or a card they mean nothing, and in the composer they are text
keys, so they keep moving the caret. `ShortcutCatalog.active` lists them only for the
conversation. `AppModel.jumpToLatestByKey` (`AppModel+SessionView.swift`) re-arms the
follower; `ConversationList.followingChanged` then scrolls to the bottom, unless the user's
own scroll re-armed it or the list is already within the follow line
(`TailFollowLogic.scrollsOnRearm`).

### Motion

`Sources/MCUI/Theme/Motion+Session.swift` names the session view's motion as
`Motion.Token`s. Each token is a `Spring` (`Motion.spring`); a spring keeps its velocity when
its target moves, so a second change redirects the first instead of restarting it.

| Token | Spring | Transition | Used by |
|---|---|---|---|
| `bubbleArrive` | 0.25 s | fade, rise 8 pt | conversation rows (`Interaction.rowTransition`) |
| `cardArrive` | 0.25 s | fade, rise 8 pt | approval, plan and form cards, queued rows |
| `cardResolve` | 0.2 s | fade, scale 0.97 | a card leaving once answered |
| `paletteOpen` | 0.16 s | fade, scale 0.98 from the top | palette, argument sheet (`CommandMotion`) |
| `completionOpen` | 0.16 s | fade, scale 0.98 from the bottom | `MentionPickerView`, `SlashSuggestionList` |
| `sessionSwitch` | 0.16 s | cross-fade | `SessionView`, animated by `SessionsBoard` |
| `banner` | 0.25 s | fade, drop 8 pt | `SessionBanners` rows (keyed by `SessionBanner.id`, one per kind), `TerminalHandoffBar`, `OpenInTerminalConfirmBar` |
| `jumpPill` | 0.2 s | fade, scale 0.9 from the bottom | `JumpToLatestPill` |

- `Motion.transition(_:reduceMotion:)` builds the transition from `transitionKind` and
  `removalKind`. For every token but `bubbleArrive` and `sessionSwitch`
  (`Motion.carriesAnimation`), it carries the token's animation, so the view moves with its
  token whatever update inserts it, and no animation spreads to its neighbours.
  `ArrivalTransition` (`.arrives(_:)`, `.arrivesAsCard()`) applies it under the
  environment's Reduce Motion setting. A view leaves `Inert` (no hit testing, disabled,
  hidden from VoiceOver), so the second click of a double-click on an answered card's
  Approve never lands on the card that takes its place.
- **Rows** move only when they arrive at the tail. `ConversationList` animates with
  `TailFollowLogic.rowAnimation(from:to:reduceMotion:)`, keyed on the last row's id. It
  compares the rows' `Ends` as last drawn: the old last row within the last
  `arrivalWindow` (64) rows is an arrival (`.token(.bubbleArrive)`); rows added above are
  `.rowsLoadedAbove`; anything else is `.rowsReplaced`. `MotionPolicy` gives the last two no
  animation, and an echo taken over in place changes neither end.
- **Session switches.** `SessionView` cross-fades (`crossFadesAsSession`). The view that
  leaves is `SessionLeaving`: `Inert`, and `sessionIsLeaving` in its environment, so its `ComposerEditor` never asks for the keyboard.
  `SessionsBoard` animates only a change of the shown session's id, so showing or hiding the
  session list does not fade. `SessionSwitchFade` makes a switch during the last one's fade
  (⌃⇥ held down) instant, so at most one fade is in flight.
- **Side panels** (FEEL1). Showing or hiding the sessions list and changing the sidebar's
  slot (Keep sidebar open) move the open session smoothly without measuring its
  conversation again on each frame. Before, the slot's width animated with the
  conversation laid out at every width in between, and its scroll place jumped between
  frames. `PanelMotion` (`Sources/MCUI/Views/PanelMotion.swift`) now drives both panels:
  - The view keeps its own copy of the panel (`PanelMotion.isOpen`), set by
    `PanelMotion.move(_:to:animation:)` after the model changes. The panels and the
    sidebar share one spring, `Motion.sidebarSpring` (0.34 s, no bounce, so the edges move
    one way only and the sidebar's edge and its slot move in step); under Reduce Motion
    nothing animates. The panel's width animates: the session's leading edge moves a little
    on each frame, its trailing edge and its top stay, and the composer never moves up or
    down.
  - While the move runs (`isMoving`, until `withAnimation`'s `.removed` completion of the
    latest move), the environment's `conversationWidthChange` carries the signed change of
    the session's width (`PanelMotion.widthChange(narrowingBy:)`, known from the move's
    start through `PanelMotion.target`; the board adds the slot's and the list's with
    `PanelMotion.combined`). `ConversationList` lays its rows out in `HeldWidth` at the
    narrower of its width when the move began and its end width
    (`Seen.heldWidth(change:)`, never wider during one move). A session that widens keeps
    its rows and takes the new width once, when the move settles; one that narrows takes
    its end width on the first frame, so no row is ever cut by the scroll view. Either way
    the rows are measured at most once during the move, and the list's row-named
    `ScrollPosition` keeps the reading row. A change against the hold's first direction is
    a reversal back to the start, so its end width is the start width. `HeldWidth` never
    lays the rows out wider than the width offered: a window made narrower during a move
    reflows them rather than cut them.
  - `SessionsBoard` keeps one tree whether the list shows or not, so the `SessionView`
    (`.id(session.id)`) is never built again and keeps its `ConversationList` state and its
    `TailFollower`. (Before, the hidden list was another branch, and a fresh
    `ConversationList.appeared()` jumped a reading user to the bottom.) The header stays.
    The list sits at the trailing edge of a column whose width moves
    (`SessionsBoard.listColumnWidth`): it rides out with the session's edge, fades, and is
    clipped by its column; the board is clipped to its own bounds. From the first frame of
    closing it is `Inert` (`SessionsBoard.listTakesInput`), and once closed it leaves the
    tree (`SessionsBoard.isListBuilt`), so it neither redraws nor sits in the focus loop.
  - `RootView` drives the sidebar's slot (`RootView.slotWidth(isFull:)`) the same way from
    `SidebarLayout.reservesFullWidth`; the sidebar animates its own pin state. Unpinning
    while the pointer is on the sidebar sets `SidebarLayout.holdsSlot`: the sidebar keeps
    its width in the layout until it collapses, so the content never slides under the open
    sidebar, where its titles were cut mid-letter.
  - `PanelMotionTests` hosts the board and the root view in a window and samples every
    drawn frame: the composer's leading edge moves one way over at least two frames in
    between, its trailing edge and top stay, no row reaches past the scroll view's trailing
    edge, the conversation's content height and offset hold while it moves, the same scroll view and composer remain, the
    reading row and the follow state hold, the composer keeps the keyboard, a click where
    a closing list's row was lands on the session, ending the last session with the list
    hidden still lets the width go, and under Reduce Motion each panel switches in one
    frame.
- **Banners** are always laid out (an empty `SessionBanners` has no height), so each row
  arrives and leaves with its own transition, once.
- The front approval card is keyed by its decision id, so the next card arrives as the
  answered one resolves.
- Under Reduce Motion a token is a 0.1 s `easeOut` fade, or nothing (`bubbleArrive`). It never
  scales or moves anything.
- `MotionPolicy.animation(for:reduceMotion:)` is nil for `.streamedText`, `.readingLine`,
  `.caret`, `.contentAboveViewport`, `.rowsLoadedAbove` and `.rowsReplaced`. Streamed text is
  kept still by `MarkdownBlocksView.still`.
- Nothing waits for a token: views are inserted at once and take input from their first
  frame. The palette's `KeyboardTakingField` becomes first responder as it enters the window.

### Memory

`AppModel.trimTimelines` runs on every `tick` (once a second).

- A session neither shown nor watched for `FeelBudget.idleTimeline` (10 minutes) keeps its
  last 200 rows (`TimelineStore.keepLastWindow`). `lastId` stays, so reopening watches with
  `after`.
- `TimelineMemory` (`Model/Timeline/TimelineMemory.swift`) estimates what a store holds: the
  UTF-8 bytes of every string, twice where a sanitized copy is kept, plus 256 bytes per row
  and 512 per call. A store over `FeelBudget.clientBytesPerSession` (40 MiB) sets its oldest
  rows aside until it is at 90% of the budget (`shrink(toBytes:)`, `shrinkTarget`), so it is
  not shrunk again by every row. The rows of the open window, at least 200, always stay.
- Rows set aside either way are counted in `setAsideCount` and `hiddenCount`. "Show earlier"
  first pages through the rows held. Then it calls `onReloadEarlier`: the model sends
  `watchTimeline(after: nil)`, and the reset that answers opens the window 200 rows wider
  and leaves the scroll position alone.
- Without a connection (or for a session not watched) `AppModel.reloadTimeline` shows the
  toast "Earlier messages load when the Studio is connected." and the store expects no answer.

## Terminal hand-off

`Sources/MCUI/Model/AppModel+Handoff.swift` is the client's side of spec §6.9. The state is in
`Model/Session/RewindRequest.swift` (`TerminalAsk`, `HandoffFlight`).

- **Drive.** The session view shows the terminal while `SessionInfo.drive == .terminal`, and
  the conversation otherwise. There is no local pane state: `AppModel.isInTerminal(_:)` reads
  the host's session. One `sessionUpdated` swaps the composer for `TerminalHandoffBar`
  (`Views/Session/TerminalHandoffBar.swift`) and the conversation for `TerminalPane`.
  - `showsLiveTerminal` is true while the shown session is in a terminal; the window's
    shortcut focus then steps aside.
  - `watchTarget` is nil for a session in a terminal, so its timeline is unwatched.
  - `reconcileHandoff()` (after every host event) keeps `terminalSessions`, the sessions in a
    terminal at the last event. The shown session going into one drops the composer's focus
    (`focusComposer()` refuses then); the shown session coming back from one focuses the
    composer, when the link takes text. The focus coordinator does the same from the drive
    (see [Keyboard and focus](#keyboard-and-focus)).
- **Open.** `openInTerminal(sessionId:)` (⌘T, the More menu, a banner):
  - needs `connection == .connected`, a live session not already in a terminal, a known
    agent, and no hand-off of it on its way; nothing is queued offline;
  - an idle session sends `openInTerminal(sessionId:interrupt: false, proof:)` at once;
  - a working session (`working` or `waitingOnMe`) sets `terminalAsk` (session and time), and
    the composer shows `OpenInTerminalConfirmBar`. `confirmOpenInTerminal()` (the button, or
    ⌘T again) is ignored within `terminalConfirmDelay` (0.3 s) of the question, and the
    question ends after `endConfirmWindow` (5 s, as ⌘E; `expireCommands()` on `tick`). A ⌘T
    on a stale question asks again. The yes checks again: live session, not in a terminal,
    known agent, live link, nothing on its way. It sends `interrupt: true` only if a turn
    still runs. A selection change closes the question (`selectionChanged`).
  - The message goes through `sendProven` with `PresenceStatement.openInTerminal(sessionId:
    interrupt:)` (`Sources/MCProtocol/Presence.swift`, signed as
    `terminal|interrupt or no-interrupt|<sha256 of the id>`), so a laptop with an approval
    key signs exactly that request. A declined Touch ID sends nothing.
- **One at a time.** An open is a `HandoffFlight` from the press (before any Touch ID; a
  declined one ends it, through `sendProven`'s `declined`), a return from its send. It
  stays in `terminalFlights` until the session's drive shows its target, a `failure` answering that session's
  `openInTerminal` or `returnFromTerminal` arrives (from an older host: any `.error`), the link drops, the session
  goes, or `commandAnswerWindow` (15 s) passes. Meanwhile open and return send nothing, and
  the bar reads "Returning…".
- **Return.** `returnFromTerminal(sessionId:)` sends `returnFromTerminal` only for a session
  in a terminal, on a live link, with nothing on its way. ⌘T in a terminal returns. It
  is sent without a proof. When the host answers `presenceRequired` for it
  (`applyHostError`), `proveReturn(of:)` signs `PresenceStatement.returnFromTerminal(sessionId:)`
  through `sendProven` and sends the return again; a declined prompt sends nothing and ends
  the return. Without a key, or with no return on its way, the refusal is shown like any other.
- **⌘T** (`toggleTerminal`) does nothing while a sheet is open (`hasOpenSheet`: a panel, the
  review, New session, a sign-in, the MCP servers sheet, `git.sheet` or `git.preview`, the full
  table view). ⌘., ⌘E, ⌘⇧R
  and ⌘K (to open the palette) wait the same way (`performSessionCommand`); ⌘K still closes
  an open palette. `TableViewerHost` reports the table view through
  `AppModel.tableViewChanged` into `isTableViewOpen`. The menu item ignores a held key's repeats
  (`CommandActions.isKeyRepeat`, `Sources/MCUI/App/AppScenes.swift`); the window's key
  handler only takes key-down presses.
- **No agent text in a command.** The messages carry the session id only. `TerminalPane`
  attaches with `TerminalCommand.attach`: an argument array, the tmux target `=<name>`, and
  a name that must be 1–64 characters of `[a-z0-9-]` (anything else is refused, never
  rewritten).
- **Removed:** `SessionPane` and the Conversation / Terminal switch, `NeedsTerminalBar`, the
  trust card (`TrustQuestion`, `AttentionAction.trustFolder`, `AppModel.trustFolder(of:)`),
  the unavailable state's "Open terminal" button, and (D1) the "Needs the terminal" kind
  (`AttentionKind.needsTerminal`, `AttentionAction.openTerminal`). A session from an older
  host that carries `needsTerminal` or `trustPrompt` decodes without them (D2 removed both
  fields from `SessionInfo`) and shows as its status says.

## Banners

`SessionBanner.banners(for:lifecycle:catalog:usage:agent:now:)`
(`Views/Session/SessionBanners.swift`) lists, in this order:

| Banner | From |
|---|---|
| `paused(reason)` | `SessionLifecycleState.paused` (`diskFull`, or `unknown`): no button, it clears when the host says the session continues |
| `loginRequired(agent)` | `SessionLifecycleState.needsLogin` |
| `unsupportedVersion(version)` | the inventory's `AgentStatus` for the session's agent: installed, not usable, and reporting a version (one with no version is not answering; Settings says so) |
| `interrupted` | `status == .interrupted` |
| `usageLimit(resetsAt:)` | a Claude session that is `idle` or `errored` while `AppModel.isAtLimit(usage)` (a turn the limit stopped leaves the session idle); the earliest future reset of a window at the limit |
| `crashed` | `SessionLifecycleState.crashed` (the host set it when the agent crashed, and clears it at the next handshake), the session still `errored`, no usage limit to explain it, and no sign-in banner. Its button, **Resume**, calls `AppModel.resume(sessionId:)`, which sends `resumeSession` for an `interrupted` or `errored` session |
| `untrustedFolder` | `SessionInfo.restriction == .untrustedFolder` |
| `mcpNeedsAuth(names)` | catalog MCP servers in `needsAuth`, at most 8 names, through `PanelServer.rows` |

`AppModel.notices(for:)` (`Model/Session/AppModel+SessionInspector.swift`) feeds them to
`SessionBanners`, less those put away. `SessionBannerRow` is one line: icon, title and
message (`SessionBannerRow.styled`, one line until its text is clicked, then all of it), the
quiet second button where there is one (`SessionBannerActions.secondary`, the MCP notice's
**Don't ask for these**), the button and ×. The whole text is the line's `.help` and its accessibility label.
`AppModel.dismissNotice(_:sessionId:)` keeps the dismissed `SessionBanner` value in
`SessionInspectorStore.dismissedNotices` (per session, one per kind, for the run of the app):
a banner whose value changes (another server, another reset time) shows again. After every
message from the host (`AppModel.apply(_:)`), `pruneDismissedNotices()` forgets a dismissed
banner that no longer shows (or whose session is gone), so the same problem returning (a
second crash, a new sign-in expiry) shows its notice again. Only a banner that shows can be
dismissed. Every button is `focusable(false)`, so a notice never takes the
keyboard. A notice is a row above the list; the list's scroll position and follow state do
not change.

## The session header and inspector (SES1)

**Widths.** `SessionInspectorLayout` and `SessionHeaderFit`
(`Sources/MCUI/Model/Session/SessionInspectorLayout.swift`) hold every number. `SessionView`
reads its frame with `onGeometryChange(for: SessionWidthClass.self)` (`SessionView.widthClass`):
the header's fit from the session's own width, and whether the inspector can be a column from
the window's width (the session's global `maxX` plus `Metrics.contentInset`), at least
`columnMinWindowWidth`, 1,440 pt. The window's width and not the session's: the list's and the
sidebar's glides move only the session's leading edge, so neither brings the column in or takes
it out mid-glide. The class changes only when a threshold is crossed, so a gliding panel calls
`AppModel.sessionResized(to:)` only then. It is kept in `SessionInspectorStore.widthClass`, so
the next session's view starts from it. The header sits in `.frame(minWidth: 0, maxWidth:
.infinity)`: a line too full for the width (the first frame, before the fit is known) can't
push the session wider, so the width read is always the one offered.

**The header.** `SessionHeader` is one `HStack`: list toggle, name (`SessionNameSwitcher`,
at least `nameMinWidth`, 120 pt, 30 when tight; it gives way first),
`SessionActivityChip` (the status in `StatusChip`'s colours, with `NowModel.activeTitle` or
the background work; it reads the timeline's `now` itself), `AgentBadge`, `PermissionBadge`
(`AppModel.chipMode(for:)`), `RunningAgentsChip`, project, `SessionGitChipFace`, the model and
context, `RestartAction`, Interrupt and End session (`HeaderButton`, icon only when tight,
the title kept as help and accessibility label), `InspectorToggle` and `SessionMoreButton`.
`SessionHeaderFit` steps down from `full` (from 1,310 pt) to `project` (1,080), `chips` (740),
`minimal` (650) and `tight` (needs 356, the narrowest session: a 960 pt window with the sidebar
pinned and the list shown): each step leaves out the model and context, then project and
branch, then agent and mode, then the buttons' words; the status chip narrows with each step
(`SessionActivityChip.maxWidth(for:)`, 220 to 90 pt), and a tight line has 6 pt gaps and a
30 pt floor for the name. `SessionHeader.folded` lists what was
left out; `SessionMoreMenu` shows it at its top. `SessionInspectorTests.eachFitsLineFitsItsNarrowestWidth`
checks that each fit's smallest layout is no wider than its threshold, with a long plan step
and the Git chip. The Now card is gone: its status is the activity chip, its plan the
inspector's Plan part, its Interrupt the header's, its background work the Agents part.

**The page row.** `AreaHeader(isCompact: true)` (`Views/Components.swift`) puts the Sessions
title, the count, search and New session on one line; `SessionsBoard` pads it 16 pt
vertically.

**The inspector.** `SessionInspector` (`Views/Session/Inspector/`) is 300 pt wide. Its parts
are `InspectorSection` cases, each an `InspectorSectionView` that folds
(`SessionInspectorStore.collapsed`, for the run of the app), each its own view reading only
its own models:

| Part | Reads | Reuses |
|---|---|---|
| Agents | `agentRows(for:)` less the main agent, `SessionRowModel.backgroundTasks` | `AgentRowView`, `BackgroundWorkView` (Stop: `stopBackgroundTask`) |
| Plan | `TimelineStore.now` (only with steps) | `NowStepChip` |
| Changes | `changeCounts`, `git.info` | `SessionGitChipFace`, `openReview` |
| Artifacts | `artifacts.listings` (listed on first show), the first 8 | `ArtifactChip`, `ArtifactsPanel` sheet |
| Ports | `ports.ports(for:)`, watched while shown (counted watches) | `PortRow` |
| Context and usage | `contextUsed`, `dashboardData.sessionUsage[id].costUSD`, `dashboard.usage` for the agent | `MeterBar`, the Context and Usage panels |
| MCP servers | `catalog(for:).mcp` through `PanelServer.rows` (only with servers); servers in `mcpOffNames` show "Off in Octopod", get no Sign in and don't count in "need sign-in" (`InspectorMcpSection.needSignIn`) | `McpServerRow`, `signInMcpFromInspector` (opens the MCP panel, seeded from the catalog, then `signInMcp`, so the sign-in page shows), the MCP panel |

`SessionInspectorLayout.placement(isWide:state:)` places it: on a wide session a column unless
the user hid it (`SessionInspectorState.isShown`, saved as
`AppPreferences.sessionInspectorShown`, shown by default, wired in `AppShell`); on a narrow one
an overlay while `isOverlaid`. The overlay is attached to the conversation's list
(`ConversationBody`), so it is as tall as the list and never covers the notices, a pending
approval (`InlineApprovals`) or the composer. `AppModel.toggleInspector()` (the header button, the
inspector's ×, `KeyIntent.toggleInspector`, ⌃⌘I from the catalog's `anywhere` rows, View ›
Show or Hide Inspector) flips the one that applies. It runs before the text-editing guard in
`perform`, so it works from the composer. Crossing the 1,440 pt window width and switching session
(`SessionsBoard.switched`) drop the overlay.

**Motion.** The column moves like the sessions list (FEEL1): `SessionView` keeps a
`PanelMotion` for it, the slot's width animates with `PanelMotion.animation` and the inspector
is clipped at its full width, `Inert` from the first frame of its closing, and out of the tree
once closed. The conversation gets `conversationWidthChange` narrowed by `columnTravel` (316
pt), combined with any outer panel's by `AddsWidthChange` (`Views/PanelMotion.swift`), which
reads the outer change itself so the session view is not drawn again on each step of the
list's or sidebar's move. `ConversationList` holds its text width until the move settles. A change caused by a resize across the threshold, or the first layout, snaps.
The conversation sits in `FillLayout` (LOOP1), so the column's moving width never asks it for
its sizes. The overlay comes and goes with `InspectorMotion` (0.2 s, from the trailing edge,
opaque `Palette.surface`). Reduce Motion: no animation for either. Inspector section headers,
links and close buttons are `focusable(false)`, and opening or hiding it never moves the
keyboard; the composer keeps it. `Tests/MCUITests/Feel/InspectorMotionTests.swift` checks the
glide in a 1,500 pt window: in-between frames, one way, the leading edge and the composer's top
still, one content height and scroll place on every moving frame, the same views afterwards,
an instant switch under Reduce Motion, and the list's glide beside an open column.

### Lingering sessions

`LingeringBanner` (`Views/Health/LingeringBanner.swift`) sits under the recovery banner at the
top of the window (`RootView`), in every area. It shows `AppModel.lingering`
(`LingeringStore`, `Model/AppModel+Lingering.swift`): the host's last
`lingeringSessions` list, cleared at every snapshot (the host sends it again after its
snapshot when it is not empty). The title is `AppModel.lingeringTitle(terminals:agents:)`,
"N terminal sessions from before the update are still running" when there are terminal rows.
At most four rows, then "and N more".

- A row's **End** (`endLingering`) sends `endLingeringSessions(ids: [id])` once; **End All**
  (`endAllLingering`, shown with two or more rows) sends every row not already being ended.
  Both go through `sendProven` with `PresenceStatement.endLingering(ids:)`: on a laptop with a
  key, Touch ID first; declining sends nothing and frees the buttons.
  A row of a kind this client does not know is shown and never ended.
- An End's id stays in `LingeringStore.ending`, and its button disabled, until the host's next
  list (its reply carries one). Nothing is sent while the link is down.
- `lingeringCheckFailed(true)` sets `LingeringStore.checkFailed`: the banner shows
  `LingeringCheckRow` ("Octopod can't check for terminal sessions from before the update (tmux
  failed)") with **Retry** (`retryLingeringCheck`) and **Continue without checking**
  (`skipLingeringCheck`, through `sendProven`). Both wait (`deciding`) for the host's answer; an error
  answering either (or an older host's plain error) frees the buttons.

## Panels

`SessionPanel` (`Model/Session/SessionPanel.swift`): `mcp`, `context`, `usage`, `rules`,
`hooks`, `memory`, `info`. Each runs one `SessionCommand` (`runCommand`): `mcpList`,
`context`, `usage`, `permissionRules`, `hooks`, `memoryFiles`, `status`. The model is in
`Model/AppModel+SessionPanels.swift`.

- `AppModel.panels` is a `SessionPanels` value: the open panel, each panel's `PanelState`
  per session (content, `receivedAt`, `requestedAt` while an answer is awaited, `failure`),
  and each session's `McpSignIn`.
- `open(_:sessionId:)` opens the panel at once on its last content and sends the command
  (offline it sends nothing). The MCP panel's first content is the catalog's server list.
- `commandOutput` goes through `applyCommandOutput`: only for a live session; into the
  panel of its command, stamped `receivedAt`. `PanelContent.of` sanitizes and bounds the
  output: text with `TextSanitizer.multiline` to 64 KiB; tables to 512 rows, 16 columns and
  512 characters a cell; MCP servers once each, at most 128, without an empty name, one over
  128 bytes, or one that sanitizing would change.
- **No answer.** A `failure` answering a `runCommand` ends the awaited refresh of that
  session's panel whose command it names (every refresh of that session when it names none)
  with "The host reported an error." (`commandsFailed(_:)`, `SessionPanels.failing`); the
  host's text is the toast. From an older host, whose errors name no command, any `.error`
  ends every awaited refresh the same way (`commandsFailed()`). A refresh older than
  `commandAnswerWindow` ends with "No answer from the agent." on `tick`; a dropped link ends
  them with "The connection dropped before the agent answered." The content stays.
- `SessionPanelSheet` (`Views/Session/Panels/SessionPanelSheet.swift`) draws every panel:
  `status(_:isOffline:now:)` is the line under the title ("Updating…", the failure, or
  "Last updated <age> ago · offline" on a dead link), `placeholder(_:isOffline:)` an empty
  panel's text. `McpPanel.swift` draws the servers and the sign-in.
- **MCP sign-in**, `signInMcp(server:sessionId:)`: only for a server the MCP panel lists in
  `needsAuth`, by its exact name. Codex, and Claude with a host that announces
  `HostFeature.mcpServers`, record `McpSignIn(server:page: .waiting)` and send
  `runCommand(.mcpLogin(server:))` (`startMcpSignIn`); with an older host Claude's button is
  "Sign in in terminal" and opens the session there (`mcpSignInTitle`). Claude's page comes
  as `signInPage(url:callbackPort:)` and is kept only when its `redirect_uri` names that
  port (`McpSignIn.claudePage`); Codex's as `openURL` (`codexPage`). A kept page is shown
  with its host and opens only on **Open in browser**, its one `forwardPort` forwarded first
  on a laptop (`AppModel.openMcpPage`, `SignInModel.openMcpPage`); `McpSignIn.opening` says
  how that went and **Open again** retries. The panel also follows the session's catalog
  (`followCatalogServers`), and **Manage servers…** opens the project's MCP servers sheet
  ([mcp-servers.md](mcp-servers.md#client)). An `openURL` answer is taken only for `mcpLogin`, only
  while one waits, and only once. `McpSignIn.page(from:)` keeps it when it is printable
  ASCII without `\`, at most 2 048 bytes, and `URLComponents` reads `https`, a host of
  `[A-Za-z0-9.-]+`, and no user or password; otherwise `.unreadable`. A page still
  `.waiting` ends `.failed` on a `failure` answering that session's `runCommand` for
  `mcpLogin` (or naming no command; from an older host, any `.error`), after `commandAnswerWindow`, or on link loss. The panel shows the host on its own line and
  the address as selectable text; nothing opens it. The sign-in ends with the next
  `mcpList` answer, and is not shown once its server no longer needs one
  (`mcpSignIn(sessionId:)`). Claude closes the panel and calls `openInTerminal`.
- Panels and their content go with their session.

### The Supervisor page's columns

The Supervisor page (⌘4) lays out three columns from its own width: goals or memory (288 pt, hidden under 1 300 pt or by ⌃⌘G), the docked supervisor thread (at least 520 pt, its messages capped at 760 pt and centred) and the suggestions (432 pt, hidden under 1 000 pt). A hidden column can show over the thread's edge without moving it (⌃⌘G, ⌃⌘U). The layout is `SupervisorPageLayout.columns(width:state:)` (`Sources/MCUI/Model/Supervisor/SupervisorPageLayout.swift`); the toggles, their saved state and the keyboard hand-over are in `AppModel+SupervisorColumns.swift`. Details: [supervisor.md](supervisor.md#the-supervisor-page-memory-and-asking-from-anywhere).

## ⌘K: sessions and projects

`CommandPalette.placeRows(sessions:projects:except:)` adds the other sessions (newest activity first) and the projects, at most 200 of each, under the sections **Sessions** and **Projects**, titled `›name`. `AppModel.paletteWithPlaces(for:)` appends them to the session's own rows when ⌘K opens and when the catalog changes. `PaletteState.ranked` lists them only once a query is typed. Choosing one performs `PaletteRow.Action.openSession(_:)` (`select(session:)`) or `.openProject(_:)` (`openProject`).

## The `@` picker across a reconnect

`apply(hostFeatures:)` asks for the open picker's query when the host can search again and no search is scheduled, so a picker opened offline never says "Searching files…" with nothing asked. A host that does not announce `structuredSessions` is never asked. `DegradedLinkFlowTests.mentionFileResultsArriveWithinSevenHundredMillisecondsWhileHistoryStreams` checks the 700 ms budget on the degraded link: the 60 ms debounce, the request's way there with one stall, and the interactive lane's p95.

## Command answers and their requests

`sendCommand(_:sessionId:requestId:)` sends `runCommand` with an optional `requestId`. The rewind's dry run sends one and keeps it in `AppModel.dryRunRequests`; `applyRewindPreview` takes a `rewindPreview` only when it names that id, or names none (an older host).

## Background work, rewind and fork

`Model/AppModel+Rewind.swift`; the request is `RewindRequest` (immutable, in
`Model/Session/RewindRequest.swift`).

- `BackgroundStopButton` on each background task sends `runCommand(.stopTask(id:))`, only
  for a task id the session reports. Its `done` says "Stopped the background task."
- A user message's context menu (`UserRowMenu` in `ConversationList.swift`), only for a live
  session:
  - **Rewind files to here** (`rewindFiles(to:sessionId:)`) records a `.files` request in
    phase `.checking` with the message's excerpt (60 characters, sanitized) and a
    `Baseline` (the session's status, the timeline's `lastId` and row count), and sends
    `rewindFiles(itemId:dryRun: true)`. It is refused while a turn runs, and while the
    session still owes an answer to an earlier dry run (`owedDryRuns`, session id to the
    time sent, kept even when that request was cancelled, failed or timed out), with a
    toast. An owed dry run is settled only by its `rewindPreview` (only for
    `rewindFiles`), a dropped link, or `owedDryRunWindow` (120 s, on `tick`); no error
    settles one: an older host's `.error` names no request, and a `failure` ends only the
    checking dry run. The preview is taken only when one was owed and
    the shown request is that session's files rewind, still checking; it becomes
    `.preview`, with a fresh baseline. So a late answer to an abandoned dry run is never
    taken for another message. `confirmRewind()` sends `dryRun: false` only for a
    preview whose baseline still matches, on a live link.
  - **Rewind conversation to here** records a `.conversation` request in `.confirming`;
    refused while a turn runs ("Rewinding waits until the agent finishes its step."). Its
    yes checks the baseline and the turn again, then sends `rewindConversation(itemId:)`.
  - **Stale.** The baseline uses the timeline's `lastId` and `rowCount`, which "Show
    earlier" does not change. `dropStaleRewind()` runs after every host event and every timeline batch: a
    preview or a question whose baseline changed goes, with "The conversation moved on:
    ask again to rewind."
  - **No answer.** A dry run ends `.failed` on a `failure` answering that session's
    `runCommand` for a rewind command (or naming no command; from an older host, any
    `.error`), after `commandAnswerWindow`, or
    when the link drops, as the panels do; a late preview is not taken.
  - `RewindConfirmBar` draws under the message (`ConversationList`'s `rewind`), or above
    the composer while that message is not drawn. Cancel has Escape.
  - `done` answers say "Files rewound to that message." and "Conversation rewound to that
    message."
  - **Fork from here** sends `fork(itemId:)`; only a `forked` answer to `fork` shows the toast.
- **For the host (F1, I4):** the client ties a preview to its request by the one dry run it
  allows at a time. The host is to echo the `itemId` in the preview and refuse a real
  rewind without a matching fresh dry run.

## Agents view

The open session's subagents and background tasks, keyboard first, as the Claude
Code CLI's agent list. Model: `Sources/MCUI/Model/AppModel+AgentsView.swift`,
`Sources/MCUI/Model/Session/AgentRows.swift`, `Sources/MCUI/Model/Session/AgentsViewState.swift`.
View: `Sources/MCUI/Views/Session/AgentsView.swift`, drawn by `SessionView.commandTransients`
on the command backdrop. Nothing here asks the host anything until a row is opened or stopped.

- **Rows** (`AgentRows.rows(session:from:)`, one `AgentRow` each), in this order:
  - the main agent, from `SessionInfo`: its `task` (or the session's name) and a state from
    `status` (`working` running, `waitingOnMe` "Waiting for you", `idle` with background
    shells "Waiting on N shells", `errored` failed, `interrupted` stopped);
  - each subagent: a top-level call named `Task` or `Agent` (`TimelineStore.subagentTools`;
    the host names Codex's `spawnAgent` calls `Agent` and its other collab calls, such as
    `wait`, `Agents`, which are not subagents) that `TimelineStore.agentCalls` still holds. The store remembers when each was first seen (`noteAgentStart`, at most
    `Limits.agentCalls`, 64) with the time of its first item (`TimelineItem.at`, set by
    the host), so a later update keeps its start. State from the call's
    status; steps are the calls nested under it, kept or only counted; elapsed is
    `durationMs` when finished, else now minus the start; tokens are `ToolCall.tokens`;
  - each background task the session listed in `SessionInfo.backgroundTasks`, kept in
    `AgentsViewState.tasks` after it ends: `noteAgentTasks()` runs after every host event
    and records a new task at the client's clock (`AgentTaskRecord.firstSeen`), marks one no
    longer listed as ended, and runs one listed again. Each listing refreshes the record's
    `startedAt`, `toolUseId` and `tokens` from `BackgroundTaskInfo`; a field the host no
    longer sends keeps its last value, and an ended task keeps them all. A task's start is
    the host's `startedAt`, or `firstSeen` from an older host. Ids must be 1–128 bytes, each
    once, at most `BackgroundTaskInfo.maxTasks` (64) per session; past the cap the oldest
    finished one goes. A session that goes takes its records, and the open view.
  - **One row per background subagent.** An agent task (`kind == .agent`) whose `toolUseId` is the id of a subagent
    call (`AgentCall.call.id`) replaces that call's row: the task row shows the call's steps
    and keeps the task's stop (`.task`), so that subagent stops alone. A call or task that
    matches nothing (an older host names no call) stays its own row.
- **Tokens.** `AgentRow.tokens` (`TokenCount.valid`) shows in the row's detail line as
  `AgentRow.tokensText`: "850 tokens", "12.3k tokens", "1.2M tokens". No count, no text.
- **Text.** Titles go through `CardText.plain` at `AgentRow.titleLimit` (120): ANSI,
  bidirectional overrides, control and hidden characters removed, one line.
- **Open** (Return, a click; `openAgent`): a subagent shows its strip (`reveal(stripId:in:)`
  widens the window with `showEarlier()` until the strip is drawn, opens it, puts
  `turnCursorId` on it and focuses the conversation); a Claude task sends
  `runCommand(.taskOutput(id:))`, whose answer is the command card above the composer; a
  Codex task has nothing to open; the main agent jumps to the newest row.
- **Stop** (`x`; `stopAgent`): a background task goes through `stopBackgroundTask`, which
  sends `runCommand(.stopTask(id:), requestId:)` (the driver's `stop_task` for Claude,
  `thread/backgroundTerminals/terminate` for Codex; no presence, as for ⌘.). It sends
  nothing while a stop of that task is awaited (the inspector's Stop pressed twice), nor for
  a session in a terminal. A subagent run in the background is its task row, stopped the
  same way ("Stop"). Any other subagent, and the main agent, is stopped with
  `interrupt(sessionId:)`, labelled "Interrupt turn": a foreground Claude subagent has no
  task the client can name, and Codex has no request that stops one subagent.
- **Answers.** Two things are kept apart. `AgentsViewState.pending` is, per session, the
  stops sent and not answered (`PendingStop`: task id, request id and `sentAt`, oldest
  first, at most 64); only an answer removes one, or giving up on it: `failCommands` (a
  dropped link, `handoffLinkLost`; no answer within `commandAnswerWindow`, 15 s, on `tick`
  via `expireCommands`) refuses each stop sent before its cutoff with the offline or
  no-answer message, so its row can be stopped again. `stops` is what each task's row shows (stopping,
  stopped, refused). A `commandOutput(… .stopTask, .done, requestId:)` settles the stop
  with that id (an id never sent settles nothing); one without an id (an older host) settles
  the oldest. A `failure` answering `runCommand` with item `stopTask` settles the stop its
  `HostErrorSubject.requestId` names (an id never sent settles nothing), refused with the
  host's text (sanitized, shown in red); from an older host, which names none, the oldest. An older
  host's `error` refuses every stop awaited. A list update that ends a task shows it
  stopped but leaves its awaited answer in the queue, so the next answer still lands on the
  right stop.
- **Interrupt refused.** A `failure` answering `interrupt` (the host has no driver for the
  session: "no turn is running") replaces the "Interrupt sent" toast with "Couldn't
  interrupt <session>: <reason>" (`interruptRefused`).
- **In a terminal** (`SessionInfo.drive == .terminal`): `AgentRows.Sources.canStop` is
  false, so no row has a stop; the view says "Open in a terminal — stop it there."
  (`AppModel.inTerminalNote`); `runningAgents(in:)` is 0, so the strip is hidden.
- **Stop all** (⌃X ⌃K): `.armStopAll` stamps `chordStartedAt`; ⌃K within
  `AgentsViewState.chordWindow` (1.5 s) sets `confirmingStopAll` when any row can be
  stopped. The bar says what will happen (`AppModel.stopAllQuestion`: "Stop 2 background
  tasks and interrupt the turn?", "Stop 1 background task?", "Interrupt the turn?"). Return
  (`confirmStopAll`) stops every task that can be stopped and interrupts once when any row's
  stop is an interrupt. Escape takes the question back.
- **Settling.** After an interrupt from the view or "Stop all", `x` and Return are taken and
  do nothing for `AgentsViewState.settleDuration` (0.6 s): a repeated `x` never interrupts
  twice, and the Return after the yes never opens a row.
- **Highlight.** `Open` keeps the highlighted row's id and index. When that row goes, the
  row now at its index (or the last) is highlighted, never the first; with no rows, none.
- **Focus.** `toggleAgents()` (⌘⇧A, the palette row, the strip, `Session › Agents…`)
  opens only over a live shown session, closes the palette, raises the backdrop and gives up
  the composer's keyboard; the coordinator remembers where focus was (`.transient(.agents)`).
  `closeAgents()` (Escape, ⌘⇧A, a click on the backdrop) returns it there. A switch to
  another session, area or project closes it (`closeCommandTransients`). Moves are taken but
  do nothing while "Stop all?" asks, so they never reach the conversation behind. ⌘K
  replaces the view; the palette then returns focus where the view took it from.
- **Header chip.** `RunningAgentsChip` ("N agents") shows in the session header while
  `runningAgents(in:)` (running subagent calls, counted without building rows, plus live
  tasks) is above 0; its help is `RunningAgentsChip.help`. Below the `chips` fit the chip is
  left off the line and its help is listed in the "…" menu. The inspector's Agents part lists the rows.
- **Older hosts.** Without `startedAt`, `toolUseId` and `tokens`, the view is as before:
  a task's start is when this client first saw it listed, a Claude agent run in the
  background can appear twice (its launching call, done once launched, and its task), no
  row shows tokens, and a `failure` without a request id settles the oldest awaited stop.

## Plan mode at start

`PermissionModeStyle.startModes` is `[.rules, .acceptEdits, .plan, .bypass]` (keys 1–4 in
New session and the supervisor's start picker). A start in any mode but `rules` is signed
from a laptop (`sendStart`).

## Settings › Agents

`AgentSettingsCard.notes(for:)` adds two lines to the Codex card: the supported version
(`AgentSettingsCard.supportedCodex`, equal to the host's `CodexVersionGate.supported`, which
a test checks) and that trust questions are answered in a terminal. An agent the host can't
use shows the host's reason (`AgentStatus.unusableReason`, cut to 120 characters) instead of
"Installed, not answering".
