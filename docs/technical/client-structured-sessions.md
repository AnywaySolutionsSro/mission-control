# Client model for structured sessions

How the macOS client sends messages into a running turn, cycles permission modes, runs
commands from the palette and the `/` list, and draws what a structured session adds to the
conversation (notices, nested subagent work). The wire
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
  - `terminal(reason)` → `.openTerminal(reason:)`. The reason shows as a toast, and the
    session's terminal pane opens.
  - `ui(surface)` → `.show(surface, argument:)`. The surface is the model or effort menu,
    the mode, Plan, rename, resume, help (the palette) or End session. An `unknown`
    surface is left out.
  - `native(name)` → `CommandPalette.nativeAction`:
    - **Panels.** MCP, context, usage, status, rules, hooks and memory become
      `.openPanel(SessionPanel)`. Until the panels land, a panel sends its command and the
      answer shows in the output view.
    - **Arguments.** `review`, `addDirectory` and `goal` become `.needsArgument`, and so
      does a `compact` with instructions that don't pass.
    - **Run at once.** `compact`, `newConversation`, `fork` (latest), `reloadPlugins`,
      `reloadSkills`, `export`, `queueList` and `cleanBackground` become `.run`.
    - **Left out.** Commands about one message or task (`rewindFiles`,
      `rewindConversation`, `stopTask`, `taskOutput`, `queueDelete`) belong to those
      items' menus.
  - `changesUserConfig` sets `caution` ("Changes your Claude settings").
  - `keyHint` is nil until the shortcut table exists.
- **Typed commands.** `sendComposer` calls `runTypedCommand` (`Model/AppModel+CommandActions.swift`).
  `CommandPalette.resolve(typed:catalog:refs:)` matches the name, then an alias.
  - An unknown name, or a passthrough command, returns nil, and the text is sent as typed.
  - A native or UI command never reaches the agent as text. One Octopod has nothing for
    (for example `/rewind`) is refused with a toast, and the draft stays.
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
- **Running.** `runSessionCommand` sends `.runCommand(sessionId:command:proof: nil)` only on
  a live link. A command is never queued; a refusal shows "Not connected: the command was
  not sent." A dry-run `rewindFiles` records its item in `rewindPreviews`.
- **State.** `AppModel.palette` (`PaletteState`), `commandArgument` (`CommandArgumentRequest`),
  `commandBackdrop` and `commandOutputs`.
  - The palette and the sheet add `TextInput.palette` / `.commandArgument` to
    `editingFields`, so the window's single-letter keys stay off.
  - Each remembers where focus came from (`FocusReturn`: the composer, the search field, or
    nothing) and gives it back on close.
  - Changing the session, area or project closes both (`closeCommandTransients`). A
    session that goes takes its rows, answers and transients (`reconcileCommands`).
- **Keys.** ⌘K is `KeyIntent.openPalette` (`KeyMap`), also a Session menu item (`AppScenes`).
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
  - Transitions are `CommandMotion`: `Motion.quick` with a slight scale, or a 0.1 s fade
    under Reduce Motion.
- **Caret.** `ComposerEditorCoordinator.show` keeps the caret when text is only appended.
  When a completion or a palette row fills the composer, `ComposerEditor.caretRequest` goes
  up (`Composer.acceptedCount`, `AppModel.composerCaretRequest`). `place` then discards and
  ends any input-method composition, sets the text, and puts the caret at the end. Its own
  text change is not reported back as typing.
- **Answers.** `.commandOutput` becomes `ShownCommandOutput` (`Model/Session/ShownCommandOutput.swift`),
  sanitized and cut once when it arrives (`AppModel+CommandAnswers.swift`). Each answer is a
  new card with its own `id`. A session the client doesn't know is ignored.
  - `CommandOutputView` draws text, tables (200 rows, 8 columns), MCP servers, rewind
    previews and links.
  - A rewind preview carries the item of this client's last dry run (`rewindItem`).
    **Rewind files** shows only while that item is still the last dry run
    (`canConfirmRewind`). Any other answer, or closing the card, forgets the dry run.
    `confirmRewind` checks again before it sends `dryRun: false`, and keeps the preview if
    the send fails.
  - A link is text with Copy (⌘⇧C) and Open (⌘⇧O). It is never opened by itself. Open
    appears only for a clean `http`/`https` URL with a host and no user name or password.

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
